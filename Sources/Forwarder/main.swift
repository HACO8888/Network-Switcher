// Network Switcher 轉發器
//
// 在本機收原生 DNS 查詢(UDP + TCP),原封不動 POST 到 DoH 端點,再把回應送回去。
// DoH 傳的就是 RFC 1035 的原始封包,所以這裡完全不需要解析 DNS 內容。
//
//   networkswitcher-forwarder --listen 127.0.0.1 --upstream https://dns.example.com/dns-query
//
// 上游主機名的解析靠 /etc/hosts 釘死 — 這支程式跑起來時,系統 DNS 已經指向它自己。

import Foundation
import Network

// MARK: - 參數

func parseArguments() -> (listen: String, port: UInt16, upstreams: [URL]) {
    var listen = "127.0.0.1"
    var port: UInt16 = 53
    var upstreams: [URL] = []
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let flag = it.next() {
        switch flag {
        case "--listen":
            if let v = it.next() { listen = v }
        case "--port":
            if let v = it.next(), let n = UInt16(v) { port = n }
        case "--upstream":
            if let v = it.next(), let url = URL(string: v) { upstreams.append(url) }
        default:
            break
        }
    }
    return (listen, port, upstreams)
}

let (listenAddress, listenPort, upstreams) = parseArguments()
guard !upstreams.isEmpty else {
    FileHandle.standardError.write(Data("需要至少一個 --upstream\n".utf8))
    exit(2)
}

// MARK: - DoH 查詢

/// 所有查詢共用一個 session,才能重用 HTTP/2 連線 — 每次查詢重新握手會慢上十倍。
///
/// 但共用的連線會跟著舊網路一起死:有線換 Wi-Fi、睡醒、VPN 上下線之後,連線池裡的那條
/// 還在、送出去卻石沉大海,每個查詢都要等滿逾時,從外面看就是「DNS 突然全死」。
/// 原本的對策是連續失敗三十次之後把自己砍掉重來 —— 那是三十個使用者等不到的查詢。
/// 現在網路一變就換一個新的 session,失敗累積到幾次也換,行程不必死。
enum Upstream {
    private static let lock = NSLock()
    private static var session = make()
    private static var streak = 0
    private static var renewedAt = Date.distantPast

    private static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["accept": "application/dns-message"]
        return URLSession(configuration: config)
    }

    /// 在鎖裡面就把工作建好、送出去。先交出 session 再讓呼叫端建的話,中間剛好 renew()
    /// 讓它失效,`dataTask` 會丟例外把整支行程帶走 —— 而換網路正是查詢最密集的時候。
    static func send(_ request: URLRequest, _ done: @escaping (Data?, URLResponse?) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        session.dataTask(with: request) { data, response, _ in done(data, response) }.resume()
    }

    static func renew(_ why: String) {
        lock.lock()
        let old = session
        session = make()
        streak = 0
        renewedAt = Date()
        lock.unlock()
        // 已經送出去的讓它自己結束;失敗的那些會在新 session 上重試一次。
        old.finishTasksAndInvalidate()
        note("重建上游連線:\(why)")
    }

    static func record(success: Bool) {
        lock.lock()
        streak = success ? 0 : streak + 1
        // 真的沒網路時也會連續失敗,那時一直重建沒有意義,還會把 log 寫滿。
        let stuck = streak >= 5 && Date().timeIntervalSince(renewedAt) > 30
        lock.unlock()
        if stuck { renew("連續 5 次查詢沒有回應") }
    }
}

/// 每個上游最近一次失敗的時間。剛失敗過的排到後面 —— 主要的那台掛掉時,
/// 不要讓每一個查詢都先花四秒去確認它還是掛的。三十秒後自然會再試它。
enum UpstreamOrder {
    private static let lock = NSLock()
    private static var failedAt: [Int: Date] = [:]

    static func order() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let down = Set(failedAt.filter { now.timeIntervalSince($0.value) < 30 }.keys)
        return upstreams.indices.filter { !down.contains($0) } + upstreams.indices.filter(down.contains)
    }

    static func mark(_ i: Int, ok: Bool) {
        lock.lock()
        defer { lock.unlock() }
        failedAt[i] = ok ? nil : Date()
    }
}

/// 依序試每個上游,全部失敗再從頭試最後一次。
///
/// 重試是為了「連線已經斷了但還不知道」的那一次:POST 不會被 URLSession 自動重送,
/// 不重試的話每次閒置過後第一個查詢都會掉,使用者感覺到的就是「點了要愣一下」。
func resolve(_ query: Data, done: @escaping (Data?) -> Void) {
    let order = UpstreamOrder.order()
    ask(query, plan: order + order.prefix(1), done: done)
}

func ask(_ query: Data, plan: [Int], done: @escaping (Data?) -> Void) {
    guard let i = plan.first else {
        Upstream.record(success: false)
        return done(nil)
    }
    var request = URLRequest(url: upstreams[i])
    request.httpMethod = "POST"
    request.setValue("application/dns-message", forHTTPHeaderField: "content-type")
    request.httpBody = query

    Upstream.send(request) { data, response in
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        // DNS 標頭就有 12 個位元組,更短的不是 DNS 回應。
        if code == 200, let data, data.count >= 12 {
            UpstreamOrder.mark(i, ok: true)
            Upstream.record(success: true)
            done(data)
        } else {
            UpstreamOrder.mark(i, ok: false)
            ask(query, plan: Array(plan.dropFirst()), done: done)
        }
    }
}

/// 問不到就老實回 SERVFAIL,不要裝死。
///
/// 不回的話客戶端要等自己的逾時再重送好幾輪,一個網頁可以轉上半分鐘的圈;
/// 回 SERVFAIL 它立刻知道這次不行。做法是原封不動退回查詢,只改標頭的旗標。
func servfail(_ query: Data) -> Data? {
    guard query.count >= 12 else { return nil }
    var out = [UInt8](query)
    out[2] = (out[2] & 0x79) | 0x80        // QR=1,保留 opcode 與 RD,清掉 AA、TC
    out[3] = 0x80 | 2                      // RA=1,RCODE=2
    return Data(out)
}

/// UDP 單一封包放不下的回應改成「被截斷」,客戶端會改用 TCP 再問一次。
/// 直接送的話超過系統上限(9216)會無聲失敗,那個名字就永遠解不出來。
func fitUDP(_ answer: Data, query: Data) -> Data {
    guard answer.count > 4096, var out = servfail(query).map({ [UInt8]($0) }) else { return answer }
    out[2] |= 0x02
    out[3] = 0x80
    return Data(out)
}

// 換網路就換連線。第一次回呼是「現在的狀態」,不是變化,不必動作。
//
// 只看**主要介面與閘道**,而且等安靜一秒才動。原本連整份介面清單都比,WARP 開關一次、
// 隧道多一個 utun 就連發好幾次 —— 每次都丟掉還好好的連線,下一個查詢又要重新握手。
let pathQueue = DispatchQueue(label: "path")
let pathMonitor = NWPathMonitor()
var settledPath: String?
var pendingRenew: DispatchWorkItem?
pathMonitor.pathUpdateHandler = { path in
    guard path.status == .satisfied else { return }
    let now = "\(path.availableInterfaces.first?.name ?? "") \(path.gateways)"
    pendingRenew?.cancel()
    guard settledPath != nil else { settledPath = now; return }
    let item = DispatchWorkItem {
        guard settledPath != now else { return }
        settledPath = now
        Upstream.renew("網路變更(\(now))")
    }
    pendingRenew = item
    pathQueue.asyncAfter(deadline: .now() + 1, execute: item)
}

// MARK: - 監聽器健康狀況
//
// listener 進入 failed 之後就不再收封包,但行程本身還活著 —— launchd 的 KeepAlive
// 只看行程在不在,救不了這種「人在心不在」的狀態,對外的症狀是 DNS 整個停擺。
// 所以出事就主動退出,讓 launchd 用乾淨的狀態重新拉起來。

let noteStamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss"
    return f
}()

func note(_ message: String) {
    // 沒有時間的紀錄沒辦法跟 helper 的 log 對照。
    FileHandle.standardOutput.write(Data("\(noteStamp.string(from: Date()))  \(message)\n".utf8))
}

func watch(_ listener: NWListener, _ kind: String) {
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
            note("\(kind) \(listenAddress):\(listenPort) 開始監聽")
        case .failed(let error):
            note("!! \(kind) 監聽器失效:\(error) — 退出讓 launchd 重啟")
            exit(1)
        case .cancelled:
            note("!! \(kind) 監聽器被取消 — 退出讓 launchd 重啟")
            exit(1)
        default:
            break
        }
    }
}

// MARK: - UDP

func serveUDP() {
    let params = NWParameters.udp
    params.requiredLocalEndpoint = NWEndpoint.hostPort(
        host: NWEndpoint.Host(listenAddress), port: NWEndpoint.Port(rawValue: listenPort)!)
    params.allowLocalEndpointReuse = true

    guard let listener = try? NWListener(using: params) else {
        FileHandle.standardError.write(Data("UDP \(listenPort) 綁定失敗\n".utf8))
        exit(1)
    }
    watch(listener, "UDP")

    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        connection.receiveMessage { data, _, _, _ in
            guard let data, !data.isEmpty else { return connection.cancel() }
            resolve(data) { answer in
                guard let answer = answer.map({ fitUDP($0, query: data) }) ?? servfail(data) else {
                    return connection.cancel()
                }
                connection.send(content: answer, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }
    listener.start(queue: .global())
}

// MARK: - TCP
//
// DNS over TCP 的每個訊息前面有兩個位元組的長度前綴,收送都要處理。

func serveTCP() {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = NWEndpoint.hostPort(
        host: NWEndpoint.Host(listenAddress), port: NWEndpoint.Port(rawValue: listenPort)!)
    params.allowLocalEndpointReuse = true

    guard let listener = try? NWListener(using: params) else {
        FileHandle.standardError.write(Data("TCP \(listenPort) 綁定失敗\n".utf8))
        exit(1)
    }
    watch(listener, "TCP")

    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        readTCPMessage(on: connection)
    }
    listener.start(queue: .global())
}

func readTCPMessage(on connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { header, _, _, error in
        guard let header, header.count == 2, error == nil else { return connection.cancel() }
        let length = Int(header[header.startIndex]) << 8 | Int(header[header.startIndex + 1])
        guard length > 0, length <= 65535 else { return connection.cancel() }

        connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, err in
            guard let body, body.count == length, err == nil else { return connection.cancel() }
            resolve(body) { answer in
                guard let answer = answer ?? servfail(body) else { return connection.cancel() }
                var framed = Data([UInt8(answer.count >> 8), UInt8(answer.count & 0xFF)])
                framed.append(answer)
                connection.send(content: framed, completion: .contentProcessed { _ in
                    // 同一條連線可以再送下一個查詢。
                    readTCPMessage(on: connection)
                })
            }
        }
    }
}

pathMonitor.start(queue: pathQueue)
serveUDP()
serveTCP()
dispatchMain()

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

/// 連線設定共用一個 session,才能重用 HTTP/2 連線 — 每次查詢重新握手會慢上十倍。
let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 5
    config.httpMaximumConnectionsPerHost = 8
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
}()

// 上游連續解不出來就重啟自己。
//
// URLSession 的連線池在網路整個換掉之後(有線換 Wi-Fi、VPN 上下線)有機會卡在
// 一個永遠不會恢復的狀態:行程活著、埠也還監聽著,但每個查詢都石沉大海。
// 從外面看就是「DNS 突然全死」,而且不會自己好。重啟能重建整個 session。
//
// 門檻放寬,因為真的沒網路時也會連續失敗 —— 那種情況重啟沒有意義,只是白費力氣。
enum UpstreamHealth {
    private static let restartAfter = 30
    private static let lock = NSLock()
    private static var streak = 0

    static func record(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if success {
            streak = 0
            return
        }
        streak += 1
        if streak >= restartAfter {
            note("!! 上游連續 \(streak) 次沒有回應 — 退出讓 launchd 重建連線")
            exit(1)
        }
    }
}

/// 依序試每個上游,第一個成功就回傳。
func resolve(_ query: Data, attempt: Int = 0, done: @escaping (Data?) -> Void) {
    guard attempt < upstreams.count else {
        UpstreamHealth.record(success: false)
        return done(nil)
    }

    var request = URLRequest(url: upstreams[attempt])
    request.httpMethod = "POST"
    request.setValue("application/dns-message", forHTTPHeaderField: "content-type")
    request.setValue("application/dns-message", forHTTPHeaderField: "accept")
    request.httpBody = query

    session.dataTask(with: request) { data, response, _ in
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200, let data, !data.isEmpty {
            UpstreamHealth.record(success: true)
            done(data)
        } else {
            resolve(query, attempt: attempt + 1, done: done)
        }
    }.resume()
}

// MARK: - 監聽器健康狀況
//
// listener 進入 failed 之後就不再收封包,但行程本身還活著 —— launchd 的 KeepAlive
// 只看行程在不在,救不了這種「人在心不在」的狀態,對外的症狀是 DNS 整個停擺。
// 所以出事就主動退出,讓 launchd 用乾淨的狀態重新拉起來。

func note(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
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
                guard let answer else { return connection.cancel() }
                connection.send(content: answer, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }
    listener.start(queue: .global())
}

// MARK: - TTCP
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
                guard let answer else { return connection.cancel() }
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

serveUDP()
serveTCP()
dispatchMain()

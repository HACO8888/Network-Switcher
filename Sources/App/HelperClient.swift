// 與特權助手溝通(unix socket,一行指令、一行 JSON)。

import Foundation

enum HelperError: LocalizedError {
    /// 連不上 socket:沒安裝、或正在重啟。
    case unreachable
    /// 連上了,但在時限內沒有回應。
    case timeout
    /// 助手明確說不行,附原因。
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: "特權助手沒有在執行。剛裝好或剛更新的話等幾秒;一直這樣就重跑 sudo ./install.sh"
        case .timeout: "特權助手太久沒有回應"
        case .refused(let why): why
        }
    }

    /// 助手本身有問題,而不是這個動作被拒絕。
    var isConnectionProblem: Bool {
        if case .refused = self { false } else { true }
    }
}

struct HelperState {
    var mode = "unknown"
    var service = ""
    var servers: [String] = []
    var online = true
    var dnsHealthy = true
    var activity = ""
    var warp = "absent"
    var relayPolicy = "auto"
    var relayMode = "off"
    var relayRunning = false
    var relayWanted = false
    var relayProblem = ""
    var relayRoutes = 0
    var relayAuto = 0
    var relayNetwork = ""
    var relayVerdict = "unknown"
    var tailscale = "absent"
    var tailscaleWarnings = 0

    init() {}

    init(_ json: [String: Any]) {
        mode = json["mode"] as? String ?? mode
        service = json["service"] as? String ?? service
        servers = json["servers"] as? [String] ?? servers
        online = json["online"] as? Bool ?? online
        dnsHealthy = json["dnsHealthy"] as? Bool ?? dnsHealthy
        activity = json["activity"] as? String ?? activity
        warp = json["warp"] as? String ?? warp
        relayPolicy = json["relayPolicy"] as? String ?? relayPolicy
        relayMode = json["relayMode"] as? String ?? relayMode
        relayRunning = json["relayRunning"] as? Bool ?? relayRunning
        relayWanted = json["relayWanted"] as? Bool ?? relayRunning
        relayProblem = json["relayProblem"] as? String ?? relayProblem
        relayRoutes = (json["relayRoutes"] as? [String])?.count ?? relayRoutes
        relayAuto = json["relayAuto"] as? Int ?? relayAuto
        relayNetwork = json["relayNetwork"] as? String ?? relayNetwork
        relayVerdict = json["relayVerdict"] as? String ?? relayVerdict
        tailscale = json["tailscale"] as? String ?? tailscale
        tailscaleWarnings = json["tailscaleWarnings"] as? Int ?? tailscaleWarnings
    }

    var warpInstalled: Bool { warp != "absent" }
    var tailscaleInstalled: Bool { tailscale != "absent" }
    var tailscaleHealthy: Bool { tailscale == "Running" && tailscaleWarnings == 0 }
    var tailscaleLabel: String {
        switch tailscale {
        case "absent": "未安裝"
        case "Running": tailscaleWarnings == 0 ? "正常" : "\(tailscaleWarnings) 個警告"
        case "Stopped": "已停用"
        case "NoState", "Starting": "連線中"
        case "NeedsLogin": "需要登入"
        case "unknown": "讀不到"
        default: tailscale
        }
    }
}

enum Helper {
    static let path = "/var/run/tw.haco.networkswitcher.sock"

    /// 查詢很快就該回來;超過就是助手有事,別讓畫面跟著等。
    static let queryTimeout = 10
    /// 會改東西的指令:切換前要實際查詢解析器、開跳板要建 SSH,慢的時候幾十秒。
    /// 但也不能無限等 —— 助手若卡住,這裡沒有上限就會一路卡著不放。
    static let actionTimeout = 90

    /// 會擋住呼叫的執行緒,一律從背景呼叫。
    static func send(_ command: String, timeout: Int = actionTimeout) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError.unreachable }
        defer { close(fd) }

        // 助手剛好在這一刻重啟的話,往斷掉的 socket 寫會收到 SIGPIPE ——
        // 預設動作是結束整個 App,圖示就從選單列消失了,沒有任何訊息。
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { src in
                strncpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), src, 103)
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard ok == 0 else { throw HelperError.unreachable }

        // 一次 write 不保證寫完 —— 匯入 WireGuard 設定時酬載有好幾 KB。
        let bytes = Array((command + "\n").utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw HelperError.unreachable }
            sent += n
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while data.last != 0x0A {
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { throw HelperError.timeout }
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        // 話講到一半就斷線 = 助手在重啟,不是「回應格式錯誤」。
        guard !data.isEmpty else { throw HelperError.unreachable }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HelperError.refused("助手回應無法解讀")
        }
        guard json["ok"] as? Bool == true else {
            throw HelperError.refused(json["error"] as? String ?? "未知錯誤")
        }
        return json
    }

    /// 在背景送指令。JSON 字典不是 Sendable,包一層帶過執行緒邊界;內容送出後沒有人會再改它。
    struct Reply: @unchecked Sendable { let json: [String: Any] }

    static func request(_ command: String, timeout: Int = actionTimeout) async -> Result<Reply, HelperError> {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    done.resume(returning: .success(Reply(json: try send(command, timeout: timeout))))
                } catch {
                    done.resume(returning: .failure(error as? HelperError ?? .refused(error.localizedDescription)))
                }
            }
        }
    }
}

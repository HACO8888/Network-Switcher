// Sources/Helper/BypassCore.swift
// 逐目標自動繞道:純函式層(可測)。執行層在 Bypass.swift。
//
// 原本的跳板判斷是「整個網路擋不擋 Tailscale」—— 一個布林值決定所有東西走不走跳板。
// 但網路擋的往往是一部分:校網用 SNI 黑名單、家用線路逐連線換出口、只有部分出口 reset。
// 這裡改成每個目的地各自挑路:直連、WARP、跳板,取第一個通的。

import Foundation

/// 監看目標:網域或 IP,可帶埠。`example.com`、`example.com:8443`、`192.0.2.7:22`。
struct BypassTarget: Hashable {
    let host: String
    let port: Int

    var isIP: Bool { Prefix(host) != nil }
    /// 443 不寫出來 —— 既有的監看清單全是裸網域,改格式不能讓它們變成另一筆。
    var key: String { port == 443 ? host : "\(host):\(port)" }
    /// 443 與 8443 用 TLS 量(SNI 過濾要握完手才看得出來),其他埠只量 TCP 連得上。
    var usesTLS: Bool { port == 443 || port == 8443 }

    static func parse(_ raw: String) -> BypassTarget? {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        var host = text
        var port = 443
        if let colon = text.lastIndex(of: ":"), text.filter({ $0 == ":" }).count == 1 {
            guard let p = Int(text[text.index(after: colon)...]), (1...65535).contains(p) else { return nil }
            port = p
            host = String(text[..<colon])
        }
        // 帶長度的網段不收:量不到「一個網段通不通」,只量得到其中一台。
        if host.contains("/") { return nil }
        let isIPv4 = host.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
        if isIPv4 {
            guard Prefix(host) != nil else { return nil }
        } else {
            // 這個字串會被拼進跳板主機上的 shell 指令 —— 格式必須嚴格。
            guard host.range(of: #"^[a-z0-9]([a-z0-9\-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9\-]*[a-z0-9])?)+$"#,
                              options: .regularExpression) != nil else { return nil }
        }
        return BypassTarget(host: host, port: port)
    }
}

enum BypassRoute: String {
    case direct, warp, relay
}

enum BypassPolicy {
    /// nil 代表「沒量到」—— 跟「量了、不通」(false)不同,不能拿來排除一條路。
    ///
    /// WARP 開著:WARP 優先。使用者開 WARP 就是要它當出口,「直連也通」不是加排除的理由。
    /// WARP 不通時改直連(= 加進 WARP 排除);直連**沒量過**也先試 —— WARP 開著時
    /// 沒排除的目的地從實體介面一定不通,不排除就永遠量不到,排除之後下一輪就量得到了。
    /// **WARP 開著時不選跳板**:2026-12-15 實測(WARP 2026.9、MASQUE、Daemon 模式),
    /// WARP 連著時 sshuttle 的 pf 重導完全失效 —— 綁不綁介面都一樣,重開 sshuttle 也一樣,
    /// 連線照樣直接出去(connect 300 ms,不是本機接手的 0 ms)。選了也是黑洞。
    ///
    /// WARP 關著:直連優先,不通才跳板。
    /// 每條路都沒量到通:回 nil,呼叫端維持原狀(不知道的時候不動)。
    static func choose(warpOn: Bool, direct: Bool?, warp: Bool?, relay: Bool?) -> BypassRoute? {
        if warpOn {
            if warp == true { return .warp }
            if warp == false, direct != false { return .direct }
            return nil
        }
        if direct == true { return .direct }
        if relay == true { return .relay }
        return nil
    }

    /// 被動偵測看到的位址該不該理。私有網段、tailnet、群播、迴路一律不理 ——
    /// 這些不可能是「被外面的網路擋」,而且導進跳板一定不通(跳板主機在公網上)。
    static func ignorable(_ ip: String) -> Bool {
        guard let p = Prefix(ip), !p.isV6 else { return true }
        return Relay.bypassSubnets.contains { Prefix($0)?.overlaps(p) ?? false }
            || (Prefix("0.0.0.0/8")?.overlaps(p) ?? false)
    }
}

// MARK: - 被動偵測

struct TCPEvent: Equatable {
    enum Kind: Equatable { case synOut, synAckIn, rstIn }
    let kind: Kind
    let remote: String
    let port: Int
    let at: TimeInterval
}

enum TCPDumpLine {
    /// `tcpdump -l -n -tt` 的一行:
    ///
    ///     1765800000.123456 IP 192.168.20.101.54321 > 192.0.2.7.443: Flags [S], seq 1, ...
    ///
    /// 方向靠本機位址判斷:來源是自己 = 送出去的。IPv6(`IP6`)先不處理。
    static func parse(_ line: String, local: String) -> TCPEvent? {
        let cols = line.split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 7, cols[1] == "IP", cols[3] == ">",
              let at = TimeInterval(cols[0]) else { return nil }
        guard let src = endpoint(String(cols[2])),
              let dst = endpoint(String(cols[4].dropLast()))   // 去掉結尾的 ':'
        else { return nil }
        guard let flagsStart = line.range(of: "Flags [") else { return nil }
        let rest = line[flagsStart.upperBound...]
        guard let close = rest.firstIndex(of: "]") else { return nil }
        let flags = rest[..<close]

        if src.ip == local {
            // 只認純 SYN(連線的第一個封包),不認 SYN-ACK(那是我們當伺服器)。
            return flags == "S" ? TCPEvent(kind: .synOut, remote: dst.ip, port: dst.port, at: at) : nil
        }
        if dst.ip == local {
            if flags == "S." { return TCPEvent(kind: .synAckIn, remote: src.ip, port: src.port, at: at) }
            if flags.hasPrefix("R") { return TCPEvent(kind: .rstIn, remote: src.ip, port: src.port, at: at) }
        }
        return nil
    }

    /// `192.0.2.7.443` → (192.0.2.7, 443)
    private static func endpoint(_ s: String) -> (ip: String, port: Int)? {
        guard let dot = s.lastIndex(of: "."), let port = Int(s[s.index(after: dot)...]) else { return nil }
        let ip = String(s[..<dot])
        return Prefix(ip) == nil ? nil : (ip, port)
    }
}

/// 被動偵測的候選:訊號只是**嫌疑**,真的改路由前執行層還要量一次。
struct PassiveCandidate: Hashable {
    enum Reason: String { case reset, timeout }
    let ip: String
    let port: Int
    let reason: Reason
}

/// 從 SYN / SYN-ACK / RST 的序列認出兩種被擋的樣子:
///
/// - **握手階段被 reset**:送出 SYN 之後幾秒內就收到 RST。SNI 過濾的典型樣子是
///   TCP 握完、ClientHello 一送出去就被 reset(2026-07 校網與家用線路對 Tailscale 都是這樣)。
///   一般的連線關閉也會有 RST,但那發生在連線用了一陣子之後 —— 時間窗把它們濾掉。
/// - **SYN 沒人回**:同一個目的地連送三次 SYN 都沒等到 SYN-ACK(IP 黑名單直接丟包的樣子)。
///
/// 同一個目的地要累積到門檻才算數,單次失敗不算 —— 對方伺服器偶爾掛掉不該變成改路由。
struct PassiveTracker {
    static let resetWindow: TimeInterval = 3      // SYN 之後多久內的 RST 算「握手階段」
    static let resetThreshold = 3                 // 幾次才算數
    static let resetMemory: TimeInterval = 600    // 多久以前的 reset 不再累計
    static let synThreshold = 3
    static let synWindow: TimeInterval = 20
    static let capacity = 4096                    // 表格上限,超過就整批丟掉舊的

    private var lastSyn: [String: TimeInterval] = [:]
    private var pending: [String: (first: TimeInterval, count: Int)] = [:]
    private var resets: [String: [TimeInterval]] = [:]

    private static func key(_ ip: String, _ port: Int) -> String { "\(ip):\(port)" }

    mutating func feed(_ e: TCPEvent) -> PassiveCandidate? {
        let k = Self.key(e.remote, e.port)
        switch e.kind {
        case .synOut:
            lastSyn[k] = e.at
            if let p = pending[k], e.at - p.first < Self.synWindow {
                pending[k] = (p.first, p.count + 1)
                if p.count + 1 >= Self.synThreshold {
                    pending[k] = nil
                    return PassiveCandidate(ip: e.remote, port: e.port, reason: .timeout)
                }
            } else {
                pending[k] = (e.at, 1)
            }
        case .synAckIn:
            pending[k] = nil
        case .rstIn:
            pending[k] = nil
            guard let s = lastSyn[k], e.at - s >= 0, e.at - s < Self.resetWindow else { return nil }
            var list = (resets[k] ?? []).filter { e.at - $0 < Self.resetMemory }
            list.append(e.at)
            if list.count >= Self.resetThreshold {
                resets[k] = nil
                return PassiveCandidate(ip: e.remote, port: e.port, reason: .reset)
            }
            resets[k] = list
        }
        if lastSyn.count > Self.capacity { lastSyn.removeAll() }
        if pending.count > Self.capacity { pending.removeAll() }
        if resets.count > Self.capacity { resets.removeAll() }
        return nil
    }
}

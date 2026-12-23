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
    /// closeOut:我們自己先送了 FIN 或 RST。
    enum Kind: Equatable { case synOut, synAckIn, rstIn, closeOut }
    let kind: Kind
    let remote: String
    let port: Int
    let at: TimeInterval
    /// 本機埠。同一個目的地同時有好幾條連線,沒有它就分不出 RST 是哪一條的。
    var localPort = 0
    /// TCP 序號(tcpdump 要帶 `-S`,否則印的是相對值)。
    var seq: UInt32?
}

enum TCPDumpLine {
    /// `tcpdump -l -n -tt -S` 的一行:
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
        let seq = rest.range(of: "seq ").flatMap { UInt32(rest[$0.upperBound...].prefix { $0.isNumber }) }

        if src.ip == local {
            let kind: TCPEvent.Kind
            // 只認純 SYN(連線的第一個封包),不認 SYN-ACK(那是我們當伺服器)。
            if flags == "S" { kind = .synOut }
            else if flags.contains("F") || flags.contains("R") { kind = .closeOut }
            else { return nil }
            return TCPEvent(kind: kind, remote: dst.ip, port: dst.port, at: at, localPort: src.port, seq: seq)
        }
        if dst.ip == local {
            if flags == "S." {
                return TCPEvent(kind: .synAckIn, remote: src.ip, port: src.port, at: at, localPort: dst.port, seq: seq)
            }
            if flags.hasPrefix("R") {
                return TCPEvent(kind: .rstIn, remote: src.ip, port: src.port, at: at, localPort: dst.port, seq: seq)
            }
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
    /// refused:SYN 直接被 RST(連握手都沒有)。
    enum Reason: String { case reset, timeout, refused }
    let ip: String
    let port: Int
    let reason: Reason
}

/// 從 SYN / SYN-ACK / RST 的序列認出三種被擋的樣子:
///
/// - **握手階段被 reset**:TCP 握完、ClientHello 一送出去就被 reset(SNI 過濾,
///   2026-07 校網與家用線路對 Tailscale 都是這樣)。
/// - **SYN 沒人回**:同一條連線的 SYN 重送三次都沒等到 SYN-ACK(IP 黑名單直接丟包)。
/// - **SYN 被直接拒絕**。
///
/// 「握手階段」靠**序號**認,不靠時間。原本是「送出 SYN 之後三秒內收到同一個目的地的 RST」,
/// 而且不分連線 —— 於是伺服器收掉一條閒置的**舊**連線時送的 RST,只要剛好落在一條**新**連線
/// 開始之後,就被當成新連線被擋。瀏覽器對同一個 CDN 隨時開開關關,三次很快就湊滿:
/// 2026-12-23 的 log 裡 Apple、Google、Microsoft、Cloudflare 共六十幾個位址全是這樣學到的,
/// 一般上網流量就這樣繞進 SSH 隧道。
///
/// 現在要同時成立:同一條連線(含本機埠)、我們沒有先關、而且對方**一個位元組都還沒送** ——
/// RST 的序號正好是 SYN-ACK 的下一個。正常用過的連線,序號一定已經往前走了。
///
/// 同一個目的地要累積到門檻才算數,單次失敗不算 —— 對方伺服器偶爾掛掉不該變成改路由。
struct PassiveTracker {
    static let resetThreshold = 3                 // 幾條連線才算數
    static let resetMemory: TimeInterval = 600    // 多久以前的 reset 不再累計
    static let synThreshold = 3
    static let synWindow: TimeInterval = 20
    static let handshakeWindow: TimeInterval = 30 // 握完手多久還沒收到資料就不再追蹤
    static let capacity = 4096                    // 表格上限,超過先丟過期的

    private struct Connection: Hashable { let ip: String; let port: Int; let localPort: Int }
    private struct Progress { var at: TimeInterval; var syns: Int; var serverSeq: UInt32? }
    private struct Remote: Hashable { let ip: String; let port: Int }

    private var connections: [Connection: Progress] = [:]
    private var resets: [Remote: [TimeInterval]] = [:]

    mutating func feed(_ e: TCPEvent) -> PassiveCandidate? {
        let c = Connection(ip: e.remote, port: e.port, localPort: e.localPort)
        prune(now: e.at)
        switch e.kind {
        case .synOut:
            guard var p = connections[c], p.serverSeq == nil, e.at - p.at < Self.synWindow else {
                connections[c] = Progress(at: e.at, syns: 1)
                return nil
            }
            p.syns += 1
            connections[c] = p
            guard p.syns == Self.synThreshold else { return nil }
            return PassiveCandidate(ip: e.remote, port: e.port, reason: .timeout)
        case .synAckIn:
            // 沒看到 SYN 的(剛開始監看)也不追 —— 不知道它走到哪裡了。
            guard connections[c] != nil else { return nil }
            connections[c]?.serverSeq = e.seq
            connections[c]?.at = e.at
            return nil
        case .closeOut:
            connections[c] = nil
            return nil
        case .rstIn:
            // 一條連線只算一次:有些設備會連送好幾個 RST。
            guard let p = connections.removeValue(forKey: c), e.at >= p.at else { return nil }
            let reason: PassiveCandidate.Reason
            if let isn = p.serverSeq {
                guard e.at - p.at < Self.handshakeWindow, e.seq == isn &+ 1 else { return nil }
                reason = .reset
            } else {
                reason = .refused
            }
            let r = Remote(ip: e.remote, port: e.port)
            var list = (resets[r] ?? []).filter { e.at - $0 < Self.resetMemory }
            list.append(e.at)
            resets[r] = list.count >= Self.resetThreshold ? nil : list
            return list.count >= Self.resetThreshold
                ? PassiveCandidate(ip: e.remote, port: e.port, reason: reason) : nil
        }
    }

    private mutating func prune(now: TimeInterval) {
        if connections.count > Self.capacity {
            connections = connections.filter { now - $0.value.at < Self.handshakeWindow }
            if connections.count > Self.capacity { connections.removeAll() }
        }
        if resets.count > Self.capacity { resets.removeAll() }
    }
}

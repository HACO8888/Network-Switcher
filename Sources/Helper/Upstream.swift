// 上游設定 —— 跳板主機與 DoH 端點,以及 /etc/hosts 的釘選。
//
// 這些原本由 install.sh 以 root 寫入。helper 本來就是 root,由它自己維護
// 才有機會走到「拖進 Applications 就能用」—— 使用者不必開終端機、不必 sudo。
//
// 設定從 App 經 unix socket 送過來。App 是一般權限,寫不進
// /Library/Application Support 與 /etc/hosts,所以這一層非得在這裡不可。

import Foundation

enum Upstream {
    static let configPath = "\(DNSMode.stateDir)/upstream.conf"

    /// /etc/hosts 裡屬於這支程式的區塊。
    ///
    /// 轉發器啟動時系統 DNS 已經指向它自己,要解析上游主機名就會死鎖。
    /// 把上游 IP 釘死打斷這個循環 —— 這是整個 DoH 路徑能起來的前提。
    private static let begin = "# >>> network-switcher >>>"
    private static let end = "# <<< network-switcher <<<"
    /// 舊名稱的區塊也要清,否則 /etc/hosts 會同時釘著兩筆,
    /// 而其中一筆指向可能已經換掉的伺服器 —— 那種錯最難查。
    private static let legacyMarkers = [("# >>> dns-switcher >>>", "# <<< dns-switcher <<<")]

    struct Settings: Equatable {
        var relayHost: String = ""      // root@1.2.3.4
        var relayKey: String = ""
        var dohURL: String = ""         // https://dns.example.com/world-query
        var dohHost: String = ""        // dns.example.com
        var dohIP: String = ""

        var isComplete: Bool {
            !relayHost.isEmpty && !dohURL.isEmpty && !dohHost.isEmpty && !dohIP.isEmpty
        }
    }

    // MARK: - 讀寫

    static func load() -> Settings {
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return Settings()
        }
        var s = Settings()
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, !parts[0].hasPrefix("#") else { continue }
            switch parts[0] {
            case "relayHost": s.relayHost = parts[1]
            case "relayKey": s.relayKey = parts[1]
            case "dohURL": s.dohURL = parts[1]
            case "dohHost": s.dohHost = parts[1]
            case "dohIP": s.dohIP = parts[1]
            default: break
            }
        }
        return s
    }

    @discardableResult
    static func save(_ s: Settings) -> String? {
        guard s.dohIP.isEmpty || isIPv4(s.dohIP) else { return "DoH 主機的 IP 格式不正確" }
        guard s.relayHost.isEmpty || s.relayHost.contains("@") else {
            return "跳板主機要寫成 使用者@位址,例如 root@1.2.3.4"
        }

        try? FileManager.default.createDirectory(
            atPath: DNSMode.stateDir, withIntermediateDirectories: true)
        let text = """
            # 由 Network Switcher 寫入,不要手改 —— App 存檔時會整份覆蓋。
            relayHost=\(s.relayHost)
            relayKey=\(s.relayKey)
            dohURL=\(s.dohURL)
            dohHost=\(s.dohHost)
            dohIP=\(s.dohIP)

            """
        do {
            try text.write(toFile: configPath, atomically: true, encoding: .utf8)
        } catch {
            return "寫入設定失敗:\(error.localizedDescription)"
        }
        // 只有擁有者讀得到 —— 這裡面有跳板主機的位址與金鑰路徑。
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: configPath)

        // relay.conf 是 Relay 模組讀的格式,一併同步,免得兩份設定各說各話。
        let relayConf = "host=\(s.relayHost)\nkey=\(s.relayKey)\n"
        try? relayConf.write(toFile: Relay.configPath, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: Relay.configPath)

        return pinHosts(host: s.dohHost, ip: s.dohIP)
    }

    private static func isIPv4(_ s: String) -> Bool {
        s.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }

    // MARK: - /etc/hosts

    /// 回傳 nil 代表成功。
    ///
    /// 空的 host/ip 代表「把區塊移掉」—— 使用者清空設定時不該留下一筆
    /// 指向舊伺服器的釘選,那會在換伺服器之後變成最難查的那種錯。
    @discardableResult
    static func pinHosts(host: String, ip: String) -> String? {
        let path = "/etc/hosts"
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return "讀不到 /etc/hosts"
        }

        for (b, e) in legacyMarkers + [(begin, end)] {
            while let r = text.range(of: b) {
                let tail = text[r.upperBound...].range(of: e).map {
                    String(text[$0.upperBound...])
                } ?? ""
                text = String(text[..<r.lowerBound]).trimmingCharacters(in: .newlines)
                    + "\n" + tail.trimmingCharacters(in: .newlines) + "\n"
            }
        }

        if !host.isEmpty, !ip.isEmpty {
            text = text.trimmingCharacters(in: .newlines) + "\n\n" + """
                \(begin)
                # 轉發器啟動時系統 DNS 已指向它自己,解析上游主機名會死鎖。
                # 這一行把上游 IP 釘死,打斷這個循環。
                \(ip)  \(host)
                \(end)

                """
        }

        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            return "寫入 /etc/hosts 失敗:\(error.localizedDescription)"
        }
        // 原子寫入會換掉 inode,權限要補回來 —— 少了這步 /etc/hosts 可能變成
        // 只有 root 讀得到,而系統解析器不是 root 在跑。
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0],
            ofItemAtPath: path)
        Log.write("已更新 /etc/hosts 釘選:\(host.isEmpty ? "(移除)" : "\(ip) \(host)")")
        return nil
    }

    /// 開機時對一次。使用者可能在別的地方改了 /etc/hosts,或升級後區塊還是舊名稱。
    static func reconcile() {
        let s = load()
        guard s.isComplete else { return }
        pinHosts(host: s.dohHost, ip: s.dohIP)
    }

    // MARK: - 給 socket 用

    static func status() -> [String: Any] {
        let s = load()
        return [
            "ok": true,
            "relayHost": s.relayHost,
            "relayKey": s.relayKey,
            "dohURL": s.dohURL,
            "dohHost": s.dohHost,
            "dohIP": s.dohIP,
            "configured": s.isComplete,
        ]
    }

    /// `config-set relayHost=… dohURL=… …` —— 只認固定的鍵,不接受任意欄位。
    static func apply(_ payload: String) -> [String: Any] {
        var s = load()
        for token in payload.split(separator: " ") {
            let parts = token.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let value = parts[1].removingPercentEncoding ?? parts[1]
            switch parts[0] {
            case "relayHost": s.relayHost = value
            case "relayKey": s.relayKey = value
            case "dohURL": s.dohURL = value
            case "dohHost": s.dohHost = value
            case "dohIP": s.dohIP = value
            default: return ["ok": false, "error": "不認識的設定項目 \(parts[0])"]
            }
        }
        if let problem = save(s) { return ["ok": false, "error": problem] }
        return status()
    }
}

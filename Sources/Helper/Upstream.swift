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
        if let problem = validate(s) { return problem }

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

    /// 這些值會變成 root 執行的 ssh 的參數、以及 /etc/hosts 的內容 —— 格式必須嚴格。
    ///
    /// 原本跳板主機只檢查「有沒有 @」。`-oProxyCommand=<指令>@x` 有 @,而 ssh 會把它當成
    /// 選項執行;金鑰路徑則是直接接在 `-i` 後面,帶空白就能再塞一個 `-o`。socket 對
    /// admin 群組開放、不問密碼,所以那等於「任何以你身分執行的程式都能拿到 root」。
    static func validate(_ s: Settings) -> String? {
        for value in [s.relayHost, s.relayKey, s.dohURL, s.dohHost, s.dohIP]
        where value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "設定值不能含換行或控制字元"
        }
        func matches(_ v: String, _ pattern: String) -> Bool {
            v.range(of: pattern, options: .regularExpression) != nil
        }
        let host = #"[A-Za-z0-9]([A-Za-z0-9.\-]*[A-Za-z0-9])?"#
        let relay = Relay.splitTarget(s.relayHost).target
        guard s.relayHost.isEmpty || matches(relay, "^[A-Za-z0-9_][A-Za-z0-9_.\\-]*@\(host)$") else {
            return "跳板主機要寫成 使用者@位址 或 使用者@位址:埠,例如 root@1.2.3.4"
        }
        guard s.relayKey.isEmpty || matches(s.relayKey, #"^/[^\s"'\\`$]+$"#) else {
            return "金鑰要寫完整路徑(以 / 開頭),不能含空白或引號"
        }
        guard s.dohURL.isEmpty || matches(s.dohURL, #"^https://[^\s"'<>]+$"#) else {
            return "DoH 端點要以 https:// 開頭"
        }
        guard s.dohHost.isEmpty || matches(s.dohHost, "^\(host)$") else { return "DoH 主機名稱格式不正確" }
        guard s.dohIP.isEmpty || Prefix(s.dohIP).map({ !$0.isV6 && $0.length == 32 }) == true else {
            return "DoH 主機的 IP 格式不正確"
        }
        return nil
    }

    // MARK: - /etc/hosts

    /// 回傳 nil 代表成功。
    ///
    /// 空的 host/ip 代表「把區塊移掉」—— 使用者清空設定時不該留下一筆
    /// 指向舊伺服器的釘選,那會在換伺服器之後變成最難查的那種錯。
    @discardableResult
    static func pinHosts(host: String, ip: String) -> String? {
        let path = "/etc/hosts"
        guard let original = try? String(contentsOfFile: path, encoding: .utf8) else {
            return "讀不到 /etc/hosts"
        }
        let text = pinned(original, host: host, ip: ip)
        // 內容沒變就別寫。每次 helper 啟動都會走到這裡,而原子寫入會換掉 inode ——
        // 沒有理由為了「一模一樣的內容」去動一個系統檔。
        guard text != original else { return nil }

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

    /// 把 `text` 裡我們的區塊換成新的,其餘原封不動。純函式,測試釘得住。
    static func pinned(_ original: String, host: String, ip: String) -> String {
        var text = original
        for (b, e) in legacyMarkers + [(begin, end)] {
            while let r = text.range(of: b) {
                // 結尾標記不見了(有人手改過)就只拿掉開頭那一行。
                // 原本是當成「後面全都是我們的」整段刪掉 —— 會連使用者自己的 hosts 一起刪。
                let after = text[r.upperBound...].range(of: e)?.upperBound
                    ?? text[r.upperBound...].firstIndex(of: "\n") ?? text.endIndex
                text = String(text[..<r.lowerBound]).trimmingCharacters(in: .newlines)
                    + "\n" + String(text[after...]).trimmingCharacters(in: .newlines) + "\n"
            }
        }
        // 端點直接寫 IP(例如 https://1.1.1.1/dns-query)就沒有名稱要解析,不必釘。
        guard !host.isEmpty, !ip.isEmpty, Prefix(host) == nil else { return text }
        return text.trimmingCharacters(in: .newlines) + "\n\n" + """
            \(begin)
            # 轉發器啟動時系統 DNS 已指向它自己,解析上游主機名會死鎖。
            # 這一行把上游 IP 釘死,打斷這個循環。
            \(ip)  \(host)
            \(end)

            """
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

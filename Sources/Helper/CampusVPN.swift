// 校園 VPN(北科 GlobalProtect):用 openconnect 連,只把校內網段導進去。
//
// 為什麼不用官方 GlobalProtect:它沒有指令列、沒辦法替使用者填帳密,而且是全隧道 ——
// 一連上全機流量都繞學校,跟跳板、WARP、Tailscale 全部打架。
//
// 最重要的一條規則:**學校拒絕過的帳密絕對不能再送一次。** 北科連續錯五次就鎖帳號,
// 而且入口網、信箱、Wi-Fi 用的是同一組。一個會自動重試的 VPN 遇上改過的密碼,
// 幾分鐘內就能把人鎖在所有系統外面。所以:
//   · 明確被拒 → 記住這組的指紋,直到使用者換一組才會再送。
//   · 被鎖、或要求額外輸入 → 停三十分鐘。
//   · 看不懂的失敗 → 不自動重試。只有「密碼根本還沒送出去」的網路錯誤才會。
//
// 密碼的去處:App 的鑰匙圈 → socket → 這裡的記憶體 → openconnect 的 stdin。
// 不落地、不進指令列(ps 看得到)、不進 log。

import CryptoKit
import Foundation

enum CampusVPN {
    static let host = "vpn.ntut.edu.tw"
    /// 只有這些走 VPN。校內系統(例如 i學園)都在這一段。
    static let networks = ["140.124.0.0/16"]

    private static let runDir = "/var/run/networkswitcher-vpn"
    private static let pidPath = "\(runDir)/openconnect.pid"
    private static let logPath = "\(runDir)/openconnect.log"
    private static let gatewayPath = "\(runDir)/gateway"
    private static let originPath = "\(runDir)/origin"
    /// 不含任何帳密,只有「到什麼時候之前不要再試」。放磁碟是因為 helper 重啟不該讓暫停失效。
    private static let holdPath = "\(Relay.stateDir)/campus-vpn-hold.txt"

    static var openconnectPath: String? {
        ["/opt/homebrew/bin/openconnect", "/usr/local/bin/openconnect"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - 狀態

    enum Phase: String { case off, connecting, on, stopping, failed }

    struct State {
        var phase = Phase.off
        var message = ""
        /// 失敗的種類,App 據此決定要不要請使用者更新密碼。
        var kind = ""
        var address = ""
    }

    struct Credentials: Equatable {
        let user: String
        let password: String

        /// 辨認「是不是同一組」用,只留在記憶體。
        var fingerprint: String {
            SHA256.hash(data: Data("\(user)\u{0}\(password)".utf8)).map { String(format: "%02x", $0) }.joined()
        }
        /// log 只寫得到這個。
        var masked: String { user.count > 5 ? "\(user.prefix(3))***\(user.suffix(2))" : "***" }
    }

    /// 連線、斷線、重連全部在這一條上,一次一件。
    private static let queue = DispatchQueue(label: "tw.haco.networkswitcher.campus-vpn", qos: .userInitiated)
    private static let state = Locked(State())
    private static let session = Locked<Credentials?>(nil)
    private static let rejected = Locked<String?>(nil)
    private static let retries = Locked(0)
    private static let exitWatch = Locked<DispatchSourceProcess?>(nil)

    static func status() -> [String: Any] {
        let s = state.value
        return ["phase": s.phase.rawValue, "message": s.message, "kind": s.kind,
                "address": s.address, "ready": openconnectPath != nil]
    }

    private static func fail(_ kind: Failure, _ message: String) {
        state.value = State(phase: .failed, message: message, kind: kind.rawValue)
    }

    // MARK: - 判讀失敗

    enum Failure: String {
        case rejected, locked, input, network, other

        /// 密碼還沒送出去就失敗的才能自動重試。
        var retryable: Bool { self == .network }
    }

    /// openconnect 結束時的輸出 → 是哪一種失敗。
    ///
    /// 順序有意義。密碼錯的時候 openconnect 會先印出學校的拒絕訊息,接著想再問一次密碼、
    /// 發現沒有終端機,再印一句 `User input required` —— 先比對後者的話,
    /// 明明是密碼錯,會被當成「別的地方正在使用」。
    static func classify(_ output: String) -> Failure {
        func has(_ pattern: String) -> Bool {
            output.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if has(#"鎖|locked"#) { return .locked }
        if has(#"authentication failure|authentication failed|invalid (user|pass|cred)|login failed|incorrect password|auth-failed"#) {
            return .rejected
        }
        if has(#"user input required|non-interactive"#) { return .input }
        if has(#"getaddrinfo failed|failed to open https connection|failed to connect to|connection (refused|timed out)|network is (unreachable|down)|no route to host"#) {
            return .network
        }
        return .other
    }

    private static func explain(_ f: Failure, _ output: String) -> String {
        switch f {
        case .rejected: return "學校不接受這組帳號密碼。為了避免帳號被鎖,更新之前不會再試"
        case .locked: return "學校說帳號被鎖住了。30 分鐘內不會再試;急著用請聯絡計網中心"
        case .input: return "學校要求再次驗證:可能密碼改過、帳號被鎖,或別的裝置正連著。30 分鐘內不會用同一組再試"
        case .network: return "連不到學校的 VPN 主機"
        case .other:
            let last = output.split(whereSeparator: \.isNewline).map(String.init)
                .last { !$0.lowercased().contains("cookie") && !$0.isEmpty } ?? "沒有錯誤訊息"
            return "VPN 沒有連上:\(last.prefix(120))"
        }
    }

    // MARK: - 暫停

    private static func holdRemaining() -> TimeInterval {
        guard let text = try? String(contentsOfFile: holdPath, encoding: .utf8),
              let until = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
        return max(0, until - Date().timeIntervalSince1970)
    }

    private static func hold(minutes: Double) {
        let until = Int(Date().timeIntervalSince1970 + minutes * 60)
        try? FileManager.default.createDirectory(atPath: Relay.stateDir, withIntermediateDirectories: true)
        try? "\(until)\n".write(toFile: holdPath, atomically: true, encoding: .utf8)
    }

    // MARK: - 指令

    /// `payload` 是 base64 的 JSON `{"user": ..., "password": ...}`。立刻回應,進度由 status 帶出來。
    static func connect(_ payload: String) -> [String: Any] {
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let c = credentials(user: json["user"] ?? "", password: json["password"] ?? "")
        else { return ["ok": false, "error": "帳號或密碼的格式不對"] }
        guard openconnectPath != nil else {
            return ["ok": false, "error": "找不到 openconnect,請先執行 brew install openconnect"]
        }
        guard !officialClientConnected() else {
            return ["ok": false, "error": "官方 GlobalProtect 正連著,同一個帳號不能兩邊同時連 —— 先把它斷開"]
        }
        guard rejected.value != c.fingerprint else {
            fail(.rejected, explain(.rejected, ""))
            return ["ok": false, "error": explain(.rejected, "")]
        }
        let wait = holdRemaining()
        // 換了一組密碼就不必等 —— 「要求再次驗證」最常見的原因就是密碼改過。真的被鎖則一定要等。
        if wait > 0, state.value.kind != Failure.input.rawValue || lastTried.value == c.fingerprint {
            return ["ok": false, "error": "為了避免帳號被鎖,\(Int(wait / 60) + 1) 分鐘後才能再試"]
        }
        if state.value.phase == .connecting || (runningPID != nil && state.value.phase == .on) { return ["ok": true] }

        session.value = c
        retries.value = 0
        state.value = State(phase: .connecting, message: "正在連線")
        queue.async { attempt() }
        return ["ok": true]
    }
    private static let lastTried = Locked<String?>(nil)

    static func disconnect() -> [String: Any] {
        // 先清掉帳密:正在等的重試醒來時看到沒有,就知道使用者已經不要了。
        session.value = nil
        if runningPID != nil || state.value.phase == .connecting {
            state.value = State(phase: .stopping, message: "正在中斷")
        }
        queue.async {
            let was = runningPID != nil
            stop()
            state.value = State()
            if was { Log.write("校園 VPN 已中斷(使用者關閉)") }
        }
        return ["ok": true]
    }

    /// 帳號會寫進 openconnect 的設定檔(一行一個選項),密碼是 stdin 的一行 ——
    /// 兩邊都不能有換行,否則等於讓人往設定檔裡塞別的選項。
    static func credentials(user: String, password: String) -> Credentials? {
        let user = user.trimmingCharacters(in: .whitespaces)
        guard user.range(of: #"^[A-Za-z0-9][A-Za-z0-9._@\-]{2,63}$"#, options: .regularExpression) != nil,
              !user.contains("\n"), !password.isEmpty, password.utf8.count <= 256,
              !password.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        return Credentials(user: user, password: password)
    }

    /// 官方 GlobalProtect 連著時會有一個叫 gpd.pan 的動態網路服務。
    private static func officialClientConnected() -> Bool {
        let r = run("/usr/sbin/scutil", [], timeout: 5, input: "show State:/Network/Service/gpd.pan/IPv4\n")
        return r.status == 0 && r.out.contains("<dictionary>")
    }

    // MARK: - 連線

    private static var runningPID: Int32? {
        guard let raw = try? String(contentsOfFile: pidPath, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
              kill(pid, 0) == 0, Relay.commandLine(of: pid)?.contains("openconnect") == true
        else { return nil }
        return pid
    }

    /// 只在 `queue` 上跑。
    private static func attempt() {
        guard let c = session.value, let binary = openconnectPath else { return }
        stop()
        guard prepare(c) else { return fail(.other, "寫不進 \(runDir)") }

        lastTried.value = c.fingerprint
        // 輸出導到檔案而不是管線:`background` 之後它還會繼續往原本的輸出寫,
        // 管線的另一頭那時已經關了。
        let r = run("/bin/sh", ["-c", "exec \"$0\" --config=\"$1\" \"$2\" > \"$3\" 2>&1",
                                binary, "\(runDir)/openconnect.conf", host, logPath],
                    timeout: 75, env: ["LC_ALL": "C"], input: c.password + "\n")
        try? FileManager.default.removeItem(atPath: "\(runDir)/openconnect.conf")
        let output = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""

        if r.status == 0, let pid = runningPID {
            let address = parseAddress(output)
            state.value = State(phase: .on, message: "已連線", address: address)
            try? FileManager.default.removeItem(atPath: holdPath)
            rememberOrigin()
            watchExit(of: pid)
            Log.write("校園 VPN 已連線(\(c.masked),\(address.isEmpty ? "位址不明" : address))")
            // 連線期間使用者按了關:上面那段不能中途取消(密碼已經送出去,要等學校回答),現在補做。
            if session.value == nil { stop(); state.value = State() }
            return
        }

        stop()
        let why = classify(output)
        Log.write("!! 校園 VPN 連線失敗(\(c.masked),\(why.rawValue))")
        guard session.value != nil else { state.value = State(); return }
        switch why {
        case .rejected:
            rejected.value = c.fingerprint
        case .locked, .input:
            hold(minutes: 30)
        case .network, .other:
            break
        }
        fail(why, explain(why, output))
        if why.retryable { retryLater() } else { session.value = nil }
    }

    /// 15 秒、1 分鐘、5 分鐘,之後就等使用者或 App。
    private static func retryLater() {
        let n = retries.value
        guard n < 3, let c = session.value else { return }
        retries.value = n + 1
        queue.asyncAfter(deadline: .now() + [15, 60, 300][n]) {
            // 等的這段時間使用者可能關掉、或換了一組。
            guard session.value == c, runningPID == nil else { return }
            state.value = State(phase: .connecting, message: "正在重新連線")
            attempt()
        }
    }

    /// 只在 `queue` 上跑。SIGTERM 會讓 openconnect 先向學校登出 —— 直接砍掉的話,
    /// 學校那邊的連線還掛著,幾分鐘內再連會被要求額外驗證。
    private static func stop() {
        exitWatch.value?.cancel()
        exitWatch.value = nil
        if let pid = runningPID {
            kill(pid, SIGTERM)
            for _ in 0..<125 where kill(pid, 0) == 0 { usleep(200_000) }
            if kill(pid, 0) == 0 {
                Log.write("!! 校園 VPN 登出逾時,強制結束")
                kill(pid, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(atPath: pidPath)
        // 正常結束時路由腳本自己會收;被強制結束的話要補收主機路由,不然它會指著舊閘道。
        if let gw = try? String(contentsOfFile: gatewayPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           Prefix(gw) != nil {
            run("/sbin/route", ["-q", "-n", "delete", "-host", gw], timeout: 5)
        }
        try? FileManager.default.removeItem(atPath: gatewayPath)
    }

    private static func watchExit(of pid: Int32) {
        let since = Date()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler {
            source.cancel()
            exitWatch.value = nil
            Log.write("校園 VPN 中斷了")
            stop()
            guard session.value != nil else { state.value = State(); return }
            // 這組密碼剛剛才被接受過,重連一次是安全的;但一連上就斷的話不能一直試。
            if Date().timeIntervalSince(since) > 300 { retries.value = 0 }
            fail(.network, "連線中斷,稍後自動重連")
            retryLater()
        }
        exitWatch.value = source
        source.resume()
    }

    /// `Configured as 172.24.1.2, with SSL connected and ESP ...`
    static func parseAddress(_ output: String) -> String {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let r = line.range(of: "Configured as ") else { continue }
            let text = String(line[r.upperBound...].prefix { $0 != "," && $0 != " " })
            if Prefix(text) != nil { return text }
        }
        return ""
    }

    // MARK: - 換網路

    private static func rememberOrigin() {
        guard let interface = NetworkService.defaultRouteInterface(),
              let a = NetworkService.ipv4Addresses()?.first(where: { $0.interface == interface })?.address else { return }
        try? a.write(toFile: originPath, atomically: true, encoding: .utf8)
    }

    /// 本機位址變了:把 VPN 主機重新釘到新的閘道,再叫 openconnect 馬上重連(SIGUSR2)。
    /// 用的是現有的登入 session,**不會**再送一次密碼。不做的話要等它自己偵測到斷線,一兩分鐘。
    static func networkChanged() {
        queue.async {
            guard let pid = runningPID else {
                // 重試用完了才等到網路回來:從頭再算。只限網路造成的失敗 ——
                // 其他種類在失敗當下就已經把帳密清掉了,session 是空的。
                if session.value != nil, state.value.kind == Failure.network.rawValue, state.value.phase == .failed {
                    retries.value = 0
                    state.value = State(phase: .connecting, message: "正在重新連線")
                    attempt()
                }
                return
            }
            let origin = ((try? String(contentsOfFile: originPath, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard Relay.isStranded(origin: origin, addresses: NetworkService.ipv4Addresses()?.map(\.address)) else { return }
            run("/bin/sh", ["\(runDir)/route.sh"], timeout: 10,
                env: ["reason": "attempt-reconnect", "VPNGATEWAY": gatewayAddress()])
            rememberOrigin()
            kill(pid, SIGUSR2)
            Log.write("校園 VPN:網路換了,重新連線")
        }
    }

    private static func gatewayAddress() -> String {
        ((try? String(contentsOfFile: gatewayPath, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// helper 重啟時 openconnect 還活著(它是背景行程):接手,不要砍掉 —— 重連要再送一次密碼。
    static func restore() {
        queue.async {
            guard let pid = runningPID else { return }
            let output = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            state.value = State(phase: .on, message: "已連線", address: parseAddress(output))
            watchExit(of: pid)
            Log.write("啟動:接手正在跑的校園 VPN(pid \(pid))")
        }
    }

    // MARK: - 給其他模組

    private static var inUse: Bool { state.value.phase == .on || state.value.phase == .connecting }

    /// 「全部」模式的跳板要讓開的網段。
    static func reservedNetworks() -> [String] { inUse ? networks : [] }

    /// WARP 連著時,VPN 主機與校內網段都要排除,否則會變成隧道包隧道。
    static func endpoints() -> [VPNEndpoint] {
        guard inUse else { return [] }
        let addresses = VPNEndpoints.resolve(host)
        return [VPNEndpoint(service: "校園 VPN", host: host, addresses: addresses.isEmpty ? [] : addresses + networks)]
    }

    // MARK: - 設定檔與腳本

    private static func prepare(_ c: Credentials) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 這裡面的腳本會以 root 執行,目錄只能有 root 寫得進去。
        guard chmod(runDir, 0o700) == 0, chown(runDir, 0, 0) == 0 else { return false }
        let files: [(String, String, Int)] = [
            ("openconnect.conf", configText(user: c.user), 0o600), ("openconnect.log", "", 0o600),
            ("route.sh", routeScript, 0o700), ("report.sh", reportScript, 0o700),
        ]
        return files.allSatisfy { name, text, mode in
            fm.createFile(atPath: "\(runDir)/\(name)", contents: Data(text.utf8), attributes: [.posixPermissions: mode])
        }
    }

    /// 帳號放設定檔而不是指令列 —— 指令列任何人用 ps 都看得到。
    static func configText(user: String) -> String {
        """
        protocol=gp
        os=mac-intel
        user=\(user)
        passwd-on-stdin
        non-inter
        background
        pid-file=\(pidPath)
        script=\(runDir)/route.sh
        csd-wrapper=\(runDir)/report.sh

        """
    }

    /// 只加校內網段的路由,不碰 DNS、不碰預設路由。
    ///
    /// VPN 主機自己的位址(140.124.4.100)**就在**要導進去的那一段裡,不先把它釘到實體閘道的話,
    /// 加密後的封包會被導進自己的隧道,連上的瞬間就斷。
    static let routeScript = """
        #!/bin/sh
        PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
        NETS="\(networks.joined(separator: " "))"

        pin_gateway() {
            gw=$(route -n get default 2>/dev/null | awk '/gateway:/ { print $2; exit }')
            [ -n "$gw" ] && [ -n "$VPNGATEWAY" ] || return 0
            route -q -n delete -host "$VPNGATEWAY" >/dev/null 2>&1
            route -q -n add -host "$VPNGATEWAY" "$gw" >/dev/null 2>&1
            echo "$VPNGATEWAY" > "\(gatewayPath)"
        }

        case "$reason" in
        connect)
            pin_gateway
            ifconfig "$TUNDEV" inet "$INTERNAL_IP4_ADDRESS" "$INTERNAL_IP4_ADDRESS" \\
                netmask 255.255.255.255 mtu "${INTERNAL_IP4_MTU:-1400}" up
            for net in $NETS; do route -q -n add -net "$net" -interface "$TUNDEV" >/dev/null; done
            ;;
        attempt-reconnect)
            pin_gateway
            ;;
        disconnect)
            for net in $NETS; do route -q -n delete -net "$net" -interface "$TUNDEV" >/dev/null 2>&1; done
            [ -n "$VPNGATEWAY" ] && route -q -n delete -host "$VPNGATEWAY" >/dev/null 2>&1
            ;;
        esac
        exit 0

        """

    /// GlobalProtect 要求的裝置狀態報告(HIP),沒有的話部分校內系統會拒絕連線。
    ///
    /// openconnect 附的範本是寫死的:不管實際狀況一律回報「有防毒、磁碟已加密」。
    /// 這裡全部改成當場去問系統 —— 代替使用者向學校申報的東西不該是編的。
    static let reportScript = """
        #!/bin/sh
        PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
        while [ $# -gt 0 ]; do
            case "$1" in
            --cookie) shift; COOKIE="$1" ;;
            --client-ip) shift; IP="$1" ;;
            --client-ipv6) shift; IPV6="$1" ;;
            --md5) shift; MD5="$1" ;;
            esac
            shift
        done
        field() { printf '%s' "$COOKIE" | tr '&' '\\n' | sed -n "s/^$1=//p" | head -1; }
        esc() { printf '%s' "$1" | sed 's/&/\\&amp;/g; s/</\\&lt;/g; s/>/\\&gt;/g; s/"/\\&quot;/g'; }

        OS_VERSION=$(sw_vers -productVersion)
        HOST=$(esc "$(field computer)")
        USER_NAME=$(esc "$(field user)")
        DOMAIN=$(esc "$(field domain)")
        HOST_ID=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/ { print tolower($4) }')
        NIC=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')
        MAC=$(ifconfig "${NIC:-en0}" 2>/dev/null | awk '/ether/ { gsub(":", "-", $2); print $2; exit }')
        XP=/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist
        XP_VERSION=$(defaults read "$XP" CFBundleShortVersionString 2>/dev/null)
        XP_DATE=$(stat -f '%Sm' -t 'datemon="%m" dateday="%d" dateyear="%Y"' "$XP" 2>/dev/null)
        fdesetup status 2>/dev/null | grep -q 'FileVault is On' && DISK=encrypted || DISK=unencrypted
        spctl --status 2>/dev/null | grep -q enabled && GATEKEEPER=yes || GATEKEEPER=no
        /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -q 'enabled' && FIREWALL=yes || FIREWALL=no

        cat <<XML
        <?xml version="1.0" encoding="UTF-8"?>
        <hip-report name="hip-report">
        <md5-sum>$MD5</md5-sum>
        <user-name>$USER_NAME</user-name>
        <domain>$DOMAIN</domain>
        <host-name>$HOST</host-name>
        <host-id>$HOST_ID</host-id>
        <ip-address>$IP</ip-address>
        <ipv6-address>$IPV6</ipv6-address>
        <generate-time>$(date +'%m/%d/%Y %H:%M:%S')</generate-time>
        <hip-report-version>4</hip-report-version>
        <categories>
        <entry name="host-info">
        <client-version>${APP_VERSION:-5.1.5-8}</client-version>
        <os>Apple Mac OS X $OS_VERSION</os>
        <os-vendor>Apple</os-vendor>
        <domain>$DOMAIN</domain>
        <host-name>$HOST</host-name>
        <host-id>$HOST_ID</host-id>
        <network-interface><entry name="${NIC:-en0}"><description>${NIC:-en0}</description><mac-address>$MAC</mac-address><ip-address><entry name="$IP"/></ip-address></entry></network-interface>
        </entry>
        <entry name="anti-malware"><list>
        <entry><ProductInfo><Prod vendor="Apple Inc." name="Xprotect" version="$XP_VERSION" defver="$XP_VERSION" engver="" $XP_DATE prodType="3" osType="1"/><real-time-protection>yes</real-time-protection><last-full-scan-time>n/a</last-full-scan-time></ProductInfo></entry>
        <entry><ProductInfo><Prod vendor="Apple Inc." name="Gatekeeper" version="$OS_VERSION" defver="" engver="" prodType="3" osType="1"/><real-time-protection>$GATEKEEPER</real-time-protection><last-full-scan-time>n/a</last-full-scan-time></ProductInfo></entry>
        </list></entry>
        <entry name="disk-backup"><list/></entry>
        <entry name="disk-encryption"><list><entry><ProductInfo><Prod vendor="Apple Inc." name="FileVault" version="$OS_VERSION"/><drives><entry><drive-name>Macintosh HD</drive-name><enc-state>$DISK</enc-state></entry><entry><drive-name>All</drive-name><enc-state>$DISK</enc-state></entry></drives></ProductInfo></entry></list></entry>
        <entry name="firewall"><list><entry><ProductInfo><Prod vendor="Apple Inc." name="Mac OS X Builtin Firewall" version="$OS_VERSION"/><is-enabled>$FIREWALL</is-enabled></ProductInfo></entry></list></entry>
        <entry name="patch-management"><list/><missing-patches/></entry>
        <entry name="data-loss-prevention"><list/></entry>
        </categories>
        </hip-report>
        XML

        """
}

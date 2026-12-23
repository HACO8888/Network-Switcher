// 助手會執行的外部工具,以及「以誰的身分執行」。
//
// 這支是 root。**root 執行的每一個檔案,都必須是只有 root 改得動的** ——
// 不然任何以使用者身分執行的程式,換掉那個檔案就能拿到 root,不用密碼、也沒有提示。
// 這個專案原本直接執行 /opt/homebrew/bin 底下的東西,而 Homebrew 的檔案屬於使用者自己。
//
// 所以分兩種:
//   需要 root 的(sshuttle、wireguard-go、wg、openconnect)
//       → 安裝時由 protect-tools.sh 複製一份到 `dir`,只用那一份。沒有就說沒有,
//         **不要退回 Homebrew 的** —— 有退路等於沒修。
//   不需要 root 的(tailscale、warp-cli)
//       → 用登入中的使用者身分執行。/Applications 對管理員帳號是可寫的,App 可以被整個換掉;
//         但換掉之後也只是用同一個帳號跑,沒有多拿到任何權限。

import Foundation
import SystemConfiguration

enum Tools {
    static let dir = "/usr/local/libexec/networkswitcher-tools"

    static func path(_ name: String) -> String? {
        let p = "\(dir)/\(name)"
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    static func missing(_ what: String, _ formula: String) -> String {
        "還沒準備好 \(what):先執行 brew install \(formula),再重跑一次安裝程式"
    }

    /// 現在坐在電腦前面的人。登入視窗、或還沒有人登入時是 nil。
    static func consoleUser() -> uid_t? {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              name != "loginwindow", uid >= 500 else { return nil }
        return uid
    }
}

/// 跟 run() 一樣,但以登入中的使用者身分執行。
///
/// 沒有人登入時回失敗(status -1)。呼叫端對「讀不到」本來就是什麼都不做,正好。
/// 不是 root(測試、開發時)就直接執行 —— 已經是使用者了。
@discardableResult
func runAsUser(_ path: String, _ args: [String], timeout: TimeInterval = 30) -> (status: Int32, out: String) {
    guard getuid() == 0 else { return run(path, args, timeout: timeout) }
    guard let uid = Tools.consoleUser() else { return (-1, "沒有使用者登入") }
    // -H:不設的話 HOME 還是 root 的,工具會去讀一個它沒有權限的目錄。
    return run("/usr/bin/sudo", ["-n", "-H", "-u", "#\(uid)", "--", path] + args, timeout: timeout)
}

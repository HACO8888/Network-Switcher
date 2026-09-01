// 只在狀況「變成這樣」的時候留一次痕跡,不是每一輪都喊一次。
//
// 為什麼需要:自我檢查每 60 秒跑一輪,而這支 daemon 遇到的問題有一大半是**常態**的 ——
// 這台機器裝了 Surfshark,它的 RemoteAddress 永遠是 `Multiple endpoints`;
// 一條主機名端點的 VPN 若對方 DNS 掛了,就是連續幾小時解不到。
// 這種事照原本的寫法每分鐘寫一行,一天就是 1440 行同一句話,
// 而 Log 只留 512 KB —— 真正重要的訊息會被自己的雜訊輪替掉。
//
// 但「只講一次」對另一種狀況是錯的:讀不到前提條件時 reconcile 直接 return,
// 排除清單從此不再維護。那是個**安靜的長期停擺**,只講一次等於沒講。
// 所以留了 `every:`:每 N 次被壓下來的呼叫再響一次(N=60 ≈ 每小時),
// 讓「還在壞」這件事持續有證據,又不會淹掉別的訊息。
//
// 恢復之後要記得 clear():鍵留著的話,同一個狀況再犯就再也不會響第一聲。

import Foundation

enum WarnOnce {
    /// key → 上次真的寫出去之後,被壓下來的次數。
    ///
    /// 自己一把鎖,不跟 WARP.gate 共用。呼叫端(VPNEndpoints.discover)本來就跑在
    /// WARP.gate 裡面,共用會死鎖;而這把鎖是葉節點 —— 持有它的時候不呼叫任何
    /// 會再拿別的鎖的東西(Log.write 是在解鎖之後才叫的),所以不可能形成環。
    private static let lock = NSLock()
    private nonisolated(unsafe) static var suppressed: [String: Int] = [:]

    /// 第一次一定寫。之後預設全部壓下來;`every > 0` 的話每壓 N 次再寫一次。
    ///
    /// 回傳「這次有沒有真的寫出去」—— 測試看得到行為,不必去讀 /var/log。
    @discardableResult
    static func fire(_ key: String, _ message: String, every: Int = 0) -> Bool {
        lock.lock()
        let shouldWrite: Bool
        if let seen = suppressed[key] {
            let n = seen + 1
            shouldWrite = every > 0 && n >= every
            suppressed[key] = shouldWrite ? 0 : n
        } else {
            shouldWrite = true
            suppressed[key] = 0
        }
        lock.unlock()

        // 一定要在鎖外面寫。Log.write 自己還有一個序列佇列,
        // 在鎖裡呼叫等於把兩把同步原語疊起來,沒有好處只有風險。
        if shouldWrite { Log.write(message) }
        return shouldWrite
    }

    /// 狀況解除了就把鍵清掉,讓它下次再犯時還能響第一聲。
    static func clear(_ key: String) {
        lock.lock()
        suppressed.removeValue(forKey: key)
        lock.unlock()
    }

    /// 保留 `keys` 裡的、清掉其餘所有以 `prefix` 開頭的鍵。
    ///
    /// 給「這一輪還想做的事」用:某一項這輪不再需要做了(不管是成功了還是已經不該做),
    /// 它的抑制計數就該歸零,否則哪天它又回來、又失敗,就再也不會有第一聲。
    static func retain(prefix: String, keys: Set<String>) {
        lock.lock()
        for key in suppressed.keys where key.hasPrefix(prefix) && !keys.contains(key) {
            suppressed.removeValue(forKey: key)
        }
        lock.unlock()
    }
}

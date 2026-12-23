// 診斷紀錄。
//
// 這支 daemon 出過一次「選單列卡在問號」的問題,查起來格外費力 ——
// 因為它完全沒有留下任何痕跡:plist 沒設輸出路徑,失敗的函式只回 nil,
// 錯誤訊息到了 App 只剩一句「找不到目前使用中的網路服務」,不知道是哪一步斷的。
//
// 所以關鍵路徑一律留痕:走了哪條 fallback、子指令回了什麼、為什麼放棄。

import Foundation

enum Log {
    static let path = "/var/log/networkswitcher-helper.log"

    /// 超過就輪替,免得長年累積把磁碟吃光。
    private static let maxBytes = 512 * 1024

    private static let queue = DispatchQueue(label: "tw.haco.networkswitcher.log")

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    /// 等已經送進佇列的訊息真的落地。主動退出前要叫,不然最後幾句會跟著行程消失。
    static func flush() { queue.sync {} }

    static func write(_ message: String) {
        queue.async {
            let line = "\(stamp.string(from: Date()))  \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            let fm = FileManager.default
            if let size = try? fm.attributesOfItem(atPath: path)[.size] as? Int, size > maxBytes {
                try? fm.removeItem(atPath: path + ".1")
                try? fm.moveItem(atPath: path, toPath: path + ".1")
            }
            if !fm.fileExists(atPath: path) {
                fm.createFile(atPath: path, contents: nil)
                chmod(path, 0o644)
            }
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        }
    }
}

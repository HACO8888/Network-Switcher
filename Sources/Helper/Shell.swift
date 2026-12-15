// 共用:執行外部指令。helper 與跳板模組都會用到。

import Foundation

/// - Parameter timeout: 逾時就送 SIGTERM,再不走就 SIGKILL。
///
/// 沒有逾時的話 `readDataToEndOfFile()` 會一直等下去,而 socket 伺服器是
/// 單執行緒序列處理的 —— 一個卡住的子行程等於整支 helper 停止回應,
/// 連「切回原始狀態」都下不了。這正是最需要它還活著的時候。
/// - Parameter env: 併進 helper 自己的環境變數(不是取代)。wireguard-go 靠
///   `WG_TUN_NAME_FILE` 告訴我們它實際拿到哪個 utun —— macOS 上沒辦法指定名稱。
@discardableResult
func run(_ path: String, _ args: [String], timeout: TimeInterval = 30,
         env: [String: String] = [:]) -> (status: Int32, out: String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    if !env.isEmpty {
        task.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
    }
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe

    // 管線的兩個 fd 一定要自己關 —— ARC 不會代勞。
    //
    // 這支 daemon 常駐,每分鐘要打好幾次子指令,所以「每次漏一個」不是小事:
    // 大約一兩個小時就把 fd 用光。而用光之後的樣子特別難認 —— Pipe() 不會拋錯,
    // 它靜默拿到一個無效的 fd,接著 posix_spawn 對它 dup2 就回 EBADF,
    // 於是每一個 run() 都只回得出 "Bad file descriptor"。
    // 從那一刻起 helper 什麼都做不了:讀不到 DNS、切不了模式、連網路服務都解不出來,
    // 而表面上看起來像是網路壞了。真正壞掉的是這裡。
    defer {
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
    }

    do { try task.run() } catch { return (-1, "\(error)") }

    // 先 TERM 給它機會收尾,兩秒後 KILL。只送 TERM 是不夠的 ——
    // 真正卡死的行程往往連訊號處理都跑不到,那樣就退回原本無限等的狀態。
    let terminator = DispatchWorkItem {
        guard task.isRunning else { return }
        kill(task.processIdentifier, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: terminator)

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    terminator.cancel()
    return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}


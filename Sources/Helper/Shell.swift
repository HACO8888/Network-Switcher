// 共用:執行外部指令。helper 與跳板模組都會用到。

import Foundation

/// - Parameter timeout: 逾時就送 SIGTERM,再不走就 SIGKILL。
///
/// 沒有逾時的話 `readDataToEndOfFile()` 會一直等下去,而 socket 伺服器是
/// 單執行緒序列處理的 —— 一個卡住的子行程等於整支 helper 停止回應,
/// 連「切回原始狀態」都下不了。這正是最需要它還活著的時候。
/// - Parameter env: 併進 helper 自己的環境變數(不是取代)。wireguard-go 靠
///   `WG_TUN_NAME_FILE` 告訴我們它實際拿到哪個 utun —— macOS 上沒辦法指定名稱。
/// - Parameter input: 從 stdin 餵進去的內容。密碼一律走這裡,指令列是任何人都看得到的。
@discardableResult
func run(_ path: String, _ args: [String], timeout: TimeInterval = 30,
         env: [String: String] = [:], input: String? = nil) -> (status: Int32, out: String) {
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

    let stdin = input.map { _ in Pipe() }
    if let stdin { task.standardInput = stdin }

    do { try task.run() } catch { return (-1, "\(error)") }

    // 內容都很短(一行密碼、一行 scutil 指令),塞得進管線的緩衝,不會卡在寫入。
    if let input, let stdin {
        try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? stdin.fileHandleForWriting.close()
        try? stdin.fileHandleForReading.close()
    }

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

    let data = drain(pipe.fileHandleForReading.fileDescriptor, of: task)
    task.waitUntilExit()
    terminator.cancel()
    return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

/// 讀到 EOF,或**行程已經結束**而管線安靜了半秒。
///
/// 不能只等 EOF:會自己 daemonize 的指令(sshuttle、wireguard-go)可能留下一個還握著
/// 管線寫入端的子行程,EOF 於是永遠不來。而逾時砍的是主行程,它早就結束了 ——
/// 所以 `readDataToEndOfFile()` 在那種情況下沒有任何東西救得了它,呼叫端就此卡死。
private func drain(_ fd: Int32, of task: Process) -> Data {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    var quietSince: Date?
    while true {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&p, 1, 100)
        if ready > 0 {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
                quietSince = nil
                continue
            }
            if n < 0, errno == EINTR { continue }
            return data
        }
        if ready < 0, errno != EINTR { return data }
        guard !task.isRunning else { continue }
        if let since = quietSince {
            if Date().timeIntervalSince(since) > 0.5 { return data }
        } else {
            quietSince = Date()
        }
    }
}

/// 往「對方已經掛斷」的 socket 寫東西時,拿到 EPIPE 就好,不要整支 daemon 陪葬。
///
/// 預設動作是 SIGPIPE → 結束行程。2026-12-23 查到 helper 八天重啟 54 次就是這個:
/// App 等到逾時先掛斷,helper 忙完回寫,當場死亡 —— log 裡只有一行又一行的「helper 啟動」,
/// 沒有任何死因(死因只在 `launchctl print` 的 last terminating signal 裡)。
///
/// 兩個看起來更簡單、其實不行的寫法:
/// - 在 accept 到的 socket 上設 `SO_NOSIGPIPE`:對方**已經**掛斷時 setsockopt 自己就回 EINVAL,
///   保護裝不上去,而那正是需要它的時候。實測照死。
/// - `signal(SIGPIPE, SIG_IGN)`:「忽略」會被 exec 出去的子行程繼承,`a | b` 這類指令
///   的左邊就停不下來。空的 handler 則會在 exec 時還原成預設。
func surviveHangups() {
    signal(SIGPIPE) { _ in }
}

// 沒有 XCTest:helper 是 swiftc 直接編的單一執行檔,不是 SwiftPM 專案。
// 這裡的斷言夠用,而且一眼看得出哪一條掛了。
import Foundation

var failures = 0
func check(_ name: String, _ ok: @autoclosure () -> Bool,
           file: StaticString = #file, line: UInt = #line) {
    if ok() { print("  ✓ \(name)") } else { failures += 1; print("  ✗ \(name)  (\(file):\(line))") }
}
func finish() -> Never {
    print(failures == 0 ? "all passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

check("sanity", 1 + 1 == 2)

finish()

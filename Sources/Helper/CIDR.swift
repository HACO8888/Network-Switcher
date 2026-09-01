// 網段的最小工具。只做「解析」與「重不重疊」兩件事 ——
// WARP 那一側的硬性防護要靠它:任何要加進排除清單的網段,
// 一旦跟跳板路由重疊就得丟掉(理由見 README「IPv4 的兩段不要排除」)。

import Foundation

struct Prefix: Equatable {
    /// 位址的位元。v4 是 4 bytes (in_addr)、v6 是 16 bytes (in6_addr)。
    /// 不同長度也安全:overlaps() 先檢查 isV6 == other.isV6,所以陣列只會跟同家族的比對,
    /// prefixBits() 走訪 b.count 而不是假設固定長度。
    private let bytes: [UInt8]
    let length: Int
    let isV6: Bool

    /// 沒有 `/nn` 就當單一位址。解析失敗回 nil —— 呼叫端該把它當「不是網段」處理,不是當 0/0。
    init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let address = parts[0].trimmingCharacters(in: .whitespaces)

        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            isV6 = false
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, address, &v6) == 1 {
            isV6 = true
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }

        let maxLength = isV6 ? 128 : 32
        if parts.count == 2 {
            guard let n = Int(parts[1]), (0...maxLength).contains(n) else { return nil }
            length = n
        } else {
            length = maxLength
        }
    }

    /// 兩個網段有交集 ⇔ 較短的那個前綴同時是兩者的前綴。
    func overlaps(_ other: Prefix) -> Bool {
        guard isV6 == other.isV6 else { return false }
        let n = min(length, other.length)
        return Prefix.prefixBits(bytes, n) == Prefix.prefixBits(other.bytes, n)
    }

    /// 統一的字串形式(單一位址也帶 /32 或 /128),拿來跟記帳檔與 warp-cli 的輸出比對。
    var normalized: String {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let text: String = bytes.withUnsafeBufferPointer { p in
            _ = inet_ntop(isV6 ? AF_INET6 : AF_INET, p.baseAddress, &buf, socklen_t(buf.count))
            return String(cString: buf)
        }
        return "\(text)/\(length)"
    }

    private static func prefixBits(_ b: [UInt8], _ n: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: b.count)
        var remaining = n
        for i in 0..<b.count where remaining > 0 {
            let take = min(8, remaining)
            out[i] = b[i] & UInt8(truncatingIfNeeded: 0xFF << (8 - take))
            remaining -= take
        }
        return out
    }
}

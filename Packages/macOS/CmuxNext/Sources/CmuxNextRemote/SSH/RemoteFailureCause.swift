import Foundation

/// What a machine's raw failure (the remote daemon's or the link's words) means, for one plain
/// sentence on the Cannot Connect sheet; Copy SSH Error keeps the raw text. User 2026-10-31 (Chief msg 19277):
/// the sheet showed lock paths, `try_lock` and `--session NAME`.
public nonisolated enum RemoteFailureCause: Equatable, Sendable {
    /// An older cmux-tui on the machine refused a session another daemon there (a Chief brain) owns.
    case sessionInUse
    /// The cause in a few words: the last `prefix: ` clause before any parenthesis or `; ` hint.
    case cause(String)
    /// Nothing short and path-free to say.
    case unknown

    public init(_ raw: String) {
        let fast: RemoteFailureCause? = raw.utf8.withContiguousStorageIfAvailable { buf -> RemoteFailureCause? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            if Self.containsStatic(buf, 0, count, "in use by another cmux daemon")
                || Self.containsStatic(buf, 0, count, "already owned by another daemon") {
                return .sessionInUse
            }
            var headEnd = count
            if let paren = Self.firstIndexOfPair(buf, 0, headEnd, 0x20, 0x28) { headEnd = paren }
            if let semi = Self.firstIndexOfPair(buf, 0, headEnd, 0x3B, 0x20) { headEnd = semi }
            var start = 0
            if let colon = Self.lastIndexOfPair(buf, 0, headEnd, 0x3A, 0x20) { start = colon + 2 }
            var lo = start
            var hi = headEnd
            while lo < hi && Self.isTrimByte(buf[lo]) { lo += 1 }
            while hi > lo && Self.isTrimByte(buf[hi - 1]) { hi -= 1 }
            let len = hi - lo
            if len == 0 || len > 120 { return .unknown }
            var allDigits = true
            var k = lo
            while k < hi {
                let b = buf[k]
                if b == 0x2F { return .unknown }
                if b < 48 || b > 57 { allDigits = false }
                k += 1
            }
            if allDigits { return .unknown }
            if lo == 0 && hi == count { return .cause(raw) }
            return .cause(String(decoding: buf[lo..<hi], as: UTF8.self))
        }.flatMap { $0 }
        if let fast {
            self = fast
            return
        }
        if raw.contains("in use by another cmux daemon") || raw.contains("already owned by another daemon") {
            self = .sessionInUse
            return
        }
        let head = raw.components(separatedBy: " (")[0].components(separatedBy: "; ")[0]
        let cause = (head.components(separatedBy: ": ").last ?? "").trimmingCharacters(in: Self.trimSet)
        self = cause.isEmpty || cause.allSatisfy(\.isNumber) || cause.contains("/") || cause.count > 120 ? .unknown : .cause(cause)
    }

    private static let trimSet = CharacterSet(charactersIn: " .;:\n")

    @inline(__always)
    private static func isTrimByte(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x2E || b == 0x3B || b == 0x3A || b == 0x0A
    }

    @inline(__always)
    private static func containsStatic(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ needle: StaticString) -> Bool {
        let nLen = needle.utf8CodeUnitCount
        guard hi - lo >= nLen else { return false }
        let p = needle.utf8Start
        let first = p[0], last = p[nLen - 1]
        let limit = hi - nLen
        var i = lo
        while i <= limit {
            if buf[i] == first && buf[i + nLen - 1] == last {
                var ok = true
                for k in 1..<(nLen - 1) where buf[i + k] != p[k] { ok = false; break }
                if ok { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private static func firstIndexOfPair(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ a: UInt8, _ b: UInt8) -> Int? {
        guard hi - lo >= 2 else { return nil }
        let limit = hi - 2
        var i = lo
        while i <= limit {
            if buf[i] == a && buf[i + 1] == b { return i }
            i += 1
        }
        return nil
    }

    @inline(__always)
    private static func lastIndexOfPair(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ a: UInt8, _ b: UInt8) -> Int? {
        guard hi - lo >= 2 else { return nil }
        var i = hi - 2
        while i >= lo {
            if buf[i] == a && buf[i + 1] == b { return i }
            i -= 1
        }
        return nil
    }
}

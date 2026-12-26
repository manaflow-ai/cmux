import Foundation

/// Zero-allocation ASCII/UTF-8 text matching fast paths for `HistoryQuery`.
/// Falls back to exact Foundation Unicode folding whenever non-ASCII bytes appear,
/// preserving bit-for-bit parity with the baseline implementation.
nonisolated struct HistoryQueryText {
    init() {}

    /// Result of matching a pure-ASCII folded needle against a single field.
    enum ASCIIFieldMatch {
        case matched
        case noMatch
        case nonASCII
    }

    /// Pre-parsed query tokens prepared once per `HistoryQuery.apply`.
    struct Needle {
        let tokens: [String]
        let asciiTokens: [[UInt8]]
        let isAllASCII: Bool

        init(_ text: String) {
            let parsed = HistoryQueryText.tokens(text)
            self.tokens = parsed
            if parsed.isEmpty {
                self.asciiTokens = []
                self.isAllASCII = true
                return
            }
            var raw: [[UInt8]] = []
            raw.reserveCapacity(parsed.count)
            var allASCII = true
            for token in parsed {
                var bytes: [UInt8] = []
                bytes.reserveCapacity(token.utf8.count)
                for b in token.utf8 {
                    // A folded token containing non-ASCII or space (0x20) could interact across field boundaries.
                    if b >= 0x80 || b == 0x20 {
                        allASCII = false
                        break
                    }
                    bytes.append(b)
                }
                if !allASCII { break }
                raw.append(bytes)
            }
            self.asciiTokens = allASCII ? raw : []
            self.isAllASCII = allASCII
        }

        /// Exact parity with `HistoryQuery.matches(entry.searchText, tokens)` without constructing `searchText`
        /// or invoking ICU `folding` on pure-ASCII entries.
        func matches(_ entry: HistoryEntry) -> Bool {
            guard !tokens.isEmpty else { return true }
            if !isAllASCII {
                return HistoryQuery.matches(entry.searchText, tokens)
            }
            for needle in asciiTokens {
                switch matchEntryFields(entry, needle: needle) {
                case .matched:
                    continue
                case .noMatch:
                    return false
                case .nonASCII:
                    return HistoryQuery.matches(entry.searchText, tokens)
                }
            }
            return true
        }

        private func matchEntryFields(_ entry: HistoryEntry, needle: [UInt8]) -> ASCIIFieldMatch {
            var sawNonASCII = false
            @inline(__always)
            func check(_ field: String?) -> Bool {
                guard let field else { return false }
                switch HistoryQueryText.matchASCIIField(field, needle: needle) {
                case .matched: return true
                case .nonASCII: sawNonASCII = true; return false
                case .noMatch: return false
                }
            }
            if check(entry.title) || check(entry.detail) || check(entry.machineName) { return .matched }
            switch entry.payload {
            case .page(let url, _):
                if check(url) { return .matched }
            case .location(let location, _):
                if check(location.workspaceTitle) || check(location.url) || check(location.cwd) { return .matched }
            case .closed(let item):
                if check(item.url) || check(item.cwd) || check(item.agentSession?.sessionID) || check(item.agentSession?.harness) {
                    return .matched
                }
            case .command(let command):
                if check(command.command) || check(command.cwd) { return .matched }
            case .agent(let session):
                if check(session.provider) || check(session.sessionID) || check(session.cwd) { return .matched }
            }
            return sawNonASCII ? .nonASCII : .noMatch
        }
    }

    @inline(__always)
    static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
    }

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// 64-bit SWAR pure-ASCII check (`< 0x80` for every byte).
    @inline(__always)
    static func isPureASCII(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = buf.baseAddress else { return true }
        let count = buf.count
        var i = 0
        let raw = UnsafeRawPointer(base)
        while i + 8 <= count {
            if (raw.loadUnaligned(fromByteOffset: i, as: UInt64.self) & 0x8080_8080_8080_8080) != 0 {
                return false
            }
            i &+= 8
        }
        while i < count {
            if base[i] >= 0x80 { return false }
            i &+= 1
        }
        return true
    }

    static func tokens(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let fast: [String]? = text.utf8.withContiguousStorageIfAvailable { buf -> [String]? in
            guard isPureASCII(buf) else { return nil }
            var result: [String] = []
            let count = buf.count
            var i = 0
            while i < count {
                while i < count && isASCIIWhitespace(buf[i]) { i &+= 1 }
                let start = i
                while i < count && !isASCIIWhitespace(buf[i]) { i &+= 1 }
                if start < i {
                    let len = i &- start
                    let token = String(unsafeUninitializedCapacity: len) { dst in
                        for j in 0..<len {
                            dst[j] = asciiLower(buf[start &+ j])
                        }
                        return len
                    }
                    result.append(token)
                }
            }
            return result
        } ?? nil
        if let fast { return fast }
        return text.split(whereSeparator: \.isWhitespace).map { HistoryQuery.fold(String($0)) }
    }

    static func matchASCIIField(_ haystack: String, needle: [UInt8]) -> ASCIIFieldMatch {
        if let result = haystack.utf8.withContiguousStorageIfAvailable({ buf in
            matchASCIIBuffer(buf, needle: needle)
        }) {
            return result
        }
        let bytes = Array(haystack.utf8)
        return bytes.withUnsafeBufferPointer { matchASCIIBuffer($0, needle: needle) }
    }

    static func matchASCIIBuffer(_ buf: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> ASCIIFieldMatch {
        guard isPureASCII(buf) else { return .nonASCII }
        let m = needle.count
        guard m > 0 else { return .matched }
        let n = buf.count
        guard m <= n else { return .noMatch }
        let first = needle[0]
        if m == 1 {
            for i in 0..<n {
                if asciiLower(buf[i]) == first { return .matched }
            }
            return .noMatch
        }
        let lastOffset = m &- 1
        let last = needle[lastOffset]
        let limit = n &- m
        var i = 0
        while i <= limit {
            if asciiLower(buf[i]) == first && asciiLower(buf[i &+ lastOffset]) == last {
                var j = 1
                while j < lastOffset && asciiLower(buf[i &+ j]) == needle[j] {
                    j &+= 1
                }
                if j == lastOffset { return .matched }
            }
            i &+= 1
        }
        return .noMatch
    }
}

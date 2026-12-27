import Foundation

/// Constructable single-pass UTF-8 scanner for `SSHFailure` classification and stderr parsing.
struct RemoteFailureScanner: Sendable {
    static let shared = RemoteFailureScanner()

    init() {}

    func classify(status: Int32, stderr: String) -> SSHFailure? {
        guard status != 0 else { return nil }
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: SSHFailure? = stderr.utf8.withContiguousStorageIfAvailable { buf -> SSHFailure? in
            let count = buf.count
            var hasHostKey = false
            var firstHostKeyPrimary: (Int, Int)?
            var firstAuth: (Int, Int)?
            var firstNetwork: (Int, Int)?
            var lastLine: (Int, Int)?
            var i = 0
            while i < count {
                while i < count {
                    let b = buf[i]
                    if b >= 0x80 { return nil }
                    if !utf8Scanner.isASCIINewline(b) { break }
                    i += 1
                }
                if i >= count { break }
                let lineStart = i
                while i < count {
                    let b = buf[i]
                    if b >= 0x80 { return nil }
                    if utf8Scanner.isASCIINewline(b) { break }
                    i += 1
                }
                var lo = lineStart
                var hi = i
                while lo < hi && utf8Scanner.isASCIIWhitespace(buf[lo]) { lo += 1 }
                while hi > lo && utf8Scanner.isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
                if lo == hi { continue }
                lastLine = (lo, hi)
                if firstHostKeyPrimary == nil && matchesHostKeyPrimary(buf, lo, hi) {
                    firstHostKeyPrimary = (lo, hi)
                }
                if !hasHostKey && matchesHostKey(buf, lo, hi) {
                    hasHostKey = true
                }
                if hasHostKey && firstHostKeyPrimary != nil {
                    break
                }
                if !hasHostKey {
                    if firstAuth == nil && matchesAuth(buf, lo, hi) {
                        firstAuth = (lo, hi)
                    } else if firstAuth == nil && firstNetwork == nil && matchesNetwork(buf, lo, hi) {
                        firstNetwork = (lo, hi)
                    }
                }
            }
            if hasHostKey {
                if let span = firstHostKeyPrimary ?? lastLine {
                    return .hostKeyUntrusted(slice(buf, span))
                }
                return .hostKeyUntrusted("")
            }
            if let span = firstAuth { return .authFailed(slice(buf, span)) }
            if let span = firstNetwork { return .unreachable(slice(buf, span)) }
            if let span = lastLine { return .remoteFailed(slice(buf, span)) }
            return .remoteFailed("ssh exited \(status)")
        }.flatMap { $0 }
        if let fast { return fast }
        return classifyUnicodeFallback(status: status, stderr: stderr)
    }

    func classifyLink(stderr: String) -> SSHFailure? {
        guard let failure = classify(status: 255, stderr: stderr) else { return nil }
        guard case .remoteFailed = failure else { return failure }
        return remoteFailureFromRaw(stderr) ?? failure
    }

    func classifyRemoteCommand(stderr: String, reason: String) -> SSHFailure {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: SSHFailure? = stderr.utf8.withContiguousStorageIfAvailable { buf -> SSHFailure? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            var spans: [(Int, Int)] = []
            spans.reserveCapacity(16)
            var prevNamed = -1
            var lastNamed = -1
            var i = 0
            while i < count {
                while i < count && utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                if i >= count { break }
                let lineStart = i
                while i < count && !utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                let idx = spans.count
                spans.append((lineStart, i))
                if hasSuffixStatic(buf, lineStart, i, "; redialing") {
                    prevNamed = lastNamed
                    lastNamed = idx
                }
            }
            let startIdx = prevNamed >= 0 ? prevNamed + 1 : 0
            var said: [(Int, Int)] = []
            said.reserveCapacity(spans.count - startIdx)
            var lastInUse = -1
            for idx in startIdx..<spans.count {
                let (lo, hi) = spans[idx]
                if hasPrefixStatic(buf, lo, hi, "remote connect: ") || hasSSHOwnPrefix(buf, lo, hi) { continue }
                if matchesSessionInUse(buf, lo, hi) { lastInUse = said.count }
                said.append((lo, hi))
            }
            let sliceStart: Int
            if lastInUse >= 0 {
                sliceStart = (lastInUse == said.count - 1) ? lastInUse : (lastInUse + 1)
            } else {
                sliceStart = 0
            }
            return remoteFailureFromSpans(buf, spans: said[sliceStart...]) ?? .remoteFailed(reason)
        }.flatMap { $0 }
        if let fast { return fast }
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        let named = lines.indices.filter { lines[$0].hasSuffix("; redialing") }
        let last = lines[(named.dropLast().last.map { $0 + 1 } ?? 0)...]
        let said = last.filter { line in !line.hasPrefix("remote connect: ") && !SSHFailure.sshOwnPrefixes.contains { line.hasPrefix($0) } }
        let current = said.lastIndex(where: namesSessionInUseUnicode).map { $0 == said.indices.last ? said[$0...] : said[($0 + 1)...] } ?? said[...]
        return remoteFailureUnicode(Array(current)) ?? .remoteFailed(reason)
    }

    func remoteCommandFailed(_ reason: String) -> Bool {
        let fast: Bool? = reason.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            let needle: StaticString = "the ssh link ended (ssh exit "
            let nLen = needle.utf8CodeUnitCount
            guard count > nLen else { return false }
            let p = needle.utf8Start
            var pos = count - nLen
            var found = -1
            while pos >= 0 {
                if buf[pos] == p[0] && buf[pos + nLen - 1] == p[nLen - 1] {
                    var ok = true
                    for k in 1..<(nLen - 1) where buf[pos + k] != p[k] { ok = false; break }
                    if ok { found = pos; break }
                }
                pos -= 1
            }
            guard found >= 0 else { return false }
            var i = found + nLen
            let digitStart = i
            var value: Int64 = 0
            while i < count {
                let b = buf[i]
                guard b >= 48 && b <= 57 else { break }
                value = value * 10 + Int64(b - 48)
                if value > Int64(Int32.max) { return false }
                i += 1
            }
            guard i > digitStart else { return false }
            let status = Int32(value)
            return status != 0 && status != 126 && status != 127 && status != 255
        }.flatMap { $0 }
        if let fast { return fast }
        guard let mark = reason.range(of: "the ssh link ended (ssh exit ", options: .backwards) else { return false }
        guard let status = Int32(reason[mark.upperBound...].prefix { $0.isNumber }) else { return false }
        return ![0, 126, 127, 255].contains(status)
    }

    func failureText(_ error: String, output: String?) -> String {
        guard let output else { return error }
        let trimmed = RemoteUTF8Scanner.shared.trimASCIIWhitespacesAndNewlines(output)
        guard !trimmed.isEmpty else { return error }
        let containsFast: Bool? = error.utf8.withContiguousStorageIfAvailable { hBuf -> Bool? in
            trimmed.utf8.withContiguousStorageIfAvailable { nBuf -> Bool? in
                for b in hBuf where b >= 0x80 { return nil }
                for b in nBuf where b >= 0x80 { return nil }
                return containsExact(hBuf, 0, hBuf.count, nBuf)
            }.flatMap { $0 }
        }.flatMap { $0 }
        let alreadyContained = containsFast ?? error.contains(trimmed)
        return alreadyContained ? error : error + "\n" + trimmed
    }

    private func remoteFailureFromRaw(_ stderr: String) -> SSHFailure? {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: SSHFailure?? = stderr.utf8.withContiguousStorageIfAvailable { buf -> SSHFailure?? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            var spans: [(Int, Int)] = []
            spans.reserveCapacity(16)
            var i = 0
            while i < count {
                while i < count && utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                if i >= count { break }
                let lineStart = i
                while i < count && !utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                spans.append((lineStart, i))
            }
            return Optional<SSHFailure?>.some(remoteFailureFromSpans(buf, spans: spans[...]))
        }.flatMap { $0 }
        if let fast { return fast }
        return remoteFailureUnicode(stderr.split(whereSeparator: \.isNewline).map(String.init))
    }

    private func remoteFailureFromSpans(_ buf: UnsafeBufferPointer<UInt8>, spans: ArraySlice<(Int, Int)>) -> SSHFailure? {
        let utf8Scanner = RemoteUTF8Scanner.shared
        var seen = Set<String>()
        var distinct: [String] = []
        distinct.reserveCapacity(min(spans.count, SSHFailure.linkCauseLines + 4))
        for (rawLo, rawHi) in spans {
            var lo = rawLo
            var hi = rawHi
            while lo < hi && utf8Scanner.isASCIIWhitespace(buf[lo]) { lo += 1 }
            while hi > lo && utf8Scanner.isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
            if lo == hi { continue }
            let line = slice(buf, (lo, hi))
            if seen.insert(line).inserted {
                if matchesSessionInUse(buf, lo, hi) {
                    return .sessionInUse(hasPrefixStatic(buf, lo, hi, "cmux-tui: ") ? slice(buf, (lo + 10, hi)) : line)
                }
                distinct.append(line)
            }
        }
        guard !distinct.isEmpty else { return nil }
        return .remoteFailed(distinct.suffix(SSHFailure.linkCauseLines).joined(separator: "\n"))
    }

    private func classifyUnicodeFallback(status: Int32, stderr: String) -> SSHFailure? {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func line(_ needles: [String]) -> String? {
            lines.first { l in needles.contains { l.localizedCaseInsensitiveContains($0) } }
        }
        if line(SSHFailure.hostKeyNeedles) != nil {
            return .hostKeyUntrusted(line(["Host key verification failed", "IDENTIFICATION HAS CHANGED"]) ?? lines.last ?? "")
        }
        if let denied = line(SSHFailure.authNeedles) { return .authFailed(denied) }
        if let network = line(SSHFailure.networkNeedles) { return .unreachable(network) }
        return .remoteFailed(lines.last ?? "ssh exited \(status)")
    }

    private func namesSessionInUseUnicode(_ line: String) -> Bool {
        SSHFailure.sessionInUseNeedles.contains { line.localizedCaseInsensitiveContains($0) }
    }

    private func remoteFailureUnicode(_ output: [String]) -> SSHFailure? {
        var seen = Set<String>()
        let lines = output.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !lines.isEmpty else { return nil }
        if let inUse = lines.first(where: namesSessionInUseUnicode) {
            return .sessionInUse(inUse.hasPrefix("cmux-tui: ") ? String(inUse.dropFirst("cmux-tui: ".count)) : inUse)
        }
        return .remoteFailed(lines.suffix(SSHFailure.linkCauseLines).joined(separator: "\n"))
    }

    private func matchesHostKeyPrimary(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        containsCI(buf, lo, hi, "host key verification failed")
            || containsCI(buf, lo, hi, "identification has changed")
    }

    private func matchesHostKey(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        containsCI(buf, lo, hi, "host key verification failed")
            || containsCI(buf, lo, hi, "remote host identification has changed")
            || containsCI(buf, lo, hi, "host key is known for")
            || containsCI(buf, lo, hi, "no matching host key type")
            || containsCI(buf, lo, hi, "host key for")
            || containsCI(buf, lo, hi, "has changed and you have requested strict checking")
    }

    private func matchesAuth(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        containsCI(buf, lo, hi, "permission denied")
            || containsCI(buf, lo, hi, "too many authentication failures")
            || containsCI(buf, lo, hi, "authentication failed")
            || containsCI(buf, lo, hi, "no mutual signature algorithm")
            || containsCI(buf, lo, hi, "sign_and_send_pubkey")
    }

    private func matchesNetwork(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        containsCI(buf, lo, hi, "could not resolve hostname")
            || containsCI(buf, lo, hi, "connection refused")
            || containsCI(buf, lo, hi, "timed out")
            || containsCI(buf, lo, hi, "no route to host")
            || containsCI(buf, lo, hi, "network is unreachable")
            || containsCI(buf, lo, hi, "connection closed by")
            || containsCI(buf, lo, hi, "connection reset")
            || containsCI(buf, lo, hi, "kex_exchange_identification")
            || containsCI(buf, lo, hi, "host is down")
            || containsCI(buf, lo, hi, "name or service not known")
            || containsCI(buf, lo, hi, "temporary failure in name resolution")
            || containsCI(buf, lo, hi, "broken pipe")
    }

    private func matchesSessionInUse(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        containsCI(buf, lo, hi, "in use by another cmux daemon")
            || containsCI(buf, lo, hi, "already owned by another daemon")
    }

    private static let sshOwnPrefixBytes: [[UInt8]] = SSHFailure.sshOwnPrefixes.map { Array($0.utf8) }

    private func hasSSHOwnPrefix(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int) -> Bool {
        let len = hi - lo
        for prefix in Self.sshOwnPrefixBytes where len >= prefix.count {
            var ok = true
            for k in 0..<prefix.count where buf[lo + k] != prefix[k] { ok = false; break }
            if ok { return true }
        }
        return false
    }

    @inline(__always)
    private func slice(_ buf: UnsafeBufferPointer<UInt8>, _ span: (Int, Int)) -> String {
        String(decoding: buf[span.0..<span.1], as: UTF8.self)
    }

    @inline(__always)
    private func containsCI(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ lowerNeedle: StaticString) -> Bool {
        let nLen = lowerNeedle.utf8CodeUnitCount
        guard hi - lo >= nLen else { return false }
        let p = lowerNeedle.utf8Start
        let first = p[0]
        let last = p[nLen - 1]
        let limit = hi - nLen
        let utf8Scanner = RemoteUTF8Scanner.shared
        var i = lo
        while i <= limit {
            if utf8Scanner.asciiLower(buf[i]) == first && utf8Scanner.asciiLower(buf[i + nLen - 1]) == last {
                var ok = true
                for k in 1..<(nLen - 1) where utf8Scanner.asciiLower(buf[i + k]) != p[k] { ok = false; break }
                if ok { return true }
            }
            i += 1
        }
        return false
    }

    private func containsExact(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ needle: UnsafeBufferPointer<UInt8>) -> Bool {
        let nLen = needle.count
        if nLen == 0 { return true }
        guard hi - lo >= nLen else { return false }
        let first = needle[0], last = needle[nLen - 1]
        let limit = hi - nLen
        var i = lo
        while i <= limit {
            if buf[i] == first && buf[i + nLen - 1] == last {
                var ok = true
                for k in 1..<(nLen - 1) where buf[i + k] != needle[k] { ok = false; break }
                if ok { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private func hasPrefixStatic(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard hi - lo >= len else { return false }
        let p = literal.utf8Start
        for k in 0..<len where buf[lo + k] != p[k] { return false }
        return true
    }

    @inline(__always)
    private func hasSuffixStatic(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard hi - lo >= len else { return false }
        let p = literal.utf8Start
        let start = hi - len
        for k in 0..<len where buf[start + k] != p[k] { return false }
        return true
    }
}

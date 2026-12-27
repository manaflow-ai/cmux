import Foundation

/// Constructable UTF-8 fast-path scanner for `SSHProbeReport`, `RemotePlatform`, and `RemoteRefusal`.
struct SSHProbeScanner: Sendable {
    static let shared = SSHProbeScanner()

    init() {}

    func parsePlatform(uname: String) -> RemotePlatform? {
        let fast: RemotePlatform?? = uname.utf8.withContiguousStorageIfAvailable { buf -> RemotePlatform?? in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !isWhitespace(b) { break }
                i += 1
            }
            let w0Start = i
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if isWhitespace(b) { break }
                i += 1
            }
            let w0End = i
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !isWhitespace(b) { break }
                i += 1
            }
            let w1Start = i
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if isWhitespace(b) { break }
                i += 1
            }
            let w1End = i
            guard w0End > w0Start, w1End > w1Start else { return Optional<RemotePlatform?>.some(nil) }
            let os: RemotePlatform.OS
            if matchesStatic(buf, w0Start, w0End, "Linux") {
                os = .linux
            } else if matchesStatic(buf, w0Start, w0End, "Darwin") {
                os = .macOS
            } else {
                return Optional<RemotePlatform?>.some(nil)
            }
            let arch: RemotePlatform.Arch
            if matchesStatic(buf, w1Start, w1End, "x86_64") || matchesStatic(buf, w1Start, w1End, "amd64") {
                arch = .x86_64
            } else if matchesStatic(buf, w1Start, w1End, "aarch64") || matchesStatic(buf, w1Start, w1End, "arm64") {
                arch = .arm64
            } else {
                return Optional<RemotePlatform?>.some(nil)
            }
            return Optional<RemotePlatform?>.some(RemotePlatform(os: os, arch: arch))
        }.flatMap { $0 }
        if let fast { return fast }
        let words = uname.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return nil }
        let os: RemotePlatform.OS
        switch words[0] {
        case "Linux": os = .linux
        case "Darwin": os = .macOS
        default: return nil
        }
        let arch: RemotePlatform.Arch
        switch words[1] {
        case "x86_64", "amd64": arch = .x86_64
        case "aarch64", "arm64": arch = .arm64
        default: return nil
        }
        return RemotePlatform(os: os, arch: arch)
    }

    func parseProbeReport(stdout: String) -> SSHProbeReport? {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: SSHProbeReport?? = stdout.utf8.withContiguousStorageIfAvailable { buf -> SSHProbeReport?? in
            let count = buf.count
            for i in 0..<count where buf[i] >= 0x80 { return nil }
            var spans: [(Int, Int)] = []
            spans.reserveCapacity(16)
            var i = 0
            while i < count {
                while i < count && utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                if i >= count { break }
                let lineStart = i
                while i < count && !utf8Scanner.isASCIINewline(buf[i]) { i += 1 }
                var lo = lineStart
                var hi = i
                while lo < hi && utf8Scanner.isASCIIWhitespace(buf[lo]) { lo += 1 }
                while hi > lo && utf8Scanner.isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
                spans.append((lo, hi))
            }
            var startIdx = -1
            for idx in stride(from: spans.count - 1, through: 0, by: -1) {
                let (lo, hi) = spans[idx]
                if hasPrefixStatic(buf, lo, hi, "cmux-probe-uname:") {
                    startIdx = idx
                    break
                }
            }
            guard startIdx >= 0 else { return Optional<SSHProbeReport?>.some(nil) }
            var endIdx = -1
            for idx in startIdx..<spans.count {
                let (lo, hi) = spans[idx]
                if matchesStatic(buf, lo, hi, "cmux-probe-end") {
                    endIdx = idx
                    break
                }
            }
            guard endIdx >= 0 else { return Optional<SSHProbeReport?>.some(nil) }
            let unameSpan = spans[startIdx]
            let unameStr = String(decoding: buf[(unameSpan.0 + 17)..<unameSpan.1], as: UTF8.self)
            let platform = parsePlatform(uname: unameStr)
            var hasMissing = false
            var firstFailed: (Int, Int)?
            var firstJSON: (Int, Int)?
            var firstNonEmpty: (Int, Int)?
            if startIdx + 1 < endIdx {
                for idx in (startIdx + 1)..<endIdx {
                    let (lo, hi) = spans[idx]
                    guard hi > lo else { continue }
                    if firstNonEmpty == nil { firstNonEmpty = (lo, hi) }
                    if !hasMissing && matchesStatic(buf, lo, hi, "cmux-probe-missing") { hasMissing = true }
                    if firstFailed == nil && hasPrefixStatic(buf, lo, hi, "cmux-probe-failed") { firstFailed = (lo, hi) }
                    if firstJSON == nil && buf[lo] == 0x7B { firstJSON = (lo, hi) }
                }
            }
            let binary: SSHProbeReport.Binary
            if hasMissing {
                binary = .missing
            } else if let failed = firstFailed {
                var fLo = failed.0 + 17
                var fHi = failed.1
                while fLo < fHi && utf8Scanner.isASCIIWhitespace(buf[fLo]) { fLo += 1 }
                while fHi > fLo && utf8Scanner.isASCIIWhitespace(buf[fHi - 1]) { fHi -= 1 }
                let code = String(decoding: buf[fLo..<fHi], as: UTF8.self)
                binary = .unrunnable("exit " + code)
            } else if let jsonSpan = firstJSON,
                      let probe = try? RemoteProbe.decode(String(decoding: buf[jsonSpan.0..<jsonSpan.1], as: UTF8.self)) {
                binary = .installed(probe)
            } else if let first = firstNonEmpty {
                binary = .unrunnable(String(decoding: buf[first.0..<first.1], as: UTF8.self))
            } else {
                binary = .unrunnable("no output")
            }
            return Optional<SSHProbeReport?>.some(SSHProbeReport(platform: platform, binary: binary))
        }.flatMap { $0 }
        if let fast { return fast }
        let lines = stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let start = lines.lastIndex(where: { $0.hasPrefix(SSHProbeReport.unameMarker) }),
              let end = lines[start...].firstIndex(of: SSHProbeReport.endMarker) else { return nil }
        let platform = RemotePlatform(uname: String(lines[start].dropFirst(SSHProbeReport.unameMarker.count)))
        let body = lines[(start + 1)..<end].filter { !$0.isEmpty }
        let binary: SSHProbeReport.Binary
        if body.contains(SSHProbeReport.missingMarker) {
            binary = .missing
        } else if let failed = body.first(where: { $0.hasPrefix(SSHProbeReport.failedMarker) }) {
            binary = .unrunnable("exit " + failed.dropFirst(SSHProbeReport.failedMarker.count).trimmingCharacters(in: .whitespaces))
        } else if let json = body.first(where: { $0.hasPrefix("{") }), let probe = try? RemoteProbe.decode(json) {
            binary = .installed(probe)
        } else {
            binary = .unrunnable(body.first ?? "no output")
        }
        return SSHProbeReport(platform: platform, binary: binary)
    }

    func parseRefusal(_ output: String) -> RemoteRefusal? {
        let fast: RemoteRefusal?? = output.utf8.withContiguousStorageIfAvailable { buf -> RemoteRefusal?? in
            let count = buf.count
            guard count >= 18 else { return Optional<RemoteRefusal?>.some(nil) }
            var mask: UInt8 = 0
            var i = 0
            let limit = count - 18
            while i <= limit {
                if buf[i] == 0x5B
                    && buf[i + 1] == 0x72 && buf[i + 2] == 0x65 && buf[i + 3] == 0x6D
                    && buf[i + 4] == 0x6F && buf[i + 5] == 0x74 && buf[i + 6] == 0x65
                    && buf[i + 7] == 0x2D {
                    let after = i + 8
                    let matchedBit: (UInt8, Int)?
                    if hasPrefixStatic(buf, after, count, "protocol-older]") {
                        matchedBit = (1 << 0, after + 15)
                    } else if hasPrefixStatic(buf, after, count, "protocol-newer]") {
                        matchedBit = (1 << 1, after + 15)
                    } else if hasPrefixStatic(buf, after, count, "wrong-app]") {
                        matchedBit = (1 << 2, after + 10)
                    } else if hasPrefixStatic(buf, after, count, "distribution-mismatch]") {
                        matchedBit = (1 << 3, after + 22)
                    } else if hasPrefixStatic(buf, after, count, "build-mismatch]") {
                        matchedBit = (1 << 4, after + 15)
                    } else {
                        matchedBit = nil
                    }
                    if let (bit, endPos) = matchedBit {
                        if (i > 0 && buf[i - 1] >= 0x80) || (endPos < count && buf[endPos] >= 0x80) {
                            return nil
                        }
                        if bit == 1 { return Optional<RemoteRefusal?>.some(.protocolOlder) }
                        mask |= bit
                    }
                }
                i += 1
            }
            if mask == 0 { return Optional<RemoteRefusal?>.some(nil) }
            if (mask & (1 << 1)) != 0 { return Optional<RemoteRefusal?>.some(.protocolNewer) }
            if (mask & (1 << 2)) != 0 { return Optional<RemoteRefusal?>.some(.wrongApp) }
            if (mask & (1 << 3)) != 0 { return Optional<RemoteRefusal?>.some(.distributionMismatch) }
            return Optional<RemoteRefusal?>.some(.buildMismatch)
        }.flatMap { $0 }
        if let fast { return fast }
        return RemoteRefusal.allCases.first { output.contains("[\($0.rawValue)]") }
    }

    @inline(__always)
    private func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    private func matchesStatic(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard end - start == len else { return false }
        let p = literal.utf8Start
        for k in 0..<len where buf[start + k] != p[k] { return false }
        return true
    }

    @inline(__always)
    private func hasPrefixStatic(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard end - start >= len else { return false }
        let p = literal.utf8Start
        for k in 0..<len where buf[start + k] != p[k] { return false }
        return true
    }
}

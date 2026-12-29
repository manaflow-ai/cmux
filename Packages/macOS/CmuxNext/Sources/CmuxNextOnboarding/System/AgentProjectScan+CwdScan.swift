import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

nonisolated extension AgentProjectScan {
    private static let kwCwd = Array(#""cwd""#.utf8)
    private static let kwBackslashU = Array("\\u".utf8)
    private static let kwCwdCompact = Array(#""cwd":""#.utf8)
    private static let kwCwdSpaced = Array(#""cwd": ""#.utf8)

    @inline(__always)
    private static func findNeedle(_ base: UnsafePointer<UInt8>, _ length: Int, _ needle: [UInt8]) -> Int? {
        guard length >= needle.count else { return nil }
        return needle.withUnsafeBufferPointer { nb in
            guard let ptr = nb.baseAddress, let hit = memmem(base, length, ptr, nb.count) else { return nil }
            return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
        }
    }

    /// The cwd from the start of a session file (its first 64 KB).
    static func recordedCwd(_ app: AgentApp, _ file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024) else { return nil }
        return recordedCwd(app, data: data)
    }

    /// Pure byte-level cwd extraction from the first 64 KB of a session file.
    static func recordedCwd(_ app: AgentApp, data: Data) -> String? {
        if app == .opencode {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return nonEmpty(object?["directory"])
        }
        return data.withUnsafeBytes { raw -> String? in
            guard let rawBase = raw.baseAddress else { return nil }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            let total = raw.count
            var offset = 0
            while offset < total {
                let remaining = total - offset
                let lineEnd: Int
                if let nl = memchr(base + offset, 0x0A, remaining) {
                    lineEnd = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                } else {
                    lineEnd = total
                }
                let lineLen = lineEnd - offset
                if lineLen > 0 {
                    let linePtr = base + offset
                    let hasCwd = findNeedle(linePtr, lineLen, kwCwd) != nil
                        || findNeedle(linePtr, lineLen, kwBackslashU) != nil
                    if hasCwd {
                        let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: linePtr), count: lineLen, deallocator: .none)
                        if let object = (try? JSONSerialization.jsonObject(with: sliceData)) as? [String: Any] {
                            let cwd: Any? = switch app {
                            case .codex: object["type"] as? String == "session_meta" ? (object["payload"] as? [String: Any])?["cwd"] : nil
                            default: object["cwd"]
                            }
                            if let cwd = nonEmpty(cwd) { return cwd }
                        } else if let cwd = cwdField(base: linePtr, length: lineLen) {
                            // A first record longer than the read (Codex puts its
                            // instructions in `session_meta`) is cut off; its cwd may
                            // still be in the part that was read.
                            return cwd
                        }
                    }
                }
                offset = lineEnd + 1
            }
            return nil
        }
    }

    /// The first `"cwd":"..."` string in a record that does not parse.
    static func cwdField(in line: Data.SubSequence) -> String? {
        line.withUnsafeBytes { raw in
            guard let rawBase = raw.baseAddress else { return nil }
            return cwdField(base: rawBase.assumingMemoryBound(to: UInt8.self), length: raw.count)
        }
    }

    private static func cwdField(base: UnsafePointer<UInt8>, length: Int) -> String? {
        let valueStart: Int
        if let hit = findNeedle(base, length, kwCwdCompact) {
            valueStart = hit + kwCwdCompact.count
        } else if let hit = findNeedle(base, length, kwCwdSpaced) {
            valueStart = hit + kwCwdSpaced.count
        } else {
            return nil
        }
        var i = valueStart
        var escaped = false
        var needsJSONDecode = false
        var foundClose = false
        while i < length {
            let b = base[i]
            if escaped {
                escaped = false
            } else if b == 0x5C {
                escaped = true
                needsJSONDecode = true
            } else if b == 0x22 {
                foundClose = true
                break
            } else if b < 0x20 || b >= 0x80 {
                needsJSONDecode = true
            }
            i += 1
        }
        guard foundClose, i > valueStart else { return nil }
        if !needsJSONDecode {
            return String(decoding: UnsafeBufferPointer(start: base + valueStart, count: i - valueStart), as: UTF8.self)
        }
        let quoteStart = valueStart - 1
        let literalLen = (i - quoteStart) + 1
        let literalData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + quoteStart), count: literalLen, deallocator: .none)
        guard let value = try? JSONSerialization.jsonObject(with: literalData, options: .fragmentsAllowed) as? String else { return nil }
        return nonEmpty(value)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }
}

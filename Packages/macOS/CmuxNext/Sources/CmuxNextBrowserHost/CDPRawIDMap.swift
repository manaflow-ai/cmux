public import CmuxNextBrowserCore
import Foundation

/// The CDP id remap of one relayed CEF tab. The shim takes raw sends only
/// with ids from 2^30 to Int32.max (`cmux_cef_shim.h`, `CEFDevToolsRawMessage`),
/// and the host's ids are small: each host command gets the next raw id, and
/// the reply gets the host's id back. Events (no top-level "id") pass through
/// unchanged; "sessionId" and every other byte stay as they were. Ids are
/// found by a scan of the top-level keys, not a full parse.
public nonisolated struct CDPRawIDMap: Sendable {
    /// Raw id -> host id of commands sent and not answered yet.
    public private(set) var pending: [Int: Int] = [:]
    /// The "sessionId" of each pending command (nil: browser session), to
    /// answer it when the relay closes. Only the id and session are kept.
    private var sessions: [Int: String?] = [:]
    private var next: Int

    /// `firstRawID` continues an earlier relay's ids for the same tab.
    public init(firstRawID: Int? = nil) {
        next = firstRawID.flatMap { CEFDevToolsRawMessage.isRawID($0) ? $0 : nil } ?? CEFDevToolsRawMessage.firstRawID
    }

    /// The raw id the next command gets.
    public var nextRawID: Int { next }

    /// The host's command with a raw id, or nil when it has no single
    /// integer top-level "id" (the shim would refuse it).
    public mutating func outbound(_ message: String) -> (message: String, rawID: Int, hostID: Int)? {
        guard let hostID = CEFDevToolsRawMessage.topLevelID(in: message) else { return nil }
        let raw = allocate()
        guard let rewritten = CEFDevToolsRawMessage.replacingTopLevelID(in: message, with: raw) else { return nil }
        pending[raw] = hostID
        sessions[raw] = Self.sessionID(of: message)
        return (rewritten, raw, hostID)
    }

    /// Drops a command the shim did not send.
    public mutating func forget(rawID: Int) {
        pending[rawID] = nil
        sessions[rawID] = nil
    }

    /// The host's commands still waiting for a reply (host id and
    /// "sessionId"), oldest first; the map forgets them (the relay closed:
    /// each gets an error reply instead).
    public mutating func drainPending() -> [(hostID: Int, sessionID: String?)] {
        guard !pending.isEmpty else {
            sessions = [:]
            return []
        }
        let sorted = pending.sorted { $0.key < $1.key }
        var waiting: [(hostID: Int, sessionID: String?)] = []
        waiting.reserveCapacity(sorted.count)
        for (rawID, hostID) in sorted {
            waiting.append((hostID: hostID, sessionID: sessions[rawID] ?? nil))
        }
        pending = [:]
        sessions = [:]
        return waiting
    }

    /// The top-level "sessionId" of a host command; parsed only when the
    /// command names one (most go to the page session's own flat session).
    static func sessionID(of message: String) -> String? {
        let fast: ScanOutcome = message.utf8.withContiguousStorageIfAvailable { buf -> ScanOutcome in
            Self.scanSessionID(buf)
        } ?? {
            let bytes = Array(message.utf8)
            return bytes.withUnsafeBufferPointer { Self.scanSessionID($0) }
        }()
        switch fast {
        case .found(let value): return value
        case .fallback: return sessionIDSlowPath(of: message)
        }
    }

    static func sessionIDSlowPath(of message: String) -> String? {
        guard message.contains("\"sessionId\""),
              let object = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any] else { return nil }
        return object["sessionId"] as? String
    }

    private enum ScanOutcome {
        case found(String?)
        case fallback
    }

    private static func scanSessionID(_ buf: UnsafeBufferPointer<UInt8>) -> ScanOutcome {
        let count = buf.count
        guard count >= 15, let base = buf.baseAddress else { return .found(nil) }
        // Fast absent check: look for `"sessionId"` (11 bytes) in raw UTF-8 before scanning JSON structure.
        var hasNeedle = false
        var search = 0
        let limit = count - 11
        while search <= limit {
            guard let hit = memchr(base + search, 0x22, limit - search + 1) else { break }
            let pos = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
            if buf[pos + 1] == 0x73 && buf[pos + 2] == 0x65 && buf[pos + 3] == 0x73 && buf[pos + 4] == 0x73
                && buf[pos + 5] == 0x69 && buf[pos + 6] == 0x6F && buf[pos + 7] == 0x6E && buf[pos + 8] == 0x49
                && buf[pos + 9] == 0x64 && buf[pos + 10] == 0x22 {
                hasNeedle = true
                break
            }
            search = pos + 1
        }
        if !hasNeedle { return .found(nil) }

        var i = 0
        while i < count && isJSONSpace(buf[i]) { i += 1 }
        guard i < count, buf[i] == 0x7B else { return .fallback } // '{'
        i += 1
        while i < count && isJSONSpace(buf[i]) { i += 1 }
        if i < count && buf[i] == 0x7D {
            i += 1
            while i < count && isJSONSpace(buf[i]) { i += 1 }
            return i == count ? .found(nil) : .fallback
        }
        var valueRange: Range<Int>?
        var seenSessionID = false
        while i < count {
            guard buf[i] == 0x22 else { return .fallback } // '"'
            let keyStart = i + 1
            var j = keyStart
            while j < count {
                let c = buf[j]
                if c == 0x5C || c < 0x20 { return .fallback } // '\\' or control
                if c == 0x22 { break }
                j += 1
            }
            guard j < count else { return .fallback }
            let isSessionID = (j - keyStart == 9)
                && buf[keyStart] == 0x73 && buf[keyStart + 1] == 0x65 && buf[keyStart + 2] == 0x73
                && buf[keyStart + 3] == 0x73 && buf[keyStart + 4] == 0x69 && buf[keyStart + 5] == 0x6F
                && buf[keyStart + 6] == 0x6E && buf[keyStart + 7] == 0x49 && buf[keyStart + 8] == 0x64
            i = j + 1
            while i < count && isJSONSpace(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x3A else { return .fallback } // ':'
            i += 1
            while i < count && isJSONSpace(buf[i]) { i += 1 }
            guard i < count else { return .fallback }
            if isSessionID {
                if seenSessionID { return .fallback }
                seenSessionID = true
                if buf[i] == 0x22 {
                    let vStart = i + 1
                    var v = vStart
                    while v < count {
                        let c = buf[v]
                        if c == 0x5C || c < 0x20 { return .fallback }
                        if c == 0x22 { break }
                        v += 1
                    }
                    guard v < count else { return .fallback }
                    valueRange = vStart..<v
                    i = v + 1
                } else {
                    guard let next = skipJSONValue(buf, from: i) else { return .fallback }
                    valueRange = nil
                    i = next
                }
            } else {
                guard let next = skipJSONValue(buf, from: i) else { return .fallback }
                i = next
            }
            while i < count && isJSONSpace(buf[i]) { i += 1 }
            guard i < count else { return .fallback }
            if buf[i] == 0x2C { // ','
                i += 1
                while i < count && isJSONSpace(buf[i]) { i += 1 }
                continue
            }
            guard buf[i] == 0x7D else { return .fallback } // '}'
            i += 1
            while i < count && isJSONSpace(buf[i]) { i += 1 }
            guard i == count else { return .fallback }
            if let range = valueRange {
                return .found(String(decoding: UnsafeBufferPointer(rebasing: buf[range]), as: UTF8.self))
            }
            return .found(nil)
        }
        return .fallback
    }

    @inline(__always)
    private static func isJSONSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private static func skipJSONString(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let count = buf.count
        var i = start + 1
        while i < count {
            let c = buf[i]
            if c == 0x5C {
                i += 2
                guard i <= count else { return nil }
                continue
            }
            if c == 0x22 { return i + 1 }
            if c < 0x20 { return nil }
            i += 1
        }
        return nil
    }

    private static func skipJSONValue(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let count = buf.count
        guard start < count else { return nil }
        let first = buf[start]
        if first == 0x22 { return skipJSONString(buf, from: start) }
        if first == 0x7B || first == 0x5B {
            var depth = 0
            var i = start
            while i < count {
                let c = buf[i]
                if c == 0x22 {
                    guard let next = skipJSONString(buf, from: i) else { return nil }
                    i = next
                    continue
                }
                if c == 0x7B || c == 0x5B {
                    depth += 1
                } else if c == 0x7D || c == 0x5D {
                    depth -= 1
                    if depth == 0 { return i + 1 }
                }
                i += 1
            }
            return nil
        }
        if first == 0x74 { // true
            guard start + 4 <= count, buf[start + 1] == 0x72, buf[start + 2] == 0x75, buf[start + 3] == 0x65 else { return nil }
            return start + 4
        }
        if first == 0x66 { // false
            guard start + 5 <= count, buf[start + 1] == 0x61, buf[start + 2] == 0x6C, buf[start + 3] == 0x73, buf[start + 4] == 0x65 else { return nil }
            return start + 5
        }
        if first == 0x6E { // null
            guard start + 4 <= count, buf[start + 1] == 0x75, buf[start + 2] == 0x6C, buf[start + 3] == 0x6C else { return nil }
            return start + 4
        }
        // JSON number
        var i = start
        if buf[i] == 0x2D { i += 1; guard i < count else { return nil } }
        if buf[i] == 0x30 {
            i += 1
        } else if (buf[i] &- 0x31) < 9 {
            i += 1
            while i < count && (buf[i] &- 0x30) < 10 { i += 1 }
        } else {
            return nil
        }
        if i < count && buf[i] == 0x2E {
            i += 1
            guard i < count && (buf[i] &- 0x30) < 10 else { return nil }
            while i < count && (buf[i] &- 0x30) < 10 { i += 1 }
        }
        if i < count && (buf[i] == 0x65 || buf[i] == 0x45) {
            i += 1
            if i < count && (buf[i] == 0x2B || buf[i] == 0x2D) { i += 1 }
            guard i < count && (buf[i] &- 0x30) < 10 else { return nil }
            while i < count && (buf[i] &- 0x30) < 10 { i += 1 }
        }
        return i
    }

    /// A message from the browser for the host: an event as it is, a reply
    /// to one of the host's commands with the host's id, nil for anything
    /// else (a reply the host never asked for).
    public mutating func inbound(_ message: String) -> String? {
        guard let id = Self.topLevelID(in: message) else { return message }
        guard let hostID = claim(rawID: id) else { return nil }
        return Self.replacingID(in: message, with: hostID)
    }

    /// The host id of pending command `rawID`, which the map forgets (its reply arrived); nil for
    /// an id the host never asked for.
    public mutating func claim(rawID id: Int) -> Int? {
        guard CEFDevToolsRawMessage.isRawID(id), let hostID = pending.removeValue(forKey: id) else { return nil }
        sessions[id] = nil
        return hostID
    }

    /// The message's top-level "id" (a byte scan, no parse).
    public static func topLevelID(in message: String) -> Int? { CEFDevToolsRawMessage.topLevelID(in: message) }

    /// The message with its top-level "id" replaced (a reply sent back with the host's id).
    public static func replacingID(in message: String, with id: Int) -> String? {
        CEFDevToolsRawMessage.replacingTopLevelID(in: message, with: id)
    }

    private mutating func allocate() -> Int {
        var id = next
        while pending[id] != nil { id = Self.after(id) }
        next = Self.after(id)
        return id
    }

    private static func after(_ id: Int) -> Int {
        id >= Int(Int32.max) ? CEFDevToolsRawMessage.firstRawID : id + 1
    }

    /// A CDP error reply to host command `message` (same id and
    /// "sessionId"), for a command the app could not relay.
    public static func errorReply(to message: String, text: String) -> String? {
        guard let id = CEFDevToolsRawMessage.topLevelID(in: message) else { return nil }
        return errorReply(hostID: id, sessionID: sessionID(of: message), text: text)
    }

    /// A CDP error reply with host id `hostID` in session `sessionID`.
    public static func errorReply(hostID: Int, sessionID: String?, text: String) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(64 + text.utf8.count + (sessionID?.utf8.count ?? 0))
        out.append(contentsOf: "{\"error\":{\"code\":-32000,\"message\":\"".utf8)
        appendJSONEscaped(text, escapeSlashes: true, to: &out)
        out.append(contentsOf: "\"},\"id\":".utf8)
        appendDecimal(hostID, to: &out)
        if let sessionID {
            out.append(contentsOf: ",\"sessionId\":\"".utf8)
            appendJSONEscaped(sessionID, escapeSlashes: true, to: &out)
            out.append(0x22) // '"'
        }
        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    private static func appendJSONEscaped(_ text: String, escapeSlashes: Bool, to out: inout [UInt8]) {
        let writeBuf: (UnsafeBufferPointer<UInt8>) -> Void = { buf in
            let count = buf.count
            var runStart = 0
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x20 && b != 0x22 && b != 0x5C && (!escapeSlashes || b != 0x2F) {
                    i += 1
                    continue
                }
                if i > runStart {
                    out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<i]))
                }
                switch b {
                case 0x22: out.append(0x5C); out.append(0x22)
                case 0x5C: out.append(0x5C); out.append(0x5C)
                case 0x2F: out.append(0x5C); out.append(0x2F)
                case 0x08: out.append(0x5C); out.append(0x62)
                case 0x0C: out.append(0x5C); out.append(0x66)
                case 0x0A: out.append(0x5C); out.append(0x6E)
                case 0x0D: out.append(0x5C); out.append(0x72)
                case 0x09: out.append(0x5C); out.append(0x74)
                default:
                    let hi = b >> 4, lo = b & 0x0F
                    out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                    out.append(hi < 10 ? hi &+ 0x30 : hi &+ 0x57)
                    out.append(lo < 10 ? lo &+ 0x30 : lo &+ 0x57)
                }
                i += 1
                runStart = i
            }
            if runStart < count {
                out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[runStart..<count]))
            }
        }
        if text.utf8.withContiguousStorageIfAvailable(writeBuf) == nil {
            Array(text.utf8).withUnsafeBufferPointer(writeBuf)
        }
    }

    private static func appendDecimal(_ value: Int, to out: inout [UInt8]) {
        if value == 0 { out.append(0x30); return }
        var mag: UInt
        if value < 0 {
            out.append(0x2D)
            mag = value == Int.min ? UInt(Int.max) + 1 : UInt(-value)
        } else {
            mag = UInt(value)
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var count = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            while mag > 0 {
                let q = mag / 10
                raw[count] = UInt8(mag - q * 10) &+ 0x30
                mag = q
                count += 1
            }
            var k = count - 1
            while k >= 0 {
                out.append(raw[k])
                k -= 1
            }
        }
    }
}

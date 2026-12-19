import Foundation

/// Zero-allocation UTF-8 JSON scanning and raw framing helpers for ``RemoteAcpmuxWire``.
///
/// Remote/Cloud chats push streamed records, permissions, changes, presence updates, and multi-MB
/// history/attach pages as already-encoded UTF-8 JSON `Data`. Validating and scanning the raw UTF-8
/// bytes avoids decoding entire payloads into Foundation `NSDictionary`/`NSArray` trees only to
/// re-serialize them back to JSON. Exotic inputs (non-UTF-8 BOMs, escaped top-level keys/strings
/// of interest, deep nesting > 64, trailing commas, or extreme numeric exponents) fall back to
/// `JSONSerialization` so behavior remains identical on every input.
nonisolated enum RemoteAcpmuxJSON {
    enum ContainerScan: Equatable {
        case raw(Range<Int>)
        case fallback
        case invalid
    }

    enum RecordScan: Equatable {
        case raw(Range<Int>, isFirstToken: Bool)
        case fallback
        case invalid
    }

    enum PresenceScan: Equatable {
        case raw(Range<Int>, sessionId: String?)
        case fallback
        case invalid
    }

    enum ChangedScan: Equatable {
        case raw(Range<Int>, sessionId: String?, sessionRange: Range<Int>?)
        case fallback
        case invalid
    }

    enum AttachScan: Equatable {
        case scanned(sessionRange: Range<Int>?, hasFirstToken: Bool)
        case fallback
        case invalid
    }

    private static let keySessionId = Array("sessionId".utf8)
    private static let keySession = Array("session".utf8)
    private static let keyMore = Array("more".utf8)
    private static let keyHasMore = Array("hasMore".utf8)
    private static let keyEvents = Array("events".utf8)
    private static let falseBytes = Array("false".utf8)
    private static let commaMoreColon = Array(",\"more\":".utf8)
    private static let openMoreColon = Array("\"more\":".utf8)

    /// Builds a JSON-RPC 2.0 notification frame directly from validated raw UTF-8 `params` bytes.
    static func notifyFrame(method: String, params: Data, range: Range<Int>) -> String {
        let prefix = #"{"jsonrpc":"2.0","method":"\#(method)","params":"#
        var out = Data()
        out.reserveCapacity(prefix.utf8.count + range.count + 1)
        out.append(contentsOf: prefix.utf8)
        let lo = params.startIndex + range.lowerBound
        out.append(params[lo..<(lo + range.count)])
        out.append(0x7D)
        return String(decoding: out, as: UTF8.self)
    }

    /// Slices `data` at a 0-based byte range, safe for non-zero `startIndex` `Data` slices.
    static func slice(_ data: Data, range: Range<Int>) -> Data {
        let lo = data.startIndex + range.lowerBound
        return data[lo..<(lo + range.count)]
    }

    /// Validates that `data` holds one well-formed UTF-8 JSON container (`{...}` or `[...]`)
    /// and returns its trimmed byte range.
    static func validateContainer(_ data: Data) -> ContainerScan {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return .invalid }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return .fallback }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count else { return .invalid }
            let lead = base[scanner.index]
            guard lead == 0x7B || lead == 0x5B else { return .invalid }
            let start = scanner.index
            switch scanner.skipValue() {
            case .ok: break
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
            let end = scanner.index
            scanner.skipSpace()
            return scanner.index == bytes.count ? .raw(start..<end) : .invalid
        }
    }

    /// Validates a pushed `.record` payload and, when `checkFirstToken` is true, checks whether
    /// its top-level `"kind"` is `"agent_message_chunk"` or `"agent_thought_chunk"`.
    static func validateRecord(_ data: Data, checkFirstToken: Bool) -> RecordScan {
        guard checkFirstToken else {
            switch validateContainer(data) {
            case .raw(let range): return .raw(range, isFirstToken: false)
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
        }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return .invalid }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return .fallback }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count else { return .invalid }
            let start = scanner.index
            let lead = base[start]
            if lead == 0x5B {
                switch scanner.skipValue() {
                case .ok: break
                case .fallback: return .fallback
                case .invalid: return .invalid
                }
                let end = scanner.index
                scanner.skipSpace()
                return scanner.index == bytes.count ? .raw(start..<end, isFirstToken: false) : .invalid
            }
            guard lead == 0x7B else { return .invalid }
            var isFirstToken = false
            var seenKind = false
            let status = scanner.scanObjectTopLevel { key, valueScanner in
                guard case .plain(let keyRange) = key else { return .fallback }
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, RemoteAcpmuxJSONScanner.keyKind) {
                    if seenKind { return .fallback }
                    seenKind = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    if base[valueScanner.index] == 0x22 {
                        switch valueScanner.scanString() {
                        case .plain(let valueRange):
                            isFirstToken = RemoteAcpmuxJSONScanner.equals(base, valueRange, RemoteAcpmuxJSONScanner.agentMessageChunk)
                                || RemoteAcpmuxJSONScanner.equals(base, valueRange, RemoteAcpmuxJSONScanner.agentThoughtChunk)
                            return .ok
                        case .escaped: return .fallback
                        case .invalid: return .invalid
                        }
                    }
                    isFirstToken = false
                }
                return valueScanner.skipValue()
            }
            switch status {
            case .ok: break
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
            let end = scanner.index
            scanner.skipSpace()
            return scanner.index == bytes.count ? .raw(start..<end, isFirstToken: isFirstToken) : .invalid
        }
    }

    /// Validates a pushed `.presence` JSON object and extracts its top-level `"sessionId"` string.
    static func scanPresence(_ data: Data) -> PresenceScan {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return .invalid }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return .fallback }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count, base[scanner.index] == 0x7B else { return .invalid }
            let start = scanner.index
            var sessionIdRange: Range<Int>?
            var seenSessionId = false
            let status = scanner.scanObjectTopLevel { key, valueScanner in
                guard case .plain(let keyRange) = key else { return .fallback }
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, keySessionId) {
                    if seenSessionId { return .fallback }
                    seenSessionId = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    if base[valueScanner.index] == 0x22 {
                        switch valueScanner.scanString() {
                        case .plain(let valueRange):
                            sessionIdRange = valueRange
                            return .ok
                        case .escaped: return .fallback
                        case .invalid: return .invalid
                        }
                    }
                    sessionIdRange = nil
                }
                return valueScanner.skipValue()
            }
            switch status {
            case .ok: break
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
            let end = scanner.index
            scanner.skipSpace()
            guard scanner.index == bytes.count else { return .invalid }
            let sessionId = sessionIdRange.map { String(decoding: bytes[$0], as: UTF8.self) }
            return .raw(start..<end, sessionId: sessionId)
        }
    }

    /// Validates a pushed `.changed` JSON container and, for objects, extracts top-level
    /// `"sessionId"` and the byte range of top-level `"session"` (when it is an object).
    static func scanChanged(_ data: Data) -> ChangedScan {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return .invalid }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return .fallback }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count else { return .invalid }
            let start = scanner.index
            let lead = base[start]
            if lead == 0x5B {
                switch scanner.skipValue() {
                case .ok: break
                case .fallback: return .fallback
                case .invalid: return .invalid
                }
                let end = scanner.index
                scanner.skipSpace()
                return scanner.index == bytes.count ? .raw(start..<end, sessionId: nil, sessionRange: nil) : .invalid
            }
            guard lead == 0x7B else { return .invalid }
            var sessionIdRange: Range<Int>?
            var sessionRange: Range<Int>?
            var seenSessionId = false
            var seenSession = false
            let status = scanner.scanObjectTopLevel { key, valueScanner in
                guard case .plain(let keyRange) = key else { return .fallback }
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, keySessionId) {
                    if seenSessionId { return .fallback }
                    seenSessionId = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    if base[valueScanner.index] == 0x22 {
                        switch valueScanner.scanString() {
                        case .plain(let valueRange):
                            sessionIdRange = valueRange
                            return .ok
                        case .escaped: return .fallback
                        case .invalid: return .invalid
                        }
                    }
                    sessionIdRange = nil
                } else if RemoteAcpmuxJSONScanner.equals(base, keyRange, keySession) {
                    if seenSession { return .fallback }
                    seenSession = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    let valStart = valueScanner.index
                    let isObject = base[valStart] == 0x7B
                    let nested = valueScanner.skipValue()
                    guard nested == .ok else { return nested }
                    sessionRange = isObject ? valStart..<valueScanner.index : nil
                    return .ok
                }
                return valueScanner.skipValue()
            }
            switch status {
            case .ok: break
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
            let end = scanner.index
            scanner.skipSpace()
            guard scanner.index == bytes.count else { return .invalid }
            let sessionId = sessionIdRange.map { String(decoding: bytes[$0], as: UTF8.self) }
            return .raw(start..<end, sessionId: sessionId, sessionRange: sessionRange)
        }
    }

    /// Ensures a top-level JSON object carries `"more"` (copied from `"hasMore"`, else `false`)
    /// without decoding and re-encoding nested arrays like `"events"`. Returns `nil` when the
    /// caller should fall back to `JSONSerialization`.
    static func withMoreFast(_ result: Data) -> Data? {
        result.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return result }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return nil }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count, base[scanner.index] == 0x7B else { return result }
            var hasMoreKey = false
            var hasMoreValueRange: Range<Int>?
            var memberCount = 0
            let status = scanner.scanObjectTopLevel { key, valueScanner in
                guard case .plain(let keyRange) = key else { return .fallback }
                memberCount &+= 1
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, keyMore) {
                    hasMoreKey = true
                    return valueScanner.skipValue()
                }
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, keyHasMore) {
                    if hasMoreValueRange != nil { return .fallback }
                    let valStart = valueScanner.index
                    let nested = valueScanner.skipValue()
                    guard nested == .ok else { return nested }
                    hasMoreValueRange = valStart..<valueScanner.index
                    return .ok
                }
                return valueScanner.skipValue()
            }
            switch status {
            case .ok: break
            case .fallback: return nil
            case .invalid: return result
            }
            let closingBrace = scanner.index - 1
            scanner.skipSpace()
            guard scanner.index == bytes.count else { return result }
            if hasMoreKey { return result }
            let insertPrefix = memberCount == 0 ? openMoreColon : commaMoreColon
            let valueLen = hasMoreValueRange?.count ?? falseBytes.count
            var out = Data()
            out.reserveCapacity(result.count + insertPrefix.count + valueLen)
            let origin = result.startIndex
            out.append(result[origin..<(origin + closingBrace)])
            out.append(contentsOf: insertPrefix)
            if let hasMoreValueRange {
                let lo = origin + hasMoreValueRange.lowerBound
                out.append(result[lo..<(lo + hasMoreValueRange.count)])
            } else {
                out.append(contentsOf: falseBytes)
            }
            out.append(result[(origin + closingBrace)..<result.endIndex])
            return out
        }
    }

    /// Scans an `_acpmux/attach` JSON payload at depth 1 to locate the small `"session"` object
    /// slice (and, only when `checkFirstToken` is true, whether `"events"` contains a first-token
    /// record) without decoding the full `"events"` array into Foundation objects.
    static func extractAttach(_ result: Data, checkFirstToken: Bool) -> AttachScan {
        result.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return .invalid }
            if RemoteAcpmuxJSONScanner.hasNonUTF8Header(base, count: bytes.count) { return .fallback }
            var scanner = RemoteAcpmuxJSONScanner.Scanner(base: base, count: bytes.count)
            scanner.skipSpace()
            guard scanner.index < bytes.count, base[scanner.index] == 0x7B else { return .invalid }
            var sessionRange: Range<Int>?
            var eventsRange: Range<Int>?
            var seenSession = false
            var seenEvents = false
            let status = scanner.scanObjectTopLevel { key, valueScanner in
                guard case .plain(let keyRange) = key else { return .fallback }
                if RemoteAcpmuxJSONScanner.equals(base, keyRange, keySession) {
                    if seenSession { return .fallback }
                    seenSession = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    let valStart = valueScanner.index
                    let isObject = base[valStart] == 0x7B
                    let nested = valueScanner.skipValue()
                    guard nested == .ok else { return nested }
                    sessionRange = isObject ? valStart..<valueScanner.index : nil
                    return .ok
                }
                if checkFirstToken && RemoteAcpmuxJSONScanner.equals(base, keyRange, keyEvents) {
                    if seenEvents { return .fallback }
                    seenEvents = true
                    guard valueScanner.index < bytes.count else { return .invalid }
                    let valStart = valueScanner.index
                    let isArray = base[valStart] == 0x5B
                    let nested = valueScanner.skipValue()
                    guard nested == .ok else { return nested }
                    eventsRange = isArray ? valStart..<valueScanner.index : nil
                    return .ok
                }
                return valueScanner.skipValue()
            }
            switch status {
            case .ok: break
            case .fallback: return .fallback
            case .invalid: return .invalid
            }
            scanner.skipSpace()
            guard scanner.index == bytes.count else { return .invalid }
            var hasFirstToken = false
            if checkFirstToken, let eventsRange {
                guard let found = RemoteAcpmuxJSONScanner.scanEventsForFirstToken(base: base, range: eventsRange) else { return .fallback }
                hasFirstToken = found
            }
            return .scanned(sessionRange: sessionRange, hasFirstToken: hasFirstToken)
        }
    }

    /// Scans an `_acpmux/events` page payload for a first-token record without decoding `"events"`.
    /// Returns `nil` to fall back to `JSONSerialization` on exotic inputs.
    static func eventsPageHasFirstToken(_ data: Data) -> Bool? {
        switch extractAttach(data, checkFirstToken: true) {
        case .scanned(_, let hasFirstToken): return hasFirstToken
        case .invalid: return false
        case .fallback: return nil
        }
    }
}

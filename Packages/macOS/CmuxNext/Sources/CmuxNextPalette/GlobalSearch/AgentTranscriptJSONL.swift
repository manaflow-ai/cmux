import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-ObjC-allocation streaming RFC 8259 JSONL scanner for Claude Code and Codex transcripts.
/// Rejects non-message lines in nanoseconds via byte pre-filtering, validates the full JSON object
/// while skipping irrelevant fields in place, and falls back to `JSONSerialization` on unusual cases.
nonisolated enum AgentTranscriptJSONL {
    nonisolated enum ParseResult {
        case matched([String])
        case rejected
        case fallback
    }

    private static let kwMessage = Array("message".utf8)
    private static let kwUser = Array("user".utf8)
    private static let kwAssistant = Array("assistant".utf8)
    private static let kwResponseItem = Array("response_item".utf8)
    private static let kwInputText = Array("input_text".utf8)
    private static let kwOutputText = Array("output_text".utf8)
    private static let kwBackslashU = Array("\\u".utf8)

    @inline(__always)
    private static func containsLiteral(_ base: UnsafePointer<UInt8>, _ len: Int, _ lit: [UInt8]) -> Bool {
        lit.withUnsafeBufferPointer { lb in
            guard let p = lb.baseAddress else { return false }
            return GlobalSearchText.findBytes(in: base, length: len, needle: p, needleLength: lb.count) != nil
        }
    }

    static func parseLine(base: UnsafePointer<UInt8>, length: Int, isCodex: Bool) -> ParseResult {
        if isCodex {
            let hasRI = containsLiteral(base, length, kwResponseItem)
            let hasIO = hasRI && (containsLiteral(base, length, kwInputText) || containsLiteral(base, length, kwOutputText))
            if !hasIO { return containsLiteral(base, length, kwBackslashU) ? .fallback : .rejected }
        } else {
            let hasMsg = containsLiteral(base, length, kwMessage)
            let hasRole = hasMsg && (containsLiteral(base, length, kwUser) || containsLiteral(base, length, kwAssistant))
            if !hasRole { return containsLiteral(base, length, kwBackslashU) ? .fallback : .rejected }
        }
        var scanner = Scanner(base: base, length: length)
        return isCodex ? scanner.parseCodex() : scanner.parseClaude()
    }

    nonisolated struct Scanner {
        let base: UnsafePointer<UInt8>
        let length: Int
        var pos: Int = 0
        var needsFallback: Bool = false

        static let maxDepth = 96

        struct Slice {
            let base: UnsafePointer<UInt8>
            let start: Int
            let count: Int

            @inline(__always)
            func equals(_ literal: StaticString) -> Bool {
                count == literal.utf8CodeUnitCount && memcmp(base + start, literal.utf8Start, count) == 0
            }
        }

        mutating func parseClaude() -> ParseResult {
            var typeValid = false
            var isMetaTrue = false
            var messageTexts: [String]?
            let ok = parseObject(depth: 1) { s, key in
                if key.equals("type") {
                    guard let matched = s.matchEnumOrSkip(depth: 1, "user", "assistant") else { return false }
                    typeValid = matched
                } else if key.equals("isMeta") {
                    guard s.pos < s.length else { return false }
                    let b = s.base[s.pos]
                    if b == 0x74 {
                        guard s.consume4(0x74, 0x72, 0x75, 0x65) else { return false }
                        isMetaTrue = true
                    } else if b == 0x66 {
                        guard s.consume5(0x66, 0x61, 0x6C, 0x73, 0x65) else { return false }
                        isMetaTrue = false
                    } else if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                        s.needsFallback = true
                        return false
                    } else {
                        guard s.skipValue(depth: 1) else { return false }
                        isMetaTrue = false
                    }
                } else if key.equals("message") {
                    if s.pos < s.length, s.base[s.pos] == 0x7B {
                        guard let extracted = s.parseClaudeMessage() else { return false }
                        messageTexts = extracted
                    } else {
                        guard s.skipValue(depth: 1) else { return false }
                        messageTexts = nil
                    }
                } else {
                    return s.skipValue(depth: 1)
                }
                return true
            }
            if needsFallback || !ok { return .fallback }
            skipWS()
            if pos != length { return .fallback }
            guard typeValid, !isMetaTrue, let texts = messageTexts, !texts.isEmpty else { return .rejected }
            let filtered = texts.filter { !AgentTranscriptText.isClaudeWrapper($0) }
            return filtered.isEmpty ? .rejected : .matched(filtered)
        }

        mutating func parseCodex() -> ParseResult {
            var typeValid = false
            var payloadTexts: [String]?
            let ok = parseObject(depth: 1) { s, key in
                if key.equals("type") {
                    guard let matched = s.matchEnumOrSkip(depth: 1, "response_item", nil) else { return false }
                    typeValid = matched
                } else if key.equals("payload") {
                    if s.pos < s.length, s.base[s.pos] == 0x7B {
                        guard let extracted = s.parseCodexPayload() else { return false }
                        payloadTexts = extracted
                    } else {
                        guard s.skipValue(depth: 1) else { return false }
                        payloadTexts = nil
                    }
                } else {
                    return s.skipValue(depth: 1)
                }
                return true
            }
            if needsFallback || !ok { return .fallback }
            skipWS()
            if pos != length { return .fallback }
            guard typeValid, let texts = payloadTexts, !texts.isEmpty else { return .rejected }
            let filtered = texts.filter { !AgentTranscriptText.isCodexWrapper($0) }
            return filtered.isEmpty ? .rejected : .matched(filtered)
        }

        private mutating func parseClaudeMessage() -> [String]? {
            var content: [String] = []
            let ok = parseObject(depth: 2) { s, key in
                if key.equals("content") {
                    content = []
                    guard s.pos < s.length else { return false }
                    let b = s.base[s.pos]
                    if b == 0x22 {
                        guard let text = s.decodeString() else { return false }
                        content = [text]
                    } else if b == 0x5B {
                        guard let blocks = s.parseContentBlocks(isCodex: false) else { return false }
                        content = blocks
                    } else {
                        return s.skipValue(depth: 2)
                    }
                    return true
                }
                return s.skipValue(depth: 2)
            }
            return ok ? content : nil
        }

        private mutating func parseCodexPayload() -> [String]? {
            var typeValid = false
            var roleValid = false
            var content: [String] = []
            let ok = parseObject(depth: 2) { s, key in
                if key.equals("type") {
                    guard let matched = s.matchEnumOrSkip(depth: 2, "message", nil) else { return false }
                    typeValid = matched
                } else if key.equals("role") {
                    guard let matched = s.matchEnumOrSkip(depth: 2, "user", "assistant") else { return false }
                    roleValid = matched
                } else if key.equals("content") {
                    content = []
                    if s.pos < s.length, s.base[s.pos] == 0x5B {
                        guard let blocks = s.parseContentBlocks(isCodex: true) else { return false }
                        content = blocks
                    } else {
                        return s.skipValue(depth: 2)
                    }
                } else {
                    return s.skipValue(depth: 2)
                }
                return true
            }
            return ok ? ((typeValid && roleValid) ? content : []) : nil
        }

        private mutating func parseContentBlocks(isCodex: Bool) -> [String]? {
            guard pos < length, base[pos] == 0x5B else { return nil }
            pos += 1
            skipWS()
            if pos < length, base[pos] == 0x5D { pos += 1; return [] }
            var texts: [String] = []
            var allObjects = true
            while pos < length {
                if pos < length, base[pos] == 0x7B {
                    var typeValid = false
                    var textValue: String?
                    let ok = parseObject(depth: 4) { s, key in
                        if key.equals("type") {
                            let target1: StaticString = isCodex ? "input_text" : "text"
                            let target2: StaticString? = isCodex ? "output_text" : nil
                            guard let matched = s.matchEnumOrSkip(depth: 4, target1, target2) else { return false }
                            typeValid = matched
                        } else if key.equals("text") {
                            if s.pos < s.length, s.base[s.pos] == 0x22 {
                                guard let decoded = s.decodeString() else { return false }
                                textValue = decoded
                            } else {
                                guard s.skipValue(depth: 4) else { return false }
                                textValue = nil
                            }
                        } else {
                            return s.skipValue(depth: 4)
                        }
                        return true
                    }
                    guard ok else { return nil }
                    if allObjects, typeValid, let textValue { texts.append(textValue) }
                } else {
                    allObjects = false
                    guard skipValue(depth: 3) else { return nil }
                }
                skipWS()
                guard pos < length else { return nil }
                let b = base[pos]
                if b == 0x2C { pos += 1; skipWS(); continue }
                if b == 0x5D { pos += 1; return allObjects ? texts : [] }
                return nil
            }
            return nil
        }
    }
}

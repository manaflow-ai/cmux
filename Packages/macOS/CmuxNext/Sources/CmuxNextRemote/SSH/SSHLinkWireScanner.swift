import Foundation

/// Constructable UTF-8 fast-path JSON encoder/decoder for `SSHLinkPortWire` and `SSHLinkState`.
struct SSHLinkWireScanner: Sendable {
    static let shared = SSHLinkWireScanner()

    init() {}

    /// Encodes a sorted-key port admin wire line matching `JSONSerialization.data(withJSONObject:options:[.sortedKeys])`.
    func formatPortWireLine(method: String, port: Int, host: String?, workspaceRoot: String?) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(48 + (host?.utf8.count ?? 0) + (workspaceRoot?.utf8.count ?? 0))
        bytes.append(0x7B)
        if let host, !host.isEmpty {
            appendStatic("\"host\":", to: &bytes)
            appendJSONString(host, to: &bytes)
            bytes.append(0x2C)
        }
        appendStatic("\"method\":", to: &bytes)
        appendJSONString(method, to: &bytes)
        appendStatic(",\"port\":", to: &bytes)
        appendInt(port, to: &bytes)
        if let workspaceRoot, !workspaceRoot.isEmpty {
            appendStatic(",\"workspace_root\":", to: &bytes)
            appendJSONString(workspaceRoot, to: &bytes)
        }
        bytes.append(0x7D)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Fast UTF-8 JSON object decoder for `SSHLinkState.decode`, falling back to `JSONSerialization` on complex inputs.
    func decodeLinkState(_ line: Data) -> SSHLinkState? {
        let fast: SSHLinkState?? = line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return Optional<SSHLinkState?>.some(nil) }
            let buf = UnsafeBufferPointer(start: base, count: raw.count)
            var i = 0
            let count = buf.count
            skipJSONWS(buf, &i)
            guard i < count && buf[i] == 0x7B else { return Optional<SSHLinkState?>.some(nil) }
            i += 1
            var okValue: Bool?
            var hasResult = false
            var stateValue: String?
            var reasonValue: String?
            var seenReason = false
            var first = true
            var closedOuter = false
            while i < count {
                skipJSONWS(buf, &i)
                guard i < count else { return Optional<SSHLinkState?>.some(nil) }
                if buf[i] == 0x7D { i += 1; closedOuter = true; break }
                if !first {
                    guard buf[i] == 0x2C else { return Optional<SSHLinkState?>.some(nil) }
                    i += 1
                    skipJSONWS(buf, &i)
                }
                first = false
                guard let key = parseASCIIJSONString(buf, &i) else { return nil }
                skipJSONWS(buf, &i)
                guard i < count && buf[i] == 0x3A else { return Optional<SSHLinkState?>.some(nil) }
                i += 1
                skipJSONWS(buf, &i)
                if key == "ok" {
                    guard okValue == nil else { return nil }
                    if hasPrefixStatic(buf, i, count, "true") {
                        okValue = true; i += 4
                    } else if hasPrefixStatic(buf, i, count, "false") {
                        okValue = false; i += 5
                    } else {
                        return nil
                    }
                } else if key == "result" {
                    guard !hasResult, i < count, buf[i] == 0x7B else { return nil }
                    hasResult = true
                    i += 1
                    var innerFirst = true
                    var closedInner = false
                    while i < count {
                        skipJSONWS(buf, &i)
                        guard i < count else { return Optional<SSHLinkState?>.some(nil) }
                        if buf[i] == 0x7D { i += 1; closedInner = true; break }
                        if !innerFirst {
                            guard buf[i] == 0x2C else { return Optional<SSHLinkState?>.some(nil) }
                            i += 1
                            skipJSONWS(buf, &i)
                        }
                        innerFirst = false
                        guard let innerKey = parseASCIIJSONString(buf, &i) else { return nil }
                        skipJSONWS(buf, &i)
                        guard i < count && buf[i] == 0x3A else { return Optional<SSHLinkState?>.some(nil) }
                        i += 1
                        skipJSONWS(buf, &i)
                        if innerKey == "state" {
                            guard stateValue == nil, let s = parseASCIIJSONString(buf, &i) else { return nil }
                            stateValue = s
                        } else if innerKey == "reason" {
                            guard !seenReason else { return nil }
                            seenReason = true
                            if hasPrefixStatic(buf, i, count, "null") {
                                i += 4
                            } else if let s = parseASCIIJSONString(buf, &i) {
                                reasonValue = s
                            } else {
                                return nil
                            }
                        } else {
                            return nil
                        }
                    }
                    guard closedInner else { return Optional<SSHLinkState?>.some(nil) }
                } else if key == "error" {
                    guard parseASCIIJSONString(buf, &i) != nil else { return nil }
                } else {
                    return nil
                }
            }
            guard closedOuter else { return Optional<SSHLinkState?>.some(nil) }
            skipJSONWS(buf, &i)
            guard i == count else { return Optional<SSHLinkState?>.some(nil) }
            guard okValue == true, hasResult, let stateValue else { return Optional<SSHLinkState?>.some(nil) }
            return Optional<SSHLinkState?>.some(SSHLinkState(state: stateValue, reason: reasonValue))
        }
        if let fast { return fast }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], object["ok"] as? Bool == true,
              let result = object["result"] as? [String: Any], let state = result["state"] as? String else { return nil }
        return SSHLinkState(state: state, reason: result["reason"] as? String)
    }

    @inline(__always)
    private func skipJSONWS(_ buf: UnsafeBufferPointer<UInt8>, _ i: inout Int) {
        let count = buf.count
        while i < count {
            let b = buf[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
        }
    }

    @inline(__always)
    private func hasPrefixStatic(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard end - start >= len else { return false }
        let p = literal.utf8Start
        for k in 0..<len where buf[start + k] != p[k] { return false }
        return true
    }

    private func parseASCIIJSONString(_ buf: UnsafeBufferPointer<UInt8>, _ i: inout Int) -> String? {
        let count = buf.count
        guard i < count && buf[i] == 0x22 else { return nil }
        i += 1
        let start = i
        var hasEscape = false
        while i < count {
            let b = buf[i]
            if b == 0x22 {
                let end = i
                i += 1
                if !hasEscape {
                    return String(decoding: buf[start..<end], as: UTF8.self)
                }
                return decodeEscapedASCIIString(buf, start: start, end: end)
            }
            if b < 0x20 || b >= 0x80 { return nil }
            if b == 0x5C {
                hasEscape = true
                guard i + 1 < count else { return nil }
                if buf[i + 1] == 0x75 { return nil }
                i += 2
                continue
            }
            i += 1
        }
        return nil
    }

    private func decodeEscapedASCIIString(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var i = start
        while i < end {
            let b = buf[i]
            if b == 0x5C {
                i += 1
                guard i < end else { return nil }
                switch buf[i] {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                default: return nil
                }
            } else {
                out.append(b)
            }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func appendStatic(_ literal: StaticString, to bytes: inout [UInt8]) {
        bytes.append(contentsOf: UnsafeBufferPointer(start: literal.utf8Start, count: literal.utf8CodeUnitCount))
    }

    private func appendInt(_ value: Int, to bytes: inout [UInt8]) {
        if value == 0 { bytes.append(0x30); return }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 24) { buf in
            let neg = value < 0
            var u: UInt = neg ? UInt(bitPattern: 0 &- value) : UInt(bitPattern: value)
            var pos = 24
            while u > 0 { pos -= 1; buf[pos] = 0x30 &+ UInt8(u % 10); u /= 10 }
            if neg { pos -= 1; buf[pos] = 0x2D }
            bytes.append(contentsOf: buf[pos..<24])
        }
    }

    private func appendJSONString(_ text: String, to bytes: inout [UInt8]) {
        bytes.append(0x22)
        for b in text.utf8 {
            switch b {
            case 0x22: bytes.append(0x5C); bytes.append(0x22)
            case 0x5C: bytes.append(0x5C); bytes.append(0x5C)
            case 0x2F: bytes.append(0x5C); bytes.append(0x2F)
            case 0x08: bytes.append(0x5C); bytes.append(0x62)
            case 0x09: bytes.append(0x5C); bytes.append(0x74)
            case 0x0A: bytes.append(0x5C); bytes.append(0x6E)
            case 0x0C: bytes.append(0x5C); bytes.append(0x66)
            case 0x0D: bytes.append(0x5C); bytes.append(0x72)
            case 0x00...0x1F:
                bytes.append(0x5C); bytes.append(0x75); bytes.append(0x30); bytes.append(0x30)
                let hi = b >> 4, lo = b & 0x0F
                bytes.append(hi < 10 ? (0x30 &+ hi) : (0x57 &+ hi))
                bytes.append(lo < 10 ? (0x30 &+ lo) : (0x57 &+ lo))
            default:
                bytes.append(b)
            }
        }
        bytes.append(0x22)
    }
}

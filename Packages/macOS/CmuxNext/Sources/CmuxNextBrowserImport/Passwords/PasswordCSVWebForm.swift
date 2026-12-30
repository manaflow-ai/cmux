import Foundation

/// Composite deduplication key for imported logins, avoiding `realm + "\0" + username`
/// string concatenation allocations on every row.
struct LoginDedupKey: Hashable, Sendable {
    let realm: String
    let username: String
}

/// Fast ASCII parser for `PasswordCSVReader.webForm(_:)` with exact fallback to
/// `URLComponents` for non-ASCII, IDN, IPv6, userinfo, or unusual percent-encoded URLs.
struct PasswordCSVWebFormParser: Sendable {
    init() {}

    func parse(_ text: String) -> (url: String, realm: String)? {
        let fast: (url: String, realm: String)?? = text.utf8.withContiguousStorageIfAvailable { buf -> (url: String, realm: String)?? in
            parseASCIIFastPath(buf, originalText: text)
        } ?? nil
        if let fast { return fast }
        return parseWithURLComponents(text)
    }

    func parse(_ bytes: UnsafeRawBufferPointer, range: Range<Int>, escaped: Bool) -> (url: String, realm: String)? {
        if !escaped, let base = bytes.baseAddress {
            let trimmed = Self.trimASCIIWhitespaces(bytes, range: range)
            if let trimmed {
                let slice = UnsafeBufferPointer(
                    start: base.advanced(by: trimmed.lowerBound).assumingMemoryBound(to: UInt8.self),
                    count: trimmed.count
                )
                if let fast = parseASCIIFastPath(slice, originalText: nil) {
                    return fast
                }
            }
        }
        let rawURL = PasswordCSVReader.textTrimmedWhitespaces(
            PasswordCSVReader.Field(range: range, escaped: escaped),
            in: bytes
        )
        return parse(rawURL)
    }

    /// Returns `nil` when `URLComponents` fallback is needed, `.some(nil)` when definitely invalid,
    /// or `.some((url, realm))` when parsed cleanly on the ASCII fast path.
    private func parseASCIIFastPath(_ buf: UnsafeBufferPointer<UInt8>,
                                    originalText: String?) -> (url: String, realm: String)?? {
        let count = buf.count
        guard count >= 8 else { return nil }
        for i in 0..<count where buf[i] >= 0x80 { return nil }

        // Match case-insensitive "http://" (7 bytes) or "https://" (8 bytes).
        let isHTTPS: Bool
        let authStart: Int
        guard (buf[0] | 0x20) == 0x68, // h
              (buf[1] | 0x20) == 0x74, // t
              (buf[2] | 0x20) == 0x74, // t
              (buf[3] | 0x20) == 0x70 else { // p
            return .some(nil)
        }
        if buf[4] == 0x3A && buf[5] == 0x2F && buf[6] == 0x2F {
            isHTTPS = false
            authStart = 7
        } else if (buf[4] | 0x20) == 0x73 && buf[5] == 0x3A && buf[6] == 0x2F && buf[7] == 0x2F {
            isHTTPS = true
            authStart = 8
        } else {
            return .some(nil)
        }

        // Scan host: clean ASCII [A-Za-z0-9.-]+ (no userinfo '@', no IPv6 '[', no '%').
        var cursor = authStart
        while cursor < count && isHostByte(buf[cursor]) { cursor += 1 }
        let hostEnd = cursor
        guard hostEnd > authStart else { return nil }

        // Optional :port (1..5 ASCII digits, no leading zero when length > 1, value <= 65535).
        var portStart: Int?
        var portEnd = hostEnd
        var portValue = 0
        if cursor < count && buf[cursor] == 0x3A {
            cursor += 1
            let pStart = cursor
            while cursor < count && buf[cursor] >= 0x30 && buf[cursor] <= 0x39 {
                portValue = portValue * 10 + Int(buf[cursor] - 0x30)
                if portValue > 65535 { return nil }
                cursor += 1
            }
            let pLen = cursor - pStart
            guard pLen > 0, !(pLen > 1 && buf[pStart] == 0x30) else { return nil }
            portStart = pStart
            portEnd = cursor
        }

        // Next byte must be end, '/', '?', or '#' (otherwise e.g. '@' userinfo -> fallback).
        if cursor < count {
            let next = buf[cursor]
            guard next == 0x2F || next == 0x3F || next == 0x23 else { return nil }
        }

        // Scan path up to '?', '#', or end.
        let pathEnd: Int
        if cursor < count && buf[cursor] == 0x2F {
            while cursor < count && buf[cursor] != 0x3F && buf[cursor] != 0x23 {
                guard isCleanPathByte(buf[cursor]) else { return nil }
                cursor += 1
            }
            pathEnd = cursor
        } else {
            pathEnd = cursor
        }

        // Validate optional ?query and #fragment so we never accept a URL that URLComponents rejects.
        if cursor < count && buf[cursor] == 0x3F {
            cursor += 1
            while cursor < count && buf[cursor] != 0x23 {
                if buf[cursor] == 0x25 {
                    guard cursor + 2 < count, isHex(buf[cursor + 1]), isHex(buf[cursor + 2]) else { return nil }
                    cursor += 3
                } else {
                    guard isCleanQueryOrFragmentByte(buf[cursor]) else { return nil }
                    cursor += 1
                }
            }
        }
        if cursor < count && buf[cursor] == 0x23 {
            cursor += 1
            while cursor < count {
                if buf[cursor] == 0x25 {
                    guard cursor + 2 < count, isHex(buf[cursor + 1]), isHex(buf[cursor + 2]) else { return nil }
                    cursor += 3
                } else {
                    guard isCleanQueryOrFragmentByte(buf[cursor]) else { return nil }
                    cursor += 1
                }
            }
        }

        let urlString: String
        if pathEnd == count, let originalText {
            urlString = originalText
        } else {
            urlString = String(decoding: UnsafeBufferPointer(rebasing: buf[0..<pathEnd]), as: UTF8.self)
        }

        let defaultPort = isHTTPS ? 443 : 80
        let includePort = portStart != nil && portValue != defaultPort
        let schemeLen = isHTTPS ? 8 : 7 // "https://" or "http://"
        let hostLen = hostEnd - authStart
        let portSegmentLen = includePort ? (portEnd - (portStart ?? portEnd) + 1) : 0
        let realmLen = schemeLen + hostLen + portSegmentLen + 1

        let realm = String(unsafeUninitializedCapacity: realmLen) { out in
            var dst = 0
            out[dst] = 0x68; dst += 1 // h
            out[dst] = 0x74; dst += 1 // t
            out[dst] = 0x74; dst += 1 // t
            out[dst] = 0x70; dst += 1 // p
            if isHTTPS { out[dst] = 0x73; dst += 1 } // s
            out[dst] = 0x3A; dst += 1 // :
            out[dst] = 0x2F; dst += 1 // /
            out[dst] = 0x2F; dst += 1 // /
            for i in authStart..<hostEnd {
                let b = buf[i]
                out[dst] = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                dst += 1
            }
            if includePort, let pStart = portStart {
                out[dst] = 0x3A; dst += 1 // :
                for i in pStart..<portEnd {
                    out[dst] = buf[i]
                    dst += 1
                }
            }
            out[dst] = 0x2F; dst += 1 // /
            return dst
        }
        return .some((urlString, realm))
    }

    private func parseWithURLComponents(_ text: String) -> (url: String, realm: String)? {
        guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let encoded = components.encodedHost?.lowercased(), !encoded.isEmpty
        else { return nil }
        let host = encoded.contains(":") && !encoded.hasPrefix("[") ? "[\(encoded)]" : encoded
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        return (url.absoluteString, "\(scheme)://\(host)\(port)/")
    }

    /// Trims ASCII spaces/tabs when boundaries are ASCII; returns `nil` if a boundary byte is non-ASCII.
    static func trimASCIIWhitespaces(_ bytes: UnsafeRawBufferPointer, range: Range<Int>) -> Range<Int>? {
        var start = range.lowerBound
        var end = range.upperBound
        while start < end {
            let b = bytes[start]
            if b == 0x20 || b == 0x09 { start += 1; continue }
            if b >= 0x80 { return nil }
            break
        }
        while end > start {
            let b = bytes[end - 1]
            if b == 0x20 || b == 0x09 { end -= 1; continue }
            if b >= 0x80 { return nil }
            break
        }
        return start..<end
    }

    private func isHostByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2E
    }

    private func isCleanPathByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
            || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E
            || b == 0x21 || b == 0x24 || b == 0x26 || b == 0x27
            || b == 0x28 || b == 0x29 || b == 0x2A || b == 0x2B
            || b == 0x2C || b == 0x3B || b == 0x3D || b == 0x3A
            || b == 0x40 || b == 0x2F
    }

    private func isCleanQueryOrFragmentByte(_ b: UInt8) -> Bool {
        isCleanPathByte(b) || b == 0x3F
    }

    private func isHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }
}

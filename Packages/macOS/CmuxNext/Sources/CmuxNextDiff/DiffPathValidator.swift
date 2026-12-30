import Foundation

/// Constructable zero-allocation UTF-8 validator and hex formatter for diff paths, tokens,
/// routes, checkpoints, and saved patch IDs.
nonisolated struct DiffPathValidator: Sendable {
    init() {}

    /// Validates a repository-relative path in a single UTF-8 pass without splitting or lowercasing allocations.
    func isRepositoryPath(_ path: String, maximumBytes: Int = 4096, rejectTildeAndDotGit: Bool = false) -> Bool {
        var copy = path
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count > 0, count <= maximumBytes else { return false }
            let first = bytes[0]
            if first == 0x2F { return false }
            if rejectTildeAndDotGit && first == 0x7E { return false }

            var segStart = 0
            for i in 0...count {
                let isEnd = i == count
                let b: UInt8 = isEnd ? 0x2F : bytes[i]
                if !isEnd && b == 0x00 { return false }
                if b == 0x2F {
                    let segLen = i &- segStart
                    if segLen == 0 { return false }
                    if segLen == 1 && bytes[segStart] == 0x2E { return false }
                    if segLen == 2 && bytes[segStart] == 0x2E && bytes[segStart &+ 1] == 0x2E { return false }
                    if rejectTildeAndDotGit && segLen == 4
                        && bytes[segStart] == 0x2E
                        && (bytes[segStart &+ 1] | 0x20) == 0x67
                        && (bytes[segStart &+ 2] | 0x20) == 0x69
                        && (bytes[segStart &+ 3] | 0x20) == 0x74
                    {
                        return false
                    }
                    segStart = i &+ 1
                }
            }
            return true
        }
    }

    /// Validates and joins manifest request path components (`"/" + components.joined(separator: "/")`) in one allocation.
    func requestPath(_ components: [String]) -> String? {
        guard !components.isEmpty else { return nil }
        var totalBytes = 0
        for component in components {
            var copy = component
            let valid = copy.withUTF8 { bytes -> Int in
                let len = bytes.count
                guard len > 0 else { return -1 }
                if len == 1 && bytes[0] == 0x2E { return -1 }
                if len == 2 && bytes[0] == 0x2E && bytes[1] == 0x2E { return -1 }
                for b in bytes where b == 0x2F || b == 0x5C { return -1 }
                return len
            }
            guard valid > 0 else { return nil }
            totalBytes &+= 1 &+ valid
        }
        var out: [UInt8] = []
        out.reserveCapacity(totalBytes)
        for component in components {
            out.append(0x2F)
            var copy = component
            copy.withUTF8 { out.append(contentsOf: $0) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Validates a route string: 1...4096 UTF-8 bytes and no Unicode `Cc` control scalar (U+0000..U+001F, U+007F..U+009F).
    func isValidRouteText(_ text: String) -> Bool {
        var copy = text
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= 1 && count <= 4096 else { return false }
            var i = 0
            while i < count {
                let b = bytes[i]
                if b < 0x20 || b == 0x7F { return false }
                if b == 0xC2 && i &+ 1 < count {
                    let next = bytes[i &+ 1]
                    if next >= 0x80 && next <= 0x9F { return false }
                    i &+= 2
                    continue
                }
                i &+= 1
            }
            return true
        }
    }

    /// Validates a 1...128 byte visible-ASCII checkpoint id (`0x21...0x7E`).
    func isCheckpoint(_ id: String) -> Bool {
        var copy = id
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= 1 && count <= 128 else { return false }
            for b in bytes where b <= 0x20 || b >= 0x7F { return false }
            return true
        }
    }

    /// Validates a 16...80 byte ASCII alphanumeric-or-dash capability token.
    func isValidToken(_ token: String) -> Bool {
        var copy = token
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= 16 && count <= 80 else { return false }
            for b in bytes {
                let ok = b == 0x2D
                    || (b >= 0x30 && b <= 0x39)
                    || (b >= 0x61 && b <= 0x7A)
                    || (b >= 0x41 && b <= 0x5A)
                if !ok { return false }
            }
            return true
        }
    }

    /// Validates an RFC 4122 ASCII UUID string (`8-4-4-4-12` hex digits) without Foundation parsing.
    func isUUID(_ id: String) -> Bool {
        var copy = id
        return copy.withUTF8 { bytes in
            guard bytes.count == 36 else { return false }
            guard bytes[8] == 0x2D, bytes[13] == 0x2D, bytes[18] == 0x2D, bytes[23] == 0x2D else { return false }
            for i in 0..<36 {
                if i == 8 || i == 13 || i == 18 || i == 23 { continue }
                let b = bytes[i]
                let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
                if !isHex { return false }
            }
            return true
        }
    }

    /// Generates `count` random bytes encoded as `count * 2` lowercase ASCII hex characters without `String(format:)`.
    func randomHex(bytes count: Int) -> String {
        guard count > 0 else { return "" }
        var generator = SystemRandomNumberGenerator()
        var out: [UInt8] = []
        out.reserveCapacity(count &* 2)
        var remaining = count
        while remaining >= 8 {
            var word = generator.next()
            for _ in 0..<8 {
                let byte = UInt8(truncatingIfNeeded: word)
                out.append(hexDigit(byte >> 4))
                out.append(hexDigit(byte & 0x0F))
                word >>= 8
            }
            remaining &-= 8
        }
        if remaining > 0 {
            var word = generator.next()
            for _ in 0..<remaining {
                let byte = UInt8(truncatingIfNeeded: word)
                out.append(hexDigit(byte >> 4))
                out.append(hexDigit(byte & 0x0F))
                word >>= 8
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func hexDigit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 &+ nibble) : (0x61 &+ (nibble &- 10))
    }
}

import Foundation

/// Open-addressed hash table of lowercased ASCII host strings stored in a single
/// contiguous byte arena, hashed right-to-left so suffix probes over a host
/// compute every dot-boundary hash in one linear pass with zero heap allocations.
struct ASCIIHostHashTable: Sendable {
    private struct Slot: Sendable {
        var offset: UInt32
        var length: UInt32

        static let empty = Slot(offset: UInt32.max, length: 0)
        var isEmpty: Bool { offset == UInt32.max }
    }

    private let arena: [UInt8]
    private let slots: [Slot]
    private let mask: Int
    let minLength: Int
    let maxLength: Int

    static let fnvOffsetBasis: UInt64 = 0xCBF2_9CE4_8422_2325
    static let fnvPrime: UInt64 = 0x0000_0100_0000_01B3

    init(lowercasedASCII strings: some Collection<String>) {
        guard !strings.isEmpty else {
            arena = []
            slots = []
            mask = 0
            minLength = Int.max
            maxLength = -1
            return
        }
        var totalBytes = 0
        var minLen = Int.max
        var maxLen = 0
        for s in strings {
            let n = s.utf8.count
            totalBytes += n
            if n < minLen { minLen = n }
            if n > maxLen { maxLen = n }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(totalBytes)

        var capacity = 8
        let target = strings.count * 2
        while capacity < target { capacity <<= 1 }
        let slotMask = capacity - 1
        var table = [Slot](repeating: .empty, count: capacity)

        for s in strings {
            let start = bytes.count
            bytes.append(contentsOf: s.utf8)
            let len = bytes.count - start
            var hash = Self.fnvOffsetBasis
            var i = start + len - 1
            while i >= start {
                hash ^= UInt64(bytes[i])
                hash &*= Self.fnvPrime
                i -= 1
            }
            var idx = Int(truncatingIfNeeded: hash) & slotMask
            while !table[idx].isEmpty {
                idx = (idx + 1) & slotMask
            }
            table[idx] = Slot(offset: UInt32(start), length: UInt32(len))
        }

        arena = bytes
        slots = table
        mask = slotMask
        minLength = minLen
        maxLength = maxLen
    }

    /// Probes the table for `bytes[start..<end]` using its precomputed right-to-left FNV-1a hash.
    @inline(__always)
    func containsLowercased(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, hash: UInt64) -> Bool {
        let len = end - start
        guard len >= minLength && len <= maxLength else { return false }
        let targetLen = UInt32(len)
        return arena.withUnsafeBufferPointer { arenaBuf in
            var idx = Int(truncatingIfNeeded: hash) & mask
            for _ in 0..<slots.count {
                let slot = slots[idx]
                if slot.isEmpty { return false }
                if slot.length == targetLen {
                    let base = Int(slot.offset)
                    var equal = true
                    var i = 0
                    while i < len {
                        let b = bytes[start + i]
                        let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                        if arenaBuf[base + i] != lower {
                            equal = false
                            break
                        }
                        i += 1
                    }
                    if equal { return true }
                }
                idx = (idx + 1) & mask
            }
            return false
        }
    }
}

/// Precomputed exact-host and strict-ancestor lookup index for ``CookieDomainFilter``.
///
/// For any filter domain `d`:
/// - `h == d` iff `h` is in `exact`
/// - `h.hasSuffix("." + d)` iff some suffix of `h` after a `.` is in `exact`
/// - `d.hasSuffix("." + h)` iff `h` is a strict suffix of some `d` after a `.` (in `ancestors`)
struct CookieDomainFilterIndex: Sendable {
    private let exactSet: Set<String>
    private let ancestorSet: Set<String>
    private let allASCII: Bool
    private let exactTable: ASCIIHostHashTable
    private let ancestorTable: ASCIIHostHashTable

    init(domains: [String]) {
        var exact = Set<String>(minimumCapacity: domains.count)
        var ancestors = Set<String>()
        var ascii = true
        for domain in domains {
            exact.insert(domain)
            if ascii && !domain.utf8.allSatisfy({ $0 < 0x80 }) { ascii = false }
            var idx = domain.startIndex
            while idx < domain.endIndex {
                if domain[idx] == "." {
                    let after = domain.index(after: idx)
                    ancestors.insert(String(domain[after...]))
                }
                idx = domain.index(after: idx)
            }
        }
        exactSet = exact
        ancestorSet = ancestors
        allASCII = ascii
        if ascii && !domains.isEmpty {
            exactTable = ASCIIHostHashTable(lowercasedASCII: exact)
            ancestorTable = ASCIIHostHashTable(lowercasedASCII: ancestors)
        } else {
            exactTable = ASCIIHostHashTable(lowercasedASCII: EmptyCollection())
            ancestorTable = ASCIIHostHashTable(lowercasedASCII: EmptyCollection())
        }
    }

    /// Matches a raw cookie `domain` (which may start with a leading `.` for domain cookies).
    func matchesCookieDomain(_ rawDomain: String) -> Bool {
        if allASCII {
            let fastResult: Bool? = rawDomain.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                let isDomainCookie = buf.count > 0 && buf[0] == 0x2E
                let start = isDomainCookie ? 1 : 0
                return matchesLowercasedASCII(buf, start: start, end: buf.count, includeAncestors: isDomainCookie)
            } ?? nil
            if let fastResult { return fastResult }
        }
        let isDomainCookie = rawDomain.hasPrefix(".")
        let host = (isDomainCookie ? String(rawDomain.dropFirst()) : rawDomain).lowercased()
        return matchesUnicodeHost(host, includeAncestors: isDomainCookie)
    }

    /// Matches a CHIPS `partitionTopLevelSite` (always checks ancestor matches as well).
    func matchesPartitionSite(_ rawSite: String) -> Bool {
        if allASCII {
            let fastResult: Bool? = rawSite.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                guard let parsed = Self.extractASCIIHostRange(buf) else { return nil }
                guard let range = parsed else { return false }
                return matchesLowercasedASCII(buf, start: range.lowerBound, end: range.upperBound, includeAncestors: true)
            } ?? nil
            if let fastResult { return fastResult }
        }
        guard let topHost = CookieDomainFilter.host(rawSite) else { return false }
        return matchesUnicodeHost(topHost, includeAncestors: true)
    }

    /// Single right-to-left pass over `buf[start..<end]`: verifies ASCII, computes the rolling
    /// suffix hash, probes `exactTable` at each `.` boundary, and probes `exactTable`/`ancestorTable`
    /// for the full host. Returns `nil` if any non-ASCII byte is encountered.
    private func matchesLowercasedASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int,
                                        includeAncestors: Bool) -> Bool? {
        var hash = ASCIIHostHashTable.fnvOffsetBasis
        var i = end - 1
        while i >= start {
            let b = buf[i]
            if b >= 0x80 { return nil }
            if b == 0x2E {
                if exactTable.containsLowercased(buf, start: i + 1, end: end, hash: hash) {
                    // Verify remaining prefix bytes are ASCII before returning true.
                    var k = start
                    while k < i {
                        if buf[k] >= 0x80 { return nil }
                        k += 1
                    }
                    return true
                }
            }
            let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
            hash ^= UInt64(lower)
            hash &*= ASCIIHostHashTable.fnvPrime
            i -= 1
        }
        if exactTable.containsLowercased(buf, start: start, end: end, hash: hash) { return true }
        if includeAncestors && ancestorTable.containsLowercased(buf, start: start, end: end, hash: hash) { return true }
        return false
    }

    func matchesUnicodeHost(_ lowerHost: String, includeAncestors: Bool) -> Bool {
        if exactSet.contains(lowerHost) { return true }
        if includeAncestors && ancestorSet.contains(lowerHost) { return true }
        var idx = lowerHost.startIndex
        while idx < lowerHost.endIndex {
            if lowerHost[idx] == "." {
                let after = lowerHost.index(after: idx)
                if exactSet.contains(String(lowerHost[after...])) { return true }
            }
            idx = lowerHost.index(after: idx)
        }
        return false
    }

    /// Attempts to extract the normalized host byte range from an ASCII raw host or URL.
    static func extractASCIIHostRange(_ buf: UnsafeBufferPointer<UInt8>) -> Range<Int>?? {
        let count = buf.count
        for i in 0..<count where buf[i] >= 0x80 { return nil }

        var start = 0
        var end = count
        while start < end && isASCIIWhitespaceOrNewline(buf[start]) { start += 1 }
        while end > start && isASCIIWhitespaceOrNewline(buf[end - 1]) { end -= 1 }
        guard start < end else { return .some(nil) }

        var schemeSep: Int?
        if end - start >= 3 {
            var i = start
            let limit = end - 2
            while i < limit {
                if buf[i] == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F {
                    schemeSep = i
                    break
                }
                i += 1
            }
        }

        var hostStart = start
        var hostEnd = end
        if let sep = schemeSep {
            guard sep > start, isASCIIAlpha(buf[start]) else { return nil }
            for i in (start + 1)..<sep where !isASCIISchemeTail(buf[i]) { return nil }

            let authStart = sep + 3
            guard authStart < end else { return nil }
            var cursor = authStart
            while cursor < end && isASCIIHostByte(buf[cursor]) { cursor += 1 }
            guard cursor > authStart else { return nil }
            hostStart = authStart
            hostEnd = cursor

            if cursor < end {
                if buf[cursor] == 0x3A {
                    cursor += 1
                    var hasDigit = false
                    while cursor < end && buf[cursor] >= 0x30 && buf[cursor] <= 0x39 {
                        hasDigit = true
                        cursor += 1
                    }
                    guard hasDigit else { return nil }
                }
                if cursor < end {
                    let next = buf[cursor]
                    guard next == 0x2F || next == 0x3F || next == 0x23 else { return nil }
                    for i in cursor..<end where !isSafeURLTailByte(buf[i]) { return nil }
                }
            }
        } else {
            for i in hostStart..<hostEnd where buf[i] == 0x2F {
                hostEnd = i
                break
            }
            for i in hostStart..<hostEnd where buf[i] == 0x3A {
                hostEnd = i
                break
            }
        }

        while hostStart < hostEnd && buf[hostStart] == 0x2E { hostStart += 1 }
        if hostEnd - hostStart >= 2 && buf[hostStart] == 0x2A && buf[hostStart + 1] == 0x2E {
            hostStart += 2
        }
        return hostStart < hostEnd ? .some(hostStart..<hostEnd) : .some(nil)
    }

    static func lowercasedASCIIString(_ buf: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> String {
        let len = range.count
        return String(unsafeUninitializedCapacity: len) { out in
            var dst = 0
            for i in range {
                let b = buf[i]
                out[dst] = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                dst += 1
            }
            return len
        }
    }

    private static func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isASCIISchemeTail(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E
    }

    private static func isASCIIHostByte(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2E
    }

    private static func isSafeURLTailByte(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39)
            || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E
            || b == 0x2F || b == 0x3F || b == 0x3A || b == 0x40
            || b == 0x21 || b == 0x24 || b == 0x26 || b == 0x27
            || b == 0x28 || b == 0x29 || b == 0x2A || b == 0x2B
            || b == 0x2C || b == 0x3B || b == 0x3D
    }
}

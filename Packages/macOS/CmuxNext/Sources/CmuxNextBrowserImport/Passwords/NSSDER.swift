import Foundation

// CMUX_NO_PASSWORD_IMPORT (set only by the cx-f58x notary test build,
// nightly.yml input notary_test_without_password_import) compiles out the
// browser password readers. Default builds include them.
#if !CMUX_NO_PASSWORD_IMPORT
/// The small part of DER that Firefox's NSS blobs use: SEQUENCE, OCTET
/// STRING, INTEGER and OBJECT IDENTIFIER, definite lengths only. The
/// encrypted blobs it reads hold no plaintext; decrypted bytes never pass
/// through here.
struct NSSDER: Sendable {
    struct Malformed: Error, Equatable {}

    static let sequence: UInt8 = 0x30
    static let octetString: UInt8 = 0x04
    static let integer: UInt8 = 0x02
    static let objectIdentifier: UInt8 = 0x06

    let tag: UInt8
    private let storage: [UInt8]
    private let range: Range<Int>

    /// The TLV's content bytes as an owned array.
    var content: [UInt8] { Array(storage[range]) }

    /// Zero-copy slice of the TLV's content bytes.
    var contentSlice: ArraySlice<UInt8> { storage[range] }

    /// One whole TLV; trailing bytes are refused.
    init(_ bytes: [UInt8]) throws(Malformed) {
        let entry: Result<(tag: UInt8, range: Range<Int>), Malformed> = bytes.withUnsafeBufferPointer { buf in
            var index = 0
            do {
                let parsed = try Self.nextHeader(in: buf, rangeEnd: buf.count, index: &index)
                guard index == buf.count else { return .failure(Malformed()) }
                return .success(parsed)
            } catch {
                return .failure(Malformed())
            }
        }
        let parsed = try entry.get()
        tag = parsed.tag
        storage = bytes
        range = parsed.range
    }

    private init(storage: [UInt8], tag: UInt8, range: Range<Int>) {
        self.storage = storage
        self.tag = tag
        self.range = range
    }

    @inline(__always)
    private static func nextHeader(in bytes: UnsafeBufferPointer<UInt8>, rangeEnd: Int,
                                   index: inout Int) throws(Malformed) -> (tag: UInt8, range: Range<Int>) {
        guard index + 2 <= rangeEnd else { throw Malformed() }
        let tag = bytes[index]
        var length = Int(bytes[index + 1])
        index += 2
        if length & 0x80 != 0 {
            let octets = length & 0x7F
            guard (1...4).contains(octets), index + octets <= rangeEnd else { throw Malformed() }
            length = 0
            for _ in 0..<octets {
                length = length << 8 | Int(bytes[index])
                index += 1
            }
        }
        guard length >= 0, length <= rangeEnd - index else { throw Malformed() }
        let contentStart = index
        index += length
        return (tag, contentStart..<index)
    }

    /// The elements of a SEQUENCE.
    func children() throws(Malformed) -> [NSSDER] {
        guard tag == Self.sequence else { throw Malformed() }
        let result: Result<[NSSDER], Malformed> = storage.withUnsafeBufferPointer { buf in
            var out: [NSSDER] = []
            var index = range.lowerBound
            let end = range.upperBound
            while index < end { // wakeup-allow: each step consumes at least two bytes
                do {
                    let entry = try Self.nextHeader(in: buf, rangeEnd: end, index: &index)
                    out.append(NSSDER(storage: storage, tag: entry.tag, range: entry.range))
                } catch {
                    return .failure(Malformed())
                }
            }
            return .success(out)
        }
        return try result.get()
    }

    func child(_ position: Int, tag expected: UInt8) throws(Malformed) -> NSSDER {
        guard tag == Self.sequence, position >= 0 else { throw Malformed() }
        let found: Result<(tag: UInt8, range: Range<Int>), Malformed> = storage.withUnsafeBufferPointer { buf in
            var index = range.lowerBound
            let end = range.upperBound
            var current = 0
            var match: (tag: UInt8, range: Range<Int>)?
            while index < end { // wakeup-allow: each step consumes at least two bytes
                do {
                    let entry = try Self.nextHeader(in: buf, rangeEnd: end, index: &index)
                    if current == position { match = entry }
                    current += 1
                } catch {
                    return .failure(Malformed())
                }
            }
            guard let match, match.tag == expected else { return .failure(Malformed()) }
            return .success(match)
        }
        let target = try found.get()
        return NSSDER(storage: storage, tag: target.tag, range: target.range)
    }

    /// An OBJECT IDENTIFIER in dotted form ("1.2.840.113549.1.5.13").
    func oid() throws(Malformed) -> String {
        guard tag == Self.objectIdentifier, !range.isEmpty else { throw Malformed() }
        let result: Result<String, Malformed> = storage.withUnsafeBufferPointer { buf in
            let first = Int(buf[range.lowerBound])
            let capacity = max(32, range.count * 10 + 8)
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { out in
                var written = 0
                Self.appendDecimal(first / 40, to: out, written: &written)
                out[written] = 0x2E; written += 1
                Self.appendDecimal(first % 40, to: out, written: &written)

                var value = 0
                var i = range.lowerBound + 1
                let end = range.upperBound
                while i < end {
                    let byte = buf[i]
                    value = value << 7 | Int(byte & 0x7F)
                    guard value < 1 << 28 else { return .failure(Malformed()) }
                    if byte & 0x80 == 0 {
                        out[written] = 0x2E; written += 1
                        Self.appendDecimal(value, to: out, written: &written)
                        value = 0
                    }
                    i += 1
                }
                return .success(String(decoding: UnsafeBufferPointer(start: out.baseAddress, count: written), as: UTF8.self))
            }
        }
        return try result.get()
    }

    /// A small non-negative INTEGER (iteration counts and key lengths).
    func smallInteger() throws(Malformed) -> Int {
        guard tag == Self.integer, !range.isEmpty, range.count <= 4 else { throw Malformed() }
        let result: Int? = storage.withUnsafeBufferPointer { buf in
            guard buf[range.lowerBound] & 0x80 == 0 else { return nil }
            var value = 0
            var i = range.lowerBound
            let end = range.upperBound
            while i < end {
                value = value << 8 | Int(buf[i])
                i += 1
            }
            return value
        }
        guard let result else { throw Malformed() }
        return result
    }

    @inline(__always)
    private static func appendDecimal(_ value: Int, to out: UnsafeMutableBufferPointer<UInt8>, written: inout Int) {
        if value < 10 {
            out[written] = UInt8(0x30 + value)
            written += 1
            return
        }
        var n = value
        let start = written
        while n > 0 {
            out[written] = UInt8(0x30 + (n % 10))
            written += 1
            n /= 10
        }
        var lo = start
        var hi = written - 1
        while lo < hi {
            let tmp = out[lo]
            out[lo] = out[hi]
            out[hi] = tmp
            lo += 1
            hi -= 1
        }
    }
}
#endif

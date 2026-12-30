public import Foundation

/// Parses Safari's `Cookies.binarycookies`: a big-endian file header
/// ("cook", page count, page sizes), then pages of little-endian cookie
/// records. Each record has flags (1 secure, 4 HttpOnly), offsets to
/// NUL-terminated domain, name, path and value strings, and expiry and
/// creation as Core Foundation absolute times (doubles).
public struct SafariBinaryCookies {
    /// Creates a parser for Safari binary cookies.
    public init() {}

    public func parse(_ data: Data, now: Date = Date()) throws -> CookieReadResult {
        try data.withUnsafeBytes { bytes in
            guard bytes.count >= 8,
                  bytes[0] == 0x63, bytes[1] == 0x6F, bytes[2] == 0x6F, bytes[3] == 0x6B else {
                throw CookieImportError.malformed("binarycookies magic")
            }
            let pageCount = Int(try be32(bytes, 4))
            var offset = 8 + pageCount * 4
            var result = CookieReadResult(cookies: [])
            let browserTime = BrowserTime()
            for page in 0..<pageCount {
                let size = Int(try be32(bytes, 8 + page * 4))
                guard size >= 8, offset <= bytes.count, size <= bytes.count - offset else {
                    throw CookieImportError.malformed("page \(page)")
                }
                let pageSlice = UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + size)])
                try parsePage(pageSlice, now: now, browserTime: browserTime, into: &result)
                offset += size
            }
            return result
        }
    }

    private func parsePage(_ page: UnsafeRawBufferPointer, now: Date, browserTime: BrowserTime,
                           into result: inout CookieReadResult) throws {
        guard try be32(page, 0) == 0x0000_0100 else { throw CookieImportError.malformed("page header") }
        let count = Int(try le32(page, 4))
        let maxPossible = max(0, (page.count - 8) / 56)
        if count > 0 {
            result.cookies.reserveCapacity(result.cookies.count + min(count, maxPossible))
        }
        for index in 0..<count {
            let start = Int(try le32(page, 8 + index * 4))
            guard start <= page.count, page.count - start >= 56 else {
                throw CookieImportError.malformed("cookie \(index)")
            }
            let size = Int(try le32(page, start))
            guard size >= 56, size <= page.count - start else {
                throw CookieImportError.malformed("cookie \(index) size")
            }
            let record = UnsafeRawBufferPointer(rebasing: page[start..<(start + size)])
            let flags = try le32(record, 8)
            let cookie = ImportedCookie(
                name: try string(record, at: Int(try le32(record, 20))),
                value: try string(record, at: Int(try le32(record, 28))),
                domain: try string(record, at: Int(try le32(record, 16))),
                path: try string(record, at: Int(try le32(record, 24))),
                secure: flags & 1 != 0, httpOnly: flags & 4 != 0,
                expires: browserTime.cocoa(double(record, 40)),
                created: browserTime.cocoa(double(record, 48))
            )
            if cookie.isExpired(at: now) { result.expired += 1 } else { result.cookies.append(cookie) }
        }
    }

    private func be32(_ bytes: UnsafeRawBufferPointer, _ at: Int) throws -> UInt32 {
        guard at >= 0, bytes.count - at >= 4 else { throw CookieImportError.malformed("truncated") }
        return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))
    }

    private func le32(_ bytes: UnsafeRawBufferPointer, _ at: Int) throws -> UInt32 {
        guard at >= 0, bytes.count - at >= 4 else { throw CookieImportError.malformed("truncated") }
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))
    }

    private func double(_ bytes: UnsafeRawBufferPointer, _ at: Int) -> Double {
        let bits = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self))
        return Double(bitPattern: bits)
    }

    private func string(_ bytes: UnsafeRawBufferPointer, at: Int) throws -> String {
        guard at > 0, at < bytes.count, let base = bytes.baseAddress else {
            throw CookieImportError.malformed("string")
        }
        let startPtr = base.advanced(by: at)
        let remaining = bytes.count - at
        guard let nulPtr = memchr(startPtr, 0, remaining) else {
            throw CookieImportError.malformed("string")
        }
        let length = startPtr.distance(to: nulPtr)
        return String(decoding: UnsafeBufferPointer(start: startPtr.assumingMemoryBound(to: UInt8.self), count: length),
                      as: UTF8.self)
    }
}

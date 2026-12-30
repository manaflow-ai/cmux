package import Foundation
import CmuxNextBrowserCore

/// One DER element: tag, the whole encoding, and the content octets.
package nonisolated struct DERElement: Hashable, Sendable {
    package let tag: UInt8
    /// Tag, length and content.
    package let encoded: Data
    package let content: Data

    /// Child elements of a constructed element (SEQUENCE, SET, explicit tags).
    package func children() throws(DERError) -> [DERElement] {
        var reader = DERReader(content)
        var result: [DERElement] = []
        while !reader.isAtEnd { result.append(try reader.next()) }
        return result
    }

    /// OBJECT IDENTIFIER in dotted form.
    package var objectIdentifier: String? {
        guard tag == 0x06, !content.isEmpty else { return nil }
        return content.withUnsafeBytes { raw -> String in
            let count = raw.count
            let first = Int(raw[0])
            var out: [UInt8] = []
            out.reserveCapacity(count * 3 + 4)
            Self.appendDecimal(first / 40, to: &out)
            out.append(0x2E) // .
            Self.appendDecimal(first % 40, to: &out)
            var value = 0
            for i in 1..<count {
                let byte = raw[i]
                value = (value << 7) | Int(byte & 0x7F)
                if byte & 0x80 == 0 {
                    out.append(0x2E)
                    Self.appendDecimal(value, to: &out)
                    value = 0
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Reference OID implementation for parity testing.
    package var objectIdentifierSlowPath: String? {
        guard tag == 0x06, let first = content.first else { return nil }
        var parts = [Int(first) / 40, Int(first) % 40]
        var value = 0
        for byte in content.dropFirst() {
            value = (value << 7) | Int(byte & 0x7F)
            if byte & 0x80 == 0 {
                parts.append(value)
                value = 0
            }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    /// Character strings (UTF8, Printable, IA5, T61, BMP, Universal).
    package var string: String? {
        switch tag {
        case 0x0C, 0x13, 0x16, 0x14, 0x81, 0x82, 0x86: String(data: content, encoding: .utf8) ?? String(data: content, encoding: .isoLatin1)
        case 0x1E: String(data: content, encoding: .utf16BigEndian)
        case 0x1C: String(data: content, encoding: .utf32BigEndian)
        default: nil
        }
    }

    private static let makeDateFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); return f
    }

    /// UTCTime or GeneralizedTime.
    package var date: Date? {
        guard tag == 0x17 || tag == 0x18 else { return nil }
        if let parsed = content.withUnsafeBytes({ raw -> Date? in
            let buf = raw.bindMemory(to: UInt8.self)
            return BrowserCivilTime.parseASN1UTCDate(tag: tag, bytes: buf)
        }) {
            return parsed
        }
        return dateSlowPath
    }

    /// Reference `DateFormatter` path used as fallback and for parity tests.
    package var dateSlowPath: Date? {
        guard let text = String(data: content, encoding: .ascii) else { return nil }
        let format = switch tag {
        case 0x17: text.count > 11 && text.dropLast().count == 12 ? "yyMMddHHmmss" : "yyMMddHHmm"
        case 0x18: "yyyyMMddHHmmss"
        default: ""
        }
        guard !format.isEmpty else { return nil }
        let dict = Thread.current.threadDictionary, key = "cmux.DERElement.date"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = Self.makeDateFormatter(); dict[key] = f; return f }()
        if formatter.dateFormat != format { formatter.dateFormat = format }
        let trimmed = text.hasSuffix("Z") ? String(text.dropLast()) : text
        guard var date = formatter.date(from: trimmed) else { return nil }
        // RFC 5280: UTCTime years 50...99 are 19xx; DateFormatter may pick 20xx.
        if tag == 0x17, let year = Int(trimmed.prefix(2)), year >= 50,
           let fixed = Calendar(identifier: .gregorian).date(byAdding: .year, value: -100, to: date),
           Calendar(identifier: .gregorian).component(.year, from: date) >= 2050 {
            date = fixed
        }
        return date
    }

    /// INTEGER as a small value (version numbers).
    package var integer: Int? {
        guard tag == 0x02, content.count <= 8 else { return nil }
        return content.reduce(0) { ($0 << 8) | Int($1) }
    }

    package init(tag: UInt8, encoded: Data, content: Data) {
        self.tag = tag
        self.encoded = encoded
        self.content = content
    }

    private static func appendDecimal(_ value: Int, to out: inout [UInt8]) {
        if value < 10 {
            out.append(UInt8(0x30 + value))
            return
        }
        var n = value
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var count = 0
        withUnsafeMutableBytes(of: &digits) { buf in
            while n > 0 {
                buf[count] = UInt8(0x30 + (n % 10))
                n /= 10
                count += 1
            }
            var i = count - 1
            while i >= 0 {
                out.append(buf[i])
                i -= 1
            }
        }
    }
}

package nonisolated enum DERError: Error, Hashable, Sendable {
    case truncated
    case unsupportedLength
    case unexpected(String)
}

/// Sequential reader over DER bytes (zero-copy `Data` slices).
package nonisolated struct DERReader {
    private let data: Data
    private var offset: Data.Index

    package init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    package var isAtEnd: Bool { offset >= data.endIndex }

    package mutating func next() throws(DERError) -> DERElement {
        let start = offset
        guard offset < data.endIndex else { throw .truncated }
        let tag = data[offset]
        offset += 1
        guard tag & 0x1F != 0x1F else { throw .unexpected("high tag number") }
        guard offset < data.endIndex else { throw .truncated }
        var length = Int(data[offset])
        offset += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4 else { throw .unsupportedLength }
            guard data.endIndex - offset >= count else { throw .truncated }
            var decoded = 0
            for i in offset ..< (offset + count) {
                decoded = (decoded << 8) | Int(data[i])
            }
            length = decoded
            offset += count
        }
        guard data.endIndex - offset >= length else { throw .truncated }
        let contentEnd = offset + length
        let contentSlice = data[offset ..< contentEnd]
        offset = contentEnd
        return DERElement(tag: tag, encoded: data[start ..< offset], content: contentSlice)
    }
}

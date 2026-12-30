import Foundation

/// Pure UTF-8 RFC 3339 timestamp parser using Howard Hinnant's civil-to-days formula.
/// Avoids Foundation `ISO8601FormatStyle` / `ISO8601DateFormatter` allocation, ICU locking,
/// and throw/catch retries on fractional timestamps.
nonisolated enum RFC3339DateParser {
    private static let pow10: [Double] = [
        1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
    ]

    /// Parses standard RFC 3339 (`YYYY-MM-DDTHH:MM:SS(.frac)?(Z|z|[+-]HH:MM)`) directly from UTF-8.
    /// Returns `.some(date)` on a fast-path match, `.some(nil)` when definitively invalid, or `.none`
    /// if the input should fall back to Foundation (e.g. uncommon ISO-8601 variants or non-strict rollover).
    static func fastParse(
        _ text: String,
        requireFractionalSeconds: Bool,
        truncateToMilliseconds: Bool,
        strictCalendar: Bool
    ) -> Date?? {
        var copy = text
        return copy.withUTF8 { buf in
            let count = buf.count
            // Minimum valid RFC 3339 is 20 bytes: YYYY-MM-DDTHH:MM:SSZ
            if count < 20 { return .some(nil) }
            // Check fixed separators: YYYY-MM-DDTHH:MM:SS
            if buf[4] != 0x2D || buf[7] != 0x2D || buf[13] != 0x3A || buf[16] != 0x3A {
                return .none
            }
            if buf[10] != 0x54 {  // 'T'
                return .none
            }
            guard let year = parse4(buf, 0),
                  let month = parse2(buf, 5),
                  let day = parse2(buf, 8),
                  let hour = parse2(buf, 11),
                  let minute = parse2(buf, 14),
                  let second = parse2(buf, 17) else {
                return .some(nil)
            }
            let validCalendar = year >= 1 && month >= 1 && month <= 12
                && day >= 1 && day <= daysInMonth(year: year, month: month)
                && hour <= 23 && minute <= 59 && second <= 59
            guard validCalendar else {
                return strictCalendar ? .some(nil) : .none
            }
            var index = 19
            var fractionalSeconds = 0.0
            if index < count, buf[index] == 0x2E {  // '.'
                index += 1
                var digits = 0
                var fracInt = 0
                let maxDigits = truncateToMilliseconds ? 3 : 9
                while index < count {
                    let b = buf[index]
                    guard b >= 0x30, b <= 0x39 else { break }
                    if digits < maxDigits {
                        fracInt = fracInt * 10 + Int(b - 0x30)
                        digits += 1
                    }
                    index += 1
                }
                guard digits > 0 else { return .some(nil) }
                fractionalSeconds = Double(fracInt) / pow10[digits]
            } else if requireFractionalSeconds {
                return .some(nil)
            }
            guard index < count else { return .some(nil) }
            let tzByte = buf[index]
            let offsetSeconds: Int
            if tzByte == 0x5A || tzByte == 0x7A {  // 'Z' or 'z'
                guard index + 1 == count else { return .some(nil) }
                offsetSeconds = 0
            } else if tzByte == 0x2B || tzByte == 0x2D {  // '+' or '-'
                let sign = tzByte == 0x2B ? 1 : -1
                if index + 6 == count, buf[index + 3] == 0x3A {
                    guard let offH = parse2(buf, index + 1),
                          let offM = parse2(buf, index + 4),
                          offH <= 23, offM <= 59 else { return .some(nil) }
                    offsetSeconds = sign * (offH * 3600 + offM * 60)
                } else {
                    return .none
                }
            } else {
                return .some(nil)
            }
            let days = daysFromCivil(year: year, month: month, day: day)
            let wholeSeconds = days * 86_400 + hour * 3600 + minute * 60 + second - offsetSeconds
            return .some(Date(timeIntervalSince1970: Double(wholeSeconds) + fractionalSeconds))
        }
    }

    @inline(__always)
    private static func parse2(_ buf: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int? {
        let a = buf[offset], b = buf[offset + 1]
        guard a >= 0x30, a <= 0x39, b >= 0x30, b <= 0x39 else { return nil }
        return Int(a - 0x30) * 10 + Int(b - 0x30)
    }

    @inline(__always)
    private static func parse4(_ buf: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int? {
        guard let hi = parse2(buf, offset), let lo = parse2(buf, offset + 2) else { return nil }
        return hi * 100 + lo
    }

    @inline(__always)
    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    @inline(__always)
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = y >= 0 ? y / 400 : (y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

extension Date {
    /// An engine date (optchat-chief `now_rfc3339`: `2026-11-06T16:02:11Z`, with or without fractional seconds).
    nonisolated init?(chiefRFC3339 text: String) {
        if let parsed = RFC3339DateParser.fastParse(
            text, requireFractionalSeconds: false, truncateToMilliseconds: false, strictCalendar: false
        ) {
            guard let date = parsed else { return nil }
            self = date
            return
        }
        if let date = try? Date.ISO8601FormatStyle().parse(text) {
            self = date
        } else if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            self = date
        } else {
            return nil
        }
    }
}

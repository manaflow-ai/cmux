package import Foundation

/// Zero-allocation civil-time UTC date arithmetic and formatting shared by
/// `BrowserCookie`, `GmailInboxFeed`, and `DERElement`.
package nonisolated struct BrowserCivilTime: Sendable {
    package nonisolated init() {}

    /// Gregorian calendar range where proleptic Gregorian matches ICU's Gregorian calendar
    /// (on and after 1583-01-01 through 9999-12-31 UTC).
    private static let minFastEpochSeconds: Int64 = -12_212_553_600 // 1583-01-01T00:00:00Z
    private static let maxFastEpochSeconds: Int64 = 253_402_300_799 // 9999-12-31T23:59:59Z

    private static let weekdayBytes: [UInt8] = Array("SunMonTueWedThuFriSat".utf8)
    private static let monthBytes: [UInt8] = Array("JanFebMarAprMayJunJulAugSepOctNovDec".utf8)

    /// Howard Hinnant's exact days since 1970-01-01 for a valid Gregorian civil date.
    package static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// Howard Hinnant's exact Gregorian civil date from days since 1970-01-01.
    package static func civilFromDays(_ daysSinceEpoch: Int64) -> (year: Int, month: Int, day: Int) {
        let z = daysSinceEpoch + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        let year = y + (m <= 2 ? 1 : 0)
        return (Int(year), Int(m), Int(d))
    }

    /// Number of days in `month` (1...12) of Gregorian `year`.
    package static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    /// Formats `date` as RFC 1123 GMT (`"EEE, dd MMM yyyy HH:mm:ss GMT"`), matching
    /// `en_US_POSIX` UTC `DateFormatter`. Returns nil outside `1583...9999` so callers
    /// can fall back to `DateFormatter`.
    package static func formatRFC1123UTC(_ date: Date) -> String? {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite else { return nil }
        let floored = floor(interval)
        guard floored >= Double(minFastEpochSeconds), floored <= Double(maxFastEpochSeconds) else { return nil }
        let totalSeconds = Int64(floored)
        var days = totalSeconds / 86_400
        var rem = Int(totalSeconds % 86_400)
        if rem < 0 {
            rem += 86_400
            days -= 1
        }
        let (year, month, day) = civilFromDays(days)
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60
        var weekday = Int((days + 4) % 7) // 1970-01-01 was Thursday (4)
        if weekday < 0 { weekday += 7 }

        let wOff = weekday * 3
        let mOff = (month - 1) * 3
        return String(unsafeUninitializedCapacity: 29) { buf in
            buf[0] = weekdayBytes[wOff]
            buf[1] = weekdayBytes[wOff + 1]
            buf[2] = weekdayBytes[wOff + 2]
            buf[3] = 0x2C // ','
            buf[4] = 0x20 // ' '
            buf[5] = UInt8(0x30 + day / 10)
            buf[6] = UInt8(0x30 + day % 10)
            buf[7] = 0x20
            buf[8] = monthBytes[mOff]
            buf[9] = monthBytes[mOff + 1]
            buf[10] = monthBytes[mOff + 2]
            buf[11] = 0x20
            buf[12] = UInt8(0x30 + (year / 1000) % 10)
            buf[13] = UInt8(0x30 + (year / 100) % 10)
            buf[14] = UInt8(0x30 + (year / 10) % 10)
            buf[15] = UInt8(0x30 + year % 10)
            buf[16] = 0x20
            buf[17] = UInt8(0x30 + hour / 10)
            buf[18] = UInt8(0x30 + hour % 10)
            buf[19] = 0x3A // ':'
            buf[20] = UInt8(0x30 + minute / 10)
            buf[21] = UInt8(0x30 + minute % 10)
            buf[22] = 0x3A
            buf[23] = UInt8(0x30 + second / 10)
            buf[24] = UInt8(0x30 + second % 10)
            buf[25] = 0x20
            buf[26] = 0x47 // 'G'
            buf[27] = 0x4D // 'M'
            buf[28] = 0x54 // 'T'
            return 29
        }
    }

    /// Parses standard RFC 3339 / ISO-8601 timestamps (`YYYY-MM-DDTHH:MM:SS[.frac](Z|[+-]HH:MM|[+-]HHMM)`).
    /// Returns nil on non-standard inputs so callers can fall back to `Date.ISO8601FormatStyle`.
    package static func parseISO8601(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        var start = 0
        var end = bytes.count
        while start < end, isASCIIWhitespace(bytes[start]) { start += 1 }
        while end > start, isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
        let len = end - start
        guard len >= 20 else { return nil }
        guard bytes[start + 4] == 0x2D, bytes[start + 7] == 0x2D,
              bytes[start + 10] == 0x54, // 'T'
              bytes[start + 13] == 0x3A, bytes[start + 16] == 0x3A
        else { return nil }
        guard let year = parse4Digits(bytes, start),
              let month = parse2Digits(bytes, start + 5),
              let day = parse2Digits(bytes, start + 8),
              let hour = parse2Digits(bytes, start + 11),
              let minute = parse2Digits(bytes, start + 14),
              let second = parse2Digits(bytes, start + 17)
        else { return nil }
        guard year >= 1583, (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }

        var idx = start + 19
        var fractionalSeconds: Double = 0
        if idx < end && bytes[idx] == 0x2E { // '.'
            idx += 1
            let fracStart = idx
            var scale = 0.1
            while idx < end, let d = asciiDigit(bytes[idx]) {
                fractionalSeconds += Double(d) * scale
                scale *= 0.1
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        guard idx < end else { return nil }
        let tzByte = bytes[idx]
        let offsetSeconds: Int64
        if tzByte == 0x5A || tzByte == 0x7A { // 'Z' or 'z'
            guard idx + 1 == end else { return nil }
            offsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
            let sign: Int64 = tzByte == 0x2B ? 1 : -1
            let rem = end - (idx + 1)
            let tzHour: Int
            let tzMin: Int
            if rem == 5 && bytes[idx + 3] == 0x3A,
               let h = parse2Digits(bytes, idx + 1), let m = parse2Digits(bytes, idx + 4) {
                tzHour = h
                tzMin = m
            } else if rem == 4,
                      let h = parse2Digits(bytes, idx + 1), let m = parse2Digits(bytes, idx + 3) {
                tzHour = h
                tzMin = m
            } else {
                return nil
            }
            guard (0...23).contains(tzHour), (0...59).contains(tzMin) else { return nil }
            offsetSeconds = sign * Int64(tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second) - offsetSeconds
        return Date(timeIntervalSince1970: Double(wholeSeconds) + fractionalSeconds)
    }

    /// Parses DER ASN.1 UTCTime (`0x17`) or GeneralizedTime (`0x18`) in UTC with exact RFC 5280
    /// `50...99 -> 19xx` / `00...49 -> 20xx` parity. Returns nil for non-standard inputs so
    /// callers can fall back to `DateFormatter`.
    package static func parseASN1UTCDate(tag: UInt8, bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        let count = bytes.count
        guard count >= 10 else { return nil }
        let hasTrailingZ = bytes[count - 1] == 0x5A
        let digitCount = hasTrailingZ ? count - 1 : count

        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int

        switch tag {
        case 0x17:
            let expectsSeconds = count > 11 && (count - 1) == 12
            let expectedDigits = expectsSeconds ? 12 : 10
            guard digitCount == expectedDigits else { return nil }
            guard let yy = parse2Digits(bytes, 0),
                  let mm = parse2Digits(bytes, 2),
                  let dd = parse2Digits(bytes, 4),
                  let hh = parse2Digits(bytes, 6),
                  let mi = parse2Digits(bytes, 8)
            else { return nil }
            if expectsSeconds {
                guard let ss = parse2Digits(bytes, 10) else { return nil }
                second = ss
            } else {
                second = 0
            }
            year = yy >= 50 ? 1900 + yy : 2000 + yy
            month = mm
            day = dd
            hour = hh
            minute = mi
        case 0x18:
            guard digitCount == 14 else { return nil }
            guard let yyyy = parse4Digits(bytes, 0),
                  let mm = parse2Digits(bytes, 4),
                  let dd = parse2Digits(bytes, 6),
                  let hh = parse2Digits(bytes, 8),
                  let mi = parse2Digits(bytes, 10),
                  let ss = parse2Digits(bytes, 12)
            else { return nil }
            year = yyyy
            month = mm
            day = dd
            hour = hh
            minute = mi
            second = ss
        default:
            return nil
        }

        guard year >= 1583, (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }

        let days = daysFromCivil(year: year, month: month, day: day)
        let totalSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: Double(totalSeconds))
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func asciiDigit(_ b: UInt8) -> Int? {
        b >= 0x30 && b <= 0x39 ? Int(b - 0x30) : nil
    }

    @inline(__always)
    private static func parse2Digits(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int? {
        guard let d0 = asciiDigit(bytes[offset]), let d1 = asciiDigit(bytes[offset + 1]) else { return nil }
        return d0 * 10 + d1
    }

    @inline(__always)
    private static func parse4Digits(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Int? {
        guard let d0 = asciiDigit(bytes[offset]), let d1 = asciiDigit(bytes[offset + 1]),
              let d2 = asciiDigit(bytes[offset + 2]), let d3 = asciiDigit(bytes[offset + 3]) else { return nil }
        return d0 * 1000 + d1 * 100 + d2 * 10 + d3
    }
}

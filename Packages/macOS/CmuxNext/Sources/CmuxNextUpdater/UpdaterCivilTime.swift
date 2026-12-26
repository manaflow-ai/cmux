import Foundation

/// Value type representing a UTC civil instant (whole seconds since Unix epoch) using O(1)
/// Howard Hinnant Gregorian arithmetic, avoiding per-call `DateFormatter`, `threadDictionary`,
/// and `Date.ISO8601FormatStyle` overhead in `UpdateChangelog` and `UpdateHighlights`.
nonisolated struct UpdaterCivilTime: Equatable, Sendable {
    /// Whole seconds since 1970-01-01T00:00:00Z.
    let epochSeconds: Int64

    /// Gregorian calendar range where proleptic Gregorian matches ICU's Gregorian calendar
    /// (1583-01-01 through 9999-12-31 UTC).
    private static let minFastEpochSeconds: Int64 = -12_212_553_600
    private static let maxFastEpochSeconds: Int64 = 253_402_300_799

    private static let makeDayFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    init(epochSeconds: Int64) {
        self.epochSeconds = epochSeconds
    }

    /// Creates a civil-time value from `date` when within the fast Gregorian range (1583...9999 UTC).
    init?(date: Date) {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite else { return nil }
        let floored = floor(interval)
        guard floored >= Double(Self.minFastEpochSeconds), floored <= Double(Self.maxFastEpochSeconds) else {
            return nil
        }
        self.epochSeconds = Int64(floored)
    }

    /// Parses `"yyyy-MM-dd"` in UTC matching `en_US_POSIX` UTC `DateFormatter`.
    init?(utcDay text: String) {
        let result: DayParseResult
        if let fast = text.utf8.withContiguousStorageIfAvailable({ Self.parseUTCDayBytes($0) }) {
            result = fast
        } else {
            let bytes = Array(text.utf8)
            result = bytes.withUnsafeBufferPointer { Self.parseUTCDayBytes($0) }
        }
        switch result {
        case .parsed(let epochSeconds):
            self.epochSeconds = epochSeconds
        case .invalid:
            return nil
        case .fallback:
            guard let parsed = Self.fallbackDayFormatter().date(from: text) else { return nil }
            self.epochSeconds = Int64(floor(parsed.timeIntervalSince1970))
        }
    }

    /// The UTC `Date` corresponding to `epochSeconds`.
    var date: Date {
        Date(timeIntervalSince1970: Double(epochSeconds))
    }

    /// Formats this civil instant as `"yyyy-MM-dd"` in UTC.
    var utcDayString: String {
        var days = epochSeconds / 86_400
        if epochSeconds % 86_400 < 0 { days -= 1 }
        let (year, month, day) = Self.civilFromDays(days)
        return String(unsafeUninitializedCapacity: 10) { buf in
            buf[0] = UInt8(0x30 + (year / 1000) % 10)
            buf[1] = UInt8(0x30 + (year / 100) % 10)
            buf[2] = UInt8(0x30 + (year / 10) % 10)
            buf[3] = UInt8(0x30 + year % 10)
            buf[4] = 0x2D
            buf[5] = UInt8(0x30 + month / 10)
            buf[6] = UInt8(0x30 + month % 10)
            buf[7] = 0x2D
            buf[8] = UInt8(0x30 + day / 10)
            buf[9] = UInt8(0x30 + day % 10)
            return 10
        }
    }

    /// Formats this civil instant as `"YYYY-MM-DDTHH:MM:SSZ"`, returning `nil` at midnight UTC
    /// (`T00:00:00Z`) without allocating a string.
    var utcISO8601Instant: String? {
        var days = epochSeconds / 86_400
        var rem = Int(epochSeconds % 86_400)
        if rem < 0 {
            rem += 86_400
            days -= 1
        }
        if rem == 0 { return nil }
        let (year, month, day) = Self.civilFromDays(days)
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60
        return String(unsafeUninitializedCapacity: 20) { buf in
            buf[0] = UInt8(0x30 + (year / 1000) % 10)
            buf[1] = UInt8(0x30 + (year / 100) % 10)
            buf[2] = UInt8(0x30 + (year / 10) % 10)
            buf[3] = UInt8(0x30 + year % 10)
            buf[4] = 0x2D
            buf[5] = UInt8(0x30 + month / 10)
            buf[6] = UInt8(0x30 + month % 10)
            buf[7] = 0x2D
            buf[8] = UInt8(0x30 + day / 10)
            buf[9] = UInt8(0x30 + day % 10)
            buf[10] = 0x54
            buf[11] = UInt8(0x30 + hour / 10)
            buf[12] = UInt8(0x30 + hour % 10)
            buf[13] = 0x3A
            buf[14] = UInt8(0x30 + minute / 10)
            buf[15] = UInt8(0x30 + minute % 10)
            buf[16] = 0x3A
            buf[17] = UInt8(0x30 + second / 10)
            buf[18] = UInt8(0x30 + second % 10)
            buf[19] = 0x5A
            return 20
        }
    }

    static func fallbackDayFormatter() -> DateFormatter {
        let dict = Thread.current.threadDictionary
        let key = "cmux.UpdaterCivilTime.day"
        if let existing = dict[key] as? DateFormatter { return existing }
        let created = makeDayFormatter()
        dict[key] = created
        return created
    }

    private enum DayParseResult {
        case parsed(Int64)
        case invalid
        case fallback
    }

    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ daysSinceEpoch: Int64) -> (year: Int, month: Int, day: Int) {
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

    private static func parseUTCDayBytes(_ bytes: UnsafeBufferPointer<UInt8>) -> DayParseResult {
        let count = bytes.count
        if count == 0 { return .invalid }
        if count == 10 && bytes[4] == 0x2D && bytes[7] == 0x2D {
            guard let year = parse4Digits(bytes, 0),
                  let month = parse2Digits(bytes, 5),
                  let day = parse2Digits(bytes, 8)
            else {
                return .fallback
            }
            guard year >= 1583, (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day) else {
                return year >= 1583 ? .invalid : .fallback
            }
            return .parsed(daysFromCivil(year: year, month: month, day: day) * 86_400)
        }
        var hasDigit = false
        for i in 0..<count {
            let b = bytes[i]
            if b >= 0x30 && b <= 0x39 { hasDigit = true; break }
            if b >= 0x80 { return .fallback }
        }
        return hasDigit ? .fallback : .invalid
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
              let d2 = asciiDigit(bytes[offset + 2]), let d3 = asciiDigit(bytes[offset + 3])
        else { return nil }
        return d0 * 1000 + d1 * 100 + d2 * 10 + d3
    }
}

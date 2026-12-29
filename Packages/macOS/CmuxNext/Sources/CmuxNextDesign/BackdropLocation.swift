public import Foundation

/// Where the sun events and a dynamic wallpaper's sun positions are read for
/// (`appearance.backgroundLocation`): degrees north and east. Unset, the system time zone's city
/// from the tz database's `zone.tab`, so cmux never asks for the person's location.
public nonisolated struct BackdropLocation: Equatable, Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Reads `"LAT,LON"` (`"37.77,-122.42"`, spaces allowed); nil for anything else or a value
    /// outside -90...90, -180...180.
    public init?(text: String) {
        let utf8 = text.utf8
        guard let comma = utf8.firstIndex(of: 0x2C) else { return nil }
        let afterComma = utf8.index(after: comma)
        guard utf8[afterComma...].firstIndex(of: 0x2C) == nil else { return nil }
        let left = Self.trimWhitespaceSlice(text, start: utf8.startIndex, end: comma)
        let right = Self.trimWhitespaceSlice(text, start: afterComma, end: utf8.endIndex)
        guard let latitude = Double(left), let longitude = Double(right),
              latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        self.init(latitude: latitude, longitude: longitude)
    }

    @inline(__always)
    private static func trimWhitespaceSlice(_ text: String, start: String.UTF8View.Index, end: String.UTF8View.Index) -> Substring {
        let utf8 = text.utf8
        var s = start
        var e = end
        while s < e && (utf8[s] == 0x20 || utf8[s] == 0x09) { s = utf8.index(after: s) }
        while e > s {
            let prev = utf8.index(before: e)
            if utf8[prev] == 0x20 || utf8[prev] == 0x09 { e = prev } else { break }
        }
        if s < e && (utf8[s] >= 0x80 || utf8[utf8.index(before: e)] >= 0x80) {
            return Substring(text[s..<e].trimmingCharacters(in: .whitespaces))
        }
        return text[s..<e]
    }

    /// The tz database's table of time zones and their cities.
    public static let zoneTable = URL(fileURLWithPath: "/usr/share/zoneinfo/zone.tab")

    /// The coordinates of `timeZone`'s city in `zone.tab`. A zone the table does not list (UTC,
    /// an alias) stands on the equator at the longitude of its offset from GMT.
    public static func of(_ timeZone: TimeZone) -> BackdropLocation {
        if let city = zones[timeZone.identifier] { return city }
        return BackdropLocation(latitude: 0, longitude: Double(timeZone.secondsFromGMT()) / 240)
    }

    /// `zone.tab` read once per process, on first use (``prewarm()`` reads it off the main thread).
    private static let zones: [String: BackdropLocation] = {
        guard let text = try? String(contentsOf: zoneTable, encoding: .utf8) else { return [:] }
        return parseZoneTable(text)
    }()

    /// Reads ``zones`` on a background thread, so the first sun reading on the main thread finds it.
    public static func prewarm() {
        // task-owner: a one-shot read of a static table; nothing to cancel
        Task.detached(priority: .utility) { _ = Self.zones.count }
    }

    /// The rows of a `zone.tab`: `CC<TAB>±DDMM[SS]±DDDMM[SS]<TAB>Zone[<TAB>comment]`.
    static func parseZoneTable(_ text: String) -> [String: BackdropLocation] {
        var zones: [String: BackdropLocation] = [:]
        if text.utf8.count > 4096 { zones.reserveCapacity(450) }
        var copy = text
        copy.withUTF8 { buf in
            let count = buf.count
            var pos = 0
            while pos < count {
                if buf[pos] == 0x0A { pos &+= 1; continue }
                let lineStart = pos
                while pos < count && buf[pos] != 0x0A { pos &+= 1 }
                let lineEnd = pos
                if buf[lineStart] == 0x23 { continue } // '#'

                // Find first two tabs: fields[0] <TAB> fields[1] <TAB> fields[2] [<TAB> ...]
                var t1 = lineStart
                while t1 < lineEnd && buf[t1] != 0x09 { t1 &+= 1 }
                if t1 >= lineEnd { continue }
                let f1Start = t1 &+ 1
                var t2 = f1Start
                while t2 < lineEnd && buf[t2] != 0x09 { t2 &+= 1 }
                if t2 >= lineEnd { continue }
                let f2Start = t2 &+ 1
                var t3 = f2Start
                while t3 < lineEnd && buf[t3] != 0x09 { t3 &+= 1 }

                guard let location = parseCoordinatesUTF8(buf, start: f1Start, end: t2) else { continue }
                let zoneName = String(decoding: UnsafeBufferPointer(rebasing: buf[f2Start..<t3]), as: UTF8.self)
                zones[zoneName] = location
            }
        }
        return zones
    }

    /// ISO 6709 `±DDMM±DDDMM` or `±DDMMSS±DDDMMSS`.
    static func coordinates(_ text: String) -> BackdropLocation? {
        var copy = text
        return copy.withUTF8 { buf in
            parseCoordinatesUTF8(buf, start: 0, end: buf.count)
        }
    }

    private static func parseCoordinatesUTF8(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> BackdropLocation? {
        guard end &- start >= 2 else { return nil }
        let first = buf[start]
        guard first == 0x2B || first == 0x2D else { return nil }
        var split = start &+ 1
        while split < end {
            let b = buf[split]
            if b == 0x2B || b == 0x2D { break }
            split &+= 1
        }
        guard split < end else { return nil }
        guard let latitude = parseAngleUTF8(buf, start: start, end: split, degreeDigits: 2),
              let longitude = parseAngleUTF8(buf, start: split, end: end, degreeDigits: 3) else { return nil }
        return BackdropLocation(latitude: latitude, longitude: longitude)
    }

    private static func parseAngleUTF8(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, degreeDigits: Int) -> Double? {
        guard start < end else { return nil }
        let sign = buf[start]
        guard sign == 0x2B || sign == 0x2D else { return nil }
        let dStart = start &+ 1
        let dCount = end &- dStart
        guard dCount == degreeDigits &+ 2 || dCount == degreeDigits &+ 4 else { return nil }

        // Fast path: all ASCII digits (100% of valid ISO 6709 coordinates).
        var allDigits = true
        for i in dStart..<end {
            let b = buf[i]
            if b < 0x30 || b > 0x39 {
                if b >= 0x80 { return nil }
                allDigits = false
                break
            }
        }
        if allDigits {
            var deg = 0
            for i in dStart..<(dStart &+ degreeDigits) {
                deg = deg &* 10 &+ Int(buf[i] &- 0x30)
            }
            let minIdx = dStart &+ degreeDigits
            let minutes = Int(buf[minIdx] &- 0x30) &* 10 &+ Int(buf[minIdx &+ 1] &- 0x30)
            let seconds: Int
            if dCount > degreeDigits &+ 2 {
                let secIdx = minIdx &+ 2
                seconds = Int(buf[secIdx] &- 0x30) &* 10 &+ Int(buf[secIdx &+ 1] &- 0x30)
            } else {
                seconds = 0
            }
            let value = Double(deg) + Double(minutes) / 60 + Double(seconds) / 3_600
            return sign == 0x2D ? -value : value
        }

        // Exact fallback for unusual ASCII non-digit characters (e.g. decimal point).
        for i in dStart..<end where buf[i] >= 0x80 { return nil }
        let raw = String(decoding: UnsafeBufferPointer(rebasing: buf[dStart..<end]), as: UTF8.self)
        let idxDeg = raw.index(raw.startIndex, offsetBy: degreeDigits)
        let idxMin = raw.index(idxDeg, offsetBy: 2)
        guard let degrees = Double(raw[..<idxDeg]), let minutes = Double(raw[idxDeg..<idxMin]) else { return nil }
        let seconds = dCount > degreeDigits &+ 2 ? Double(raw[idxMin...]) ?? 0 : 0
        let value = degrees + minutes / 60 + seconds / 3_600
        return sign == 0x2D ? -value : value
    }
}

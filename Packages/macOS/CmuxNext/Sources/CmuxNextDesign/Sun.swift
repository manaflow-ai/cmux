public import Foundation
import CmuxNextDesignTokens

/// Where the sun is in the sky: degrees above the horizon (negative below it) and compass bearing
/// (north 0, east 90).
public nonisolated struct SunPosition: Equatable, Sendable, Codable {
    public let altitude: Double
    public let azimuth: Double

    public init(altitude: Double, azimuth: Double) {
        self.altitude = altitude
        self.azimuth = azimuth
    }

    /// The angle between two sky positions, in degrees (great-circle distance).
    public func angle(to other: SunPosition) -> Double {
        let (a1, a2) = (altitude * .pi / 180, other.altitude * .pi / 180)
        let delta = (azimuth - other.azimuth) * .pi / 180
        let cosine = sin(a1) * sin(a2) + cos(a1) * cos(a2) * cos(delta)
        return acos(min(max(cosine, -1), 1)) * 180 / .pi
    }
}

/// One local day's sun events; nil for an event that does not happen that day (polar day or night).
public nonisolated struct SunEvents: Equatable, Sendable {
    /// Civil dawn and dusk: the sun 6 degrees below the horizon.
    public let dawn: Date?
    public let sunrise: Date?
    public let noon: Date
    public let sunset: Date?
    public let dusk: Date?
}

nonisolated extension SunPosition {
    /// The sun's altitude below which a dynamic picture shows its dark frame (civil dusk).
    public static let darkAltitude = -6.0

    /// Whether the sun is at or below ``darkAltitude``.
    public var isDark: Bool { altitude <= Self.darkAltitude }
}

/// The sun's position and the day's events, from cmux-design-core's `wallpaper.sunPosition` and
/// `wallpaper.sunEvents` (the NOAA solar calculator equations, Meeus).
nonisolated extension BackdropLocation {
    /// The sun's position at `date` seen from here.
    public func sunPosition(at date: Date) -> SunPosition {
        DesignCore.value("wallpaper.sunPosition", SunAsk(location: .init(self), t: date.timeIntervalSince1970),
                         else: SunPosition(altitude: 90, azimuth: 180))
    }

    /// The sun events of the local day holding `date` in `calendar`'s time zone.
    public func sunEvents(on date: Date, calendar: Calendar) -> SunEvents {
        let ask = SunAsk(location: .init(self), t: date.timeIntervalSince1970, zone: .init(calendar.timeZone, around: date))
        let reply = DesignCore.value("wallpaper.sunEvents", ask, else: SunEventsReply(noon: date.timeIntervalSince1970))
        func date(_ t: Double?) -> Date? { t.map(Date.init(timeIntervalSince1970:)) }
        return SunEvents(dawn: date(reply.dawn), sunrise: date(reply.sunrise), noon: Date(timeIntervalSince1970: reply.noon),
                         sunset: date(reply.sunset), dusk: date(reply.dusk))
    }
}

/// The `{location, t, zone}` request of the sun ops.
private nonisolated struct SunAsk: Encodable {
    struct Location: Encodable {
        let latitude: Double
        let longitude: Double
        init(_ location: BackdropLocation) { (latitude, longitude) = (location.latitude, location.longitude) }
    }

    let location: Location
    let t: Double
    var zone: BackdropZone?
}

/// `wallpaper.sunEvents`' reply: Unix seconds.
private nonisolated struct SunEventsReply: Decodable {
    var dawn: Double?
    var sunrise: Double?
    var noon: Double
    var sunset: Double?
    var dusk: Double?
}

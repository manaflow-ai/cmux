public import Foundation
import CmuxNextDesignTokens

/// Where the sun events and a dynamic wallpaper's sun positions are read for
/// (`appearance.backgroundLocation`): degrees north and east. Unset, the system time zone's city
/// from the tz database's `zone.tab`, so cmux never asks for the person's location.
public nonisolated struct BackdropLocation: Equatable, Hashable, Sendable, Codable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Reads `"LAT,LON"` (`"37.77,-122.42"`, spaces allowed); nil for anything else or a value
    /// outside -90...90, -180...180.
    public init?(text: String) {
        guard let location = DesignCore.value("wallpaper.locationParse", ["text": text], as: BackdropLocation?.self, else: nil)
        else { return nil }
        self = location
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

    /// The rows of a `zone.tab`: `CC<TAB>±DDMM[SS]±DDDMM[SS]<TAB>Zone[<TAB>comment]` (`wallpaper.zoneTable`).
    static func parseZoneTable(_ text: String) -> [String: BackdropLocation] {
        DesignCore.value("wallpaper.zoneTable", ["text": text], else: [:])
    }

    /// ISO 6709 `±DDMM±DDDMM` or `±DDMMSS±DDDMMSS` (`wallpaper.locationCoordinates`).
    static func coordinates(_ text: String) -> BackdropLocation? {
        DesignCore.value("wallpaper.locationCoordinates", ["text": text], as: BackdropLocation?.self, else: nil)
    }
}

public import Foundation
import CmuxNextDesignTokens

/// A background that changes through the day (`appearance.backgroundSchedule`): each entry's
/// picture shows from its time until the next entry's. A time is a local clock time (`07:00`) or a
/// sun event with an optional offset (`sunset-30m`, `sunrise+1h`). Now's picture is the entry whose
/// time today is the latest at or before now; before the first, yesterday's last. A sun event that
/// does not happen on a day (polar day or night) is skipped that day. A clock time a spring-forward
/// gap skips fires at the first instant after the gap; one a fall-back repeats fires the first time.
public nonisolated struct BackdropTimeOfDay: Equatable, Sendable {
    /// When an entry starts.
    public enum When: Hashable, Sendable {
        /// Minutes after local midnight.
        case clock(minutes: Int)
        /// A sun event, moved by `offset` seconds.
        case sun(SunEvent, offset: TimeInterval)
    }

    public enum SunEvent: String, CaseIterable, Sendable {
        case dawn, sunrise, noon, sunset, dusk
    }

    /// The entries by when, each with its value (a background id).
    public let entries: [(when: When, value: String)]

    public init(entries: [(when: When, value: String)]) {
        // A stable order (by when, then value), so two readings of one object compare equal.
        self.entries = entries.sorted { ("\($0.when)", $0.value) < ("\($1.when)", $1.value) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entries.map { $0.when } == rhs.entries.map { $0.when } && lhs.entries.map { $0.value } == rhs.entries.map { $0.value }
    }

    /// Whether any entry needs the sun (and so a location).
    public var usesSun: Bool { entries.contains { if case .sun = $0.when { true } else { false } } }

    /// Reads one schedule key: `H:MM` or `HH:MM` (24 h), or `dawn` | `sunrise` | `noon` | `sunset` |
    /// `dusk` with an optional `+N` / `-N` offset in `m` or `h` (`sunset-30m`, `dusk+90m`, `sunrise+1h`), as written.
    /// cmux-design-core's `wallpaper.timeOfDayWhen`.
    public static func when(_ text: String) -> When? {
        DesignCore.value("wallpaper.timeOfDayWhen", ["text": text], as: When?.self, else: nil)
    }

    /// Reads a schedule object: every key must be a valid `when` and every value a string
    /// `isValue` accepts; nil otherwise.
    public static func parse(_ members: [String: String], isValue: (String) -> Bool) -> BackdropTimeOfDay? {
        var entries: [(when: When, value: String)] = []
        for (key, value) in members {
            guard let start = Self.when(key), isValue(value) else { return nil }
            entries.append((when: start, value: value))
        }
        return BackdropTimeOfDay(entries: entries)
    }

    /// The entry shown at `date` and when the next one starts (nil: none within a week), from
    /// cmux-design-core's `wallpaper.timeOfDayResolve` (occurrences over a week around `date`).
    public func resolve(at date: Date, location: BackdropLocation?, calendar: Calendar) -> (value: String?, next: Date?) {
        guard !entries.isEmpty else { return (nil, nil) }
        let ask = ResolveAsk(entries: entries.map { .init(when: $0.when, value: $0.value) }, t: date.timeIntervalSince1970,
                             location: location,
                             zone: BackdropZone(calendar.timeZone, around: date))
        let reply = DesignCore.value("wallpaper.timeOfDayResolve", ask, else: ResolveReply())
        return (reply.value, reply.next.map(Date.init(timeIntervalSince1970:)))
    }
}

/// `When` as the crate writes it: `{"kind": "clock", "minutes"}` or `{"kind": "sun", "event", "offset"}`.
nonisolated extension BackdropTimeOfDay.When: Codable {
    private enum Key: String, CodingKey { case kind, minutes, event, offset }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "clock": self = .clock(minutes: try c.decode(Int.self, forKey: .minutes))
        case "sun":
            guard let event = BackdropTimeOfDay.SunEvent(rawValue: try c.decode(String.self, forKey: .event)) else {
                throw DecodingError.dataCorruptedError(forKey: .event, in: c, debugDescription: "unknown sun event")
            }
            self = .sun(event, offset: try c.decode(Double.self, forKey: .offset))
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown kind \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .clock(let minutes): try c.encode("clock", forKey: .kind); try c.encode(minutes, forKey: .minutes)
        case .sun(let event, let offset):
            try c.encode("sun", forKey: .kind); try c.encode(event.rawValue, forKey: .event); try c.encode(offset, forKey: .offset)
        }
    }
}

/// `wallpaper.timeOfDayResolve`'s request.
private nonisolated struct ResolveAsk: Encodable {
    struct Entry: Encodable { let when: BackdropTimeOfDay.When; let value: String }
    let entries: [Entry]
    let t: Double
    let location: BackdropLocation?
    let zone: BackdropZone
}

/// `wallpaper.timeOfDayResolve`'s reply: the value shown and the next change, in Unix seconds.
private nonisolated struct ResolveReply: Decodable {
    var value: String?
    var next: Double?
}

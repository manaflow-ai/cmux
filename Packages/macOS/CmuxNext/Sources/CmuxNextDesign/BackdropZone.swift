public import Foundation

/// A `TimeZone` as cmux-design-core's wallpaper ops take it (`wallpaper/zone.rs`): the offset in
/// force a week before `date`, then each offset change up to a week after it. The crate reads no
/// tz database, so every calendar step it takes around `date` is done on this table.
public nonisolated struct BackdropZone: Encodable, Equatable, Sendable {
    public struct Transition: Encodable, Equatable, Sendable {
        public let at: Double
        public let offset: Int
    }

    public let offset: Int
    public let transitions: [Transition]

    public init(_ zone: TimeZone, around date: Date, days: Double = 7) {
        let start = date.addingTimeInterval(-days * 86_400), end = date.addingTimeInterval(days * 86_400)
        offset = zone.secondsFromGMT(for: start)
        var transitions: [Transition] = []
        var cursor = start
        while let next = zone.nextDaylightSavingTimeTransition(after: cursor), next <= end {
            transitions.append(Transition(at: next.timeIntervalSince1970, offset: zone.secondsFromGMT(for: next)))
            cursor = next
        }
        self.transitions = transitions
    }
}

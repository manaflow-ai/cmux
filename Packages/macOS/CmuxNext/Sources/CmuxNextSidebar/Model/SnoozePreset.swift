public import Foundation

/// What a snooze choice resolves to on the wire and in local optimistic state.
public nonisolated enum SnoozeTarget: Hashable, Sendable {
    case until(Date)
    case untilNeeded

    public var untilDate: Date? {
        switch self {
        case .until(let date): date
        case .untilNeeded: nil
        }
    }

    public var isUntilNeeded: Bool {
        if case .untilNeeded = self { return true }
        return false
    }
}

/// The preset snooze choices shown in hover menus, context menus, and the command palette.
public nonisolated enum SnoozeChoice: Hashable, Sendable {
    case oneHour
    case tonight
    case tomorrow
    case nextWeek
    case untilNeeded
    case custom(Date)

    /// The menu presets visible at `now`. Omits `tonight` once 18:00 local has passed so every menu item
    /// represents a distinct future target.
    public static func menuChoices(now: Date = Date(), calendar: Calendar = .current) -> [SnoozeChoice] {
        var choices: [SnoozeChoice] = [.oneHour]
        if let sixPM = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now), sixPM > now {
            choices.append(.tonight)
        }
        choices.append(contentsOf: [.tomorrow, .nextWeek, .untilNeeded])
        return choices
    }

    /// Resolves this choice to a concrete deadline or `.untilNeeded` in `calendar`.
    public func resolve(now: Date = Date(), calendar: Calendar = .current) -> SnoozeTarget {
        switch self {
        case .oneHour:
            return .until(now.addingTimeInterval(60 * 60))
        case .tonight:
            if let todaySix = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now), todaySix > now {
                return .until(todaySix)
            }
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(24 * 60 * 60)
            let tomorrowSix = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: tomorrow) ?? tomorrow
            return .until(tomorrowSix)
        case .tomorrow:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(24 * 60 * 60)
            let nineAM = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
            return .until(nineAM)
        case .nextWeek:
            // Next Monday at 09:00 local; on a Monday, jumps +7 days to the following Monday.
            let weekday = calendar.component(.weekday, from: now) // 1 = Sun, 2 = Mon, ...
            let daysUntilMonday = (9 - weekday) % 7
            let offset = daysUntilMonday == 0 ? 7 : daysUntilMonday
            let monday = calendar.date(byAdding: .day, value: offset, to: now) ?? now.addingTimeInterval(Double(offset) * 24 * 60 * 60)
            let nineAM = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: monday) ?? monday
            return .until(nineAM)
        case .untilNeeded:
            return .untilNeeded
        case .custom(let date):
            return .until(date)
        }
    }
}

@MainActor
public extension SnoozeChoice {
    /// Menu label for this preset (localized in `Strings+Priority.swift`).
    var menuTitle: String {
        switch self {
        case .oneHour: Strings.snoozeInOneHour
        case .tonight: Strings.snoozeTonight
        case .tomorrow: Strings.snoozeTomorrow
        case .nextWeek: Strings.snoozeNextWeek
        case .untilNeeded: Strings.snoozeUntilNeeded
        case .custom: Strings.snoozeCustom
        }
    }

    /// Public label for the "Custom…" menu entry across modules.
    static var customMenuTitle: String { Strings.snoozeCustom }

    /// Short time hint beside a preset menu item (e.g. `"6:00 PM"`, `"Mon 9:00 AM"`), nil for `untilNeeded`.
    func menuHint(now: Date = Date(), calendar: Calendar = .current) -> String? {
        switch resolve(now: now, calendar: calendar) {
        case .untilNeeded: return nil
        case .until(let date):
            return Self.compactWakeLabel(until: date, untilNeeded: false, now: now, calendar: calendar)
        }
    }

    /// Compact, tabular-friendly wake label for a Snoozed row or preset hint:
    /// `"Until needed"`, `"45m"`, `"6:00 PM"`, `"Tom 9 AM"`, `"Mon 9 AM"`, or `"Dec 14"`.
    static func compactWakeLabel(until: Date?, untilNeeded: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        if untilNeeded { return Strings.snoozeUntilNeededShort }
        guard let until else { return Strings.snoozeUntilNeededShort }
        let remaining = until.timeIntervalSince(now)
        if remaining <= 0 { return Strings.snoozeWakingNow }
        if remaining < 60 { return "<1m" }
        if remaining < 60 * 60 {
            return "\(Int((remaining / 60).rounded(.up)))m"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = calendar.locale ?? .autoupdatingCurrent
        if calendar.isDate(until, inSameDayAs: now) {
            formatter.dateFormat = "h:mm a"
            return formatter.string(from: until)
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(until, inSameDayAs: tomorrow) {
            formatter.dateFormat = "h a"
            return "\(Strings.snoozeTomorrowShort) \(formatter.string(from: until))"
        }
        if remaining < 7 * 24 * 60 * 60 {
            formatter.dateFormat = "EEE h a"
            return formatter.string(from: until)
        }
        formatter.dateFormat = "MMM d"
        return formatter.string(from: until)
    }
}

/// Objective-C box for passing a `SnoozeChoice` through `NSMenuItem.representedObject`.
public final class SnoozeChoiceBox: NSObject {
    public let choice: SnoozeChoice
    public init(_ choice: SnoozeChoice) { self.choice = choice }
}

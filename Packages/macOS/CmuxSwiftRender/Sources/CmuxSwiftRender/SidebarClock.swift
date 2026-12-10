import Foundation

/// Clock data is produced by the renderer without projecting workspace state.
public enum SidebarClock {
    public static func value(now: Date = Date(), calendar: Calendar = .current) -> SwiftValue {
        let components = calendar.dateComponents([.hour, .minute, .second, .weekday], from: now)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0
        return .object([
            "time": .string(String(format: "%02d:%02d:%02d", hour, minute, second)),
            "hour": .int(hour),
            "minute": .int(minute),
            "second": .int(second),
            "weekday": .int(components.weekday ?? 0),
            "epoch": .int(Int(now.timeIntervalSince1970)),
        ])
    }
}

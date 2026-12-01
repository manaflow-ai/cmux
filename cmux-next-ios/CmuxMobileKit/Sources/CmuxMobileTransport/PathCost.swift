import Foundation

/// What the device's current route costs, from `NWPath.isExpensive` (cellular, a
/// personal hotspot) and `NWPath.isConstrained` (Low Data Mode). `NetworkPathMonitor`
/// writes it on every path update; retry loops read it to space out work that
/// spends data while nobody is looking (Leo, 2026-11-30: "i saw that my cellular
/// data had like 40gb of the cmux internal thing").
public enum PathCost: Int, Sendable, Equatable {
    case free = 0
    case expensive = 1
    case constrained = 2

    /// Low Data Mode wins over expensive: the person asked for less.
    public static func of(expensive: Bool, constrained: Bool) -> PathCost {
        if constrained { return .constrained }
        return expensive ? .expensive : .free
    }

    /// The last path update's cost (`.free` before the first one).
    public static var current: PathCost {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }

    private static let box = PathCostBox()
}

private final class PathCostBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PathCost = .free

    func withLock<T>(_ body: (inout PathCost) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

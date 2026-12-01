/// How a pulsing status indicator fades (`appearance.statusIndicator.pulse`).
/// Smooth is today's eased fade; a look sets stepped to hold, dim in even
/// steps, hold and brighten again, as its reference app's working pulse does.
public nonisolated enum StatusIndicatorPulse: String, Hashable, Sendable, CaseIterable {
    /// An eased fade between full and the low opacity (the default).
    case smooth
    /// Holds full, falls to half in 6 even steps, holds, and rises in 6 steps, over 2 s.
    case stepped
}

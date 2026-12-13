public import CmuxNextDesignTokens
@_exported public import CmuxNextHostPressure

/// What Debug Settings shows instead of the host's real level (captures, design review).
public nonisolated enum HostPressureForce: String, Sendable, CaseIterable, TunableChoice {
    case off, warning, critical

    public var tunableTitle: String {
        switch self {
        case .off: "Off (the host's real level)"
        case .warning: "Warning"
        case .critical: "Critical"
        }
    }

    public var level: HostPressureLevel? {
        switch self {
        case .off: nil
        case .warning: .warning
        case .critical: .critical
        }
    }
}

/// The indicator's look (design versions for the gallery; `gauge` is the default).
public nonisolated enum HostPressureIndicatorStyle: String, Sendable, CaseIterable, TunableChoice {
    case gauge, triangle, load

    public var tunableTitle: String {
        switch self {
        case .gauge: "Gauge, a triangle at critical"
        case .triangle: "Triangle at both levels"
        case .load: "Gauge with the load against its limit"
        }
    }
}

/// The popover's pressure gauges (RFD 0182 B10): off (the default) or one of three design versions.
public nonisolated enum HostPressureGaugeStyle: String, Sendable, CaseIterable, TunableChoice {
    case off, bars, meters, compact

    public var tunableTitle: String {
        switch self {
        case .off: "Off"
        case .bars: "Bars with their numbers"
        case .meters: "Segmented meters"
        case .compact: "Compact chips"
        }
    }
}

/// Debug Settings of the host pressure indicator (DEV and NIGHTLY; Release and RC never activate
/// the store, so they keep the defaults). English developer text, as every Debug Settings section.
public nonisolated struct HostPressureTunables {
    public nonisolated init() {}
    public static let section = TunableSection(id: "hostPressure", title: "Host Pressure", symbol: "gauge.with.dots.needle.67percent", order: 50)

    /// Off (the default; Lawrence 2026-11-02: "get rid of host-pressure warning by default, can be enabled
    /// in cmd shift p tho"): no service, no timer, no reads. On (Debug Settings, or the palette's Show Host
    /// Pressure Warning, `hostPressure.showWarning`): each seen window subscribes; one monitor reads on events (a window coming into sight, memory pressure), never on a timer.
    public static let enabled = Tunable<Bool>.toggle(
        "hostPressure.enabled", section, "Show the host pressure indicator",
        help: "Off by default; the palette's Show Host Pressure Warning turns it on. On: a still gauge after the toolbar band when this Mac is busy or overloaded, with a popover of the load, acpmux's reasons and its busiest sessions. It reads the host every 15 seconds only while a window can be seen. Off: no indicator, no timer and no reads.",
        default: false, code: "HostPressureTunables.enabled")

    public static let force = Tunable<HostPressureForce>.choice(
        "hostPressure.force", section, "Force level",
        help: "With the indicator on, shows it at this level with sample numbers (at critical: load 146 on 12 performance cores, memory pressure warn, swap growing), whatever the host is at. Off follows the host.",
        default: .off, code: "HostPressureTunables.force")

    public static let style = Tunable<HostPressureIndicatorStyle>.choice(
        "hostPressure.style", section, "Indicator look",
        help: "The top-row indicator's design version: a gauge (a triangle at critical; the default), a triangle at both levels, or the gauge with the load against its limit (9.6 / 12).",
        default: .gauge, code: "HostPressureTunables.style")

    /// The critical banner, a new dev surface: off by default (cmux#22662), and inert while off.
    public static let banner = Tunable<Bool>.toggle(
        "hostPressure.banner", section, "Critical banner",
        help: "Off by default. With the indicator on, at critical a banner names acpmux's reasons and offers Show Details. Off: the indicator only.",
        default: false, code: "HostPressureTunables.banner")

    /// The pressure gauges, a new dev surface: off by default, and inert while off.
    public static let gauges = Tunable<HostPressureGaugeStyle>.choice(
        "hostPressure.gauges", section, "Pressure gauges",
        help: "Off by default. With the indicator on, the popover shows one gauge per pressure the host reports (CPU, memory, and tokens, cache and Mac slots where acpmux has a reading), as bars, segmented meters or compact chips. Off: no gauges.",
        default: .off, code: "HostPressureTunables.gauges")

    public static var all: [TunableDescriptor] {
        [enabled.descriptor, force.descriptor, style.descriptor, banner.descriptor, gauges.descriptor]
    }
}

/// The popover's pressure gauges (RFD 0182 B10): off (the default) or one of three design versions.
public nonisolated enum HostPressureGaugeStyle: String, Sendable, CaseIterable {
    case off, bars, meters, compact
}

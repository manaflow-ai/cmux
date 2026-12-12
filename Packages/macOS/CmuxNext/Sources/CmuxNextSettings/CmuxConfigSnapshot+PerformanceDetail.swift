extension CmuxConfigSnapshot {
    /// `diagnostics.performanceDetail` (``PerformanceDetailSetting``).
    public var performanceDetail: Bool { PerformanceDetailSetting().value(in: root) }
}

public nonisolated struct SettingChoice: Sendable, Hashable {
    public let value: String
    public let title: String
    /// The string catalog key of `title`; nil for a product name.
    public let titleKey: String?
    /// What the choice does, shown as the row's summary while it is set (`sidebar.minimalMode`: which parts
    /// of the sidebar hide); nil shows the row's own summary.
    public let summary: String?
    /// The string catalog key of `summary`.
    public let summaryKey: String?

    public init(_ value: String, _ title: String) {
        self.value = value
        self.title = title
        self.titleKey = nil
        self.summary = nil
        self.summaryKey = nil
    }

    /// A choice whose title (and summary) come from the string catalog.
    public init(_ value: String, _ title: SettingText, summary: SettingText? = nil) {
        self.value = value
        self.title = title.text
        self.titleKey = title.key
        self.summary = summary?.text
        self.summaryKey = summary?.key
    }
}

public nonisolated struct SettingNumber: Sendable, Hashable {
    /// `fraction` is a proportion (0.5) shown as a percentage. `count` and
    /// `days` are whole numbers edited with a stepper.
    public enum Unit: Sendable, Hashable { case points, milliseconds, seconds, minutes, days, count, fraction }

    public let range: ClosedRange<Double>
    public let step: Double
    public let unit: Unit
    /// Where the control sits while the key is absent and the default is
    /// derived (`defaultValue` nil).
    public let placeholder: Double

    public init(_ range: ClosedRange<Double>, step: Double, unit: Unit, placeholder: Double? = nil) {
        self.range = range
        self.step = step
        self.unit = unit
        self.placeholder = placeholder ?? range.lowerBound
    }
}

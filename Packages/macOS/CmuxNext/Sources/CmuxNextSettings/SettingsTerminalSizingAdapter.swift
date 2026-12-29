public import CmuxNextCompat

/// Bridges ``SettingsController`` to ``TerminalSizingSettings`` without coupling
/// `CmuxNextTerminalSharing` to `CmuxNextSettings` or extending ``SettingsController``.
@MainActor
public struct SettingsTerminalSizingAdapter: TerminalSizingSettings {
    private let settings: SettingsController

    public init(_ settings: SettingsController) {
        self.settings = settings
    }

    public var modes: [TerminalSizingMode] {
        guard case .choice(let choices)? = SettingsSchema.descriptor(for: MobileSettings.terminalSizingPath)?.kind else { return [] }
        return choices.map { TerminalSizingMode(value: $0.value, title: $0.title) }
    }

    public var mode: String { settings.snapshot.mobile.terminalSizing.rawValue }
    public var order: [String] { settings.snapshot.mobile.terminalSizingOrder }

    public func write(mode: String?, order: [String]?) async throws {
        var writes: [(path: [String], value: JSONValue?)] = []
        if let order { writes.append((MobileSettings.terminalSizingOrderPath, .array(order.map(JSONValue.string)))) }
        if let mode { writes.append((MobileSettings.terminalSizingPath, .string(mode))) }
        try await settings.setSettings(writes, by: SettingWriter.currentRun())
    }
}

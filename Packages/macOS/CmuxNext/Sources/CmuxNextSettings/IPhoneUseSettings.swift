/// `iphoneUse.*` in cmux.json: what agents may do with the iPhones and simulators on this Mac
/// through cmux iPhone Use (plans/cmux-next/iphone-use.md).
///
/// - `mode` (`approvedPhones` by default): off, ask every time, approved phones or full access.
///   Under approved phones a simulator is always approved and a real phone asks once; the policy
///   itself is Rust (cmux-phone-core `iphone_use_decide`), which takes `mode.rawValue`.
///
/// Like `computerUse.*`, the mode is the person's alone: agent policy `userOnly`, and only the
/// person's own click or key changes it (``ComputerUseSettings/isPersonOnly(_:)``).
public nonisolated struct IPhoneUseSettings: Sendable, Equatable {
    // The row is in the Computer Use list of schemas/settings/source/machines.json, so its path and
    // default are ComputerUseSettings' (`iphoneUseModePath`, `iphoneUseModeDefault`) and the enum
    // (`IPhoneUseMode`) is generated beside them (SettingsSchema+Machines*.generated.swift).
    public static var modePath: [String] { ComputerUseSettings.iphoneUseModePath }
    public var mode = ComputerUseSettings.iphoneUseModeDefault

    public init() {}

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["iphoneUse"], diagnostics: &diagnostics) else { return settings }
        if let value = reader.choice("mode", IPhoneUseMode.self) { settings.mode = value }
        diagnostics = reader.diagnostics
        return settings
    }
}

/// `iphoneUse.*` in cmux.json: what agents may do with the iPhones and simulators on this Mac
/// through cmux iPhone Use (plans/cmux-next/iphone-use.md).
///
/// - `mode` (`approvedPhones` by default): off, ask every time, approved phones or full access.
///   Under approved phones a simulator is always approved and a real phone asks once; the policy
///   itself is Rust (cmux-phone-core `iphone_use_decide`), which takes `mode.rawValue`.
/// - `driver` (`auto` by default): which driver drives a real iPhone when an agent names none: the first
///   ready one (xctest, bluetooth, mirroring), or one the person picked. Rust (cmux-phone-core
///   `iphone_use_driver_order`) takes `driver.rawValue`; an agent's own `driver` argument still wins.
///
/// Like `computerUse.*`, the mode is the person's alone: agent policy `userOnly`, and only the
/// person's own click or key changes it (``ComputerUseSettings/isPersonOnly(_:)``).
public nonisolated struct IPhoneUseSettings: Sendable, Equatable {
    // The row is in the Computer Use list of schemas/settings/source/machines.json, so its path and
    // default are ComputerUseSettings' (`iphoneUseModePath`, `iphoneUseModeDefault`) and the enum
    // (`IPhoneUseMode`) is generated beside them (SettingsSchema+Machines*.generated.swift).
    public static var modePath: [String] { ComputerUseSettings.iphoneUseModePath }
    public var mode = ComputerUseSettings.iphoneUseModeDefault
    public static var driverPath: [String] { ComputerUseSettings.iphoneUseDriverPath }
    public var driver = ComputerUseSettings.iphoneUseDriverDefault

    public init() {}

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["iphoneUse"], diagnostics: &diagnostics) else { return settings }
        if let value = reader.choice("mode", IPhoneUseMode.self) { settings.mode = value }
        if let value = reader.choice("driver", IPhoneUseDriver.self) { settings.driver = value }
        diagnostics = reader.diagnostics
        return settings
    }
}

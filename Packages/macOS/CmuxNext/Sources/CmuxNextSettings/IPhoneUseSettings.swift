/// `iphoneUse.*` in cmux.json: what agents may do with the iPhones and simulators on this Mac
/// through cmux iPhone Use (plans/cmux-next/iphone-use.md).
///
/// - `mode` (`approvedPhones` by default): off, ask every time, approved phones or full access.
///   Under approved phones a simulator is always approved and a real phone asks once; the policy
///   itself is Rust (cmux-phone-core `iphone_use_decide`), which takes `mode.rawValue`.
/// - `driver` (`bluetooth` by default): which driver drives a real iPhone when an agent names none. Bluetooth is
///   iPhone Use's way; `auto` (the first ready of bluetooth, xctest, mirroring), xctest and mirroring are for
///   development, kept off the Settings page. Rust (cmux-phone-core
///   `iphone_use_driver_order`) takes `driver.rawValue`; an agent's own `driver` argument still wins.
///
/// Like `computerUse.*`, the mode is the person's alone: agent policy `userOnly`, and only the
/// person's own click or key changes it (``ComputerUseSettings/isPersonOnly(_:)``).
public nonisolated struct IPhoneUseSettings: Sendable, Equatable {
    // The rows are the iPhone Use list of schemas/settings/source/machines.json (its own Settings page, beside
    // Computer Use), so the paths, defaults and enums are generated on this type (SettingsSchema+Machines*.generated.swift).
    public static var modePath: [String] { iphoneUseModePath }
    public var mode = Self.iphoneUseModeDefault
    public static var driverPath: [String] { iphoneUseDriverPath }
    public var driver = Self.iphoneUseDriverDefault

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

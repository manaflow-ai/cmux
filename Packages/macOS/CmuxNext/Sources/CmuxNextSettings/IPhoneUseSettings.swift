/// `iphoneUse.*` in cmux.json: what agents may do with the real iPhones connected to this Mac
/// through cmux iPhone Use (plans/cmux-next/iphone-use.md).
///
/// - `mode` (`approvedPhones` by default): off, ask every time, approved phones or full access.
///   Under approved phones each iPhone asks once (simulators are Computer Use's; the policy still
///   lets one through without asking, for scripts that name it); the policy
///   itself is Rust (cmux-phone-core `iphone_use_decide`), which takes `mode.rawValue`.
///
/// - `connection` (`automatic` by default): how cmux reaches a real iPhone, Cable (USB, through Xcode) or
///   Bluetooth. One value for the Mac: Automatic already decides per phone from that phone's Cable checks
///   (cmux-phone-core `connection::choose`, which takes `connection.rawValue`).
///
/// Like `computerUse.*`, the mode and the connection is the person's alone: agent policy `userOnly`, and only the
/// person's own click or key changes it (``ComputerUseSettings/isPersonOnly(_:)``).
public nonisolated struct IPhoneUseSettings: Sendable, Equatable {
    // The rows are the iPhone Use list of schemas/settings/source/machines.json (its own Settings page, beside
    // Computer Use), so the paths, defaults and enums are generated on this type (SettingsSchema+Machines*.generated.swift).
    public static var modePath: [String] { iphoneUseModePath }
    public var mode = Self.iphoneUseModeDefault
    public static var connectionPath: [String] { iphoneUseConnectionPath }
    public var connection = Self.iphoneUseConnectionDefault

    public init() {}

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["iphoneUse"], diagnostics: &diagnostics) else { return settings }
        if let value = reader.choice("mode", IPhoneUseMode.self) { settings.mode = value }
        if let value = reader.choice("connection", IPhoneUseConnection.self) { settings.connection = value }
        diagnostics = reader.diagnostics
        return settings
    }
}

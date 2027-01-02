import Foundation

/// Who manages a settings key (spec/enterprise.md 4.4): the device's MDM
/// profile, or the policy of the device's managing team.
public nonisolated enum ManagedSource: Sendable, Hashable {
    case device
    case team(String)
}

/// Values an administrator set for cmux, read from the managed preference
/// domain. Keys that start with a lowercase letter are cmux.json key paths
/// (`appearance.borders`); keys that start with an uppercase letter are
/// policy keys that are not user settings (`EnrollmentToken`,
/// `DisabledFeatures`, ...). Forced values override the user's file;
/// recommended (non-forced) values only replace the product default. Any
/// local user can write non-forced values (`defaults write`), so policy keys
/// are read from forced values only.
public nonisolated struct ManagedPreferences: Sendable, Equatable {
    public var forced: [String: JSONValue]
    public var recommended: [String: JSONValue]

    public init(forced: [String: JSONValue] = [:], recommended: [String: JSONValue] = [:]) {
        self.forced = forced
        self.recommended = recommended
    }

    public static let empty = ManagedPreferences()

    /// The managed preference domain every channel (stable, NIGHTLY, DEV)
    /// reads. Not a bundle id, so the app's own `UserDefaults` never mix in;
    /// non-forced values there act only as defaults (a user could write them).
    public static let domain = "com.manaflow.cmux"
    /// Classic cmux's domain: only the forced ``classicKeys`` are read, so a profile
    /// written for it keeps its locks after the update to 2.0 (cmux#86216).
    public static let legacyDomain = "com.cmuxterm.app"
    /// DEV and test builds read this plist instead of the domain.
    public static let fileOverrideKey = "CMUX_NEXT_MANAGED_PREFS_FILE"

    /// Policy keys that are not cmux.json settings (docs/mdm/managed-preferences.md).
    public static let policyKeys: [ManagedPolicyKey] = [
        ManagedPolicyKey("EnrollmentToken", type: .string,
                         help: "Team enrollment token from the cmux dashboard. Signed-in users in a verified domain of the team join it; the token alone never grants membership."),
        ManagedPolicyKey("ManagedTeam", type: .string, help: "Team id (team_...) that manages this device."),
        ManagedPolicyKey("RestrictToManagedTeam", type: .boolean, help: "Refuse sign-in to any team other than ManagedTeam on this device."),
        ManagedPolicyKey("DisabledFeatures", type: .stringArray(["computerUse", "browserAutomation", "mcp", "cloud", "apps", "remoteHosts"]),
                         help: "Features to turn off: their UI, actions and host operations are removed."),
        ManagedPolicyKey("UpdateChannel", type: .choice(["stable", "nightly"]), help: "Update channel this device follows."),
        ManagedPolicyKey("MinimumVersion", type: .string, help: "Oldest cmux version allowed to sign in, for example 1.2.0."),
        ManagedPolicyKey("AllowedSignInMethods", type: .stringArray(["sso", "password", "oauth"]), help: "Sign-in methods the app offers."),
        ManagedPolicyKey("DisableAutoUpdate", type: .boolean, help: "Turn off automatic updates (also honored in the legacy com.cmuxterm.app domain)."),
        ManagedPolicyKey("DisableTelemetry", type: .boolean, help: "Turn off anonymous telemetry, crash reports included, whatever the user chose (also honored in the legacy com.cmuxterm.app domain)."),
        ManagedPolicyKey("ComputerUseActsAsPerson", type: .boolean,
                         help: "Computer use can act as me: clicks and key presses computer use makes in a chat count as the person's for Send, Retry and Approve, and nothing else. Off by default. Honored only as a forced value from an installed profile; the person can still turn it off until cmux restarts, and every action it lets through is logged."),
        ManagedPolicyKey("HelpersAllowedSources", type: .choice(["any", "developerID"]),
                         help: "Force which code-signing sources may run as helpers. developerID requires a Developer ID signature and sealed code."),
        ManagedPolicyKey("BrowserURLAllowlist", type: .stringArray([]),
                         help: "Hosts a browser tab may open: example.com, *.example.com (its subdomains only) or https://example.com:8443. An empty list allows no website. Local servers and files stay available unless the two keys below turn them off. URLBlocklist still applies."),
        ManagedPolicyKey("BrowserAllowLocalhost", type: .boolean,
                         help: "false blocks localhost and loopback addresses in browser tabs, even one BrowserURLAllowlist names."),
        ManagedPolicyKey("BrowserAllowLocalFiles", type: .boolean,
                         help: "false blocks local files in browser tabs."),
        ManagedPolicyKey("DisableTLSTrustBypass", type: .boolean,
                         help: "Offer no way past a certificate warning in browser tabs, and honor no earlier choice to proceed."),
        ManagedPolicyKey("DisableFileTransfer", type: .boolean,
                         help: "Refuse files cmux would copy between this Mac and another machine or phone."),
        ManagedPolicyKey("DisableDeviceDiscovery", type: .boolean,
                         help: "Do not list the other computers on this Mac's private network as machines to add. A machine added by its address still works."),
        ManagedPolicyKey("DisableAICredentialUpload", type: .boolean,
                         help: "Refuse saving this Mac's AI provider keys and sign-ins to cmux."),
        ManagedPolicyKey("SocketControlMode", type: .choice(["off", "cmuxOnly"]),
                         help: "Force who may use the automation socket: off, or cmuxOnly for processes cmux started. Any other forced value means off."),
    ]

    /// Whether `key` names a cmux.json setting (as opposed to a policy key).
    public static func isSettingKey(_ key: String) -> Bool {
        SettingsRust.answer("managed.is_setting_key", ["key": .string(key)])["valid"]?.boolValue ?? false
    }

    /// The forced value of `key` as JSON. A policy key whose value has no JSON form (`<data>`, `<date>`) keeps a
    /// null: the administrator did force it, and a policy that closes on a value of the wrong type
    /// (`BrowserURLAllowlist`, `DisabledFeatures`, `SocketControlMode`) must see one.
    static func forcedJSON(_ key: String, fromPropertyList value: Any) -> JSONValue? {
        if let json = json(fromPropertyList: value) { return json }
        let isPolicy = key != "Recommended" && key.first.map { ("A"..."Z").contains($0) } == true
        guard isPolicy else { return nil }
        return .some(.null)
    }

    /// Converts a property list value (CFPreferences or a plist file) to JSON.
    /// Dates and data have no cmux.json form and are dropped.
    public static func json(fromPropertyList value: Any) -> JSONValue? {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            return .array(array.compactMap { json(fromPropertyList: $0) })
        case let dictionary as [String: Any]:
            return .object(dictionary.compactMapValues { json(fromPropertyList: $0) })
        default:
            return nil
        }
    }
}

/// Reads the managed preferences. Implementations must be cheap enough to
/// call on every settings load and must not block on the network.
public protocol ManagedPreferenceReader: Sendable {
    func read() -> ManagedPreferences
}

public extension ManagedSource {
    /// The managed source as the Settings page reads it (`managed` of a row or of its snapshot).
    nonisolated var pageInfo: JSONValue {
        switch self {
        case .device: ["source": "device", "reason": "device", "team": .null]
        case .team(let name): ["source": "team", "reason": "team", "team": name.isEmpty ? .null : .string(name)]
        }
    }
}

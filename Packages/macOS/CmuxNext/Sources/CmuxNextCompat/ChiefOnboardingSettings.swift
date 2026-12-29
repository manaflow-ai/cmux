/// Chief's turn permission mode (`chief.permissionMode`).
public nonisolated enum ChiefPermissionMode: String, CaseIterable, Hashable, Sendable {
    /// Bypass (the default): Chief runs each command without asking.
    case bypass = "bypassPermissions"
    /// Auto: a safety check approves or refuses each command.
    case auto
    /// Manual: Chief stops at each change that would need approval.
    case manual = "default"

    /// The mode with no `chief.permissionMode` in the settings.
    public static let `default` = ChiefPermissionMode.bypass
}

/// The settings Meet Chief reads and writes (``ChiefOnboarding``): what Chief may do on this Mac, and whether it
/// routes its subagents to the best agent.
///
/// The app conforms with its settings (each write is the person's own, as Settings makes it); tests pass a fake.
/// The properties are read inside observation, so an observable conformer wakes the card when a setting changes
/// elsewhere (Settings, `cmux settings set`, cmux-next.json).
@MainActor
public protocol ChiefOnboardingSettings: AnyObject {
    /// The permission mode in effect now (`chief.permissionMode`).
    var mode: ChiefPermissionMode { get }
    /// Whether an administrator (MDM or the team policy) sets the mode, so the person cannot change it here.
    var modeManaged: Bool { get }
    /// Writes `mode` as the person's pick.
    /// - Throws: The settings write's error (a managed key, a file that could not be written).
    func setMode(_ mode: ChiefPermissionMode) async throws

    /// Whether Chief routes each subagent to the agent best at its task (`chief.autoRouteSubagents`).
    var autoRouteSubagents: Bool { get }
    /// Writes `on` as the person's pick.
    /// - Throws: The settings write's error.
    func setAutoRouteSubagents(_ on: Bool) async throws

    /// Localized display titles for each permission mode (`chief.permissionMode`'s choices in Settings).
    var modeTitles: [ChiefPermissionMode: String] { get }
}

public extension ChiefOnboardingSettings {
    var modeTitles: [ChiefPermissionMode: String] { [:] }
}

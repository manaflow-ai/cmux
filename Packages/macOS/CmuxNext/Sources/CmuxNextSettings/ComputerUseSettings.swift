public import Foundation

/// How much agents may do with the apps on this Mac (`computerUse.mode`). The raw values are the
/// cmux Computer Use engine's (`cmux_computer_use::policy::Mode`).
public nonisolated enum ComputerUseMode: String, Sendable, Hashable, CaseIterable {
    /// No agent sees or uses any app.
    case off
    /// Screenshots and reading app contents; no clicks or typing.
    case lookOnly
    /// Asks once per app in each agent session.
    case askEveryTime
    /// Asks the first time each app is used and remembers the answer.
    case approvedApps
    /// Any app except the denied ones, without asking (the default).
    case fullAccess

}

/// `computerUse.*` in cmux.json: what agents may do with the apps on this Mac through cmux
/// Computer Use, which is built in (no helper to install).
///
/// - `mode` (`fullAccess` by default): off, look only, ask every time, approved apps or full access.
/// - `deniedApps`: apps no agent may use in any mode. Each entry is an app id (`com.apple.Terminal`),
///   an id prefix (`com.1password.*`) or `name:App Name`. The default is the engine's list
///   (password managers and System Settings; agents may act in cmux and in terminals); the person
///   may remove or add entries.
/// - `allowOwnMachines` (on): agents on the person's other machines (same account) may use this one.
/// - `pauseOnTakeover` (on): agents pause while the person uses the mouse or keyboard.
/// - `showCursor` (on): the blue agent cursor shows where an agent acts.
/// - `cursorTag` (`hover`): when an agent cursor shows its tag (the agent's workspace name, or a tag
///   the agent set): while the person's pointer is over it, always, or never.
/// - `settle` (`openai`: look at once; `adaptive` waits for the screen to settle): what the engine waits for after each action before it looks again.
/// - `allowForeground` (off): agents may send input that takes focus or moves the real pointer.
/// - `livePreview` (on): a chat shows a small live view of the app its agent uses.
/// - `floatingPreview` (off, prototype): that live view also floats over every app in a panel that
///   never takes focus; the menu bar's Computer Use menu shows and hides it.
/// - `menus` (`open`): agents may open pop-up and context menus of background apps (`refuse`: never).
/// - `whileLocked` (off): while the screen is locked, agents keep using app windows (lists, window
///   captures, background input to a window); without it every call but status is refused
///   (`cmux-tui/crates/cmux-computer-use/src/locked.rs`).
///
/// `computerUse.enabled` and `computerUse.driver` are retired. An old file's
/// `"enabled": false` still turns Computer Use off (mode `off`) until the person picks a mode
/// (``RenamedSettingKeys``: a write of `computerUse.mode` removes the old key).
public nonisolated struct ComputerUseSettings: Sendable, Equatable {
    // The paths and defaults of the rows are generated from schemas/settings/source/machines.json
    // (SettingsSchema+Machines.generated.swift).
    public static let enabledPath = ["computerUse", "enabled"]
    public static let driverPath = ["computerUse", "driver"]

    /// The engine's default deny list, entry for entry
    /// (`cmux-tui/crates/cmux-computer-use/src/policy.rs`, `default_denied_apps`;
    /// `ComputerUseSettingsTests` compares the two): password managers and keychains, and System
    /// Settings.
    public static var defaultDeniedApps: [String] { deniedAppsDefault }

    public var mode = ComputerUseSettings.modeDefault
    public var deniedApps = ComputerUseSettings.deniedAppsDefault
    public var allowOwnMachines = ComputerUseSettings.allowOwnMachinesDefault
    public var pauseOnTakeover = ComputerUseSettings.pauseOnTakeoverDefault
    public var allowForeground = ComputerUseSettings.allowForegroundDefault
    public var showCursor = ComputerUseSettings.showCursorDefault
    public var cursorTag = ComputerUseSettings.cursorTagDefault
    public var settle = ComputerUseSettings.settleDefault
    public var livePreview = ComputerUseSettings.livePreviewDefault
    public var floatingPreview = ComputerUseSettings.floatingPreviewDefault
    public var menus = ComputerUseSettings.menusDefault
    public var whileLocked = ComputerUseSettings.whileLockedDefault
    public init() {}

    /// Reads `computerUse.*` (Rust `computer_use.parse`, cmux-config app_ops/section_reads.rs): an earlier
    /// build's mode reads as the nearest mode today, an old file's `"enabled": false` keeps it off, the
    /// deny list loses duplicates; a bad value keeps its default and adds a diagnostic.
    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        let reply = SettingsRust.answer("computer_use.parse", ["root": root])
        diagnostics += (reply["diagnostics"]?.arrayValue ?? []).compactMap { item in
            guard let path = item["path"]?.stringValue, let message = item["message"]?.stringValue else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path, message: message)
        }
        let values = reply["values"]?.objectValue ?? [:]
        func choice<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            values[key]?.stringValue.flatMap(T.init(rawValue:)) ?? fallback
        }
        settings.mode = choice("mode", settings.mode)
        if let apps = values["deniedApps"]?.arrayValue { settings.deniedApps = apps.compactMap(\.stringValue) }
        settings.allowOwnMachines = values["allowOwnMachines"]?.boolValue ?? settings.allowOwnMachines
        settings.pauseOnTakeover = values["pauseOnTakeover"]?.boolValue ?? settings.pauseOnTakeover
        settings.allowForeground = values["allowForeground"]?.boolValue ?? settings.allowForeground
        settings.showCursor = values["showCursor"]?.boolValue ?? settings.showCursor
        settings.cursorTag = choice("cursorTag", settings.cursorTag)
        settings.settle = choice("settle", settings.settle)
        settings.livePreview = values["livePreview"]?.boolValue ?? settings.livePreview
        settings.floatingPreview = values["floatingPreview"]?.boolValue ?? settings.floatingPreview
        settings.menus = choice("menus", settings.menus)
        settings.whileLocked = values["whileLocked"]?.boolValue ?? settings.whileLocked
        return settings
    }

    /// The legacy value of `computerUse.mode` an old file's `computerUse.enabled` stands for:
    /// `false` is `"off"`; `true` (or anything else) is no choice, so the default applies.
    static func legacyMode(_ enabled: JSONValue) -> JSONValue? {
        enabled.boolValue == false ? .string(ComputerUseMode.off.rawValue) : nil
    }

    /// The engine's `PolicyConfig` JSON (camelCase keys) for this Mac: never a cloud VM. `cursorTag`
    /// is read by cmux Remote's worker for the agent cursor (the engine ignores it).
    public func policyConfigJSON() -> Data {
        let config = PolicyConfig(mode: mode.rawValue, deniedApps: deniedApps, allowOwnMachines: allowOwnMachines,
                                  pauseOnTakeover: pauseOnTakeover, allowForeground: allowForeground,
                                  showCursor: showCursor, cursorTag: cursorTag.rawValue, settle: settle.rawValue, cloudVm: false,
                                  menus: menus.rawValue, livePreview: livePreview, whileLocked: whileLocked)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // A struct of strings and booleans always encodes; an empty object is the engine's default.
        return (try? encoder.encode(config)) ?? Data("{}".utf8)
    }

    private struct PolicyConfig: Encodable {
        let mode: String
        let deniedApps: [String]
        let allowOwnMachines: Bool
        let pauseOnTakeover: Bool
        let allowForeground: Bool
        let showCursor: Bool
        let cursorTag: String
        let settle: String
        let cloudVm: Bool
        let menus: String
        /// `computerUse.livePreview`: off, the worker streams no window and every card goes.
        let livePreview: Bool
        /// `computerUse.whileLocked`: the engine's `PolicyConfig.while_locked`. The app's push replaces
        /// the policy the daemon read from the settings, so a key left out here is off on a Mac.
        let whileLocked: Bool
    }
}

extension ComputerUseSettings {
    /// SECURITY: Computer Use may act in cmux itself (Leo, 2026-11-22: "why not. it should be able to"),
    /// so Settings > Computer Use (`computerUse.*`: the mode, the deny list, foreground input, the saved
    /// approvals) changes only with the person's own click or key, never one an agent posted to cmux:
    /// the Settings page, its Reset All, the `--confirm` sheet and Saved approvals check this.
    public static func isPersonOnly(_ path: [String]) -> Bool { path.first == modePath.first }

    /// A stored deny list as it applies today, or nil when it stays as it is: a list that still holds
    /// every entry an earlier default held and today's does not (the terminals and cmux itself; Leo,
    /// 2026-11-22: "why not. it should be able to") was copied from that default, so those entries leave
    /// and the person's own stay; a list missing any of them was shaped by the person. Rust
    /// `computer_use.migrated_denied_apps`, the engine's `migrate_denied_apps` rule.
    public static func migratedDeniedApps(_ list: [String]) -> [String]? {
        let reply = SettingsRust.answer("computer_use.migrated_denied_apps", ["list": .array(list.map(JSONValue.string))])
        return reply["list"]?.arrayValue?.compactMap(\.stringValue)
    }
}

extension SettingsController {
    /// Once at launch (``runLaunchMigrations(marker:)``): a stored `computerUse.deniedApps` copied from an
    /// earlier default loses the terminals and cmux (``ComputerUseSettings/migratedDeniedApps(_:)``),
    /// so agents may act there as on a new install; the person's own entries stay. A list equal to
    /// today's default is removed (the key follows the default again). A managed list is the
    /// organization's and is left alone. Returns whether it wrote.
    @discardableResult
    public func migrateComputerUseDeniedApps() async throws -> Bool {
        let path = ComputerUseSettings.deniedAppsPath
        guard managedKeys[path.joined(separator: ".")] == nil, case .array(let items)? = try await file.value(at: path),
              let kept = ComputerUseSettings.migratedDeniedApps(items.compactMap(\.stringValue)) else { return false }
        if kept == ComputerUseSettings.deniedAppsDefault {
            try await removePruning(path)
        } else {
            try await file.set(.array(kept.map(JSONValue.string)), at: path)
            await reloadAfterWrite()
        }
        return true
    }
}

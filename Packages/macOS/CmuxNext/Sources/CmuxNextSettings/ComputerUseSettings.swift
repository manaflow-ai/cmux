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

    /// The modes of earlier Computer Use development builds, read as the nearest mode today, so a
    /// file written by one shows no invalid-value warning: `standard` and `unrestricted` asked no
    /// questions (full access), `bounded` kept a grown list of apps (approved apps), `ask` asked.
    public init?(earlierBuildValue value: String) {
        switch value {
        case "standard", "unrestricted": self = .fullAccess
        case "bounded": self = .approvedApps
        case "ask": self = .askEveryTime
        default: return nil
        }
    }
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

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var settings = Self()
        guard var reader = ConfigFieldReader(root, at: ["computerUse"], diagnostics: &diagnostics) else { return settings }
        if let raw = reader.members["mode"]?.stringValue, let earlier = ComputerUseMode(earlierBuildValue: raw) {
            settings.mode = earlier
        } else if let value = reader.choice("mode", ComputerUseMode.self) {
            settings.mode = value
        } else if reader.members["mode"] == nil, reader.members["enabled"]?.boolValue == false {
            // The retired switch: an old file's "enabled": false keeps Computer Use off.
            settings.mode = .off
        }
        if let value = reader.bool("allowOwnMachines") { settings.allowOwnMachines = value }
        if let value = reader.bool("pauseOnTakeover") { settings.pauseOnTakeover = value }
        if let value = reader.bool("allowForeground") { settings.allowForeground = value }
        if let value = reader.bool("showCursor") { settings.showCursor = value }
        if let value = reader.choice("cursorTag", ComputerUseCursorTag.self) { settings.cursorTag = value }
        if let value = reader.choice("settle", ComputerUseSettle.self) { settings.settle = value }
        if let value = reader.bool("livePreview") { settings.livePreview = value }
        if let value = reader.bool("floatingPreview") { settings.floatingPreview = value }
        if let value = reader.choice("menus", ComputerUseMenus.self) { settings.menus = value }
        if let value = reader.bool("whileLocked") { settings.whileLocked = value }
        diagnostics = reader.diagnostics
        if let value = root.value(at: deniedAppsPath) {
            if let items = value.arrayValue, items.allSatisfy({ !($0.stringValue ?? "").isEmpty }) {
                var seen = Set<String>()
                settings.deniedApps = items.compactMap(\.stringValue).filter { seen.insert($0).inserted }
            } else {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: deniedAppsPath.joined(separator: "."),
                                                      message: "expected a list of app ids"))
            }
        }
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
    /// `iphoneUse.mode` (what agents may do with iPhones and simulators) is the same. `iphoneUse.driver` is
    /// not: it picks how a phone is driven, never whether, and an agent's own `driver` argument wins anyway.
    public static func isPersonOnly(_ path: [String]) -> Bool {
        path.first == modePath.first || path == IPhoneUseSettings.modePath
    }

    /// The entries earlier default deny lists held that today's does not: the terminals and cmux
    /// itself (Leo, 2026-11-22: "why not. it should be able to"). The engine's list, entry for entry
    /// (`policy.rs`, `retired_default_denied_apps`; `ComputerUseSettingsTests` compares the two).
    public static let retiredDefaultDeniedApps = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "com.github.wez.wezterm", "org.alacritty", "dev.warp.*", "windowsterminal.exe", "cmd.exe",
        "powershell.exe", "pwsh.exe", "org.gnome.Terminal", "org.gnome.Ptyxis", "org.kde.konsole",
        "com.cmuxterm.app", "com.cmuxterm.app.*",
    ]

    /// A stored deny list as it applies today, or nil when it stays as it is: a list that still holds
    /// every retired entry was copied from an earlier default (an edit of the list stores all of it),
    /// so those entries leave and the person's own stay. A list missing any of them was shaped by the
    /// person (a terminal kept on purpose stays). The engine's `migrate_denied_apps`, the same rule.
    public static func migratedDeniedApps(_ list: [String]) -> [String]? {
        let trimmed = Set(list.map { $0.trimmingCharacters(in: .whitespaces) })
        guard retiredDefaultDeniedApps.allSatisfy(trimmed.contains) else { return nil }
        return list.filter { !retiredDefaultDeniedApps.contains($0.trimmingCharacters(in: .whitespaces)) }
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

import Foundation

/// Defaults that depend on the running build rather than the schema. They fill keys that no layer
/// sets (the file, MDM, the team policy), in the effective root only: cmux-next.json is shared by
/// NIGHTLY, cmux NEXT, RC and stable, so a NIGHTLY default written there would become stable's value too
/// (a DEV build has a file of its own, `BuildStatePaths`, and starts it empty).
/// Settings shows them as the value in effect, and Reset returns to them.
public nonisolated struct SettingsBuildDefaults: Sendable, Equatable {
    public var values: [[String]: JSONValue]

    public static let none = SettingsBuildDefaults(values: [:])

    public init(values: [[String]: JSONValue]) {
        self.values = values
    }

    /// `updates.automatic` follows the channel (`UpdateTrack.downloadsAutomaticallyByDefault`):
    /// Download Automatically (the schema's default) on every channel since Leo 2026-11-07 ("Yeah,
    /// let's do that, man"), so the value it fills matches the schema; a channel whose default is
    /// Notify Only would differ here.
    ///
    /// `mobile.allowIPhoneConnections` is on in a DEV build (`BuildStatePaths.isolatesSharedState`): DEV builds
    /// pair with the person's iPhone by default, so a fresh one is reachable from the phone without a trip to
    /// Settings. Its own file starts empty, so this is the value in effect until someone sets the key there;
    /// NIGHTLY and stable keep the schema's off.
    ///
    /// `updates.automatic` is Install When Idle in cmux NEXT's NIGHTLY (`UpdateTrack.installsWhenIdleByDefault`;
    /// Leo 2026-11-22: "cosmic-gray was supposed to auto-update when i was away from the keyboard. like, auto be
    /// de facto able to click the restart button") and off (the schema's default) in release.
    public static func channel(downloadsAutomatically: Bool, devBuild: Bool = false, installsWhenIdle: Bool = false,
                               rerouteGuiPromptsToAgyTerminal: Bool = false) -> SettingsBuildDefaults {
        var values: [[String]: JSONValue] = [:]
        if installsWhenIdle {
            values[UpdatesSettings.automaticPath] = .string(UpdatesAutomaticSetting.idle.rawValue)
        } else if downloadsAutomatically {
            values[UpdatesSettings.automaticPath] = .string(UpdatesAutomaticSetting.download.rawValue)
        }
        if devBuild { values[MobileSettings.allowIPhoneConnectionsPath] = .bool(true) }
        if rerouteGuiPromptsToAgyTerminal { values[AgentPaneComposerSetting.reroutePromptsToAgyTerminalPath] = .bool(true) }
        return SettingsBuildDefaults(values: values)
    }

    /// True on Lawrence's Macs (`lawrence`) in a NIGHTLY or DEV build, where GUI agent chat prompts reroute to an
    /// `agy` terminal tab by default. Stable and RC keep the schema's off, so no release user is opted in by name.
    public static func defaultsToAgyTerminalPrompts(userName: String? = nil, prereleaseBuild: Bool) -> Bool {
        prereleaseBuild && (userName ?? NSUserName()).lowercased() == "lawrence"
    }

    /// The value of `CMUX_NEXT_SETTINGS_BUILD_DEFAULTS` (``BuildStatePaths/settingsBuildDefaultsKey``) for this
    /// build's Rust children: nil when the build has none.
    public var childEnvironmentValue: String? {
        guard !values.isEmpty else { return nil }
        let dotted = Dictionary(uniqueKeysWithValues: values.map { ($0.key.joined(separator: "."), $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(dotted)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// `root` with every build default whose key it leaves unset. A key an old key it replaced still
    /// answers for (``RenamedSettingKeys``: `updates.downloadAutomatically: false` reads as Notify Only) is
    /// not unset: the person's old pick wins over the build's default.
    func filling(_ root: JSONValue) -> JSONValue {
        values.reduce(root) { root, entry in
            root.value(at: entry.key) == nil && RenamedSettingKeys.legacyValue(for: entry.key, in: root) == nil
                ? root.setting(entry.value, at: entry.key) : root
        }
    }
}

extension SettingsController {
    /// `descriptor`'s default in this build: its build default (``SettingsBuildDefaults``), else the schema's.
    public func defaultValue(of descriptor: SettingDescriptor) -> JSONValue? {
        buildDefaults.values[descriptor.path] ?? descriptor.defaultValue
    }

    /// Whether `value` is what `descriptor` has with its key unset: this build's default, and no layer
    /// below the file fills the key. The file then leaves the key out, so it follows a later change of
    /// the default (Leo 2026-11-08: "if I'm on the default selection and the default selection changes
    /// its properties, that's something that should happen").
    func isUnsetValue(_ value: JSONValue, of descriptor: SettingDescriptor) -> Bool {
        value == defaultValue(of: descriptor) && !layerBelowFileSets(descriptor.id)
    }

    /// Whether the person's file sets `descriptor` to something other than this build's default,
    /// so Settings offers Reset (an explicit off in NIGHTLY, whose default is on, counts).
    public func isCustomized(_ descriptor: SettingDescriptor) -> Bool {
        guard let stored = descriptor.storedValue(in: fileRoot) else { return false }
        // A value kept over the active theme file is the person's even at the default: Reset returns
        // to the file's value (#44894).
        if setsInThemeFile(descriptor.id), ThemeFileExceptionsSetting.keys(in: fileRoot).contains(descriptor.id) { return true }
        // Resetting an explicit group style returns ownership to the sidebar look.
        if descriptor.path == SidebarSectionsSetting.groupHeaderBackgroundPath, layerBelowFileSets(descriptor.id) { return true }
        return stored != defaultValue(of: descriptor)
    }
}

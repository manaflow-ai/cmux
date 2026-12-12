internal import CmuxNextDesignTokens
internal import Foundation

// The settings' value rules live in cmux-design-core (`tokens.settings_*`, cmux-tui/crates/cmux-design-core/src/
// tokens/settings/live.rs): the effective getters, the density lookups and which side effects a change fires. The
// effects themselves (notifications, stores, repaints) run here. Each derived getter keeps its reply in its own
// ``TokenMemo``, so a layout read is a memo hit and tracks only the settings that getter reads.

/// `tokens.settings_derived`'s request: unset fields are the Swift defaults.
nonisolated struct SettingsLiveState: Encodable, Sendable {
    var titleAreaTone: TitleAreaTone?
    var gooeyTabs: GooeyTabs?
    var focusIndicator: FocusIndicator?
    var focusIndicatorOverride: FocusIndicator?
    var inactiveTabStyle: InactiveTabStyle?
    var inactiveTabStyleOverride: InactiveTabStyle?
    var terminalFontFamily: String?
    var terminalConfigFontFamily: String?
    var hoverCardsEnabled: Bool?
    var calmMode: CalmMode?
    var experiments: [String: Bool]?
    var themedPromptsOverride: Bool?
    var interfaceSizeOverride: Bool?
    var overrides: [String: CGFloat]?
    var borders: BorderMode?
    var bordersOverride: BorderMode?
}

nonisolated struct SettingsDerived: Decodable, Sendable {
    var effectiveTitleAreaTone: TitleAreaTone
    var effectiveFocusIndicator: FocusIndicator
    var effectiveInactiveTabStyle: InactiveTabStyle
    var effectiveTerminalFontFamily: String?
    var showsHoverCards: Bool
    var showsHoverFills: Bool
    var themedPrompts: Bool
    var interfaceScaleEnabled: Bool
    var pageMetrics: [CGFloat?]
}

nonisolated struct DensityByID: Encodable, Sendable {
    var id: String
    var customDensities: [DensityTokens]
}

nonisolated struct SettingsChange<Value: Encodable>: Encodable {
    var key: String
    var old: Value
    var new: Value
    var state: [String: String?]
}

/// One side effect a stored setting's `didSet` runs (`tokens.settings_change_effects`).
nonisolated enum SettingsEffect: String, Decodable, Sendable {
    case motionSpeed, reduceMotion, hoverCardsDidChange, inactiveDimDidChange, desktopTint, wallpaperLighting
    case samplesForGroups, publishPromptTheme, repaintAll
}

extension DesignSettings {
    /// `overrides` keyed by `MetricKey` raw value (an enum-keyed dictionary encodes as an array).
    var overrideValues: [String: CGFloat] { Self.wire(overrides) }

    static func wire(_ overrides: [MetricKey: CGFloat]) -> [String: CGFloat] {
        Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value) })
    }

    /// The one field `tokens.settings_derived` answers the change rules read.
    static func wire(_ sections: SidebarSectionsPreferences) -> [String: [String: Bool]] {
        ["groupPalette": ["followsWallpaper": sections.groupPalette.followsWallpaper]]
    }

    /// The field `field` of `tokens.settings_derived` at `state`, kept in `memo` until a setting it read changes.
    func derived<Value>(_ memo: TokenMemo<Value>, _ field: KeyPath<SettingsDerived, Value>,
                        else fallback: @autoclosure () -> Value, _ state: () -> SettingsLiveState) -> Value {
        memo.value {
            tokenMemos.core.value("tokens.settings_derived", state(), as: SettingsDerived?.self, else: nil)?[keyPath: field]
                ?? fallback()
        }
    }

    /// Runs the side effects cmux-design-core names for `key` going from `old` to `new`.
    func changed<Value: Encodable>(_ key: String, _ old: Value, _ new: Value, state: [String: String?] = [:]) {
        let effects = DesignCore.value("tokens.settings_change_effects",
                                       SettingsChange(key: key, old: old, new: new, state: state),
                                       as: [SettingsEffect].self, else: [])
        effects.forEach(run)
    }

    private func run(_ effect: SettingsEffect) {
        switch effect {
        case .motionSpeed: motionChanges.post(.speed)
        case .reduceMotion: motionChanges.post(.reduceMotion)
        case .hoverCardsDidChange: NotificationCenter.default.post(name: Self.hoverCardsDidChange, object: nil)
        case .inactiveDimDidChange: NotificationCenter.default.post(name: WindowMaterialView.inactiveDimDidChange, object: nil)
        case .desktopTint: BackdropImageStore.shared.desktop.tintEnabled = wallpaperTint
        case .wallpaperLighting:
            BackdropImageStore.shared.light.enabled = wallpaperLighting
            BackdropImageStore.shared.desktop.lightingEnabled = wallpaperLighting
        case .samplesForGroups:
            BackdropImageStore.shared.desktop.samplesForGroups = sidebarSections.groupPalette.followsWallpaper
        case .publishPromptTheme: PromptThemeFile.publish(ThemeScope.app.store.tokens, enabled: themedPrompts)
        case .repaintAll: ThemeScope.app.store.repaintAll()
        }
    }
}

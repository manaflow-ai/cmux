import Foundation

/// Device-local preferences read below `CmuxMobileModel` (the terminal, code cards,
/// diffs, the agent composer). Settings writes them through `SettingsStore`
/// under these same `UserDefaults` keys; SwiftUI views read them with
/// `@AppStorage(CmuxMobilePreferences.Key...)` so a change applies at once.
public enum CmuxMobilePreferences {
    public enum Key {
        public static let terminalFontSize = "cmuxMobile.settings.terminalFontSize"
        public static let wrapCode = "cmuxMobile.settings.wrapCode"
        public static let keyClicks = "cmuxMobile.settings.keyClicks"
        public static let predictiveEcho = "cmuxMobile.settings.predictiveEcho"
        /// The predictive echo default this install has been moved to (``migratePredictiveEchoDefault(_:)``).
        public static let predictiveEchoDefaultVersion = "cmuxMobile.settings.predictiveEchoDefaultVersion"
        /// Settings → Terminal → Jump to Bottom Button (CMUX-10): off removes the
        /// terminal's Jump to bottom row above the composer.
        public static let terminalJumpToBottom = "cmuxMobile.settings.terminalJumpToBottom"
        /// The Terminal and Chat toggle (on by default, no Settings row): on, a Claude Code or Codex
        /// tab's page menu offers Show Chat / Show Terminal where both faces work. A launch argument
        /// (`-cmuxMobile.settings.terminalChatToggle NO`) or a test turns it off.
        public static let terminalChatToggle = "cmuxMobile.settings.terminalChatToggle"
        /// Settings → Transport → Ultra mode (off, auto, always); read at each dial (`FFIMacLinkDialer`).
        public static let ultra = "cmuxMobile.settings.ultra"
        /// Settings → Transport → Align Keepalives (off by default); read at each dial and by
        /// the app's keepalive timers (`KeepaliveBeat.defaultsKey`, the same key).
        public static let alignKeepalives = "cmuxMobile.settings.alignKeepalives"
        /// Settings → Transport → Agent CLI Screen Changes (off by default): a Claude Code,
        /// Codex or opencode terminal comes as the cells that changed, not its PTY bytes.
        /// Read at each terminal attach (`DaemonTerminalSession.agentCLIHybridDefaultsKey`).
        public static let agentCLIHybrid = "cmuxMobile.settings.agentCLIHybrid"
        public static let dismissKeyboardAfterSend = "cmuxMobile.settings.dismissKeyboardAfterSend"
        public static let followUp = "cmuxMobile.settings.followUp"
        /// Workspaces → one line per workspace (the Mac's Compact Workspace List).
        public static let compactWorkspaceList = "cmuxMobile.settings.compactWorkspaceList"
        /// Settings → Horizontal Tabs (on by default in this dogfood lane): a workspace's top bar shows the
        /// workspace's tabs, pane by pane, as a paged strip of chips (Conductor's iPhone toolbar) in place of the
        /// title capsule. The tab grid stays.
        public static let horizontalTabs = "cmuxMobile.settings.horizontalTabs"
        /// Developer switch: how the horizontal tabs' strip jumps many tabs at once (a quick
        /// slide, `TabsKitQuickSlide`'s raw values): `off`, `rail`, `scrub`, `drop`, `fling`, `dock`.
        public static let quickSlide = "devswitch.tabs.quickSlide"
        /// Developer switch: how the dock's preview card becomes the page at the lift
        /// (`TabsKitQuickSlideLanding`'s raw values): `snapshot`, `early`, `live`.
        public static let quickSlideLanding = "devswitch.tabs.quickSlideLanding"
        /// Settings → Advanced → Site Monograms on Tab Cards (taste prototype, off by default): a
        /// browser card with no picture yet shows its site's letter on the site's hue, not the globe.
        public static let tabCardMonograms = "cmuxMobile.settings.tabCardMonograms"
        /// Settings → Advanced → Keep Sends While Offline (off by default until tested on a real
        /// phone): a chat send made with the Mac out of reach is kept on this phone, across an
        /// app kill, and goes once, in order, when any link is back, instead of coming back to the
        /// composer after 30 s (Leo, 2026-12-01: "you can just type and you can just send").
        public static let keepSendsOffline = "cmuxMobile.settings.keepSendsOffline"
        /// Settings → Needs You Look (the Mac's `notifications.attention.mark`, the same values):
        /// `badge` (default) or `glow`, a waiting workspace row that glows until it is opened.
        public static let attentionMark = "cmuxMobile.settings.attentionMark"
        /// Long-press menu items the person hid (Settings → Long-Press Menus), by item id.
        public static let hiddenMenuItems = "cmuxMobile.settings.hiddenMenuItems"
        /// Developer switch `shell.toolbarPlacement`: where a workspace's chrome sits around its top
        /// bar. `top`: one toolbar at the top (the page's ‹ › dock under Back). `bottom`: the dock
        /// at the bottom edge, as before. The grid's bottom bar (+, N Tabs, Done) stays in both.
        public static let toolbarPlacement = "devswitch.shell.toolbarPlacement"
    }

    /// The terminal's font size in points when the person never changed it.
    public static let defaultTerminalFontSize = 12
    /// The sizes Settings offers (and the terminal accepts).
    public static let terminalFontSizes = 9...24
    public static let defaultWrapCode = false
    public static let defaultKeyClicks = true
    /// Off (Aziz, 2026-12-04: "turn predictive echo off by default"): the terminal shows only what
    /// the Mac sent. Settings → Terminal → Predictive echo still turns it on. `SettingsStore` keeps
    /// the same default (`SettingsStore.defaultPredictiveEcho`; a test holds the two equal).
    public static let defaultPredictiveEcho = false
    public static let defaultTerminalJumpToBottom = true
    public static let defaultTerminalChatToggle = true
    public static let defaultDismissKeyboardAfterSend = true
    /// The toolbar placement a build starts with: one toolbar at the top in DEV builds (Aziz,
    /// 2026-12-03: "move the toolbar to the top since a lot of tasks like the horizontal tabs rely
    /// on it"), the bottom thumb row in release builds until it is picked.
    #if DEBUG
    public static let defaultToolbarPlacement = "top"
    #else
    public static let defaultToolbarPlacement = "bottom"
    #endif
    public static let defaultHorizontalTabs = true
    /// The quick slide every build starts with: the fisheye dock (Aziz, 2026-12-03, on the
    /// hold-and-scrub strip: "I expected something smoother and more elaborate"; then "i like the
    /// horizontal slide"). Release builds (cmux INTERNAL, the App Store) have it too: they have no
    /// Developer page to pick one, and off left INTERNAL without the slide (I42).
    public static let defaultQuickSlide = "dock"
    /// The dock's landing a build starts with (I22: the one the frame traces picked).
    public static let defaultQuickSlideLanding = "snapshot"

    /// Whether a workspace's top bar shows the paged strip of its pane's tabs.
    public static func horizontalTabs(_ defaults: UserDefaults = .standard) -> Bool {
        // `bool(forKey:)` also reads a launch argument's "NO"/"YES" string.
        defaults.object(forKey: Key.horizontalTabs) == nil ? defaultHorizontalTabs : defaults.bool(forKey: Key.horizontalTabs)
    }
    public static let defaultTabCardMonograms = false
    public static let defaultKeepSendsOffline = false
    /// Off until Leo picks it up (2026-11-24: "don't unilaterally MERGE ui stuff yet ... having people be able to
    /// easily toggle" it).
    public static let defaultSwipeDownCollapsesComposer = false
    /// `FollowUpBehavior.steer.rawValue`: a message sent while the agent works
    /// interrupts it instead of waiting for the turn to end.
    public static let steerFollowUp = "steer"

    public static func terminalFontSize(_ defaults: UserDefaults = .standard) -> Int {
        let stored = defaults.object(forKey: Key.terminalFontSize) as? Int ?? defaultTerminalFontSize
        return min(max(stored, terminalFontSizes.lowerBound), terminalFontSizes.upperBound)
    }

    public static func wrapCode(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.wrapCode) as? Bool ?? defaultWrapCode
    }

    public static func keyClicks(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.keyClicks) as? Bool ?? defaultKeyClicks
    }

    public static func terminalJumpToBottom(_ defaults: UserDefaults = .standard) -> Bool {
        // `bool(forKey:)` also reads a launch argument's "NO"/"YES" string.
        defaults.object(forKey: Key.terminalJumpToBottom) == nil
            ? defaultTerminalJumpToBottom : defaults.bool(forKey: Key.terminalJumpToBottom)
    }

    /// Whether a Claude Code or Codex tab offers Show Chat / Show Terminal (on by default).
    public static func terminalChatToggle(_ defaults: UserDefaults = .standard) -> Bool {
        // `bool(forKey:)` also reads a launch argument's "NO"/"YES" string.
        defaults.object(forKey: Key.terminalChatToggle) == nil
            ? defaultTerminalChatToggle : defaults.bool(forKey: Key.terminalChatToggle)
    }

    /// Typed characters show at once over a slow link, underlined until the
    /// remote echoes them (the terminal's `TerminalSurfacePrediction`). Off unless the person
    /// turned it on.
    public static func predictiveEcho(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.predictiveEcho) as? Bool ?? defaultPredictiveEcho
    }

    /// The predictive echo default's current version: 1 is off by default (2026-12-04).
    static let predictiveEchoDefaultVersion = 1

    /// Once per install, at launch before anything reads the setting: a stored "on" from before
    /// the default became off is dropped, so the install reads the new default (off). Builds
    /// before it could store "on" while the default was on (a Settings toggle off and back on,
    /// the pre-rename settings move), and that "on" says nothing about wanting it now. The
    /// version is stored, so a person who turns it on afterwards keeps it on.
    public static func migratePredictiveEchoDefault(_ defaults: UserDefaults = .standard) {
        guard defaults.integer(forKey: Key.predictiveEchoDefaultVersion) < predictiveEchoDefaultVersion else { return }
        if defaults.object(forKey: Key.predictiveEcho) as? Bool == true {
            defaults.removeObject(forKey: Key.predictiveEcho)
        }
        defaults.set(predictiveEchoDefaultVersion, forKey: Key.predictiveEchoDefaultVersion)
    }

    public static func dismissKeyboardAfterSend(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.dismissKeyboardAfterSend) as? Bool ?? defaultDismissKeyboardAfterSend
    }

    /// Whether prompt queueing is off: Queue (send after this turn) steers the running turn too
    /// (acpmux `_meta.acpmux.steer`), as the Mac's ⌘Return does then ([`steersMidTurn`]).
    public static func steersFollowUps(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: Key.followUp) == steerFollowUp
    }

    /// Whether a message sent while the agent works steers it, as the Mac's composer decides:
    /// Send and Return steer the turn (Leo, 2026-11-05: "Why are my messages being
    /// QUEUED INSTEAD OF STEERING"); only Queue (send after this turn), the Mac's ⌘Return, waits
    /// for the turn, and with queueing off it steers too. An agent that cannot steer still runs
    /// it after the turn.
    public static func steersMidTurn(queue: Bool, _ defaults: UserDefaults = .standard) -> Bool {
        !queue || steersFollowUps(defaults)
    }

    /// The Mac's Toggle Prompt Queueing, from a chat: queueing on (a message sent mid-turn waits
    /// for the turn) or off (it steers the turn, acpmux `_meta.acpmux.steer`). One choice for every
    /// chat, as on the Mac; Settings → Composer shows the same choice.
    public static func setQueueing(_ on: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(on ? queueFollowUp : steerFollowUp, forKey: Key.followUp)
    }

    /// `FollowUpBehavior.queue.rawValue`.
    public static let queueFollowUp = "queue"

    /// Whether browser cards with no picture show the site monogram (off by default).
    public static func tabCardMonograms(_ defaults: UserDefaults = .standard) -> Bool {
        // `bool(forKey:)` also reads a launch argument's "NO"/"YES" string.
        defaults.object(forKey: Key.tabCardMonograms) == nil ? defaultTabCardMonograms : defaults.bool(forKey: Key.tabCardMonograms)
    }

    /// Whether chat sends are kept while the Mac is out of reach (off by default).
    public static func keepSendsOffline(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Key.keepSendsOffline) == nil ? defaultKeepSendsOffline : defaults.bool(forKey: Key.keepSendsOffline)
    }
    public static func compactWorkspaceList(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Key.compactWorkspaceList)
    }
}

/// Settings → Long-Press Menus (the Mac's Customize Right-Click Menus…): items the person hid
/// from the phone's long-press menus. Only hiding is offered; the order stays the Mac's.
public enum CmuxMobileMenuCustomization {
    /// One menu the person can trim, and the items it offers there.
    public struct Menu: Identifiable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var items: [Item]
    }

    public struct Item: Identifiable, Sendable, Equatable {
        /// `<menu>.<item>`: stable across launches and languages.
        public var id: String
        public var title: String
        public var systemImage: String
    }

    /// The menus Settings lists, with every item that can be hidden.
    public static let menus: [Menu] = [
        Menu(id: "workspaceRow", title: String(localized: "Workspace rows"), items: [
            Item(id: "workspaceRow.tabs", title: String(localized: "Tabs"), systemImage: "square.on.square"),
            Item(id: "workspaceRow.sendMessage", title: String(localized: "Mention in Chief…"), systemImage: "paperplane"),
            Item(id: "workspaceRow.arrange", title: String(localized: "Pin, Appearance, Options, Group and Move"), systemImage: "pin"),
            Item(id: "workspaceRow.rename", title: String(localized: "Rename"), systemImage: "pencil"),
            Item(id: "workspaceRow.duplicate", title: String(localized: "Duplicate Workspace"), systemImage: "plus.square.on.square"),
            Item(id: "workspaceRow.bulkClose", title: String(localized: "Close Other Workspaces and Others"), systemImage: "xmark.square"),
        ]),
        Menu(id: "homeRow", title: String(localized: "Home conversations"), items: [
            Item(id: "homeRow.pin", title: String(localized: "Pin"), systemImage: "pin"),
            Item(id: "homeRow.read", title: String(localized: "Mark as Read or Unread"), systemImage: "message.badge"),
            Item(id: "homeRow.delete", title: String(localized: "Delete Conversation from List"), systemImage: "trash"),
        ]),
    ]

    /// The items the menus leave out now: none while the customization does not ``applies(_:)``.
    public static func hidden(_ defaults: UserDefaults = .standard) -> Set<String> {
        applies(defaults) ? stored(defaults) : []
    }

    /// The items the person turned off, kept while the page is hidden.
    static func stored(_ defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: CmuxMobilePreferences.Key.hiddenMenuItems) ?? [])
    }

    public static func isShown(_ id: String, _ defaults: UserDefaults = .standard) -> Bool {
        !hidden(defaults).contains(id)
    }

    /// Whether the person's choices apply. Long-Press Menus is hidden for v1 (the model's
    /// `UnfinishedFeature.longPressMenus`), so in Release every item shows again; a developer build
    /// reads that feature's switch by its key (`devswitch.features.longPressMenus`; this module
    /// does not link the model).
    public static func applies(_ defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        return defaults.string(forKey: switchKey) == "on"
        #else
        return false
        #endif
    }

    /// The developer switch `applies` reads (the model's `UnfinishedFeature.longPressMenus.switchKey`).
    public static let switchKey = "devswitch.features.longPressMenus"

    public static func setShown(_ shown: Bool, _ id: String, _ defaults: UserDefaults = .standard) {
        var set = stored(defaults)
        if shown { set.remove(id) } else { set.insert(id) }
        if set.isEmpty {
            defaults.removeObject(forKey: CmuxMobilePreferences.Key.hiddenMenuItems)
        } else {
            defaults.set(set.sorted(), forKey: CmuxMobilePreferences.Key.hiddenMenuItems)
        }
    }

    /// Every item shown again.
    public static func reset(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: CmuxMobilePreferences.Key.hiddenMenuItems)
    }
}

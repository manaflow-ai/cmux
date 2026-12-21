#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// One place Settings search can lead: a setting or page, the pages that show it, and where it sits.
struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    /// Stable, for tests and accessibility identifiers (`settings.search.result.<id>`).
    let id: String
    /// The title as its row shows it.
    let title: String
    /// The page it sits on (nil: the entry is a root page itself).
    let trail: String?
    /// Other words a person might type for it (English; the title and trail are matched in the person's language too).
    let keywords: [String]
    /// The pages pushed to show it, from the root: Accent color is `[.appearance, .accentColor]`, so Back
    /// goes to Appearance as it would had the person tapped through.
    let path: [SettingsRoute]
    let symbol: String
    let tint: SettingsTint
}

/// What this launch can show, for the index: rows hidden for v1, by gate or by build are never results.
struct SettingsSearchAvailability: Equatable, Sendable {
    /// The active team's name (nil: no team row).
    var team: String?
    var screenSharing = false
    var chiefCalls = false
    var longPressMenus = false
    var matchMacTheme = false
    var cloud = false
    var internalSettings = false
    var developer = false
    /// The root shows the Send crash reports and Share diagnostics rows: the person's switch, or on for the team (not `.none`).
    var diagnostics = false
}

/// Settings search: every page and setting a person can reach, as ``SettingsSearchEntry`` values, and the
/// query match. Pure, so the index and the ranking are unit tested (`SettingsSearchIndexTests`).
enum SettingsSearchIndex {
    // The root pages' tiles: the root rows and their results share them.
    static let general = (symbol: "gearshape.fill", tint: SettingsTint.gray)
    static let appearance = (symbol: "circle.lefthalf.filled", tint: SettingsTint.indigo)
    static let terminal = (symbol: "apple.terminal.fill", tint: SettingsTint.graphite)
    static let browser = (symbol: "globe", tint: SettingsTint.sky)
    static let composer = (symbol: "keyboard.fill", tint: SettingsTint.orange)
    static let chiefCalls = (symbol: "phone.fill", tint: SettingsTint.green)
    static let devices = (symbol: "laptopcomputer.and.iphone", tint: SettingsTint.blue)
    static let connection = (symbol: "antenna.radiowaves.left.and.right", tint: SettingsTint.green)
    static let screenSharing = (symbol: "rectangle.on.rectangle", tint: SettingsTint.indigo)
    static let cloudMachines = (symbol: "cloud.fill", tint: SettingsTint.sky)
    static let automations = (symbol: "clock.fill", tint: SettingsTint.orange)
    static let notifications = (symbol: "bell.badge.fill", tint: SettingsTint.red)
    static let privacy = (symbol: "hand.raised.fill", tint: SettingsTint.blue)
    static let developer = (symbol: "hammer.fill", tint: SettingsTint.graphite)
    static let internalSettings = (symbol: "testtube.2", tint: SettingsTint.purple)
    static let help = (symbol: "questionmark", tint: SettingsTint.teal)
    /// Share diagnostics, the root's one switch (``DiagnosticsSharingRow``).
    static let diagnostics = (symbol: "stethoscope", tint: SettingsTint.green)
    /// Send crash reports, beside it (``DiagnosticsCrashReportsRow``).
    static let crashReports = (symbol: "exclamationmark.triangle.fill", tint: SettingsTint.orange)
    static let about = (symbol: "info", tint: SettingsTint.pink)
    static let account = (symbol: "person.fill", tint: SettingsTint.gray)
    static let team = (symbol: "person.2.fill", tint: SettingsTint.orange)

    static func entries(_ available: SettingsSearchAvailability) -> [SettingsSearchEntry] {
        var all: [SettingsSearchEntry] = []
        func add(_ id: String, _ title: String, in trail: String? = nil, _ path: [SettingsRoute],
                 _ icon: (symbol: String, tint: SettingsTint), _ keywords: [String] = []) {
            all.append(SettingsSearchEntry(id: id, title: title, trail: trail, keywords: keywords, path: path,
                                           symbol: icon.symbol, tint: icon.tint))
        }
        let general = String(localized: "General")
        let appearance = String(localized: "Appearance")
        let terminal = String(localized: "Terminal")
        let browser = String(localized: "Browser")
        let composer = String(localized: "Composer")
        let notifications = String(localized: "Notifications")
        let privacy = String(localized: "Privacy & Security")
        let devices = String(localized: "Devices")
        let help = String(localized: "Help")
        let about = String(localized: "About")
        let connection = TransportPage.title

        add("account", String(localized: "Account"), [.account], account,
            ["profile", "name", "email", "sign-in", "apple", "google", "github", "delete account"])
        if let team = available.team {
            add("team", team, [.team], Self.team, ["team", "members", "invite", "color", "icon"])
        }

        add("devices", devices, [.devices], Self.devices,
            ["mac", "macs", "iphone", "phone", "pair", "paired", "unpair", "qr", "scan", "remove this phone", "remote hosts"])
        add("devices.pair", String(localized: "Scan QR on your Mac"), in: devices, [.devices], Self.devices, ["pair a mac", "code", "camera"])
        add("connection", connection, [.transport], Self.connection,
            ["transport", "wireguard", "webrtc", "tailscale", "relay", "network", "vpn", "turn"])
        add("connection.ultra", String(localized: "Ultra mode"), in: connection, [.transport], Self.connection, ["packet loss", "repair", "fec"])
        add("connection.keepalives", String(localized: "Align keepalives"), in: connection, [.transport], Self.connection, ["battery", "radio"])
        add("connection.agentScreen", String(localized: "Agent CLI Screen Changes"), in: connection, [.transport], Self.connection,
            ["claude code", "codex", "data"])
        if available.screenSharing {
            add("screenSharing", String(localized: "Screen Sharing"), [.screenSharing], Self.screenSharing, ["vnc", "remote desktop", "control", "screen"])
        }
        if available.cloud {
            add("cloudMachines", String(localized: "Cloud Machines"), [.cloudMachines], cloudMachines, ["cloud", "vm", "machine"])
            add("automations", String(localized: "Automations"), [.automations], automations, ["cloud", "schedule"])
        }

        add("general", general, [.general], Self.general, ["preferences"])
        add("general.compactWorkspaceList", String(localized: "Compact workspace list"), in: general, [.general], Self.general,
            ["density", "workspaces", "list"])
        add("general.horizontalTabs", String(localized: "Horizontal tabs"), in: general, [.general], Self.general, ["tab bar", "pages"])
        add("general.haptics", String(localized: "Haptic feedback"), in: general, [.general], Self.general, ["vibration", "taptic"])
        if available.longPressMenus {
            add("general.longPressMenus", String(localized: "Long-Press Menus"), in: general, [.general, .longPressMenus], Self.general,
                ["context menu", "hidden items"])
        }

        add("appearance", appearance, [.appearance], Self.appearance, ["light", "dark", "system", "mode", "theme", "look"])
        add("appearance.accent", String(localized: "Accent color"), in: appearance, [.appearance, .accentColor], Self.appearance,
            ["tint", "colour", "color"])
        add("appearance.appIcon", String(localized: "App Icon"), in: appearance, [.appearance], Self.appearance,
            ["home screen", "alternate", "logo", "tinted", "clear", "mono"])
        if available.matchMacTheme {
            add("appearance.matchMac", String(localized: "Match Mac theme"), in: appearance, [.appearance], Self.appearance, ["theme", "mac"])
        }

        add("terminal", terminal, [.terminal], Self.terminal, ["shell", "font", "ghostty"])
        add("terminal.fontSize", String(localized: "Font size"), in: terminal, [.terminal], Self.terminal, ["text size", "points", "zoom"])
        add("terminal.sizing", String(localized: "Terminal Size When Shared"), in: terminal, [.terminal, .terminalSizing], Self.terminal,
            ["fit to phone", "resize", "columns", "rows"])
        add("terminal.predictiveEcho", String(localized: "Predictive echo"), in: terminal, [.terminal], Self.terminal, ["latency", "typing"])
        add("terminal.jumpToBottom", String(localized: "Jump to Bottom Button"), in: terminal, [.terminal], Self.terminal, ["scroll"])
        add("terminal.wrapCode", String(localized: "Wrap code and diff lines"), in: terminal, [.terminal], Self.terminal, ["diff", "code"])
        add("terminal.keyClicks", String(localized: "Key clicks"), in: terminal, [.terminal], Self.terminal, ["sound", "keyboard"])

        add("browser", browser, [.browser], Self.browser, ["web", "pages", "stream", "mirror"])
        add("browser.openNewPages", String(localized: "Open New Pages"), in: browser, [.browser], Self.browser, ["automatic", "stream", "iphone"])
        add("browser.signIns", String(localized: "Sign-ins from Macs"), in: browser, [.browser], Self.browser, ["cookies", "site data", "login"])

        add("composer", composer, [.composer], Self.composer, ["message", "send", "keyboard"])
        add("composer.dismissKeyboard", String(localized: "Dismiss keyboard after sending"), in: composer, [.composer], Self.composer, ["keyboard"])
        add("composer.followUp", String(localized: "Follow-up while running"), in: composer, [.composer], Self.composer, ["queue", "steer"])
        add("composer.newTaskLaunch", String(localized: "New tasks start"), in: composer, [.composer], Self.composer,
            ["agent chat", "terminal", "task", "workspaces"])

        if available.chiefCalls {
            add("chiefCalls", String(localized: "Chief Calls"), [.chiefCalls], chiefCalls, ["voice", "openai", "api key", "call"])
        }

        add("notifications", notifications, [.notifications], Self.notifications, ["push", "alerts", "badges"])
        add("notifications.allow", String(localized: "Allow notifications"), in: notifications, [.notifications], Self.notifications, ["permission"])
        add("notifications.previews", String(localized: "Show previews"), in: notifications, [.notifications], Self.notifications, ["lock screen"])

        add("privacy", privacy, [.privacy], Self.privacy, ["security", "lock"])
        add("privacy.faceID", String(localized: "Require Face ID"), in: privacy, [.privacy], Self.privacy, ["passcode", "lock", "biometric", "touch id"])
        add("privacy.folders", String(localized: "Folders on Macs"), in: privacy, [.privacy, .folderAccess], Self.privacy, ["files", "browse", "access"])
        if available.diagnostics {
            // On the root itself: no page to push (`path` is empty), so the root scrolls to its row instead.
            add("diagnostics", String(localized: "mobile.diagnostics.share", defaultValue: "Share diagnostics", bundle: .module),
                [], Self.diagnostics, ["telemetry", "analytics", "usage", "privacy"])
            add("diagnostics.crashReports", String(localized: "mobile.diagnostics.crashReports", defaultValue: "Send crash reports", bundle: .module),
                [], Self.crashReports, ["crash", "crashes", "sentry", "privacy"])
        }

        if available.developer {
            add("developer", String(localized: "Developer"), [.developer], Self.developer,
                ["debug", "mock", "demo", "switches", "performance", "session timeline"])
        }
        if available.internalSettings {
            add("internal", InternalSettingsPage.title, [.internalSettings], internalSettings, ["testflight", "team"])
        }

        add("help", help, [.help], Self.help, ["support", "troubleshooting", "faq"])
        add("help.feedback", String(localized: "Send feedback"), in: help, [.help], Self.help, ["bug", "report", "issue"])
        add("help.diagnostics", String(localized: "Diagnostic code"), in: help, [.help], Self.help, ["copy logs", "logs", "support"])

        add("about", about, [.about], Self.about, ["version", "build", "cmux"])
        add("about.acknowledgements", String(localized: "Acknowledgements"), in: about, [.about, .acknowledgements], Self.about,
            ["licenses", "open source", "credits"])
        add("about.terms", String(localized: "Terms of Use"), in: about, [.about], Self.about, ["legal", "terms of service"])
        add("about.privacyPolicy", String(localized: "Privacy Policy"), in: about, [.about], Self.about, ["legal"])
        add("about.discord", String(localized: "Join the cmux Discord"), in: about, [.about], Self.about, ["community", "chat"])
        add("about.x", String(localized: "Follow @cmux on X"), in: about, [.about], Self.about, ["twitter", "social"])
        add("about.github", String(localized: "cmux on GitHub"), in: about, [.about], Self.about, ["source", "code"])
        return all
    }

    /// The entries `query` names, best first: every word of the query starts a word of the entry (its title,
    /// trail or keywords), case and accent folded. A title that starts with the whole query ranks first, then
    /// titles holding every word, then trail or keyword matches; ties keep the index's order.
    static func results(_ query: String, in entries: [SettingsSearchEntry]) -> [SettingsSearchEntry] {
        let needle = fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        var ranked: [(rank: Int, index: Int, entry: SettingsSearchEntry)] = []
        for (index, entry) in entries.enumerated() {
            let title = fold(entry.title)
            let titleWords = words(title)
            let otherWords = words(([entry.trail ?? ""] + entry.keywords).map(fold).joined(separator: " "))
            let rank: Int
            if title.hasPrefix(needle) {
                rank = 0
            } else if terms.allSatisfy({ term in titleWords.contains { $0.hasPrefix(term) } }) {
                rank = 1
            } else if terms.allSatisfy({ term in (titleWords + otherWords).contains { $0.hasPrefix(term) } }) {
                rank = 2
            } else {
                continue
            }
            ranked.append((rank, index, entry))
        }
        return ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.entry)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    /// Words split on anything that is not a letter or digit ("Follow-up" is "follow" and "up"; "@cmux" is "cmux").
    private static func words(_ text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }
}

/// The root's search results: one tile row per match, its page under the title, or the system's empty state.
struct SettingsSearchResults: View {
    let results: [SettingsSearchEntry]
    let query: String
    let open: (SettingsSearchEntry) -> Void

    var body: some View {
        if results.isEmpty {
            ContentUnavailableView.search(text: query)
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("settings.search.empty")
        } else {
            Section {
                ForEach(results) { entry in
                    Button { open(entry) } label: {
                        HStack(spacing: 8) {
                            SettingsSearchResultLabel(entry: entry)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.colors.label3)
                                .accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                    .accessibilityIdentifier("settings.search.result.\(entry.id)")
                }
            } header: {
                Text("Results")
            }
        }
    }
}

private struct SettingsSearchResultLabel: View {
    let entry: SettingsSearchEntry
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        CmuxMobileGutterRow(.fixed(SettingsTileMetrics.column(typeSize))) {
            SettingsTile(symbol: entry.symbol, tint: entry.tint)
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                UnbrokenText(entry.title).foregroundStyle(theme.colors.label)
                if let trail = entry.trail {
                    Text(verbatim: trail).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
#endif

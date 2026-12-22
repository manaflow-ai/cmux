#if os(iOS)
import CmuxMobileAuth
import CmuxMobileBillingUI
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxMobileScreenSharing
import SwiftUI
import UIKit
import UserNotifications

private let theme = CmuxMobileTheme.standard

/// Settings tab root (SPEC 9): inset grouped list on `bgGrouped`, leading
/// drawer circle, centered title, sub-pages pushed with the system edge swipe.
public struct SettingsScreen<Leading: ToolbarContent>: View {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    let settings: SettingsStore
    let leading: () -> Leading
    let inviteToTeam: (Team) -> Void
    /// PROTOTYPE (`duo.teams` = settings or menu): the team's page lists the teams to switch to (nil: it
    /// does not, the drawer switches).
    let switchTeam: ((String) -> Void)?
    /// Saves a team's color and icon: the same path as the sidebar's editor
    /// (`PUT /v1/teams/:id/prefs` when live, this iPhone only otherwise).
    let saveAppearance: (TeamAppearance, Team) -> Void
    /// The live service for the device list and account deletion (nil in mock mode).
    let directory: (any SettingsDeviceDirectory)?
    /// The Macs' terminal sizing policies (nil in mock mode).
    let sizing: (any TerminalSizingService)?
    /// The stack's path. Not an `@Binding`: SwiftUI counted a binding into the shell model as
    /// changed whenever the tab view above updated (every tab bar badge change), and ran this
    /// whole list again each time, twice per update, while the person scrolled it. ``body`` reads
    /// the path itself, so a change of the path still updates the stack.
    private let pathAccess: PathAccess
    private var path: [SettingsRoute] {
        get { pathAccess.binding.wrappedValue }
        nonmutating set { pathAccess.binding.wrappedValue = newValue }
    }
    let scrollRequest: String?
    /// Starts a live Chief call (Settings → Chief Calls' Call Chief); nil where calls can't start.
    let callChief: (() -> Void)?
    /// Screen Sharing with the account's Macs (nil in mock mode: no row).
    let screenSharing: ScreenSharingService?
    /// The account's Cloud pages (Cloud Machines, Automations) and Connect GitHub (nil: no Cloud rows).
    let cloudPages: SettingsCloudPages?
    private let callKeys = OpenAIKeyModel.shared
    private let callPreferences = VoiceCallPreferences.shared
    private let accentTheme = CmuxMobileAccentTheme.shared
    @State private var editingTeam: Team?
    /// One device list for the "Devices" count here and the Devices page.
    @State private var deviceList = SettingsDeviceList()
    @State private var notificationPermission: NotificationPermission?
    /// The search field's text (Search Settings, at the bottom).
    @State private var query = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    /// `wide` lays the root out beside its page, as the system Settings app on iPhone Duo's inner display.
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    // The v1-hidden features' developer switches (UnfinishedFeature): read so a flip redraws the rows.
    @AppStorage(UnfinishedFeature.chiefCalls.switchKey) private var chiefCallsSwitch = ""
    @AppStorage(UnfinishedFeature.voice.switchKey) private var voiceSwitch = ""
    @AppStorage(UnfinishedFeature.matchMacTheme.switchKey) private var matchMacThemeSwitch = ""
    @AppStorage(UnfinishedFeature.longPressMenus.switchKey) private var longPressMenusSwitch = ""

    public init(auth: CmuxMobileAuthModel, store: AppStore, settings: SettingsStore, path: Binding<[SettingsRoute]>, scrollRequest: String? = nil, directory: (any SettingsDeviceDirectory)? = nil, sizing: (any TerminalSizingService)? = nil, callChief: (() -> Void)? = nil, screenSharing: ScreenSharingService? = nil, cloudPages: SettingsCloudPages? = nil, inviteToTeam: @escaping (Team) -> Void, saveAppearance: @escaping (TeamAppearance, Team) -> Void, switchTeam: ((String) -> Void)? = nil, @ToolbarContentBuilder leading: @escaping () -> Leading) {
        self.scrollRequest = scrollRequest
        self.callChief = callChief
        self.screenSharing = screenSharing
        self.cloudPages = cloudPages
        self.directory = directory
        self.sizing = sizing
        self.auth = auth
        self.store = store
        self.settings = settings
        pathAccess = PathAccess(binding: path)
        self.inviteToTeam = inviteToTeam
        self.saveAppearance = saveAppearance
        self.switchTeam = switchTeam
        self.leading = leading
    }

    public var body: some View {
        #if DEBUG
        let _ = SettingsScrollProbe.noteBody()
        #endif
        let _ = path
        Group {
            if layoutClass == .wide { split } else { stack }
        }
        .cmuxMobileNeutralControlTint()
    }

    /// The phone layout: the root list, its pages pushed over it.
    private var stack: some View {
        NavigationStack(path: pathAccess.binding) {
            root(selection: nil)
                .navigationDestination(for: SettingsRoute.self) { route in
                    destination(route)
                }
        }
    }

    /// The wide layout (iPhone Duo's inner display, a regular × regular window), as the system
    /// Settings app lays out there: the root rows in the list column, the chosen page beside it in
    /// its own stack. The path stays the one source: its first route is the list's selection, the
    /// rest the detail's pushes, so search, links and a fold or unfold land on the same page.
    private var split: some View {
        let shown = SettingsSplitPath.shown(path)
        return NavigationSplitView {
            root(selection: Binding(get: { shown }, set: { path = SettingsSplitPath.selecting($0) }))
                .environment(\.settingsRowValuesHidden, true)
                // The list stays beside its page, as the system Settings app's does: no toggle to hide it.
                .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack(path: Binding(get: { SettingsSplitPath.pushes(path) },
                                          set: { path = SettingsSplitPath.path(shown: shown, pushes: $0) })) {
                destination(shown)
                    .navigationDestination(for: SettingsRoute.self) { route in
                        destination(route)
                    }
            }
            // Another row is a new page, as a push is.
            .id(shown)
        }
    }

    /// The root rows: a selection list in the split, plain rows that push in the stack.
    @ViewBuilder private func rootList(selection: Binding<SettingsRoute?>?) -> some View {
        if let selection {
            List(selection: selection) { rootRows }
        } else {
            List { rootRows }
        }
    }

    private func root(selection: Binding<SettingsRoute?>?) -> some View {
            ScrollViewReader { proxy in
            rootList(selection: selection)
            .searchable(text: $query, placement: .toolbar, prompt: Text("Search Settings"))
            // 20 pt from the search field to the first card (SPEC 2.3: the inset groups' 20 pt margin, on
            // the 4 pt grid). The margin adds to the list's own top inset, so it is the difference.
            .contentMargins(.top, SettingsRootMetrics.searchToFirstCard - SettingsRootMetrics.listTopInset,
                            for: .scrollContent)
            .onChange(of: scrollRequest) { _, target in
                guard let target else { return }
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { proxy.scrollTo(target, anchor: target == "bottom" ? .bottom : .top) }
            }
            #if DEBUG
            .background { SettingsScrollProbe.Attach() }
            #endif
            // The list column is the system's sidebar list, as the Settings app's on iPhone Duo's inner
            // display: plain rows and a selection pill, not the phone's cards.
            .settingsRootListStyle(sidebar: selection != nil)
            .environment(\.defaultMinListRowHeight, theme.metrics.settingsRowHeight)
            .scrollContentBackground(.hidden)
            .settingsListWidth()
            // The list column on the plain background beside the page's grouped one, as the system Settings app.
            .background((selection != nil ? theme.colors.bg : theme.colors.bgGrouped).color.ignoresSafeArea())
            .navigationTitle(MobileNavigationText.settings)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { leading() }
            .sheet(item: $editingTeam) { team in
                TeamAppearanceEditor(team: team) { saveAppearance($0, team) }
            }
            // The count follows the account's Macs as discovery finds them.
            .task(id: store.accountMacCount) { await deviceList.load(directory) }
            // Screen Sharing hidden while its page shows (its DEV switch, UnfinishedFeature): the
            // page goes rather than stand empty.
            .onChange(of: screenSharing == nil) { _, gone in
                if gone { path.removeAll { $0 == .screenSharing } }
            }
            // The same for the other v1-hidden pages.
            .onChange(of: showsChiefCalls) { _, shows in
                if !shows { path.removeAll { $0 == .chiefCalls } }
            }
            .onChange(of: showsLongPressMenus) { _, shows in
                if !shows { path.removeAll { $0 == .longPressMenus } }
            }
            .onAppear { Task { notificationPermission = await NotificationPermission.current() } }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { notificationPermission = await NotificationPermission.current() }
            }
            }
    }

    /// The root's sections, or the search results while a query is typed.
    @ViewBuilder private var rootRows: some View {
              if searchText.isEmpty {
                accountSection.id("top")
                // Plan: the current plan and the App Store plans screen; nothing
                // when the root injected no billing model (billing off in v1,
                // BillingGate; mock, DEBUG, staging).
                MobileSettingsPlanSection()
                if let team = store.activeTeam {
                    Section {
                        NavigationLink(value: SettingsRoute.team) {
                            // The avatar centered on the icon column: the name at the other titles' x.
                            CmuxMobileGutterRow(.fixed(SettingsTileMetrics.column(typeSize))) {
                                // At the tiles' side, not SettingsTeamAvatar's own scale: same 2D size as every tile.
                                TeamAvatar(name: team.name, colorHex: team.appearance.colorHex,
                                           emoji: team.appearance.emoji, size: SettingsTileMetrics.side(typeSize),
                                           transparent: team.appearance.isTransparent)
                            } content: {
                                UnbrokenText(team.name)
                            }
                        }
                    }
                }
                Section {
                    // The Macs as a count badge, as other terminal apps count their remote hosts.
                    NavigationLink(value: SettingsRoute.devices) {
                        tileLabel("Devices", SettingsSearchIndex.devices, badge: devicesValue)
                    }
                    .accessibilityIdentifier("settings.devices")
                    // "Connection", never Transport/WireGuard: TransportKind's note (App Review, 2026-12-05).
                    NavigationLink(value: SettingsRoute.transport) {
                        SettingsTileLabel(verbatim: TransportPage.title, symbol: SettingsSearchIndex.connection.symbol,
                                          tint: SettingsSearchIndex.connection.tint, value: transportValue)
                    }
                    .accessibilityIdentifier("settings.transport")
                    if screenSharing != nil {
                        NavigationLink(value: SettingsRoute.screenSharing) {
                            tileLabel("Screen Sharing", SettingsSearchIndex.screenSharing)
                        }
                        .accessibilityIdentifier("settings.screenSharing")
                    }
                }
                if let cloudPages, CloudGate.enabled {
                    // The Mac's Automations and Artifacts pages and Connect GitHub, with this account's own sign-in.
                    Section {
                        NavigationLink(value: SettingsRoute.cloudMachines) {
                            tileLabel("Cloud Machines", SettingsSearchIndex.cloudMachines)
                        }
                        .accessibilityIdentifier("settings.cloudMachines")
                        NavigationLink(value: SettingsRoute.automations) {
                            tileLabel("Automations", SettingsSearchIndex.automations)
                        }
                        .accessibilityIdentifier("settings.automations")
                        cloudPages.connectGitHub()
                            .labelStyle(SettingsTileLabelStyle(symbol: "link", tint: .graphite))
                    }
                }
                Section {
                    NavigationLink(value: SettingsRoute.general) {
                        tileLabel("General", SettingsSearchIndex.general)
                    }
                    .accessibilityIdentifier("settings.general")
                    NavigationLink(value: SettingsRoute.appearance) {
                        tileLabel("Appearance", SettingsSearchIndex.appearance, value: appearanceValue)
                    }
                    .accessibilityIdentifier("settings.appearancePage")
                    NavigationLink(value: SettingsRoute.terminal) {
                        tileLabel("Terminal", SettingsSearchIndex.terminal, value: "\(settings.terminalFontSize) pt")
                    }
                    .accessibilityIdentifier("settings.terminal")
                    NavigationLink(value: SettingsRoute.browser) {
                        tileLabel("Browser", SettingsSearchIndex.browser,
                                  value: settings.browserOpenDefault == .phone && CmuxMobileDevice.isPad
                                    ? String(localized: "On iPad") : settings.browserOpenDefault.shortTitle)
                    }
                    .accessibilityIdentifier("settings.browser.row")
                    NavigationLink(value: SettingsRoute.composer) {
                        tileLabel("Composer", SettingsSearchIndex.composer, value: settings.followUp.title)
                    }
                    .accessibilityIdentifier("settings.composer")
                    if showsChiefCalls {
                        NavigationLink(value: SettingsRoute.chiefCalls) {
                            tileLabel("Chief Calls", SettingsSearchIndex.chiefCalls,
                                      value: callKeys.hasKey ? callPreferences.model.title : String(localized: "Not set up"))
                        }
                        .accessibilityIdentifier("settings.chiefCalls.row")
                    }
                }
                .id("appearance")
                Section {
                    NavigationLink(value: SettingsRoute.notifications) {
                        tileLabel("Notifications", SettingsSearchIndex.notifications,
                                  value: notificationPermission?.rootValue(push: BuildCapabilities.current.push))
                    }
                    .accessibilityIdentifier("settings.notifications")
                    NavigationLink(value: SettingsRoute.privacy) {
                        tileLabel("Privacy & Security", SettingsSearchIndex.privacy,
                                  value: settings.requireFaceID ? String(localized: "Face ID") : nil)
                    }
                    .accessibilityIdentifier("settings.privacy")
                }
                if showsDeveloper || InternalSettings.isAvailable {
                    Section {
                        if showsDeveloper {
                            NavigationLink(value: SettingsRoute.developer) {
                                tileLabel("Developer", SettingsSearchIndex.developer)
                            }
                            .accessibilityIdentifier("settings.developer")
                        }
                        // Only in cmux INTERNAL, the team's own TestFlight build: one row to its own page.
                        if InternalSettings.isAvailable {
                            NavigationLink(value: SettingsRoute.internalSettings) {
                                SettingsTileLabel(verbatim: InternalSettingsPage.title, symbol: SettingsSearchIndex.internalSettings.symbol,
                                                  tint: SettingsSearchIndex.internalSettings.tint)
                            }
                            .accessibilityIdentifier("settings.internal")
                        }
                    }
                }
                Section {
                    // Help, Troubleshooting and Support, Send feedback, Diagnostics and Copy Logs: one nested page.
                    NavigationLink(value: SettingsRoute.help) {
                        tileLabel("Help", SettingsSearchIndex.help)
                    }
                    .accessibilityIdentifier("settings.help")
                    NavigationLink(value: SettingsRoute.about) {
                        tileLabel("About", SettingsSearchIndex.about, value: VersionFooter.version)
                    }
                    .accessibilityIdentifier("settings.about")
                }
                Section {
                    SignOutRow(auth: auth)
                } footer: {
                    VersionFooter().id("bottom")
                }
              } else {
                // Search: every page and setting this launch can show, each pushing the pages that hold it.
                SettingsSearchResults(results: SettingsSearchIndex.results(searchText, in: SettingsSearchIndex.entries(searchAvailability)),
                                      query: searchText) { entry in
                    path = entry.path
                }
              }
    }

    /// Settings > Chief Calls, the OpenAI key page of calls and voice mode: while either shows
    /// (UnfinishedFeature.chiefCalls and .voice, both hidden for v1).
    private var showsChiefCalls: Bool { showsCalls || UnfinishedFeature.voice.isEnabled(stored: voiceSwitch) }
    /// Its Call Chief button only while calls show.
    private var showsCalls: Bool { UnfinishedFeature.chiefCalls.isEnabled(stored: chiefCallsSwitch) }
    /// Appearance > Match Mac theme (UnfinishedFeature.matchMacTheme, hidden for v1).
    private var showsMatchMacTheme: Bool { UnfinishedFeature.matchMacTheme.isEnabled(stored: matchMacThemeSwitch) }
    /// Settings > Long-Press Menus (UnfinishedFeature.longPressMenus, hidden for v1).
    private var showsLongPressMenus: Bool { UnfinishedFeature.longPressMenus.isEnabled(stored: longPressMenusSwitch) }

    /// The query, trimmed: empty draws the root, anything else the results.
    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The rows this launch shows, so search never leads to a hidden page.
    private var searchAvailability: SettingsSearchAvailability {
        SettingsSearchAvailability(
            team: store.activeTeam?.name, screenSharing: screenSharing != nil, chiefCalls: showsChiefCalls,
            longPressMenus: showsLongPressMenus, matchMacTheme: showsMatchMacTheme, cloud: cloudPages != nil && CloudGate.enabled,
            internalSettings: InternalSettings.isAvailable, developer: showsDeveloper)
    }

    /// Settings → Developer: always in DEBUG, else only for an account granted the session timeline.
    private var showsDeveloper: Bool { DeveloperPage.isAvailable }

    /// Appearance's root value: the mode the cards pick.
    private var appearanceValue: String {
        switch settings.appearance {
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        case .system: String(localized: "Automatic")
        }
    }

    /// A root row with its tile.
    private func tileLabel(_ title: LocalizedStringResource, _ icon: (symbol: String, tint: SettingsTint),
                           value: String? = nil, badge: String? = nil) -> SettingsTileLabel {
        SettingsTileLabel(title, symbol: icon.symbol, tint: icon.tint, value: value, badge: badge)
    }

    /// The Devices page's Mac rows, counted; no value until they load.
    private var devicesValue: String? {
        SettingsDeviceRows.rootValue(service: deviceList.devices, hasService: directory != nil,
                                     liveMacs: store.teams.flatMap(\.macs))
    }

    /// What registered feature rows and pages read (``SettingsFeatureRows``).
    private var rowContext: SettingsRowContext {
        SettingsRowContext(auth: auth, store: store, settings: settings)
    }

    private var transportValue: String {
        #if DEBUG
        return settings.transport.settingsValue(blockUDP: DeveloperOptions.blockUDP, relayOnly: DeveloperOptions.relayOnly)
        #else
        return settings.transport.title
        #endif
    }

    @ViewBuilder private var accountSection: some View {
        if let user = auth.user {
            Section {
                NavigationLink(value: SettingsRoute.account) {
                    // The initials on a tile in the icon column, so the name starts at every other title's x.
                    CmuxMobileGutterRow(.fixed(SettingsTileMetrics.column(typeSize))) {
                        SettingsInitialsTile(initials: user.initials)
                    } content: {
                        VStack(alignment: .leading, spacing: 2) {
                            UnbrokenText(user.name, weight: .semibold)
                            if let email = user.email {
                                EmailText(email).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder private func destination(_ route: SettingsRoute) -> some View {
        switch route {
        case .account: AccountPage(auth: auth, directory: directory)
        case .team:
            if let team = store.activeTeam {
                TeamPage(team: team, auth: auth, edit: { editingTeam = team }, invite: { inviteToTeam(team) },
                         teams: switchTeam == nil ? [] : store.teams, switchTeam: switchTeam)
            }
        case .transport: TransportPage(settings: settings, store: store, relayAvailable: directory?.relayAvailable)
        case .devices: DevicesPage(store: store, directory: directory, list: deviceList)
        case .terminal: TerminalPage(settings: settings)
        case .terminalSizing: TerminalSizingMacsPage(store: store)
        case .terminalSizingMac(let macID): TerminalSizingMacPage(macID: macID, store: store, service: sizing)
        case .composer: ComposerPage(settings: settings)
        case .browser: BrowserSettingsPage(settings: settings, store: store)
        case .browserSignInsMac(let macID): BrowserSignInsMacPage(macID: macID, store: store)
        case .folderAccess: FolderAccessPage(store: store)
        case .folderAccessMac(let macID): FolderAccessMacPage(macID: macID, store: store)
        case .accentColor: AccentColorPage(accents: accentTheme)
        case .notifications: NotificationsPage(settings: settings, macs: store.notificationMacs,
                                                       permission: notificationPermission)
        case .acknowledgements: AcknowledgementsPage()
        case .help: HelpPage()
        case .chiefCalls: ChiefCallsPage(keys: callKeys, preferences: callPreferences, callChief: showsCalls ? callChief : nil)
        case .screenSharing:
            if let screenSharing { ScreenSharingPage(service: screenSharing) }
        case .cloudMachines:
            cloudPages?.machines()
        case .automations:
            cloudPages?.automations()
        case .longPressMenus:
            LongPressMenusPage()
        case .general: GeneralPage(settings: settings, context: rowContext)
        case .appearance: AppearancePage(settings: settings, accents: accentTheme)
        case .privacy: PrivacyPage(settings: settings, store: store)
        case .developer:
            if showsDeveloper { DeveloperPage(auth: auth, store: store, context: rowContext) }
        case .about: AboutPage()
        case .internalSettings:
            if InternalSettings.isAvailable { InternalSettingsPage() }
        case .devSwitches:
            #if DEBUG
            DevSwitchesPage()
            #else
            EmptyView()
            #endif
        case .feature(let id):
            if let page = SettingsFeatureRows.page(id)?.destination { page(rowContext) }
        }
    }
}

private extension View {
    @ViewBuilder func settingsRootListStyle(sidebar: Bool) -> some View {
        if sidebar { listStyle(.sidebar) } else { listStyle(.insetGrouped) }
    }
}

/// How the wide layout reads and writes ``SettingsScreen``'s one path: its first route is the
/// list's selection, the rest the detail's pushes. An empty path shows General, as the system
/// Settings app opens on it beside its list, without writing it, so a fold back to the phone layout
/// still opens on the root.
enum SettingsSplitPath {
    /// The page beside the list.
    static func shown(_ path: [SettingsRoute]) -> SettingsRoute { path.first ?? .general }

    /// What the detail's stack pushed over that page.
    static func pushes(_ path: [SettingsRoute]) -> [SettingsRoute] { Array(path.dropFirst()) }

    /// The path once the list picks a row: that page alone, nothing pushed over it.
    static func selecting(_ route: SettingsRoute?) -> [SettingsRoute] { route.map { [$0] } ?? [] }

    /// The path once the detail's stack changes.
    static func path(shown: SettingsRoute, pushes: [SettingsRoute]) -> [SettingsRoute] { [shown] + pushes }
}

/// ``SettingsScreen``'s path binding, wrapped so SwiftUI doesn't treat it as one of the view's
/// dynamic properties (see `pathAccess`).
private struct PathAccess {
    let binding: Binding<[SettingsRoute]>
}

/// Pushed settings pages.
public enum SettingsRoute: Hashable, Sendable {
    case account, team, transport, devices, terminal, composer, notifications, acknowledgements
    /// Help: the help links, Send feedback, and Diagnostics (Share diagnostics, the diagnostic code, Copy Logs).
    case help
    /// Browser → Open New Pages: on this iPhone, streamed from the Mac, or Automatic.
    case browser
    /// Browser → Sign-ins from Macs → one Mac's page (Ask, Always Allow, Never Allow).
    case browserSignInsMac(String)
    /// Folders on Macs: whether this iPhone may browse each Mac's folders.
    case folderAccess
    /// Folders on Macs → one Mac's page (Ask, Allow, Don't Allow).
    case folderAccessMac(String)
    /// Chief Calls: the OpenAI API key, model and voice for live calls with Chief.
    case chiefCalls
    /// Terminal → Terminal Size When Shared, and one Mac's page under it.
    case terminalSizing
    case terminalSizingMac(String)
    /// Screen Sharing: see and control the account's Macs.
    case screenSharing
    /// Appearance → Accent color: the one accent every chrome tint reads.
    case accentColor
    /// Cloud → Cloud Machines (the account's Cloud machines).
    case cloudMachines
    /// Cloud → Automations (the account's Cloud automations).
    case automations
    /// Long-Press Menus: the menu items the person hid (General → Long-Press Menus).
    case longPressMenus
    /// The root's section pages: General (lists, haptics), Appearance (mode, accent), Privacy & Security
    /// (Face ID, Folders on Macs, diagnostics), Developer (DEBUG, or a granted session timeline) and About.
    case general, appearance, privacy, developer, about
    /// Developer → Switches: every developer switch (``DevSwitches``) with its picker (DEBUG and Demo builds).
    case devSwitches
    /// Internal: the choices only cmux INTERNAL offers (``InternalSettings``), its own page.
    case internalSettings
    /// A registered feature's own page (``SettingsFeatureRows/destination``), by its id.
    case feature(String)

    /// The route named by its case name (DEBUG launch arguments). The old
    /// name "pairedMacs" opens Devices.
    public init?(name: String) {
        if name == "pairedMacs" {
            self = .devices
            return
        }
        // `folderAccessMac:<mac id>`: one Mac's Folders on Macs page (its captures).
        if name.hasPrefix("folderAccessMac:"), name.count > "folderAccessMac:".count {
            self = .folderAccessMac(String(name.dropFirst("folderAccessMac:".count)))
            return
        }
        let all: [SettingsRoute] = [.account, .team, .transport, .devices, .terminal, .terminalSizing, .composer, .browser, .notifications,
                                    .folderAccess, .acknowledgements, .chiefCalls, .screenSharing, .accentColor, .cloudMachines, .automations,
                                    .longPressMenus, .devSwitches, .help, .internalSettings,
                                    .general, .appearance, .privacy, .developer, .about]
        guard let route = all.first(where: { "\($0)" == name }) else {
            // A registered feature's page, by its id (SettingsFeatureRows).
            guard SettingsFeatureRows.page(name) != nil else { return nil }
            self = .feature(name)
            return
        }
        // Screen Sharing's page only while the feature shows (UnfinishedFeature, hidden for v1).
        if route == .screenSharing, !UnfinishedFeature.screenSharing.isEnabled() { return nil }
        // The other v1-hidden pages the same way.
        if route == .chiefCalls, !UnfinishedFeature.chiefCalls.isEnabled(), !UnfinishedFeature.voice.isEnabled() { return nil }
        if route == .longPressMenus, !UnfinishedFeature.longPressMenus.isEnabled() { return nil }
        // Internal only where the build offers it (cmux INTERNAL).
        if route == .internalSettings, !InternalSettings.isAvailable { return nil }
        // No Cloud on the iPhone for now (CloudGate).
        if route == .cloudMachines || route == .automations, !CloudGate.enabled { return nil }
        self = route
    }
}

/// A settings row icon: a line symbol fitted in a 19 pt square, in the 22 pt column, both growing with
/// Dynamic Type up to twice their size.
struct SettingsIcon: View {
    let glyph: SettingsGlyph
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ symbol: String) {
        self.glyph = .symbol(symbol)
    }

    init(_ glyph: SettingsGlyph) {
        self.glyph = glyph
    }

    var body: some View {
        // The grouped lists' icon column, the one header and footer text start after.
        // Fitted into one square box rather than set at a font size, so a wide symbol (Haptic feedback's)
        // takes the same 2D bounds as a compact one and every icon in a list reads as one size.
        let box = min(size, 34) * 1.12
        glyph.image
            .resizable()
            .scaledToFit()
            .frame(width: box, height: box)
            .frame(width: CmuxMobileListColumn.grouped(typeSize).mark)
    }
}

/// The Settings root's own spacing.
enum SettingsRootMetrics {
    /// From the search field's bottom to the first card's top.
    static let searchToFirstCard: CGFloat = 20
    /// The inset-grouped list's own gap under the search field, measured on iOS 27.2 (11 pt with no
    /// margin; a 20 pt `contentMargins(.top:)` gave 30).
    static let listTopInset: CGFloat = 11
}

/// A row label on a pushed Settings page, in the pages' plain style: the title at the row's edge, an
/// optional one-line-or-more detail under it in the secondary color (what a footer said, inside the row),
/// and a trailing value. No icon: the root's tiles name the sections; inside them the titles carry the row.
/// An action row (opens a link, copies, invites, signs out) passes `action:` and gets a line icon before
/// the title. At accessibility text sizes the value goes under the title, so the title never breaks mid-word.
struct SettingsLabel: View {
    let title: String
    let glyph: SettingsGlyph?
    let value: String?
    let detail: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: LocalizedStringResource, value: String? = nil, detail: LocalizedStringResource? = nil) {
        self.init(verbatim: String(localized: title), value: value, detail: detail.map { String(localized: $0) })
    }

    init(verbatim title: String, value: String? = nil, detail: String? = nil) {
        self.title = title
        self.glyph = nil
        self.value = value
        self.detail = detail
    }

    init(_ title: LocalizedStringResource, action symbol: String, value: String? = nil) {
        self.init(verbatim: String(localized: title), action: symbol, value: value)
    }

    init(verbatim title: String, action symbol: String, value: String? = nil) {
        self.init(verbatim: title, action: .symbol(symbol), value: value)
    }

    init(verbatim title: String, action glyph: SettingsGlyph, value: String? = nil) {
        self.title = title
        self.glyph = glyph
        self.value = value
        self.detail = nil
    }

    var body: some View {
        HStack(spacing: CmuxMobileListColumn.groupedGap) {
            if let glyph {
                SettingsIcon(glyph).foregroundStyle(theme.colors.label)
            }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    UnbrokenText(title).foregroundStyle(theme.colors.label)
                    if let value {
                        // Unbroken like the title: at AX5 the root's Browser value broke as "Automat-" / "ic".
                        UnbrokenText(value).foregroundStyle(theme.colors.label2)
                    }
                    detailText
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                    detailText
                }
                if let value {
                    Spacer(minLength: 8)
                    Text(value).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2).lineLimit(1)
                }
            }
        }
        .padding(.vertical, detail == nil ? 0 : 3)
    }

    @ViewBuilder private var detailText: some View {
        if let detail {
            Text(verbatim: detail)
                .font(.footnote)
                .foregroundStyle(theme.colors.label2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One choice of a single-choice list (Transport, Browser): an optional icon in the icon column, the
/// title, a one-line-or-more detail under it, and the checkmark on the chosen row. Every choice page
/// draws its rows with this, so they share one type ramp, press fill, haptic and checkmark.
struct SettingsChoiceRow: View {
    let title: String
    let detail: String?
    let symbol: String?
    let selected: Bool
    let choose: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, detail: String? = nil, symbol: String? = nil, selected: Bool, choose: @escaping () -> Void) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.selected = selected
        self.choose = choose
    }

    var body: some View {
        Button {
            guard !selected else { return }
            choose()
            theme.haptics.selection()
        } label: {
            HStack(alignment: .center, spacing: CmuxMobileListColumn.groupedGap) {
                // At accessibility sizes the icon goes, so the title keeps the width for whole words
                // (beside an icon and the checkmark, "Automatic" broke mid-word at AX5).
                if let symbol, !typeSize.isAccessibilitySize {
                    SettingsIcon(symbol).foregroundStyle(theme.colors.label).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    UnbrokenText(title).foregroundStyle(theme.colors.label)
                    if let detail {
                        Text(detail)
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.colors.label)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, detail == nil ? 0 : 4)
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A disclosure row drawn like the other settings rows: the label in the icon and text columns, and
/// the same small gray chevron the navigation rows end with, turned down while open (the system
/// style drew a bold chevron in the tint, unlike every row around it).
struct SettingsDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(theme.motion.snap.animation.unlessReduceMotion) { configuration.isExpanded.toggle() }
            } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.colors.label3)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(configuration.isExpanded ? "Expanded" : "Collapsed"))
            if configuration.isExpanded {
                // Under the title, on the page's text column.
                VStack(alignment: .leading, spacing: 10) {
                    configuration.content
                }
                .padding(.top, 10)
                .cmuxMobileTextColumn()
                .transition(.opacity)
            }
        }
    }
}

extension TransportKind {
    /// Its icon on the Transport page.
    var settingsSymbol: String {
        switch self {
        case .wireguard: "link"
        case .webrtc: "point.3.connected.trianglepath.dotted"
        case .tailscale: "network"
        }
    }
}

/// An email address on one line: shrinks, then truncates in the middle;
/// never hyphenated.
struct EmailText: View {
    let email: String

    init(_ email: String) {
        self.email = email
    }

    var body: some View {
        Text(verbatim: email)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .truncationMode(.middle)
    }
}

/// A team avatar that grows with Dynamic Type (up to twice its size).
struct SettingsTeamAvatar: View {
    let team: Team
    let size: CGFloat
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        TeamAvatar(
            name: team.name, colorHex: team.appearance.colorHex, emoji: team.appearance.emoji,
            size: size * min(scale, 2), transparent: team.appearance.isTransparent
        )
    }
}

extension NotificationPermission {
    /// The system's current answer (nil outside an app bundle).
    static func current() async -> NotificationPermission? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .on
        case .denied: return .off
        case .notDetermined: return .notDetermined
        @unknown default: return nil
        }
    }
}

struct LinkRow: View {
    let title: LocalizedStringResource
    let glyph: SettingsGlyph
    let url: String
    @Environment(\.openURL) private var openURL

    init(_ title: LocalizedStringResource, symbol: String, url: String) {
        self.init(title, glyph: .symbol(symbol), url: url)
    }

    /// A brand's logo (About → Community) as the row's icon, drawn as the line icons are.
    init(_ title: LocalizedStringResource, glyph: SettingsGlyph, url: String) {
        self.title = title
        self.glyph = glyph
        self.url = url
    }

    var body: some View {
        Button {
            if let url = URL(string: url) { openURL(url) }
        } label: {
            HStack {
                SettingsLabel(verbatim: String(localized: title), action: glyph)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.colors.label3)
            }
        }
    }
}

/// Initials in a circle on `surfaceRaised` (Claude's "AA").
struct UserInitials: View {
    let initials: String
    let size: CGFloat
    let background: CmuxMobileColorToken
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    /// Raised gray inside a row; white on the light grouped background
    /// (Account's header, which has no row).
    static let onGrouped = CmuxMobileColorToken(dark: CmuxMobileRGBA(hex: "#2C2C2E"), light: CmuxMobileRGBA(hex: "#FFFFFF"))

    init(_ initials: String, size: CGFloat, background: CmuxMobileColorToken = theme.colors.surfaceRaised) {
        self.initials = initials
        self.size = size
        self.background = background
    }

    var body: some View {
        let size = size * min(scale, 2)
        Text(initials)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(theme.colors.label)
            .frame(width: size, height: size)
            .background(background, in: .circle)
            .accessibilityHidden(true)
    }
}

#if DEBUG
/// Settings → Developer's rows (DEBUG and Demo builds; ``DeveloperPage``): demo toggles read at launch,
/// so a phone demo needs no launch arguments. Relay only lives on the
/// Transport page.
struct DeveloperSection: View {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    /// What registered developer rows read (``SettingsFeatureRows``).
    let context: SettingsRowContext
    @AppStorage(DeveloperOptions.mockDataKey) private var mockData = false
    @AppStorage(DeveloperOptions.launchDemoKey) private var launchDemo = ""
    @AppStorage(DeveloperOptions.slowApprovalKey) private var slowApproval = false
    @AppStorage(DevSwitches.key(StressMockFleet.switchName)) private var stressMock = "off"
    @State private var launchedWithMock = DeveloperOptions.mockData
    /// The Cloud service this launch uses and where it came from (the tag's `CMUX_NEXT_CLOUD_BACKEND`,
    /// kept from an earlier launch, a rig's variable, or the build's own).
    @State private var cloudBackend = CloudBackendOverride.cloudService(
        environment: ProcessInfo.processInfo.environment,
        infoValue: Bundle.main.object(forInfoDictionaryKey: "CmuxMobileCloudAPIBase") as? String,
        defaults: .standard, debug: true)

    var body: some View {
        let mock = DeveloperOptions.mockSwitch(stored: mockData)
        Section {
            TransportDetails(store: store)
            Toggle(isOn: Binding(get: { mock.on }, set: { mockData = $0 })) {
                SettingsLabel("Mock (layout only)")
            }
            .disabled(mock.forced)
            .accessibilityIdentifier("settings.developer.mock")
            // Mock approvals wait 2 s, so "Sending…" can be seen.
            Toggle(isOn: $slowApproval) {
                SettingsLabel("Slow mock approval")
            }
            .disabled(!mock.on)
            Picker(selection: $launchDemo) {
                Text("None").tag("")
                ForEach(DeveloperOptions.demos, id: \.id) { demo in
                    Text(verbatim: demo.title).tag(demo.id)
                }
            } label: {
                SettingsLabel("Demo at next launch")
            }
            .pickerStyle(.menu)
            // Rows features register (SettingsFeatureRowCatalog.swift; Switches among them), each in its own file.
            SettingsFeatureRowList(placement: .developer, context: context)
            HStack {
                SettingsLabel("Service")
                Spacer()
                Text(verbatim: auth.apiBaseURL?.host() ?? (auth.isMock ? "Mock" : "None"))
                    .foregroundStyle(theme.colors.label3)
                    .lineLimit(1)
            }
            // No Cloud on the iPhone for now (CloudGate): no Cloud backend to name.
            if CloudGate.enabled {
                HStack {
                    SettingsLabel("Cloud backend")
                    Spacer()
                    Text(verbatim: cloudBackend?.label ?? "None")
                        .foregroundStyle(theme.colors.label3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityIdentifier("settings.developer.cloudBackend")
            }
            if mockData != launchedWithMock || !launchDemo.isEmpty {
                Button(role: .destructive) {
                    exit(0)
                } label: {
                    SettingsLabel("Quit to apply", action: "arrow.clockwise")
                }
            }
        } header: {
            Text("Developer")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(mock.forced ? "Set by the launch environment." : "Sample user, teams and Macs for checking layout. Applies at next launch.")
                Text("Dev test account: enter 42 as the email.")
            }
        }
        if stressMock == "on" { StressMockSection(store: store) }
    }
}
#endif

/// "Version 1.0 (123) · tag", centered, text only.
struct VersionFooter: View {
    /// The marketing version alone ("1.0"): the root's About value.
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    /// "Version 1.0 (123) · tag".
    static var line: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = info["CFBundleVersion"] as? String ?? "1"
        let tag = (info["CmuxMobileTag"] as? String).flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        return "Version \(version) (\(build))" + (tag.map { " · \($0)" } ?? "")
    }

    var body: some View {
        Text(verbatim: Self.line)
            .font(theme.type.legal)
            .foregroundStyle(theme.colors.label3)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        .padding(.top, 28)
        .accessibilityElement(children: .combine)
    }
}
#endif

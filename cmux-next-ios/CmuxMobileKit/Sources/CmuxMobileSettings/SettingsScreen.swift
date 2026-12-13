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
    @Bindable private var macTheme = CmuxMobileMacTheme.shared
    @State private var editingTeam: Team?
    /// One device list for the "Devices" count here and the Devices page.
    @State private var deviceList = SettingsDeviceList()
    @State private var notificationPermission: NotificationPermission?
    @Environment(\.scenePhase) private var scenePhase
    // The v1-hidden features' developer switches (UnfinishedFeature): read so a flip redraws the rows.
    @AppStorage(UnfinishedFeature.chiefCalls.switchKey) private var chiefCallsSwitch = ""
    @AppStorage(UnfinishedFeature.voice.switchKey) private var voiceSwitch = ""
    @AppStorage(UnfinishedFeature.matchMacTheme.switchKey) private var matchMacThemeSwitch = ""
    @AppStorage(UnfinishedFeature.longPressMenus.switchKey) private var longPressMenusSwitch = ""

    public init(auth: CmuxMobileAuthModel, store: AppStore, settings: SettingsStore, path: Binding<[SettingsRoute]>, scrollRequest: String? = nil, directory: (any SettingsDeviceDirectory)? = nil, sizing: (any TerminalSizingService)? = nil, callChief: (() -> Void)? = nil, screenSharing: ScreenSharingService? = nil, cloudPages: SettingsCloudPages? = nil, inviteToTeam: @escaping (Team) -> Void, saveAppearance: @escaping (TeamAppearance, Team) -> Void, @ToolbarContentBuilder leading: @escaping () -> Leading) {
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
        self.leading = leading
    }

    public var body: some View {
        @Bindable var settings = settings
        #if DEBUG
        let _ = SettingsScrollProbe.noteBody()
        #endif
        let _ = path
        NavigationStack(path: pathAccess.binding) {
            ScrollViewReader { proxy in
            List {
                accountSection.id("top")
                // Plan: the current plan and the App Store plans screen; nothing
                // when the root injected no billing model (billing off in v1,
                // BillingGate; mock, DEBUG, staging).
                MobileSettingsPlanSection()
                if let team = store.activeTeam {
                    Section {
                        NavigationLink(value: SettingsRoute.team) {
                            // The avatar centered on the icon column: the name at the other titles' x.
                            CmuxMobileGutterRow {
                                SettingsTeamAvatar(team: team, size: 28)
                            } content: {
                                UnbrokenText(team.name)
                            }
                        }
                    }
                }
                Section {
                    NavigationLink(value: SettingsRoute.devices) {
                        SettingsLabel("Devices", symbol: "laptopcomputer.and.iphone", value: devicesValue)
                    }
                    .accessibilityIdentifier("settings.devices")
                    if screenSharing != nil {
                        NavigationLink(value: SettingsRoute.screenSharing) {
                            SettingsLabel("Screen Sharing", symbol: "rectangle.on.rectangle")
                        }
                        .accessibilityIdentifier("settings.screenSharing")
                    }
                } header: {
                    Text("Connection").cmuxBrandSectionHeader()
                }
                if let cloudPages, CloudGate.enabled {
                    // The Mac's Automations and Artifacts pages and Connect GitHub, with this account's own sign-in.
                    Section {
                        NavigationLink(value: SettingsRoute.cloudMachines) {
                            SettingsLabel("Cloud Machines", symbol: "cloud")
                        }
                        .accessibilityIdentifier("settings.cloudMachines")
                        NavigationLink(value: SettingsRoute.automations) {
                            SettingsLabel("Automations", symbol: "clock.badge.checkmark")
                        }
                        .accessibilityIdentifier("settings.automations")
                        cloudPages.connectGitHub()
                    } header: {
                        Text("Cloud").cmuxBrandSectionHeader()
                    }
                }
                Section {
                    if showsChiefCalls {
                        NavigationLink(value: SettingsRoute.chiefCalls) {
                            SettingsLabel("Chief Calls", symbol: "phone",
                                          value: callKeys.hasKey ? callPreferences.model.title : String(localized: "Not set up"))
                        }
                        .accessibilityIdentifier("settings.chiefCalls.row")
                    }
                    NavigationLink(value: SettingsRoute.terminal) {
                        SettingsLabel("Terminal", symbol: "apple.terminal", value: "\(settings.terminalFontSize) pt")
                    }
                    NavigationLink(value: SettingsRoute.browser) {
                        SettingsLabel("Browser", symbol: "globe", value: settings.browserOpenDefault.shortTitle)
                    }
                    .accessibilityIdentifier("settings.browser.row")
                    NavigationLink(value: SettingsRoute.composer) {
                        SettingsLabel("Composer", symbol: "keyboard", value: settings.followUp.title)
                    }
                    // The Mac's Compact Workspace List: one line per workspace.
                    Toggle(isOn: $settings.compactWorkspaceList) {
                        SettingsLabel("Compact workspace list", symbol: "rectangle.grid.1x2")
                    }
                    .accessibilityIdentifier("settings.compactWorkspaceList")
                    // Rows features register (SettingsFeatureRowCatalog.swift), each in its own file.
                    SettingsFeatureRowList(placement: .general, context: rowContext)
                    if showsLongPressMenus {
                        NavigationLink(value: SettingsRoute.longPressMenus) {
                            SettingsLabel("Long-Press Menus", symbol: "contextualmenu.and.cursorarrow")
                        }
                        .accessibilityIdentifier("settings.longPressMenus")
                    }
                } header: {
                    // Every section below the account and team rows has a header; this one had none.
                    Text("General").cmuxBrandSectionHeader()
                }
                Section {
                    // cmux windows on the Mac, the chosen one the key window (I39, Aziz 2026-12-04).
                    AppearanceCards(selection: $settings.appearance)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
                    // ask-87d30da8e5: the accent (until one is picked) and the terminals take the Mac's theme;
                    // the app's own backgrounds stay the stock ones.
                    if showsMatchMacTheme {
                        Toggle(isOn: $macTheme.matchesMac) {
                            SettingsLabel("Match Mac theme", symbol: "macbook.and.iphone")
                        }
                        .accessibilityIdentifier("settings.matchMacTheme")
                    }
                    NavigationLink(value: SettingsRoute.accentColor) {
                        SettingsLabel("Accent color", symbol: "paintpalette", value: AccentColorPage.title(accentTheme))
                    }
                    .accessibilityIdentifier("settings.accentColor")
                    Toggle(isOn: $settings.hapticsEnabled) {
                        SettingsLabel("Haptic feedback", symbol: "iphone.radiowaves.left.and.right")
                    }
                } header: {
                    Text("Appearance").cmuxBrandSectionHeader()
                }
                .id("appearance")
                Section {
                    NavigationLink(value: SettingsRoute.notifications) {
                        SettingsLabel("Notifications", symbol: "bell",
                                      value: notificationPermission?.rootValue(push: BuildCapabilities.current.push))
                    }
                    // Which Macs' folders this iPhone may browse (Browse Folders…'s first-use alert, Aziz 2026-12-04).
                    NavigationLink(value: SettingsRoute.folderAccess) {
                        SettingsLabel("Folders on Macs", symbol: "folder",
                                      value: FolderAccessPage.value(.shared, macs: MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)))
                    }
                    .accessibilityIdentifier("settings.folderAccess")
                    Toggle(isOn: $settings.requireFaceID) {
                        SettingsLabel("Require Face ID", symbol: "faceid")
                    }
                } header: {
                    Text("Privacy & notifications").cmuxBrandSectionHeader()
                } footer: {
                    Text("Require Face ID or passcode to open cmux on this device.")
                }
                Section {
                    // "Connection", never Transport/WireGuard: TransportKind's note (App Review, 2026-12-05).
                    NavigationLink(value: SettingsRoute.transport) {
                        SettingsLabel(verbatim: TransportPage.title, symbol: "antenna.radiowaves.left.and.right", value: transportValue)
                    }
                    // Only in cmux INTERNAL, the team's own TestFlight build: one row to its own page.
                    if InternalSettings.isAvailable { InternalSettingsRow() }
                } header: {
                    Text("Advanced").cmuxBrandSectionHeader()
                }
                #if DEBUG
                DeveloperSection(auth: auth, store: store, context: rowContext)
                #else
                // Granted accounts only (a verified manaflow.ai email): the Session Timeline's switch.
                SessionTimelineDeveloperSection()
                #endif
                Section {
                    // Help, Troubleshooting and Support, Send feedback, Diagnostics and Copy Logs: one nested page.
                    NavigationLink(value: SettingsRoute.help) {
                        SettingsLabel("Help", symbol: "questionmark.circle")
                    }
                    .accessibilityIdentifier("settings.help")
                    LinkRow("Join the cmux Discord", symbol: "bubble.left.and.bubble.right", url: "https://discord.gg/xsgFEVrWCZ")
                    LinkRow("Follow @cmux on X", symbol: "at", url: "https://x.com/cmux")
                    LinkRow("cmux on GitHub", symbol: "chevron.left.forwardslash.chevron.right", url: "https://github.com/manaflow-ai/cmux")
                    LinkRow("Terms of Use", symbol: "doc.text", url: "https://cmux.com/terms-of-service")
                    LinkRow("Privacy Policy", symbol: "hand.raised", url: "https://cmux.com/privacy-policy")
                    NavigationLink(value: SettingsRoute.acknowledgements) {
                        SettingsLabel("Acknowledgements", symbol: "info.circle")
                    }
                } header: {
                    Text("About").cmuxBrandSectionHeader()
                }
                Section {
                    SignOutRow(auth: auth)
                } footer: {
                    VersionFooter().id("bottom")
                }
            }
            .onChange(of: scrollRequest) { _, target in
                guard let target else { return }
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { proxy.scrollTo(target, anchor: target == "bottom" ? .bottom : .top) }
            }
            #if DEBUG
            .background { SettingsScrollProbe.Attach() }
            #endif
            .listStyle(.insetGrouped)
            // Prompt brand: color means a live agent, so switches are ink, not green.
            .tint(CmuxMobileBrand.shared.isPrompt ? CmuxBrand.Palette.ink.color : nil)
            .environment(\.defaultMinListRowHeight, theme.metrics.settingsRowHeight)
            .scrollContentBackground(.hidden)
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { leading() }
            .navigationDestination(for: SettingsRoute.self) { route in
                destination(route)
            }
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
        .cmuxMobileNeutralControlTint()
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
                    HStack(spacing: 14) {
                        UserInitials(user.initials, size: 40)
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
                TeamPage(team: team, auth: auth, edit: { editingTeam = team }, invite: { inviteToTeam(team) })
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
    /// Long-Press Menus: the menu items the person hid.
    case longPressMenus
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
                                    .longPressMenus, .devSwitches, .help, .internalSettings]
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

/// A settings row icon: 17 pt line symbol in a 22 pt frame, both growing with
/// Dynamic Type up to twice their size.
struct SettingsIcon: View {
    let symbol: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        // The grouped lists' icon column, the one header and footer text start after.
        Image(systemName: symbol)
            .font(.system(size: min(size, 34)))
            .frame(width: CmuxMobileListColumn.grouped(typeSize).mark)
    }
}

/// A settings row label: icon, title, trailing value. At accessibility text
/// sizes the value goes under the title, as in iOS Settings, so the title
/// never breaks mid-word.
struct SettingsLabel: View {
    let title: String
    let symbol: String
    let value: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: LocalizedStringResource, symbol: String, value: String? = nil) {
        self.title = String(localized: title)
        self.symbol = symbol
        self.value = value
    }

    /// A title already in the person's language (a catalog's own localized title).
    init(verbatim title: String, symbol: String, value: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.value = value
    }

    var body: some View {
        HStack(spacing: CmuxMobileListColumn.groupedGap) {
            SettingsIcon(symbol).foregroundStyle(theme.colors.label)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    UnbrokenText(title).foregroundStyle(theme.colors.label)
                    if let value {
                        // Unbroken like the title: at AX5 the root's Browser value broke as "Automat-" / "ic".
                        UnbrokenText(value).foregroundStyle(theme.colors.label2)
                    }
                }
            } else {
                Text(verbatim: title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                if let value {
                    Spacer(minLength: 8)
                    Text(value).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2).lineLimit(1)
                }
            }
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
    let symbol: String
    let url: String
    @Environment(\.openURL) private var openURL

    init(_ title: LocalizedStringResource, symbol: String, url: String) {
        self.title = title
        self.symbol = symbol
        self.url = url
    }

    var body: some View {
        Button {
            if let url = URL(string: url) { openURL(url) }
        } label: {
            HStack {
                SettingsLabel(title, symbol: symbol)
                Spacer()
                Image(systemName: "chevron.right")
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
/// Settings → Developer (DEBUG and Demo builds): demo toggles read at launch,
/// so a phone demo needs no launch arguments. Relay only lives on the
/// Transport page.
private struct DeveloperSection: View {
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
                SettingsLabel("Mock (layout only)", symbol: "theatermasks")
            }
            .disabled(mock.forced)
            .accessibilityIdentifier("settings.developer.mock")
            // Mock approvals wait 2 s, so "Sending…" can be seen.
            Toggle(isOn: $slowApproval) {
                SettingsLabel("Slow mock approval", symbol: "hourglass")
            }
            .disabled(!mock.on)
            Picker(selection: $launchDemo) {
                Text("None").tag("")
                ForEach(DeveloperOptions.demos, id: \.id) { demo in
                    Text(verbatim: demo.title).tag(demo.id)
                }
            } label: {
                SettingsLabel("Demo at next launch", symbol: "play.rectangle")
            }
            .pickerStyle(.menu)
            // Rows features register (SettingsFeatureRowCatalog.swift; Switches among them), each in its own file.
            SettingsFeatureRowList(placement: .developer, context: context)
            HStack {
                SettingsLabel("Service", symbol: "server.rack")
                Spacer()
                Text(verbatim: auth.apiBaseURL?.host() ?? (auth.isMock ? "Mock" : "None"))
                    .foregroundStyle(theme.colors.label3)
                    .lineLimit(1)
            }
            // No Cloud on the iPhone for now (CloudGate): no Cloud backend to name.
            if CloudGate.enabled {
                HStack {
                    SettingsLabel("Cloud backend", symbol: "cloud")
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
                    SettingsLabel("Quit to apply", symbol: "arrow.clockwise")
                }
            }
        } header: {
            Text("Developer").cmuxBrandSectionHeader()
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
    var body: some View {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info["CFBundleVersion"] as? String ?? "1"
        let tag = (info["CmuxMobileTag"] as? String).flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        let line = "Version \(version) (\(build))" + (tag.map { " · \($0)" } ?? "")
        if CmuxMobileBrand.shared.isPrompt {
            // Prompt brand: the cmux mark (the icon's chevron, a resting cursor) before the version in mono.
            // One line, as tall as today's: the mark sized to the version's caps.
            HStack(spacing: CmuxBrand.Space.s) {
                CmuxPromptMark(height: 11, cursor: .done)
                Text(verbatim: line)
                    .font(CmuxBrand.Typeface.stamp)
                    .foregroundStyle(CmuxBrand.Palette.ink3)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 28)
            .accessibilityElement(children: .combine)
        } else {
            Text(verbatim: line)
                .font(theme.type.legal)
                .foregroundStyle(theme.colors.label3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            .padding(.top, 28)
            .accessibilityElement(children: .combine)
        }
    }
}

extension View {
    /// A Settings section header: under the Prompt brand a mono, tracked, upper-case label (the
    /// Workspaces list's section titles), else the system's.
    func cmuxBrandSectionHeader() -> some View { modifier(BrandSectionHeader()) }
}

private struct BrandSectionHeader: ViewModifier {
    func body(content: Content) -> some View {
        if CmuxMobileBrand.shared.isPrompt {
            content
                .font(CmuxBrand.Typeface.label)
                .tracking(CmuxBrand.Typeface.labelTracking)
                .textCase(.uppercase)
                .foregroundStyle(CmuxBrand.Palette.ink2)
        } else {
            content
        }
    }
}
#endif

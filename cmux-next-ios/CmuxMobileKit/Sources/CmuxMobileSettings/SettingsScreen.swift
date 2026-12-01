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
    /// The Macs that install a pull request's cmux Dev on this phone (Developer; nil in mock mode).
    let tryPullRequests: (any TryPullRequestService)?
    @Binding var path: [SettingsRoute]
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
    @AppStorage(CmuxMobilePreferences.Key.tabCardMonograms) private var tabCardMonograms = CmuxMobilePreferences.defaultTabCardMonograms
    @AppStorage(CmuxMobilePreferences.Key.keepSendsOffline) private var keepSendsOffline = CmuxMobilePreferences.defaultKeepSendsOffline
    @State private var confirmsSignOut = false
    @State private var editingTeam: Team?
    /// One device list for the "Devices" count here and the Devices page.
    @State private var deviceList: SettingsDeviceList
    @State private var notificationPermission: NotificationPermission?
    @Environment(\.scenePhase) private var scenePhase

    /// Where a scrolled-to id lands. The ends pin to their edge; a section in
    /// the middle is centered, since `.top` aligns its header with the top of
    /// the scroll view, under the inline bar and the menu button (iOS release
    /// bar read-back: "Settings: menu button clears section header").
    static func anchor(_ target: String) -> UnitPoint {
        switch target {
        case "bottom": .bottom
        case "top": .top
        default: .center
        }
    }

    public init(auth: CmuxMobileAuthModel, store: AppStore, settings: SettingsStore, path: Binding<[SettingsRoute]>, scrollRequest: String? = nil, directory: (any SettingsDeviceDirectory)? = nil, sizing: (any TerminalSizingService)? = nil, tryPullRequests: (any TryPullRequestService)? = nil, callChief: (() -> Void)? = nil, screenSharing: ScreenSharingService? = nil, cloudPages: SettingsCloudPages? = nil, inviteToTeam: @escaping (Team) -> Void, saveAppearance: @escaping (TeamAppearance, Team) -> Void, @ToolbarContentBuilder leading: @escaping () -> Leading) {
        _deviceList = State(initialValue: SettingsDeviceList(cache: auth.apiBaseURL == nil ? nil : auth.lastKnownList(screen: "devices")))
        self.scrollRequest = scrollRequest
        self.callChief = callChief
        self.screenSharing = screenSharing
        self.cloudPages = cloudPages
        self.directory = directory
        self.sizing = sizing
        self.tryPullRequests = tryPullRequests
        self.auth = auth
        self.store = store
        self.settings = settings
        _path = path
        self.inviteToTeam = inviteToTeam
        self.saveAppearance = saveAppearance
        self.leading = leading
    }

    public var body: some View {
        @Bindable var settings = settings
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            List {
                accountSection.id("top")
                // Plan: the current plan and the App Store plans screen; nothing
                // when the root injected no billing model (mock, DEBUG, staging).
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
                    Text("Connection")
                }
                if let cloudPages {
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
                        if cloudPages.vault != nil {
                            NavigationLink(value: SettingsRoute.vault) {
                                SettingsLabel("Vault", symbol: "lock.shield")
                            }
                            .accessibilityIdentifier("settings.vault")
                        }
                        cloudPages.connectGitHub()
                        // AutoCloud (the Mac's `cloud.autoCloud`), this phone's own choice.
                        Toggle(isOn: $settings.cloudAutoMode) {
                            SettingsLabel(verbatim: String(localized: "mobile.settings.cloudAutoMode", defaultValue: "AutoCloud", bundle: .module),
                                          symbol: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityIdentifier("settings.cloudAutoMode")
                    } header: {
                        Text("Cloud")
                    } footer: {
                        Text(String(localized: "mobile.settings.cloudAutoMode.footer",
                                    defaultValue: "AutoCloud shows the chats that keep running in the Cloud when your Mac sleeps or goes offline.",
                                    bundle: .module))
                    }
                }
                Section {
                    NavigationLink(value: SettingsRoute.chiefCalls) {
                        SettingsLabel("Chief Calls", symbol: "phone",
                                      value: callKeys.hasKey ? callPreferences.model.title : String(localized: "Not set up"))
                    }
                    .accessibilityIdentifier("settings.chiefCalls.row")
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
                    // The Mac's Needs You Look (`notifications.attention.mark`): a waiting workspace's
                    // dot, or a gentle glow until it is opened. Badge by default (Leo, 2026-11-19).
                    Picker(selection: $settings.attentionMark) {
                        ForEach(AttentionMarkLook.allCases) { Text($0.title).tag($0) }
                    } label: {
                        SettingsLabel("Needs You look", symbol: "bell.badge")
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.attentionMark")
                    NavigationLink(value: SettingsRoute.longPressMenus) {
                        SettingsLabel("Long-Press Menus", symbol: "contextualmenu.and.cursorarrow")
                    }
                    .accessibilityIdentifier("settings.longPressMenus")
                }
                Section {
                    AppearanceTiles(selection: $settings.appearance)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
                    // ask-87d30da8e5: on (the default), the chrome, wallpaper, accent (until one is picked) and
                    // terminals follow the Mac's theme; off, the phone's own stock look. Leo, 2026-11-22: "if you
                    // want it different, then it's a toggle."
                    Toggle(isOn: $macTheme.matchesMac) {
                        SettingsLabel("Match Mac theme", symbol: "macbook.and.iphone")
                    }
                    .accessibilityIdentifier("settings.matchMacTheme")
                    NavigationLink(value: SettingsRoute.accentColor) {
                        SettingsLabel("Accent color", symbol: "paintpalette", value: AccentColorPage.title(accentTheme))
                    }
                    .accessibilityIdentifier("settings.accentColor")
                    Toggle(isOn: $settings.hapticsEnabled) {
                        SettingsLabel("Haptic feedback", symbol: "iphone.radiowaves.left.and.right")
                    }
                } header: {
                    Text("Appearance")
                }
                .id("appearance")
                Section {
                    NavigationLink(value: SettingsRoute.notifications) {
                        SettingsLabel("Notifications", symbol: "bell",
                                      value: notificationPermission?.rootValue(push: BuildCapabilities.current.push))
                    }
                    Toggle(isOn: $settings.requireFaceID) {
                        SettingsLabel("Require Face ID", symbol: "faceid")
                    }
                } header: {
                    Text("Privacy & notifications")
                } footer: {
                    Text("Require Face ID or passcode to open cmux on this device.")
                }
                Section {
                    NavigationLink(value: SettingsRoute.transport) {
                        SettingsLabel("Transport", symbol: "antenna.radiowaves.left.and.right", value: transportValue)
                    }
                    // Experiment (off by default): a tab card with no picture yet shows its site's letter.
                    Toggle(isOn: $tabCardMonograms) {
                        SettingsLabel("Site Monograms on Tab Cards", symbol: "textformat.alt")
                    }
                    .accessibilityIdentifier("settings.tabCardMonograms")
                    // Experiment (off by default): sends wait for the Mac instead of coming back.
                    Toggle(isOn: $keepSendsOffline) {
                        SettingsLabel("Keep Sends While Offline", symbol: "tray.and.arrow.up")
                    }
                    .accessibilityIdentifier("settings.keepSendsOffline")
                } header: {
                    Text("Advanced")
                } footer: {
                    Text("Messages you send while your Mac is out of reach wait on this iPhone and go when it is back, even after cmux is closed.")
                }
                #if DEBUG
                DeveloperSection(auth: auth, store: store)
                #endif
                Section {
                    LinkRow("Help", symbol: "questionmark.circle", url: "https://cmux.com/docs")
                    // The Mac's Help links (menu bar and Help menu).
                    LinkRow("Troubleshooting and Support", symbol: "lifepreserver", url: "https://cmux.com/support")
                    LinkRow("Join the cmux Discord", symbol: "bubble.left.and.bubble.right", url: "https://discord.gg/xsgFEVrWCZ")
                    LinkRow("Follow @cmux on X", symbol: "at", url: "https://x.com/cmux")
                    LinkRow("cmux on GitHub", symbol: "chevron.left.forwardslash.chevron.right", url: "https://github.com/manaflow-ai/cmux")
                    // The Mac's bug report form, marked so HQ counts the report (FeedbackFormLink); its macOS,
                    // chip and install fields describe the paired Mac.
                    LinkRow("Send feedback", symbol: "envelope", url: Self.feedbackURL)
                        .accessibilityIdentifier("settings.sendFeedback")
                    CopyLogsRow()
                    LinkRow("Terms of Use", symbol: "doc.text", url: "https://cmux.com/terms-of-service")
                    LinkRow("Privacy Policy", symbol: "hand.raised", url: "https://cmux.com/privacy-policy")
                    NavigationLink(value: SettingsRoute.acknowledgements) {
                        SettingsLabel("Acknowledgements", symbol: "info.circle")
                    }
                } header: {
                    Text("About")
                }
                Section {
                    Button(role: .destructive) {
                        confirmsSignOut = true
                    } label: {
                        CmuxMobileGutterRow {
                            SettingsIcon("rectangle.portrait.and.arrow.right").accessibilityHidden(true)
                        } content: {
                            Text("Sign out").font(theme.type.rowTitle)
                        }
                        .foregroundStyle(theme.colors.danger)
                    }
                    .accessibilityIdentifier("settings.logout")
                    .confirmationDialog("Sign out of cmux?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
                        Button("Sign out", role: .destructive) { Task { await auth.signOut() } }
                        Button("Cancel", role: .cancel) {}
                    }
                } footer: {
                    VersionFooter().id("bottom")
                }
            }
            .onChange(of: scrollRequest) { _, target in
                guard let target else { return }
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { proxy.scrollTo(target, anchor: Self.anchor(target)) }
            }
            .listStyle(.insetGrouped)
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
            .task(id: SettingsDeviceList.RefreshSource(directory: directory.map(ObjectIdentifier.init),
                                                       macCount: store.accountMacCount)) { await deviceList.load(directory) }
            .onAppear { Task { notificationPermission = await NotificationPermission.current() } }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { notificationPermission = await NotificationPermission.current() }
            }
            }
        }
        .cmuxMobileNeutralControlTint()
    }

    /// The Devices page's Mac rows, counted; no value until they load.
    private var devicesValue: String? {
        deviceList.macs(store: store, hasService: directory != nil).map { String($0.count) }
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
                TeamPage(team: team, auth: auth, cache: auth.lastKnownList(screen: "members", teamID: team.id),
                         edit: { editingTeam = team }, invite: { inviteToTeam(team) })
                    .id(team.id)
            }
        case .transport: TransportPage(settings: settings, store: store, relayAvailable: directory?.relayAvailable)
        case .devices: DevicesPage(store: store, directory: directory, list: deviceList)
        case .terminal: TerminalPage(settings: settings)
        case .terminalSizing: TerminalSizingMacsPage(store: store, accountID: auth.user?.id, directory: directory, list: deviceList)
        case .terminalSizingMac(let macID): TerminalSizingMacPage(macID: macID, store: store, list: deviceList, peers: directory?.terminalSizingPeers, service: sizing)
        case .composer: ComposerPage(settings: settings, voice: callPreferences)
        case .browser: BrowserSettingsPage(settings: settings)
        case .accentColor: AccentColorPage(accents: accentTheme)
        case .notifications: NotificationsPage(settings: settings, macs: store.notificationMacs,
                                                       permission: notificationPermission)
        case .acknowledgements: AcknowledgementsPage()
        case .chiefCalls: ChiefCallsPage(keys: callKeys, preferences: callPreferences, callChief: callChief)
        case .screenSharing:
            if let screenSharing { ScreenSharingPage(service: screenSharing) }
        case .cloudMachines:
            cloudPages?.machines()
        case .automations:
            cloudPages?.automations()
        case .vault:
            cloudPages?.vault?()
        case .longPressMenus:
            LongPressMenusPage()
        case .tryPullRequest: TryPullRequestMacsPage(store: store)
        case .tryPullRequestMac(let macID): TryPullRequestPage(macID: macID, store: store, service: tryPullRequests)
        }
    }

    /// Settings > Send feedback: the bug report form with HQ's report marker (FeedbackFormLink).
    static var feedbackURL: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return FeedbackFormLink.url(
            appVersion: info["CFBundleShortVersionString"] as? String ?? "?",
            build: info["CFBundleVersion"] as? String ?? "?",
            osVersion: UIDevice.current.systemVersion
        ).absoluteString
    }
}

/// Pushed settings pages.
public enum SettingsRoute: Hashable, Sendable {
    case account, team, transport, devices, terminal, composer, notifications, acknowledgements
    /// Browser → Open New Pages: on this iPhone, streamed from the Mac, or Automatic.
    case browser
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
    /// Developer → Try a Pull Request (cmux Dev): the Macs that install one, and one Mac's list.
    case tryPullRequest
    case tryPullRequestMac(String)
    /// Cloud → Vault (the end-to-end encrypted secrets vault).
    case vault

    /// The route named by its case name (DEBUG launch arguments). The old
    /// name "pairedMacs" opens Devices.
    public init?(name: String) {
        if name == "pairedMacs" {
            self = .devices
            return
        }
        let all: [SettingsRoute] = [.account, .team, .transport, .devices, .terminal, .terminalSizing, .composer, .browser, .notifications,
                                    .acknowledgements, .chiefCalls, .screenSharing, .accentColor, .cloudMachines, .automations,
                                    .longPressMenus, .tryPullRequest, .vault]
        guard let route = all.first(where: { "\($0)" == name }) else { return nil }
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
                        Text(value).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2)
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

/// Light / Dark / System tiles (96 x 64 previews, selected 2 pt `label` stroke).
struct AppearanceTiles: View {
    @Binding var selection: AppearanceMode

    var body: some View {
        HStack(spacing: 12) {
            ForEach(AppearanceMode.allCases) { mode in
                let selected = mode == selection
                Button {
                    selection = mode
                    theme.haptics.selection()
                } label: {
                    VStack(spacing: 8) {
                        AppearancePreview(mode: mode)
                            .frame(height: 64)
                            .clipShape(.rect(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(selected ? theme.colors.label.color : theme.colors.separator.color, lineWidth: selected ? 2 : 0.5)
                            }
                            .animation(theme.motion.snap.animation.unlessReduceMotion, value: selected)
                        Text(mode.title)
                            .font(theme.type.meta.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? theme.colors.label : theme.colors.label2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

private struct AppearancePreview: View {
    let mode: AppearanceMode

    var body: some View {
        ZStack {
            switch mode {
            case .light: page(dark: false)
            case .dark: page(dark: true)
            case .system:
                page(dark: false)
                page(dark: true).mask { DiagonalHalf() }
            }
        }
    }

    private func page(dark: Bool) -> some View {
        let bg = dark ? Color.black : Color.white
        let ink = dark ? Color.white : Color.black
        return ZStack(alignment: .topLeading) {
            bg
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(ink.opacity(0.55)).frame(width: 34, height: 4)
                Capsule().fill(ink.opacity(0.3)).frame(width: 24, height: 4)
            }
            .padding(10)
            Circle().fill(ink).frame(width: 12, height: 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(9)
        }
    }
}

private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

#if DEBUG
/// Settings → Developer (DEBUG and Demo builds): demo toggles read at launch,
/// so a phone demo needs no launch arguments. Relay only lives on the
/// Transport page.
private struct DeveloperSection: View {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    @AppStorage(DeveloperOptions.mockDataKey) private var mockData = false
    @AppStorage(DeveloperOptions.launchDemoKey) private var launchDemo = ""
    @AppStorage(DeveloperOptions.slowApprovalKey) private var slowApproval = false
    @AppStorage(DeveloperOptions.tabHistoryStyleKey) private var tabHistoryStyle = "dock"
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
            NavigationLink(value: SettingsRoute.tryPullRequest) {
                SettingsLabel("Try a Pull Request", symbol: "arrow.triangle.pull")
            }
            .accessibilityIdentifier("settings.developer.tryPullRequest")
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
            // Where a web tab's page back and forward live (Thumb Dock ships); Back leaves the tab in all but Today.
            Picker(selection: $tabHistoryStyle) {
                ForEach(DeveloperOptions.tabHistoryStyles, id: \.id) { style in
                    Text(verbatim: style.title).tag(style.id)
                }
            } label: {
                SettingsLabel(verbatim: "Tab History", symbol: "arrow.left.arrow.right")
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.developer.tabHistoryStyle")
            HStack {
                SettingsLabel("Service", symbol: "server.rack")
                Spacer()
                Text(verbatim: auth.apiBaseURL?.host() ?? (auth.isMock ? "Mock" : "None"))
                    .foregroundStyle(theme.colors.label3)
                    .lineLimit(1)
            }
            HStack {
                SettingsLabel("Cloud backend", symbol: "cloud")
                Spacer()
                Text(verbatim: cloudBackend?.label ?? "None")
                    .foregroundStyle(theme.colors.label3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityIdentifier("settings.developer.cloudBackend")
            if mockData != launchedWithMock || !launchDemo.isEmpty {
                Button(role: .destructive) {
                    exit(0)
                } label: {
                    SettingsLabel("Quit to apply", symbol: "arrow.clockwise")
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
        Text(verbatim: "Version \(version) (\(build))" + (tag.map { " · \($0)" } ?? ""))
            .font(theme.type.legal)
            .foregroundStyle(theme.colors.label3)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        .padding(.top, 28)
        .accessibilityElement(children: .combine)
    }
}
#endif

#if os(iOS)
import CmuxMobileBilling
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxConnectivityTelemetry
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import CmuxMobileOnboarding
import CmuxMobileScreenSharing
import CmuxMobileSettings
import CmuxMobileVoice
import CmuxMobileWorkspaces
import CmuxMobileSupport
import CmuxMobileTerminal
import SwiftUI
import OSLog
import UIKit

private let theme = CmuxMobileTheme.standard

/// One model, built by the first caller and handed to every later one until `discard()`.
@MainActor
final class KeptModel<Model: AnyObject> {
    private var kept: Model?
    private var keptKey: AnyHashable?

    /// The kept model, made once per `key`: a new key (the review demo flag
    /// changing for the same account) makes a new one.
    func model(key: AnyHashable = 0, make: () -> Model) -> Model {
        if let kept, keptKey == key { return kept }
        let made = make()
        kept = made
        keptKey = key
        return made
    }

    /// The kept model, if one was made.
    var current: Model? { kept }

    func discard(cleanup: (Model) -> Void = { _ in }) {
        if let kept { cleanup(kept) }
        kept = nil
    }
}

/// The signed-in shell: the UIKit drawer container with the team sidebar under
/// a four-tab `TabView`.
struct ShellView: View {
    /// App Store plans from the root (nil hides Settings → Plan).
    @Environment(BillingModel.self) private var billing: BillingModel?
    @State private var shell: ShellModel
    @State private var inviteEmail = ""
    /// Screen Sharing's DEV switch (``UnfinishedFeature/screenSharing``): a flip builds or ends the
    /// service at once. Release builds ignore the stored value.
    @AppStorage(UnfinishedFeature.screenSharing.switchKey) private var screenSharingSwitch = ""
    /// WebRTC in the transport picker (hidden for v1): turned off while chosen, the link goes back to WireGuard.
    @AppStorage(UnfinishedFeature.webrtcTransport.switchKey) private var webrtcSwitch = ""
    private let options: ShellLaunchOptions
    /// RootView's coordinator; it can arrive after the shell is built.
    private let live: LiveCoordinator?

    /// RootView re-creates this view on every update, and each creation runs this initializer. The
    /// model is built (and wired to `live`, which writes the shared Feed and browser wiring) once, by
    /// the first creation; later ones get the same model, so no throwaway model overwrites that wiring
    /// with closures that die with it.
    init(store: AppStore, auth: CmuxMobileAuthModel, settings: SettingsStore, sidebar: SidebarModel, live: LiveCoordinator?,
         options: ShellLaunchOptions, kept: KeptModel<ShellModel>) {
        let shell = kept.model(key: auth.isReviewDemo) {
            let shell = ShellModel(store: store, auth: auth, settings: settings, sidebar: sidebar)
            shell.attach(live: live)
            #if DEBUG
            // Synthetic connection metadata for captures; never reads a real machine.
            if auth.isMock, UserDefaults.standard.bool(forKey: "cmux-mobile-link-status-demo"),
               let mac = store.activeTeam?.macs.first {
                let phase = LinkMachine.Phase.connected(.wireGuard, .direct, rttMillis: 27)
                let status = phase.statusLine(macName: mac.name, media: .up(.turn, rttMillis: 30))
                let detail = phase.diagnosticLine(macName: mac.name, media: .up(.turn, rttMillis: 30))
                if store.macLinkStatus[mac.id] != status { store.macLinkStatus[mac.id] = status }
                if store.macLinkDiagnostics[mac.id] != detail { store.macLinkDiagnostics[mac.id] = detail }
            }
            // The same for a link a network blocks (`network_blocked`, NetworkBlock): `blocked`, `tls`
            // or `update` names the relay's answer (`-cmux-mobile-link-block-demo tls`).
            if auth.isMock, let cause = UserDefaults.standard.string(forKey: "cmux-mobile-link-block-demo"),
               let mac = store.activeTeam?.macs.first {
                let relay = ["tls": "tls_rejected", "update": "peer_cannot"][cause] ?? "no_answer"
                let block = NetworkBlock(udp: "silent", turn: "no_allocation", relay: relay)
                let phase = LinkMachine.Phase.waiting(.wireGuard, attempt: 3, reason: block.reason, retryIn: .seconds(8))
                store.macLinkStatus[mac.id] = phase.statusLine(macName: mac.name, block: block)
                store.macLinkDiagnostics[mac.id] = phase.diagnosticLine(macName: mac.name, block: block)
            }
            // A fixed path report for Settings → Transport → Connection and the DEV link overlay.
            if auth.isMock, let demo = UserDefaults.standard.string(forKey: "cmux-mobile-link-report-demo") {
                LinkOverlayHost.applyLaunchDemo(demo, to: store)
            }
            #endif
            if let tab = options.initialTab.flatMap(RootTab.init(launchName:)) { shell.tab = RootTab.available(tab, feedEnabled: shell.feedEnabled) }
            if let page = options.settingsPage.flatMap(SettingsRoute.init(name:)) {
                shell.tab = .settings
                shell.settingsPath = [page]
            }
            return shell
        }
        _shell = State(initialValue: shell)
        self.options = options
        self.live = live
    }

    var body: some View {
        SidebarContainer(
            model: shell.sidebar,
            sidebar: TeamSidebar(store: shell.store, shell: shell, sidebar: shell.sidebar),
            // The container hosts the tabs in their own hosting controller: pass the
            // root's objects across it (Settings → Plan reads the billing model).
            content: ShellTabs(shell: shell).environment(shell.store).environment(billing)
                // A screen outside this module (Chief's failed turn) shows the app's top toast below.
                .environment(\.cmuxMobileToastSlot, $shell.toast)
        )
        .ignoresSafeArea()
        #if DEBUG
        .modifier(BillingDemoSheet(billing: billing))
        .modifier(LinkOverlayHost(store: shell.store))
        #endif
        .cmuxMobileToast($shell.toast, screen: shell.toastScreen)
        .modifier(LiveCallHost(shell: shell))
        // A share from the Share extension on its way: progress, Retry, Open (ShareDeliveries).
        .modifier(ShareDeliveryHost(shell: shell))
        .sheet(item: $shell.shareURL) { item in
            ShareSheet(url: item.url).presentationDetents([.medium, .large])
        }
        .sheet(item: $shell.cloudChats) { item in
            CloudChatsScreen(shell: shell, attention: item.attention)
        }
        .sheet(item: $shell.editingTeam) { team in
            TeamAppearanceEditor(team: team) { shell.saveAppearance($0, for: team) }
        }
        .sheet(item: $shell.connectedDevices) { item in
            TerminalConnectedDevicesSheet(live: item.live, macID: item.macID, surface: item.surface, service: shell.sizingService)
                .presentationDetents([.medium, .large])
        }
        .alert("Invite to \(shell.invitingTeam?.name ?? "team")", isPresented: Binding(
            get: { shell.invitingTeam != nil },
            set: { if !$0 { shell.invitingTeam = nil } }
        )) {
            TextField("Email", text: $inviteEmail)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
            Button("Cancel", role: .cancel) { inviteEmail = "" }
            Button("Send") {
                if let team = shell.invitingTeam { shell.sendInvite(email: inviteEmail, to: team) }
                inviteEmail = ""
            }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("They'll get an email invitation to join.")
        }
        .onChange(of: shell.live?.followed) { _, followed in
            guard let followed else { return }
            // Followed to another team: the old team's screens close, as on a tap.
            shell.closeTeamScreens()
            shell.toast = CmuxMobileToast(symbol: "desktopcomputer", text: "\(followed.macName) is in \(followed.teamName). Switched to it.")
        }
        .modifier(LinkSettingsObserver(shell: shell))
        .modifier(FolderTrustAlert(shell: shell))
        // A chat pushed outside Workspaces (Home, Feed) whose tab closed went back: its screen
        // says what closed in the app's top toast, once (Workspaces shows it in its own slot).
        .onChange(of: shell.store.closeNotice?.id) { _, _ in
            guard shell.tab != .workspaces, let notice = shell.store.closeNotice else { return }
            shell.store.closeNotice = nil
            shell.toast = CmuxMobileToast(symbol: notice.symbol, text: notice.text, detail: notice.detail,
                                          action: notice.actionTitle.map { title in CmuxMobileToast.Action(title) { notice.copyDraft() } },
                                          staysUntilDismissed: notice.lifetime == nil, shownFor: notice.lifetime)
        }
        // Notification taps: open now, or once the Mac's tree places the tab.
        .onChange(of: NotificationRouter.shared.pending, initial: true) { _, route in
            guard let route else { return }
            if shell.open(route) { NotificationRouter.shared.opened() }
        }
        .modifier(NotificationRouteObserver(shell: shell))
        // A named Home conversation link may arrive before the Mac's Home
        // rows or Cloud Chief are loaded; continue the pending route as those
        // owners publish their identities, instead of opening another Chief.
        .onChange(of: MacHomeFeed.shared.rowsRevision) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .onChange(of: ChiefSources.shared.cloud.conversationID) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .onChange(of: ChiefSources.shared.mac.conversationID) { _, _ in
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        // Design/terminal P10: remember where the user is; finish a launch
        // restore once the workspace is listed (or its Mac says it is gone).
        // Back to the workspace and tab that were open (P10), once, on the
        // model SwiftUI keeps. Not from `init`: RootView re-creates this view
        // (and a throwaway model) on every update, and a restore there wrote
        // the shared store from each one: an endless update loop at launch.
        // A tapped notification decides where the app opens instead.
        .onAppear {
            if options.restoresLastLocation, NotificationRouter.shared.pending == nil { shell.beginRestore() }
        }
        .onChange(of: shell.lastOpenLocation) { _, location in
            shell.locationChanged(location)
        }
        // The unfinished features' DEV switches apply live (UnfinishedFeature).
        .onChange(of: screenSharingSwitch) { _, _ in shell.refreshScreenSharing() }
        .onChange(of: webrtcSwitch) { _, _ in shell.settings.refreshOfferedTransport() }
        .modifier(WorkspaceDataObserver(shell: shell))
        .onChange(of: pushKinds, initial: true) { _, preferences in
            PushRegistration.shared.setPreferences(preferences)
            PushRegistration.voip.setPreferences(preferences)
        }
        .onAppear {
            LaunchMarks.shared.markNextFrame("shell_frame")
            // The terminal engine starts when the main thread first idles, not in the first terminal tap.
            TerminalEngineWarmup.shared.schedule()
            // And the process's first text view (about 95 ms, once): not in the first open of the Chief tab.
            TextInputWarmup.shared.schedule()
            NotificationRouter.shared.isShowing = { [weak shell] route in shell?.isShowing(route) ?? false }
            // On the model SwiftUI keeps (init also builds throwaway ones).
            FeedRouting.shared.openTerminal = { [weak shell] item in shell?.openTerminal(item) }
        }
        // `initial`: on a cold launch RootView can build this view again after its coordinator arrived,
        // with the kept model still attached to none (KeptModel builds it once, at the first creation);
        // a change-only `onChange` never fired for the new view, so the shell stayed offline: no Agent
        // Chats, terminals "Still connecting" (pair 1 over a real link, 2026-12-03).
        .onChange(of: live.map(ObjectIdentifier.init), initial: true) { _, _ in
            shell.follow(live: live)
            // A tapped notification that waited for the link (cold launch) opens now, or waits for its Mac's tree.
            if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
        }
        .task {
            #if DEBUG
            if CommandLine.arguments.contains("-cmux-mobile-team-transparent") { DemoDriver(shell: shell).seedTransparentTeams() }
            KeyboardPinTrace.startIfRequested()
            // Settings > Developer > Switches > Caret Trace: the composer's caret to a rolling file.
            CaretTrace.attach()
            // Before the demo: WorkspacesLaunchStatesUITests reads every frame of its first load.
            LaunchBandMeter.startIfRequested()
            MainStallWatchdog.startPingLogIfRequested()
            PerfStallSampler.startLogIfRequested()
            NewTabLiveProbe.attach(shell)
            PhoneNavRig.attach(shell)
            // Settings > Developer > Performance: the monitor, its dashboard and the stress bench.
            PerfHub.attach(shell)
            // The mock Mac's live tab changes for the paged strip's UI tests (CMUX_MOBILE_MOCK_STRIP=1).
            MockStripMac.start(shell.store, creation: shell.mockCreation)
            #endif
            if options.sidebarOpen { shell.sidebar.open() }
            #if DEBUG
            if let demo = options.demo { await DemoDriver(shell: shell).run(demo) }
            await ListStressRig.runIfConfigured(shell: shell)
            MockGroupsLiveTicker.runIfConfigured(store: shell.store)
            MockAgentsWorkingTicker.runIfConfigured(store: shell.store)
            // `CMUX_MOBILE_DEBUG_TABBAR_PRESS=open|openprompt`: a page opens under a press held on the tab bar.
            TabBarPressRig.attach(shell)
            // `-cmux-mobile-mock-mac-standby starts|refuses|never`: Start cmux on an offline Mac (StartMacFromPhoneUITests).
            MockMacStandby.runIfConfigured(store: shell.store)
            // The stress fleet's chats come over acpmux's protocol from an in-app Mac (StressCodexMac).
            StressCodexLink.install()
            // `CMUX_MOBILE_STRESS_MOCK=N`: N workspaces of Codex chats, kept busy (Settings > Developer > Stress).
            StressMockFleet.shared.seedFromEnvironment(into: shell.store)
            // `CMUX_MOBILE_TABS_STRESS_*`: the tab grid's stress bench's busy Mac and working chats.
            await TabsStressFixture.runIfConfigured(shell: shell)
            // `CMUX_MOBILE_CHAT_BENCH=1`: the first stress chat opens by itself (the chat scroll bench runs in it).
            ChatBenchLaunch.openIfRequested(shell)
            await DebugLaunch.run(selectTab: { if $0 == .feed { shell.showFeedForDemo() } else { shell.tab = $0 } })
            #endif
        }
    }
}

/// A tapped notification's route that waits (review #4): opened as the Feed
/// once its budget ends, dropped when the person goes elsewhere. Its own
/// modifier, so ShellView's chain stays small enough to type-check.
private struct NotificationRouteObserver: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        content
            .onChange(of: NotificationRouter.shared.expired) { _, _ in
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
            .onChange(of: shell.tab) { _, tab in
                // A route waits on the Feed (Home without it): going elsewhere drops it.
                if tab != shell.routeFallbackTab { NotificationRouter.shared.userNavigated() }
            }
    }
}

/// Follows the workspaces and the Macs' data (restore, terminal pages, a
/// waiting notification route). Its own modifier: the reads re-run only this
/// modifier's body, not ShellView's, which rebuilt the drawer, the tabs and
/// every bar's toolbar on each Mac tree update.
private struct WorkspaceDataObserver: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        // Keyed on the store's revision and the active space's Macs, never on the workspaces
        // themselves: comparing every workspace (twice, filtered once more for the active
        // space) ran on each Mac update while the person scrolled any tab.
        content
            .onChange(of: ActiveWorkspacesKey(store: shell.store)) { _, _ in
                shell.continueRestore()
            }
            .onChange(of: shell.store.macData) { _, _ in
                shell.continueRestore()
                // Its Mac answered or went away: open the route, or the Feed.
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
            .onChange(of: shell.live?.workspaces.tree?.surfaces ?? [:]) { _, _ in
                shell.terminalTabs.liveDataChanged()
            }
            .onChange(of: shell.store.workspacesRevision) { _, _ in
                // A terminal page shown before the tree arrived (a launch
                // restore) attaches now (design/terminal R1-0).
                shell.terminalTabs.liveDataChanged()
                // A tapped notification waits for its Mac's tree (a cold launch), then opens.
                if let route = NotificationRouter.shared.pending, shell.open(route) { NotificationRouter.shared.opened() }
            }
    }
}

/// What the active space's workspaces depend on, in a few integers and ids: the store's
/// revision (any workspace changed), the active space and its Macs.
private struct ActiveWorkspacesKey: Equatable {
    var revision: Int
    var teamID: String
    var macIDs: [String]

    @MainActor init(store: AppStore) {
        revision = store.workspacesRevision
        teamID = store.activeTeamID
        macIDs = store.activeTeam?.macs.map(\.id) ?? []
    }
}

/// Hands the link the Settings transport and developer path choices, and
/// the app's return to the foreground. Its own modifier so ShellView's
/// chain stays small enough to type-check in a Release build.
private struct LinkSettingsObserver: ViewModifier {
    let shell: ShellModel
    @Environment(\.scenePhase) private var scenePhase
    /// Settings → Developer "Relay only"; read through `DeveloperOptions`,
    /// which ignores it outside DEBUG builds.
    @AppStorage(DeveloperOptions.relayOnlyKey) private var relayOnlyPreference = false
    /// Settings → Developer "Block UDP"; read through `DeveloperOptions`.
    @AppStorage(DeveloperOptions.blockUDPKey) private var blockUDPPreference = false

    func body(content: Content) -> some View {
        content
            .onChange(of: shell.settings.transport) { _, transport in
                shell.live?.setTransport(transport.link)
            }
            .onChange(of: relayOnlyPreference) { _, _ in
                shell.live?.setRelayOnly(DeveloperOptions.relayOnly)
            }
            .onChange(of: blockUDPPreference) { _, _ in
                shell.live?.setBlockUDP(DeveloperOptions.blockUDP)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    shell.live?.foreground()
                    // The content extension's replies, and those waiting for the app.
                    PushReplies.shared.drainOutbox()
                    // What the Share extension handed over while the app was away.
                    ShareDeliveries.shared.drain()
                }
                // Inactive (Control Center, a banner, the app switcher's first
                // moment) still shows the page: only the background hides it.
                // Hidden pages stop painting on the Mac and give up the lane.
                StreamedBrowserDirectory.shared.setAppActive(phase != .background)
                // What the browser tabs keep between launches is in its file before the app can be suspended.
                if phase == .background { NativeBrowserTabs.shared.saveSoon() }
                // Relative times stop ticking unseen, and read the time at once on return.
                MinuteClock.shared.setActive(phase != .background)
                // The notification preview shows these chats' last messages.
                if phase == .background {
                    shell.live?.background()
                    Task { await PushSnapshots().save() }
                    // The Share extension's list of chats and terminals, for a share from another app.
                    ShareSnapshots.save(shell: shell)
                }
            }
    }
}

extension ShellView {
    /// What Settings → Notifications asks the service for.
    var pushKinds: PushRegistration.Preferences {
        PushRegistration.Preferences(kinds: shell.settings.notifyLevel.kinds, mutedMacs: shell.settings.notifyMutedMacs,
                                     previews: shell.settings.notifyPreviews)
    }
}

extension CmuxMobileModel.TransportKind {
    /// The link layer's transport for the Settings choice.
    var link: CmuxMobileTransport.TransportKind {
        switch self {
        case .webrtc: .webRTC
        case .wireguard: .wireGuard
        case .tailscale: .tailnet
        }
    }
}

/// The live Chief call over the signed-in shell: the full-screen call, the
/// pill while it is minimized, and every Call Chief entry point
/// (``ChiefCallLauncher``) routed to ``ShellModel/callChief()``.
private struct LiveCallHost: ViewModifier {
    let shell: ShellModel
    private let call = ChiefLiveCall.shared
    private let voice = AgentVoiceMode.shared
    /// Voice mode is hidden for v1 (UnfinishedFeature.voice): with no account installed there is no
    /// voice button in either composer and nothing starts the voice bar. A flip installs or removes it.
    @AppStorage(UnfinishedFeature.voice.switchKey) private var voiceSwitch = ""

    /// Chief calls on or off (a developer switch): incoming calls start and stop with it.
    @AppStorage(UnfinishedFeature.chiefCalls.switchKey) private var callsSwitch = ""

    private var voiceAccountID: String? {
        guard UnfinishedFeature.voice.isEnabled(stored: voiceSwitch), shell.auth.isSignedIn else { return nil }
        return shell.auth.user?.id
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let session = call.session, call.isMinimized, !session.hasEnded {
                    LiveCallPill(call: call, session: session)
                        .padding(.top, 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if let session = voice.session {
                    // Voice mode on an agent session: captions, mute and end, over every screen.
                    AgentVoiceBar(mode: voice, session: session)
                        .padding(.top, 2)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: call.isMinimized)
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: voice.session?.id)
            .fullScreenCover(isPresented: Binding(
                get: { call.showsScreen },
                set: { if !$0 { call.isMinimized = true } }
            )) {
                if let session = call.session {
                    LiveCallScreen(call: call, session: session) { shell.openChiefCallSettings() }
                }
            }
            .task(id: [shell.auth.isSignedIn ? shell.auth.user?.id : nil, callsSwitch]) {
                let user = shell.auth.isSignedIn ? shell.auth.user : nil
                call.configure(store: shell.store, accountID: user?.id,
                               userName: user?.name.split(separator: " ").first.map(String.init))
                call.navigator = shell.callNavigator
                #if DEBUG
                ChiefIncomingCalls.shared.onVoIPToken = { token in
                    if let token { PushRegistration.voip.didRegister(deviceToken: token) } else { PushRegistration.voip.withdrawToken() }
                }
                ChiefIncomingCalls.shared.watch(user != nil && UnfinishedFeature.chiefCalls.isEnabled() ? shell.store : nil)
                #endif
                ChiefCallLauncher.shared.handler = { [shell] chief in shell.callChief(chief) }
                voice.install(accountID: voiceAccountID)
                voice.openKeySettings = { [shell] in shell.openChiefCallSettings() }
                // One audio line at a time: voice mode ends a Chief call, a Chief call ends voice mode.
                voice.endOtherAudio = { [call] in call.close() }
                AgentChatLauncher.shared.handler = { [shell] prompt in shell.startAgentChat(prompt: prompt) }
                ChiefMessenger.shared.compose = { [weak shell] subject in shell?.messageChief(about: subject) }
                ChiefMessenger.shared.composeText = { [weak shell] text in shell?.messageChief(text: text) }
            }
            .onChange(of: voiceAccountID) { _, id in voice.install(accountID: id) }
            .onDisappear {
                ChiefCallLauncher.shared.handler = nil
                voice.install(accountID: nil)
                AgentChatLauncher.shared.handler = nil
                ChiefMessenger.shared.compose = nil
                ChiefMessenger.shared.composeText = nil
            }
    }
}

extension ShellModel {
    /// What the shell shows under its top toast: the tab and each tab's stack depth. A toast that
    /// stays up moves under the new screen's bar when it changes (``View/cmuxMobileToast(_:screen:)``).
    var toastScreen: AnyHashable {
        [tab.rawValue, String(chiefPath.count), String(workspacesPath.count), String(feedPath.count), String(settingsPath.count)]
    }
}
#endif

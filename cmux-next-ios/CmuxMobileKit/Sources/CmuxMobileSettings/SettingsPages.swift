#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileOnboarding
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI
import UIKit
import UserNotifications

private let theme = CmuxMobileTheme.standard

extension View {
    /// Keep each setting and its value within one glance, while the navigation
    /// bar and grouped background still follow the full window on iPad.
    @ViewBuilder func settingsListWidth() -> some View {
        if CmuxMobileDevice.isPad {
            frame(maxWidth: 760).frame(maxWidth: .infinity)
        } else {
            self
        }
    }

    func settingsPage(_ title: LocalizedStringKey) -> some View {
        listStyle(.insetGrouped)
            // Bold section titles in the label color, as the pages' only structure now that rows carry no
            // icons (Rex's pages: a title over each card, the descriptions inside the rows).
            .headerProminence(.increased)
            .environment(\.defaultMinListRowHeight, theme.metrics.settingsRowHeight)
            .scrollContentBackground(.hidden)
            .settingsListWidth()
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            #if DEBUG
            .background { SettingsScrollProbe.Attach() }
            #endif
    }
}

struct AccountPage: View {
    let auth: CmuxMobileAuthModel
    let directory: (any SettingsDeviceDirectory)?
    @State private var methods: SettingsLoad<[SignInMethod]> = .loading
    /// The account `methods` was loaded for.
    @State private var methodsUserID: String?
    @State private var confirmsDeletion = false
    /// Apple's subscription page while the App Store warning is up.
    @State private var renewingSubscription: URL?
    /// Delete Account was tapped and the pre-delete check is in flight; its
    /// task runs from `.task(id:)`, so leaving the page cancels it.
    @State private var checkingDeletion = false
    @State private var deleting = false
    @State private var deletionError: String?
    /// The sign-in glyph grows with Dynamic Type like the other row icons.
    @ScaledMetric(relativeTo: .body) private var signInGlyph: CGFloat = 18

    var body: some View {
        List {
            if let user = auth.user {
                // The header card only: name and email once, centered, with
                // no row background (Apple Account).
                Section {
                    VStack(spacing: 6) {
                        UserInitials(user.initials, size: 64, background: UserInitials.onGrouped)
                            .padding(.bottom, 6)
                        UnbrokenText(user.name, style: .title2, weight: .semibold, alignment: .center)
                            .foregroundStyle(theme.colors.label)
                            .multilineTextAlignment(.center)
                        if let email = user.email {
                            EmailText(email).font(.subheadline).foregroundStyle(theme.colors.label2)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .accessibilityElement(children: .combine)
                }
            }
            Section {
                switch methods {
                case .loading:
                    CmuxMobileGutterRow {
                        CmuxSpinner()
                    } content: {
                        Text("Loading").foregroundStyle(theme.colors.label2)
                    }
                case .failed(let message):
                    SettingsLoadError(message: message) { Task { await loadMethods() } }
                case .loaded(let list) where list.isEmpty:
                    Text("No sign-in methods are linked.").foregroundStyle(theme.colors.label2).cmuxMobileTextColumn()
                case .loaded(let list):
                    ForEach(list) { method in
                        CmuxMobileGutterRow {
                            SignInMethodGlyph(method, size: min(signInGlyph, 34))
                                .foregroundStyle(theme.colors.label)
                        } content: {
                            HStack {
                                UnbrokenText(method.title)
                                if let detail = method.detail(accountEmail: auth.user?.email) {
                                    Spacer(minLength: 8)
                                    EmailText(detail).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text("Sign-in methods")
            }
            // Sign out above Delete Account: the same row, confirmation and path as the end of Settings.
            Section {
                // Not while a deletion is checked or in flight, like Delete Account below.
                SignOutRow(auth: auth)
                    .disabled(deleting || checkingDeletion)
            }
            Section {
                Button(role: .destructive) {
                    // Set here, before the next render, so a second tap
                    // cannot start a second check.
                    checkingDeletion = true
                } label: {
                    // The same icon column, size and tint as Sign out above it, so the two labels align.
                    CmuxMobileGutterRow {
                        SettingsIcon("trash").accessibilityHidden(true)
                    } content: {
                        HStack {
                            Text("Delete Account").font(theme.type.rowTitle)
                            if deleting || checkingDeletion {
                                Spacer()
                                CmuxSpinner()
                            }
                        }
                    }
                    .foregroundStyle(theme.colors.danger)
                }
                .disabled(deleting || checkingDeletion)
                .accessibilityIdentifier("settings.deleteAccount")
            } footer: {
                Text("Permanently deletes your account and data across all cmux apps.")
            }
        }
        .settingsPage("Account")
        .task(id: auth.user?.id) { await loadMethods() }
        .task(id: checkingDeletion) { if checkingDeletion { await askBeforeDeleting() } }
        // An alert, not a confirmation dialog: on iOS 26 a confirmation
        // dialog opens as a popover with no Cancel button, closed only by a
        // tap outside it. Account deletion (Guideline 5.1.1(v)) shows Cancel
        // beside Delete Account on every iPhone and iPad.
        .alert("Delete your cmux account?", isPresented: $confirmsDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Account", role: .destructive) { Task { await delete() } }
        } message: {
            if CmuxMobileDevice.isPad {
                Text("Your cmux account is used by every cmux app (Mac, iPhone, iPad and web). Deleting it signs you out everywhere, removes your devices from the cmux service and permanently deletes your account. This can't be undone.")
            } else {
                Text("Your cmux account is used by every cmux app (Mac, iPhone and web). Deleting it signs you out everywhere, removes your Macs and phones from the cmux service and permanently deletes your account. This can't be undone.")
            }
        }
        // Deleting the account does not cancel an App Store subscription
        // (Guideline 5.1.1(v)): Apple keeps charging until it is cancelled in
        // the App Store. This alert stands in for the confirmation above, so
        // its Delete Account deletes.
        .alert(
            Text(String(localized: "mobile.account.deleteAppStore.title", defaultValue: "Your subscription keeps renewing", bundle: .module)),
            isPresented: Binding(get: { renewingSubscription != nil }, set: { if !$0 { renewingSubscription = nil } }),
            presenting: renewingSubscription
        ) { manageURL in
            Button(String(localized: "mobile.account.deleteAppStore.manage", defaultValue: "Manage Subscription", bundle: .module)) {
                Task { await openAppStoreSubscriptionManagement(fallback: manageURL) }
            }
            Button("Delete Account", role: .destructive) { Task { await delete() } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(String(localized: "mobile.account.deleteAppStore.message", defaultValue: "Deleting your cmux account doesn't cancel your App Store subscription: cancel it in the App Store. Deletion signs you out everywhere and is permanent.", bundle: .module))
        }
        .alert("Account not deleted", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deletionError ?? "")
        }
    }

    /// Delete Account: asks the cmux service whether an App Store
    /// subscription will keep renewing, then shows the App Store warning or
    /// the plain confirmation (``AccountDeletionPrompt``).
    private func askBeforeDeleting() async {
        let check = await auth.accountDeletionCheck()
        guard !Task.isCancelled else { return }
        checkingDeletion = false
        switch AccountDeletionPrompt(check: check) {
        case .appStoreSubscriptionWarning(let manageURL): renewingSubscription = manageURL
        case .confirmation: confirmsDeletion = true
        }
    }

    private func delete() async {
        deleting = true
        defer { deleting = false }
        var purge: (@MainActor () async throws -> Void)?
        if let directory {
            purge = { try await directory.deleteAccountData() }
        }
        do {
            try await auth.deleteAccount(purgeServiceData: purge)
        } catch let error as CmuxMobileAuthModel.AccountDeletionError {
            deletionError = error.message
        } catch {
            deletionError = "Your account couldn't be deleted. Try again."
        }
    }

    private func loadMethods() async {
        // The page reloads each time it is shown again (a tab switch back to Settings): it keeps
        // the rows it has instead of swapping them for "Loading" and back, as the Team page does.
        // Only a first load or another account shows "Loading".
        let userID = auth.user?.id
        if case .loaded = methods, methodsUserID == userID {} else { methods = .loading }
        methodsUserID = userID
        do {
            methods = .loaded(try await auth.signInMethods())
        } catch is CancellationError {
        } catch {
            methods = .failed("Couldn't load your sign-in methods.")
        }
    }
}

/// A Settings list loaded from the cloud service.
enum SettingsLoad<Value: Sendable>: Sendable {
    case loading
    case loaded(Value)
    case failed(String)
}

/// A failed load with a Retry button.
struct SettingsLoadError: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        CmuxMobileGutterRow {
            SettingsIcon("exclamationmark.triangle").foregroundStyle(theme.colors.label2)
        } content: {
            HStack {
                Text(message).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                Spacer(minLength: 8)
                Button("Retry", action: retry).font(theme.type.rowTitle)
            }
        }
    }
}

struct TeamPage: View {
    let team: Team
    let auth: CmuxMobileAuthModel
    let edit: () -> Void
    let invite: () -> Void
    @State private var members: SettingsLoad<[TeamMember]> = .loading

    var body: some View {
        List {
            Section {
                Button(action: edit) {
                    // Avatars centered on the icon column: every title, header
                    // and footer on the page starts at one x.
                    CmuxMobileGutterRow {
                        SettingsTeamAvatar(team: team, size: 28)
                    } content: {
                        HStack {
                            Text("Color and icon").font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.colors.label3)
                        }
                    }
                }
            } footer: {
                Text("Only you see these changes.")
            }
            Section {
                switch members {
                case .loading:
                    CmuxMobileGutterRow {
                        CmuxSpinner()
                    } content: {
                        Text("Loading members").foregroundStyle(theme.colors.label2)
                    }
                case .failed(let message):
                    SettingsLoadError(message: message) { Task { await loadMembers() } }
                case .loaded(let list):
                    ForEach(list) { member in
                        CmuxMobileGutterRow {
                            UserInitials(member.initials, size: 28)
                        } content: {
                            HStack {
                                Text(member.name).font(theme.type.rowTitle)
                                Spacer()
                                if member.isYou {
                                    Text("You").font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text("Members")
            }
            // The personal space is just you: nobody to invite.
            if !team.isPersonalSpace {
                Section {
                    Button(action: invite) {
                        SettingsLabel("Invite to team", action: "person.badge.plus")
                    }
                }
            }
        }
        .settingsPage(LocalizedStringKey(team.name))
        .task(id: team.id) { await loadMembers() }
        .cmuxRefreshable { await loadMembers() }
    }

    private func loadMembers() async {
        if case .loaded = members {} else { members = .loading }
        do {
            members = .loaded(try await auth.teamMembers(teamID: team.id))
        } catch is CancellationError {
        } catch {
            members = .failed("Couldn't load the team's members.")
        }
    }
}

struct TerminalPage: View {
    let settings: SettingsStore

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                Stepper(value: $settings.terminalFontSize, in: CmuxMobilePreferences.terminalFontSizes) {
                    SettingsLabel("Font size", value: "\(settings.terminalFontSize) pt")
                }
                .settingsRow("terminal.fontSize")
                TerminalFontPreview(size: CGFloat(settings.terminalFontSize))
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            } header: {
                Text("Text")
            }
            Section {
                NavigationLink(value: SettingsRoute.terminalSizing) {
                    SettingsLabel("Terminal Size When Shared", detail: "Which device controls a shared terminal's size.")
                }
                .accessibilityIdentifier("settings.terminalSizing")
                .settingsRow("terminal.sizing")
                Toggle(isOn: $settings.predictiveEcho) {
                    SettingsLabel("Predictive echo", detail: "On a slow connection, typing shows at once, underlined until the remote confirms it.")
                }
                .accessibilityIdentifier("settings.predictiveEcho")
                .settingsRow("terminal.predictiveEcho")
                Toggle(isOn: $settings.terminalJumpToBottom) {
                    SettingsLabel("Jump to Bottom Button", detail: "Above the composer when you scroll up. Full-screen apps such as vim never show it.")
                }
                .accessibilityIdentifier("settings.terminalJumpToBottom")
                .settingsRow("terminal.jumpToBottom")
            } header: {
                Text("Session")
            }
            Section {
                Toggle(isOn: $settings.wrapCode) { SettingsLabel("Wrap code and diff lines") }
                    .settingsRow("terminal.wrapCode")
                Toggle(isOn: $settings.keyClicks) { SettingsLabel("Key clicks", detail: "Follows the silent switch.") }
                    .settingsRow("terminal.keyClicks")
            } header: {
                Text("Code")
            }
        }
        .settingsPage("Terminal")
    }
}

/// The Font size preview: a few lines of a terminal at the chosen size, in a terminal's colors
/// (prompt, command, output, success), so the size reads as it will in a real session.
struct TerminalFontPreview: View {
    let size: CGFloat

    private static let background = Color(hex: "#0B0B0D")
    private static let text = Color(hex: "#E6E6E6")
    private static let dim = Color(hex: "#8E8E93")
    private static let path = Color(hex: "#64D2FF")
    private static let ok = Color(hex: "#30D158")

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.35) {
            line([("~/cmux", Self.path), (" $ ", Self.dim), ("swift build", Self.text)])
            line([("Building for debugging...", Self.dim)])
            line([("Build complete! ", Self.ok), ("(2.41s)", Self.dim)])
        }
        .font(.system(size: size, design: .monospaced))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Self.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Preview at \(Int(size)) points"))
        .animation(theme.motion.snap.animation.unlessReduceMotion, value: size)
    }

    /// One line of colored runs, as one Text.
    private func line(_ runs: [(String, Color)]) -> Text {
        runs.reduce(Text(verbatim: "")) { line, run in line + Text(verbatim: run.0).foregroundStyle(run.1) }
    }
}

struct ComposerPage: View {
    let settings: SettingsStore

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                Toggle(isOn: $settings.dismissKeyboardAfterSend) {
                    SettingsLabel("Dismiss keyboard after sending")
                }
                .settingsRow("composer.dismissKeyboard")
                Picker(selection: $settings.followUp) {
                    ForEach(FollowUpBehavior.allCases) { Text($0.title).tag($0) }
                } label: {
                    SettingsLabel("Follow-up while running")
                }
                .pickerStyle(.menu)
                .settingsRow("composer.followUp")
            } footer: {
                // The Mac's Toggle Prompt Queueing: Send steers either way, as the Mac's Return does.
                Text("Send steers the running turn. With Queue, a long press on Send can queue a message for after the turn; with Steer, that steers too.")
            }
            Section {
                Picker(selection: $settings.newTaskLaunch) {
                    Text("Agent chat").tag(TaskLaunch.chat)
                    Text("Terminal").tag(TaskLaunch.terminal)
                } label: {
                    SettingsLabel("New tasks start")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.composer.newTaskLaunch")
                .settingsRow("composer.newTaskLaunch")
            } footer: {
                Text("The composer at the bottom of Workspaces starts an agent chat, or the agent's command line in a terminal.")
            }
        }
        .settingsPage("Composer")
    }
}

/// Settings → Notifications. The permission is real in every build: Chief's
/// replies arrive as local alerts (`ChiefAlerts`) while cmux is running. Only
/// TestFlight builds (push) also get notifications from the Macs.
struct NotificationsPage: View {
    let settings: SettingsStore
    /// The account's Macs, for per-Mac on and off.
    let macs: [MacDevice]
    @State private var permission: NotificationPermission?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    /// `permission` is the answer the Settings root already read, so the page opens with the
    /// "Allow notifications" value, its footer and the dimmed sections drawn instead of popping
    /// in a moment later. `refresh()` still reads the system again when the page appears.
    init(settings: SettingsStore, macs: [MacDevice] = [], permission: NotificationPermission? = nil) {
        self.settings = settings
        self.macs = macs
        _permission = State(initialValue: permission)
    }

    private var push: Bool { BuildCapabilities.current.push }

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                Button {
                    if permission == .notDetermined {
                        Task {
                            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) ?? false
                            if granted, push { UIApplication.shared.registerForRemoteNotifications() }
                            await refresh()
                        }
                    } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    SettingsLabel("Allow notifications", value: permission?.title)
                }
                .accessibilityIdentifier("settings.notifications.allow")
                .settingsRow("notifications.allow")
            } footer: {
                if !push {
                    Text("Chief alerts require cmux to stay running.")
                }
            }
            if push {
                kindsSection(settings: $settings)
            } else {
                Section {
                    // A plain row like the page's others: the note at the row's edge, no icon.
                    UnbrokenText(String(localized: "Notifications from your Macs need the TestFlight build."))
                        .foregroundStyle(theme.colors.label2)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.notifications.macsUnavailable")
                }
            }
        }
        .settingsPage("Notifications")
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh() } }
        }
    }

    @ViewBuilder
    private func kindsSection(settings: Bindable<SettingsStore>) -> some View {
        let off = permission == .off
        Group {
            Section {
                Picker(selection: settings.notifyLevel) {
                    ForEach(NotificationLevel.allCases) { level in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(level.title)
                            Text(level.detail).font(.footnote).foregroundStyle(theme.colors.label2)
                        }
                        // No icon: the text still starts at the page's text column.
                        .cmuxMobileTextColumn()
                        .tag(level)
                        .accessibilityIdentifier("settings.notifications.level.\(level.rawValue)")
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Notify me").id("notifications.level")
            } footer: {
                if off { Text("Enable notifications in iOS Settings.") }
            }
            if !macs.isEmpty {
                Section {
                    ForEach(macs) { mac in
                        Toggle(isOn: Binding(get: { self.settings.notifies(macID: mac.id) },
                                             set: { self.settings.setNotifications(macID: mac.id, on: $0) })) {
                            SettingsLabel("\(mac.name)")
                        }
                        .accessibilityIdentifier("settings.notifications.mac.\(mac.id)")
                        .settingsRow("notifications.mac.\(mac.id)")
                    }
                } header: {
                    Text("Macs")
                }
            }
            Section {
                Toggle(isOn: settings.notifyPreviews) { SettingsLabel("Show previews") }
                    .accessibilityIdentifier("settings.notifications.previews")
                    .settingsRow("notifications.previews")
            } footer: {
                Text(self.settings.notifyPreviews
                    ? "Notifications include the question or recent output."
                    : "The lock screen shows only who needs you and the Mac.")
            }
        }
        .disabled(off)
        .opacity(off ? 0.4 : 1)
    }

    private func refresh() async {
        permission = await NotificationPermission.current()
    }
}

/// Settings → Connection: how this iPhone reaches your Macs first, then the connection's settings, and
/// last the path each connected Mac's link rides now (``LinkReportSection``). DEBUG and Demo builds add
/// the Relay only developer switch.
struct TransportPage: View {
    /// The page's title and its Settings row's: "Connection" (TransportKind's note on the words).
    static var title: String {
        String(localized: "mobile.settings.connection", defaultValue: "Connection", bundle: .module)
    }

    let settings: SettingsStore
    let store: AppStore
    /// Whether the service has a relay (nil: not known yet).
    let relayAvailable: Bool?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// Whether this iPhone is on a tailnet now (``TailscaleStatus``), checked while the page shows.
    @State private var tailscaleUp = TailscaleStatus.isConnected
    #if DEBUG
    @AppStorage(DeveloperOptions.relayOnlyKey) private var relayOnly = false
    @AppStorage(DeveloperOptions.blockUDPKey) private var blockUDP = false
    @AppStorage(DeveloperOptions.forceRelayKey) private var forceRelay = false
    @AppStorage(DeveloperOptions.proxyOnlyKey) private var proxyOnly = false
    @AppStorage(DeveloperOptions.dropWireGuardKey) private var dropWireGuard = false
    @AppStorage(DeveloperOptions.browserVideoOnChannelKey) private var browserVideoOnChannel = false
    #endif

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                // No WebRTC while it is hidden for v1 (UnfinishedFeature.webrtcTransport).
                ForEach(TransportKind.offered()) { kind in
                    SettingsChoiceRow(kind.pickerTitle, detail: kind.pickerDetail, symbol: kind.settingsSymbol,
                                      selected: settings.transport == kind) {
                        settings.transport = kind
                    }
                    .accessibilityIdentifier("settings.transport.\(kind.rawValue)")
                }
            } footer: {
                if relayAvailable == false {
                    Text("Relay unavailable. Connections from outside your network may fail. Switching reconnects to your Macs.")
                } else {
                    Text("Switching reconnects to your Macs.")
                }
            }
            if settings.transport == .tailscale {
                tailscaleSection(fallback: $settings.tailscaleFallback)
            }
            Section {
                Picker(selection: $settings.ultra) {
                    ForEach(UltraConnection.allCases) { Text($0.title).tag($0) }
                } label: {
                    // One short line: a menu picker whose label runs to several lines drops its value under
                    // the label. The full explanation is the card's footer.
                    SettingsLabel("Ultra mode", detail: "Repairs lost packets in milliseconds.")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.transport.ultra")
                .settingsRow("connection.ultra")
                Toggle(isOn: $settings.alignKeepalives) {
                    SettingsLabel("Align keepalives", detail: "Sends every connection's keepalive together, every 10 seconds, so the radio wakes once instead of once per connection.")
                }
                .accessibilityIdentifier("settings.transport.alignKeepalives")
                .settingsRow("connection.keepalives")
                Toggle(isOn: $settings.agentCLIHybrid) {
                    SettingsLabel("Agent CLI Screen Changes", detail: "A terminal running an agent CLI such as Claude Code or Codex arrives as only the parts of its screen that changed, at most 10 times a second. It looks the same and uses less data.")
                }
                .accessibilityIdentifier("settings.transport.agentCLIHybrid")
                .settingsRow("connection.agentScreen")
            } header: {
                Text("Performance")
            } footer: {
                Text("Ultra mode on Auto sends repair data only once a packet is lost, so a drop costs milliseconds instead of seconds; on cellular it stays within the data it protects. Always sends it on every network, at about 2 to 3 times the data. Changes apply at the next connection.")
            }
            #if !DEBUG
            Section {
                TransportDetails(store: store)
            }
            #endif
            #if DEBUG
            Section {
                TransportDetails(store: store, explainsDeveloperOptions: true)
                Toggle(isOn: $relayOnly) {
                    SettingsLabel("Relay only")
                }
                // Turning off stays possible when the relay goes away while on.
                .disabled(relayAvailable == false && !relayOnly)
                .accessibilityIdentifier("settings.transport.relayOnly")
                Toggle(isOn: $blockUDP) {
                    SettingsLabel("Block UDP")
                }
                .disabled(relayAvailable == false && !blockUDP)
                .accessibilityIdentifier("settings.transport.blockUDP")
                // The last resort on its own: cmux's WebSocket relay over HTTPS, at the next connection.
                Toggle(isOn: $forceRelay) {
                    SettingsLabel("Relay via cmux (HTTPS) only")
                }
                .accessibilityIdentifier("settings.transport.forceRelay")
                Toggle(isOn: $proxyOnly) {
                    SettingsLabel("Proxy only")
                }
                .accessibilityIdentifier("settings.transport.proxyOnly")
                Toggle(isOn: $dropWireGuard) {
                    SettingsLabel("Drop WireGuard")
                }
                .accessibilityIdentifier("settings.transport.dropWireGuard")
                Toggle(isOn: $browserVideoOnChannel) {
                    SettingsLabel("Browser video on channel")
                }
                .accessibilityIdentifier("settings.transport.browserVideoOnChannel")
            } header: {
                Text("Developer")
            }
            #endif
            // Last, below every setting (Aziz, 2026-12-05: "This status section should go at the very last
            // row. mode selection should be first."): each connected Mac's path, round trip and keystroke
            // echo; absent with no Mac linked.
            LinkReportSection(store: store)
        }
        .settingsPage(LocalizedStringKey(Self.title))
        // The link reports the Connection section shows, read once a second only while this page shows.
        .task { await store.followLinkReports() }
        .task(id: settings.transport) {
            // The Tailscale app connects and disconnects outside cmux: keep the row current.
            guard settings.transport == .tailscale else { return }
            while !Task.isCancelled {
                tailscaleUp = TailscaleStatus.isConnected
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { tailscaleUp = TailscaleStatus.isConnected }
        }
    }

    /// Tailscale only: whether this iPhone is on a tailnet, a way to fix it, and the fallback.
    @ViewBuilder
    private func tailscaleSection(fallback: Binding<Bool>) -> some View {
        Section {
            HStack(spacing: CmuxMobileListColumn.groupedGap) {
                SettingsIcon("network").foregroundStyle(theme.colors.label).accessibilityHidden(true)
                Text("Tailscale")
                    .font(theme.type.rowTitle)
                    .foregroundStyle(theme.colors.label)
                Spacer(minLength: 8)
                Text(tailscaleUp ? "Connected" : "Not connected")
                    .font(theme.type.rowTitle)
                    .foregroundStyle(tailscaleUp ? theme.colors.label2 : theme.colors.danger)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.transport.tailscale.status")
            if !tailscaleUp {
                Button {
                    openURL(TailscaleStatus.appURL) { opened in
                        if !opened { openURL(TailscaleStatus.appStoreURL) }
                    }
                } label: {
                    // The iOS "open another app" row: accent-tinted words, the leave-the-app arrow at the end.
                    HStack(spacing: CmuxMobileListColumn.groupedGap) {
                        SettingsIcon("arrow.up.forward.app").accessibilityHidden(true)
                        Text("Open Tailscale").font(theme.type.rowTitle)
                        Spacer(minLength: 8)
                    }
                    .foregroundStyle(theme.colors.accent)
                    .contentShape(.rect)
                }
                .accessibilityIdentifier("settings.transport.tailscale.open")
            }
            Toggle(isOn: fallback) {
                SettingsLabel(verbatim: String(localized: "mobile.transport.tailscale.fallback", defaultValue: "Fall back to built-in", bundle: .module))
            }
            .accessibilityIdentifier("settings.transport.tailscale.fallback")
        } header: {
            Text("Tailscale")
        } footer: {
            if tailscaleUp {
                Text(verbatim: String(localized: "mobile.transport.tailscale.footerUp",
                                      defaultValue: "Your Macs are reached at their tailnet addresses. Tailscale must also be running on each Mac. With Fall back to built-in on, a Mac that isn't on your tailnet is reached the built-in way instead.",
                                      bundle: .module))
            } else {
                Text(verbatim: String(localized: "mobile.transport.tailscale.footerDown",
                                      defaultValue: "Connect Tailscale on this iPhone to reach your Macs. Until then they show as offline, unless Fall back to built-in is on.",
                                      bundle: .module))
            }
        }
    }

}

/// Live connection information is available on demand without filling normal status lines.
struct TransportDetails: View {
    let store: AppStore
    var explainsDeveloperOptions = false
    #if DEBUG
    @State private var expanded = UserDefaults.standard.bool(forKey: "cmux-mobile-transport-details")
    #else
    @State private var expanded = false
    #endif

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if store.macLinkDiagnostics.isEmpty {
                Text("No active connections.")
                    .foregroundStyle(theme.colors.label2)
            } else {
                ForEach(store.macLinkDiagnostics.keys.sorted(), id: \.self) { macID in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: store.teams.lazy.flatMap(\.macs).first(where: { $0.id == macID })?.name ?? String(localized: "Mac"))
                            .font(theme.type.rowTitle)
                        Text(verbatim: store.macLinkDiagnostics[macID] ?? "")
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            #if DEBUG
            if explainsDeveloperOptions {
                Text("Relay only forces TURN. Block UDP uses TURN over TLS for WireGuard; WebRTC is unchanged. Both reconnect immediately.")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
                Text("Proxy only blocks UDP and lets TURN over TLS out only through the system's proxy. Drop WireGuard drops WireGuard over UDP while STUN still answers, as a firewall that inspects packets. Both apply at the next connection.")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
                Text("Browser video on channel skips the media lane at the next connection.")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
            }
            #endif
        } label: {
            SettingsLabel("Connection details")
        }
        .disclosureGroupStyle(SettingsDisclosureStyle())
        .accessibilityIdentifier("settings.transport.details")
    }
}

struct AcknowledgementsPage: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        List {
            ForEach(Acknowledgement.groups, id: \.id) { group in
                Section {
                    ForEach(group.items, id: \.name) { item in
                        Link(destination: item.url) {
                            VStack(alignment: .leading, spacing: 2) {
                                // At accessibility sizes the license goes under the name: beside it, it
                                // broke names mid-word ("webrtc" then "-rs" at AX5).
                                if typeSize.isAccessibilitySize {
                                    UnbrokenText(item.name).foregroundStyle(theme.colors.label)
                                    Text(verbatim: item.license).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                } else {
                                    HStack {
                                        Text(verbatim: item.name).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                                        Spacer(minLength: 8)
                                        Text(verbatim: item.license).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                    }
                                }
                                Text(item.use).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text(group.title)
                }
            }
        }
        .settingsPage("Acknowledgements")
    }
}

/// Third-party software in the app: the Swift packages CmuxMobileKit links
/// (`CmuxMobileKit/Package.swift`), the Rust crates in the link library
/// (`rust/Cargo.toml`, `cmux-mobile-link-ffi`), and the vendored web renderer
/// (`CmuxMobileMarkdown/Resources/web/THIRD_PARTY.txt`).
struct Acknowledgement: Sendable {
    let name: String
    let license: String
    let use: LocalizedStringResource
    let url: URL

    struct Group: Sendable {
        let id: String
        let title: LocalizedStringResource
        let items: [Acknowledgement]

        init(title: String.LocalizationValue, items: [Acknowledgement]) {
            self.id = "\(items.first?.name ?? "")"
            self.title = LocalizedStringResource(title)
            self.items = items
        }
    }

    private init(_ name: String, _ license: String, _ use: LocalizedStringResource, _ url: String) {
        self.name = name
        self.license = license
        self.use = use
        self.url = URL(string: url)!
    }

    static var groups: [Group] { [
        Group(title: "Terminal", items: [
            Acknowledgement("Ghostty", "MIT", "Terminal emulation and rendering", "https://github.com/ghostty-org/ghostty"),
        ]),
        // Uses say what each library does for the built-in connection, in the words the Connection
        // page uses, never WireGuard/tunnel/VPN (App Review, 2026-12-05: TransportKind's note).
        Group(title: "Connection", items: [
            Acknowledgement("webrtc-rs", "MIT or Apache 2.0", "WebRTC data channels to your Mac", "https://github.com/webrtc-rs/webrtc"),
            Acknowledgement("BoringTun", "BSD 3-Clause", "Built-in connection protocol", "https://github.com/cloudflare/boringtun"),
            Acknowledgement("smoltcp", "0BSD", "TCP/IP for the built-in connection", "https://github.com/smoltcp-rs/smoltcp"),
            Acknowledgement("x25519-dalek", "BSD 3-Clause", "Key exchange", "https://github.com/dalek-cryptography/curve25519-dalek"),
            Acknowledgement("rustls", "Apache 2.0, ISC or MIT", "TLS", "https://github.com/rustls/rustls"),
            Acknowledgement("ring", "Apache 2.0 and ISC", "Cryptography", "https://github.com/briansmith/ring"),
            Acknowledgement("Tokio", "MIT", "Asynchronous runtime", "https://github.com/tokio-rs/tokio"),
            Acknowledgement("reqwest", "MIT or Apache 2.0", "HTTP client", "https://github.com/seanmonstar/reqwest"),
            Acknowledgement("tokio-tungstenite", "MIT", "WebSockets", "https://github.com/snapview/tokio-tungstenite"),
            Acknowledgement("ip_network", "BSD 2-Clause", "Network addressing", "https://github.com/JakubOnderka/ip_network"),
            Acknowledgement("Serde", "MIT or Apache 2.0", "Serialization", "https://github.com/serde-rs/serde"),
            Acknowledgement("UniFFI", "MPL 2.0", "Swift bindings for the connection library", "https://github.com/mozilla/uniffi-rs"),
        ]),
        Group(title: "Sign-in", items: [
            Acknowledgement("Stack Auth Swift SDK", "MIT", "Sign-in", "https://github.com/stack-auth/stack-auth"),
            Acknowledgement("swift-crypto", "Apache 2.0", "Cryptography for sign-in", "https://github.com/apple/swift-crypto"),
            Acknowledgement("swift-asn1", "Apache 2.0", "Used by swift-crypto", "https://github.com/apple/swift-asn1"),
        ]),
        Group(title: "Rendering", items: [
            Acknowledgement("marked", "MIT", FeedGate.isEnabled() ? LocalizedStringResource("Markdown in the Feed") : LocalizedStringResource("Markdown"), "https://github.com/markedjs/marked"),
            Acknowledgement("Temml", "MIT", "Math", "https://github.com/ronkok/Temml"),
            Acknowledgement("highlight.js", "BSD 3-Clause", "Code highlighting", "https://github.com/highlightjs/highlight.js"),
            Acknowledgement("Geist", "SIL OFL 1.1", "The welcome screen's wordmark", "https://github.com/vercel/geist-font"),
        ]),
    ] + voice }

    /// Voice control's, in the builds that have a microphone use.
    private static var voice: [Group] {
        #if DEBUG
        [Group(title: "Voice", items: [
            Acknowledgement("FluidAudio", "Apache 2.0", "Runs the speech model on this iPhone", "https://github.com/FluidInference/FluidAudio"),
            Acknowledgement("Parakeet Ultra", "CC BY 4.0", "Speech recognition", "https://huggingface.co/FluidInference/parakeet-ultra-coreml"),
            Acknowledgement("Parakeet TDT v3", "CC BY 4.0", "Speech recognition", "https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml"),
            Acknowledgement("Silero VAD", "MIT", "Hears when speech starts and stops", "https://huggingface.co/FluidInference/silero-vad-coreml"),
        ])]
        #else
        []
        #endif
    }
}
#endif

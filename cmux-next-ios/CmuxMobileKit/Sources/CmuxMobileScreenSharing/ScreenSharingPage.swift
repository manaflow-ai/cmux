#if os(iOS)
public import CmuxDeviceHub
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxScreenKit
import CmuxScreenKitUI
public import SwiftUI
import CmuxSpinner

private let theme = CmuxMobileTheme.standard

/// Settings → Screen Sharing: the account's Macs (from the device hub), the
/// viewer's choices, and the full-screen viewer of the Mac being shared. A
/// Mac shares its screen from its own Settings › Devices; the first time this
/// phone asks, the Mac shows Allow / Deny. A Mac that can't be shared (not
/// shared, offline, blocked, or the hub refused it) says why in an alert when
/// it's tapped, over the list, never as a full-screen card (user 2026-11-13).
public struct ScreenSharingPage: View {
    let service: ScreenSharingService
    /// A Mac to share as soon as the account lists it (a workspace's + › Screen Sharing names
    /// its Mac); nil, or no Mac by that name, leaves the choice to the list.
    let connectTo: String?
    @State private var connectedOnce = false
    /// Check Again's list read; the page going away cancels it.
    @State private var checking: Task<Void, Never>?

    public init(service: ScreenSharingService, connectTo: String? = nil) {
        self.service = service
        self.connectTo = connectTo
    }

    public var body: some View {
        List {
            macsSection
            ScreenSharingViewerSettings(preferences: service.preferences)
        }
        .navigationTitle("Screen Sharing")
        .navigationBarTitleDisplayMode(.inline)
        // Its own tint: shown as a workspace's sheet or tab it sat under the app's neutral `label`
        // tint, and a switch takes its on track from the tint (white under a white knob in Dark
        // Mode, user 2026-11-05). Pickers follow `label`, switches stay green.
        .cmuxMobileNeutralControlTint()
        .cmuxRefreshable { await service.refresh() }
        .onAppear {
            service.start()
            // An already read list is kept for the next showing too, not only one that changes.
            service.listChanged()
            connectToNamedMac()
        }
        // A request still waiting for the hub when the page goes (Done, back) ends with it.
        .onDisappear {
            checking?.cancel()
            checking = nil
            service.leaveUnshownRequest()
        }
        .onChange(of: service.macs.map { "\($0.id)|\($0.name)|\(service.unavailability(of: $0) == nil)" }) {
            service.listChanged()
            connectToNamedMac()
        }
        // The list was read (it may hold the same Macs the last one did, drawn from it).
        .onChange(of: service.discovery) {
            service.listChanged()
            connectToNamedMac()
        }
        .fullScreenCover(item: Binding(get: { service.viewerOnScreen }, set: { if $0 == nil { service.dismissViewer() } })) { viewer in
            ScreenSharingViewerScreen(viewer: viewer, retry: { viewer.request(viewer.lastScope) },
                                      close: { service.dismissViewer() })
        }
        .alert(service.alert.map { $0.refusal.title($0.hostName) } ?? "",
               isPresented: Binding(get: { service.alert != nil }, set: { if !$0 { service.alert = nil } }),
               presenting: service.alert) { alert in
            alertActions(alert)
        } message: { alert in
            if let message = alert.refusal.message { Text(message) }
        }
        .accessibilityIdentifier("screenSharing.page")
    }

    @ViewBuilder private func alertActions(_ alert: ScreenSharingMacAlert) -> some View {
        switch alert.refusal {
        case .notShared, .hostOffline, .permissionNone:
            Button("Check Again") {
                checking?.cancel()
                // task-owner: one list refresh for the alert's Check Again, then that tap's outcome;
                // cancelled when the page goes away
                checking = Task { await service.checkAgain(alert.hostID, scope: alert.requested) }
            }
            Button("OK", role: .cancel) {}
        case .viewOnly:
            Button("Connect View Only") { service.select(alert.hostID, scope: .view) }
            Button("Cancel", role: .cancel) {}
        case .other:
            Button("Try Again") { service.select(alert.hostID, scope: alert.requested) }
            Button("Cancel", role: .cancel) {}
        case .notFound:
            Button("OK", role: .cancel) {}
        }
    }

    /// A tap on a Mac. The person chose: the named Mac no longer connects on its own.
    private func select(_ mac: HubDevice, scope: SessionScope?) {
        connectedOnce = true
        service.select(mac, scope: scope)
    }

    /// Once per showing: the Mac named `connectTo`, when exactly one Mac has that name and it can
    /// be shared now. One that can't stays in the list, and says why when it's tapped.
    private func connectToNamedMac() {
        // Only from a read list: a Mac drawn from the last one may be offline or not shared now.
        guard !connectedOnce, service.discovery == .listed, service.viewer == nil, service.alert == nil,
              let mac = Self.namedMac(connectTo, in: service.macs, unavailable: { service.unavailability(of: $0) }) else { return }
        connectedOnce = true
        service.connect(to: mac, scope: service.preferences.defaultScope)
    }

    /// The one Mac named `name` that can be shared now.
    static func namedMac(_ name: String?, in macs: [HubDevice], unavailable: (HubDevice) -> ScreenSharingRefusal?) -> HubDevice? {
        guard let name = normalized(name) else { return nil }
        let matches = macs.filter { normalized($0.name) == name }
        guard matches.count == 1, let mac = matches.first, unavailable(mac) == nil else { return nil }
        return mac
    }

    static func normalized(_ name: String?) -> String? {
        guard let name else { return nil }
        let folded = name.replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.isEmpty ? nil : folded
    }

    /// One "Your Macs" section holds the one state of the list: finding (a spinner),
    /// can't reach (why, and Try Again), no Macs (only once the list was read), or the Macs.
    @ViewBuilder private var macsSection: some View {
        let macs = service.macs
        Section {
            switch service.discovery {
            case .finding:
                if macs.isEmpty {
                    CmuxMobileGutterRow {
                        CmuxSpinner()
                    } content: {
                        Text("Finding your Macs…").foregroundStyle(theme.colors.label2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("screenSharing.finding")
                }
            case let .failed(message):
                // The settings pages' failed-load row: the reason, and Try Again beside it.
                CmuxMobileGutterRow {
                    ScreenSharingRowIcon("exclamationmark.triangle").foregroundStyle(theme.colors.label2)
                } content: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Your Macs can't be reached").font(theme.type.rowTitle)
                            Text(message).font(theme.type.meta).foregroundStyle(theme.colors.label2).lineLimit(3)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("screenSharing.failed")
                        Spacer(minLength: 8)
                        Button("Try Again") { Task { await service.refresh() } }
                            .font(theme.type.rowTitle.weight(.medium))
                            .buttonStyle(.cmuxPressFill)
                    }
                }
            case .listed:
                if macs.isEmpty {
                    Text("No Macs. Sign in to cmux on your Mac with this account, then turn on Share This Mac in its Settings › Devices.")
                        .font(theme.type.rowSubtitle).foregroundStyle(theme.colors.label2)
                        .cmuxMobileTextColumn()
                        .accessibilityIdentifier("screenSharing.empty")
                }
            }
            ForEach(macs) { mac in
                ScreenSharingMacRow(mac: mac, access: service.access(to: mac),
                                    connecting: service.pendingSelection?.hostID == mac.id
                                        || (service.viewerOnScreen == nil && service.viewer?.hostID == mac.id
                                            && service.viewer?.phase.isRequesting == true)) { scope in
                    select(mac, scope: scope)
                }
            }
        } header: {
            Text("Your Macs")
        } footer: {
            Text("A Mac asks before it shares the first time. You can change what this \(CmuxMobileDevice.name) may do on the Mac in its Settings › Devices.")
        }
    }
}

/// One Mac: its name, whether it can be shared now, and this phone's access to it. A Mac that
/// can't be shared stays tappable: the tap says why.
struct ScreenSharingMacRow: View {
    let mac: HubDevice
    let access: DeviceScope
    /// The hub is being asked for this Mac (the row spins until it answers).
    var connecting = false
    /// Connect, or say why not; nil asks for the default scope.
    let connect: (SessionScope?) -> Void

    private var available: Bool { mac.online && mac.macScreenShared && access != .none }

    var body: some View {
        Button { connect(nil) } label: {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(theme.type.rowTitle)
                    .foregroundStyle(available ? theme.colors.label : theme.colors.label2)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                    Text(status).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                }
                Spacer(minLength: 8)
                if connecting {
                    CmuxSpinner(role: .connecting)
                } else if available {
                    Image(systemName: "chevron.right").font(theme.type.meta).foregroundStyle(theme.colors.label2)
                }
            }
        }
        .disabled(connecting)
        .contextMenu {
            if available {
                Button("Connect with Full Control", systemImage: "cursorarrow.click.2") { connect(.full) }
                Button("Connect View Only", systemImage: "eye") { connect(.view) }
            }
        }
        .accessibilityIdentifier("screenSharing.mac.\(mac.name)")
    }

    private var status: String {
        guard mac.online else { return String(localized: "Offline") }
        guard mac.macScreenShared else { return String(localized: "Not shared") }
        switch access {
        case .none: return String(localized: "Blocked for this \(CmuxMobileDevice.name)")
        case .view: return String(localized: "Sharing · View Only")
        case .full: return String(localized: "Sharing · Full Control")
        case .ask: return String(localized: "Sharing · Asks first")
        }
    }
}

/// The viewer's choices (Settings → Screen Sharing → Viewer).
struct ScreenSharingViewerSettings: View {
    let preferences: ScreenSharingPreferences

    var body: some View {
        @Bindable var preferences = preferences
        Section {
            // Icons on every row, as on the other Settings pages.
            Picker(selection: $preferences.defaultScope) {
                Text("Full Control").tag(SessionScope.full)
                Text("View Only").tag(SessionScope.view)
            } label: {
                ScreenSharingRowLabel("Connect with", symbol: "hand.raised")
            }
            Picker(selection: $preferences.defaults.inputMode) {
                ForEach(ScreenInputMode.allCases) { Text($0.title).tag($0) }
            } label: {
                ScreenSharingRowLabel("Touch", symbol: "hand.tap")
            }
            .accessibilityIdentifier("screenSharing.inputMode")
            Picker(selection: $preferences.defaults.quality) {
                ForEach(ScreenQuality.allCases) { Text($0.title).tag($0) }
            } label: {
                ScreenSharingRowLabel("Quality", symbol: "sparkles.tv")
            }
            Toggle(isOn: $preferences.defaults.showTrackpad) {
                ScreenSharingRowLabel("Show Trackpad", symbol: "rectangle.and.hand.point.up.left")
            }
            .accessibilityIdentifier("screenSharing.showTrackpad")
            Toggle(isOn: $preferences.defaults.fitToDisplay) {
                ScreenSharingRowLabel("Fit to Display", symbol: "arrow.up.left.and.arrow.down.right")
            }
            Toggle(isOn: $preferences.defaults.showStats) {
                ScreenSharingRowLabel("Show Stats", symbol: "chart.bar")
            }
        } header: {
            Text("Viewer")
        } footer: {
            Text("Direct Touch clicks where you touch; Trackpad moves a pointer. Drag the trackpad's notch down to tuck it away. Auto quality keeps text sharp on a slow network.")
        }
    }
}

/// The full-screen viewer: the Mac's screen once approved, else the card for
/// where the request is (waiting for the Mac, declined, refused, ended).
struct ScreenSharingViewerScreen: View {
    let viewer: ScreenSharingViewer
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        Group {
            if let screen = viewer.screen {
                ScreenSessionView(session: screen, features: Self.features, close: close)
            } else {
                card.background(theme.colors.bg.color.ignoresSafeArea())
            }
        }
        .onAppear { ScreenSharingOrientation.shared.begin() }
        .onDisappear { ScreenSharingOrientation.shared.end() }
        // Back from the background (or a lock): a reattach sleeping out its backoff tries now.
        .onChange(of: scenePhase) { if scenePhase == .active { viewer.reattachNow() } }
    }

    @Environment(\.scenePhase) private var scenePhase

    static let features = ScreenFeatures.all

    @ViewBuilder private var card: some View {
        switch viewer.phase {
        case .idle, .requesting, .approved:
            EmptyState(symbol: "desktopcomputer", title: "Connecting to \(viewer.hostName)…",
                       secondaryTitle: "Cancel", secondary: close)
        case .waitingForApproval:
            EmptyState(symbol: "hand.raised", title: "Waiting for \(viewer.hostName)",
                       message: "Allow this \(CmuxMobileDevice.name) on the Mac to start sharing.", secondaryTitle: "Cancel", secondary: close)
        case .streaming:
            EmptyState(symbol: "desktopcomputer", title: "Starting the screen…", secondaryTitle: "Close", secondary: close)
        case .reconnecting:
            EmptyState(symbol: "arrow.triangle.2.circlepath", title: "Reconnecting to \(viewer.hostName)…",
                       message: "The Mac is still reachable. Reconnecting this screen…", secondaryTitle: "Close", secondary: close)
        case .declined:
            EmptyState(symbol: "hand.raised.slash", title: "\(viewer.hostName) declined",
                       message: "Someone at the Mac said Deny.", primaryTitle: "Ask Again", primary: retry,
                       secondaryTitle: "Close", secondary: close)
        case let .refused(refusal, _):
            EmptyState(symbol: "exclamationmark.triangle", title: refusal.title(viewer.hostName), message: refusal.message,
                       primaryTitle: refusal.isOther || refusal == .hostOffline ? "Try Again" : nil, primary: retry,
                       secondaryTitle: "Close", secondary: close)
        case let .ended(reason):
            EmptyState(symbol: "rectangle.on.rectangle.slash", title: "Sharing ended",
                       message: LocalizedStringKey(ScreenSharingEndCopy.message(reason, host: viewer.hostName)),
                       primaryTitle: "Connect Again", primary: retry, secondaryTitle: "Close", secondary: close)
        }
    }
}

extension ScreenSharingRefusal {
    func title(_ host: String) -> LocalizedStringKey {
        switch self {
        case .permissionNone: "\(host) doesn't allow this \(CmuxMobileDevice.name)"
        case .viewOnly: "\(host) allows View Only"
        case .hostOffline: "\(host) is offline"
        case .notShared: "\(host) isn't sharing its screen"
        case .notFound: "\(host) isn't one of your devices"
        case .other: "Couldn't reach \(host)"
        }
    }

    var message: LocalizedStringKey? {
        switch self {
        case .permissionNone: "Change this \(CmuxMobileDevice.name)'s access on the Mac, in Settings › Devices."
        case .viewOnly: "Connect View Only, or allow Full Control on the Mac."
        case .hostOffline: "Open cmux on the Mac and make sure it's online."
        case .notShared: "Turn on Share This Mac in the Mac's Settings › Devices."
        case .notFound: nil
        case let .other(reason?): "The device hub could not start the session: \(reason)"
        case .other: "Check your connection and try again."
        }
    }
}

/// What the ended card says for the hub's end reasons (PROTOCOL.md, End reasons).
enum ScreenSharingEndCopy {
    static func message(_ reason: String?, host: String) -> String {
        switch reason {
        case "host_stopped": String(localized: "\(host) stopped sharing.")
        case "sharing_off": String(localized: "\(host) turned off Share This Mac.")
        case "permission_revoked": String(localized: "\(host) changed this \(CmuxMobileDevice.name)'s access.")
        case "peer_offline": String(localized: "\(host) went offline.")
        case "signed_out", "device_removed:host": String(localized: "\(host) signed out.")
        case "device_removed:viewer": String(localized: "This \(CmuxMobileDevice.name) was removed from your devices.")
        case "expired": String(localized: "Nobody answered on \(host).")
        case "failed": String(localized: "The connection to \(host) dropped.")
        default: String(localized: "The session with \(host) is over.")
        }
    }
}

/// A Screen Sharing row's icon: the Settings rows' icon column (17 pt line symbol, growing with
/// Dynamic Type up to twice its size).
struct ScreenSharingRowIcon: View {
    let symbol: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ symbol: String) { self.symbol = symbol }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(size, 34)))
            .frame(width: CmuxMobileListColumn.grouped(typeSize).mark)
            .accessibilityHidden(true)
    }
}

/// A Screen Sharing row's label: the icon, then the title on the Settings pages' text column.
struct ScreenSharingRowLabel: View {
    let title: LocalizedStringKey
    let symbol: String

    init(_ title: LocalizedStringKey, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: CmuxMobileListColumn.groupedGap) {
            ScreenSharingRowIcon(symbol).foregroundStyle(theme.colors.label)
            Text(title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
        }
    }
}
#endif

#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileOnboarding
import SwiftUI

/// Setup's permissions page (T14 prototype) on its own, for screenshots, recordings and
/// `PermissionsOnboardingUITests`: two Macs in a personal space, ``MacFolderAccess`` and ``MacSignIns`` over an
/// in-memory defaults suite cleared at launch, and stand-ins for iOS's alerts (drawn as iOS draws them, answered
/// by a tap), so nothing the page does reaches the simulator's settings or the app's own state. When the page
/// ends, a result screen lists what it wrote, and Start Over opens it fresh.
///
/// `-cmux-mobile-permissions-onboarding checklist|cards|recommended|minimal`; iOS's answers before the page:
/// `-cmux-mobile-permissions-notifications notAsked|on|off`, `-cmux-mobile-permissions-local-network
/// notAsked|on|off|unavailable`; `-cmux-mobile-permissions-answer allow|deny` answers each stand-in alert by itself
/// after a moment (no tap, for unattended clips); `-cmux-mobile-permissions-macs 0|1|2` (default 2);
/// `-cmuxMobile.settings.appearance light|dark`.
@MainActor
public struct PermissionsOnboardingDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-permissions-onboarding")
    }

    @State private var fixture: PermissionsOnboardingDemoFixture
    @AppStorage("cmuxMobile.settings.appearance") private var appearance = AppearanceMode.system.rawValue

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        _fixture = State(initialValue: PermissionsOnboardingDemoFixture(arguments: arguments))
    }

    private var colorScheme: ColorScheme? {
        switch AppearanceMode(rawValue: appearance) {
        case .dark: .dark
        case .light: .light
        case .system, nil: nil
        }
    }

    public var body: some View {
        NavigationStack {
            if let applied = fixture.applied {
                PermissionsOnboardingDemoResult(fixture: fixture, applied: applied)
            } else {
                PermissionsOnboardingPage(model: fixture.model) { fixture.applied = $0 }
                    .id(fixture.run)
            }
        }
        .cmuxMobileNeutralControlTint()
        .alert(fixture.system.alertTitle, isPresented: Binding(
            get: { fixture.system.alert != nil },
            // Only the alert's buttons answer it (a dismissal never stands in for a tap).
            set: { _ in }
        )) {
            Button(String(localized: "Don't Allow", bundle: .module), role: .cancel) { fixture.system.answer(false) }
            Button(String(localized: "Allow", bundle: .module)) { fixture.system.answer(true) }
        } message: {
            Text(fixture.system.alertMessage)
        }
        .preferredColorScheme(colorScheme)
    }
}

/// The demo's iOS: each permission's answer, and the stand-in alert up now.
@MainActor
@Observable
final class PermissionsDemoSystem {
    var notifications: PermissionAnswer
    var localNetwork: PermissionAnswer
    /// Every stand-in alert shown, in order.
    private(set) var asked: [OnboardingPermission] = []
    /// The permission whose stand-in alert is up.
    private(set) var alert: OnboardingPermission?
    /// The last alert shown: its words stay while it animates out.
    private var shown: OnboardingPermission?
    /// When the last alert was answered: the next waits for it to leave, as iOS shows one alert at a time.
    @ObservationIgnored private var answeredAt: Date?
    /// Answers each alert by itself after a moment (nil: a tap answers).
    let autoAnswer: Bool?
    @ObservationIgnored private var waiting: CheckedContinuation<Bool, Never>?

    init(notifications: PermissionAnswer, localNetwork: PermissionAnswer, autoAnswer: Bool?) {
        self.notifications = notifications
        self.localNetwork = localNetwork
        self.autoAnswer = autoAnswer
    }

    var system: PermissionsOnboardingModel.System {
        PermissionsOnboardingModel.System(
            notifications: { [self] in notifications },
            requestNotifications: { [self] in await request(.notifications) },
            localNetwork: { [self] in localNetwork },
            requestLocalNetwork: { [self] in await request(.localNetwork) }
        )
    }

    /// iOS's words for each alert (the local network's message is the app's NSLocalNetworkUsageDescription).
    var alertTitle: String {
        switch alert ?? shown {
        case .localNetwork: "“cmux” would like to find and connect to devices on your local network."
        default: "“cmux” Would Like to Send You Notifications"
        }
    }

    var alertMessage: String {
        switch alert ?? shown {
        case .localNetwork: "Connect directly to your Mac on this network for a faster, private link."
        default: "Notifications may include alerts, sounds, and icon badges. These can be configured in Settings."
        }
    }

    private func request(_ permission: OnboardingPermission) async -> PermissionAnswer {
        // No Wi-Fi: the prototype probe has nowhere to send, so iOS shows nothing.
        if permission == .localNetwork, localNetwork == .unavailable { return .unavailable }
        if let answeredAt, Date().timeIntervalSince(answeredAt) < 0.8 {
            try? await Task.sleep(for: .seconds(0.8 - Date().timeIntervalSince(answeredAt)))
        }
        asked.append(permission)
        shown = permission
        alert = permission
        if let autoAnswer {
            // Pacing for an unattended clip: the alert stays long enough to read, then answers as a tap would.
            Task { [self] in
                try? await Task.sleep(for: .seconds(1.4))
                self.answer(autoAnswer)
            }
        }
        let allowed = await withCheckedContinuation { waiting = $0 }
        let answer: PermissionAnswer = allowed ? .on : .off
        if permission == .notifications { notifications = answer } else { localNetwork = answer }
        return answer
    }

    /// The alert's Allow or Don't Allow.
    func answer(_ allow: Bool) {
        guard let waiting else { return }
        self.waiting = nil
        alert = nil
        answeredAt = Date()
        waiting.resume(returning: allow)
    }
}

@MainActor
@Observable
final class PermissionsOnboardingDemoFixture {
    static let suite = "permissions-onboarding-demo"

    let variant: PermissionsOnboardingVariant
    let store: AppStore
    private let start: (notifications: PermissionAnswer, localNetwork: PermissionAnswer, autoAnswer: Bool?)
    private(set) var folders: MacFolderAccess
    private(set) var signIns: MacSignIns
    private(set) var system: PermissionsDemoSystem
    private(set) var model: PermissionsOnboardingModel
    /// What the page wrote, once it ended.
    var applied: PermissionsOnboardingModel.Applied?
    /// Bumped by Start Over: a fresh page.
    private(set) var run = 0

    var macs: [MacDevice] { MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID) }

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        let variant = value("-cmux-mobile-permissions-onboarding").flatMap(PermissionsOnboardingVariant.init(rawValue:)) ?? .checklist
        let macCount = max(0, min(2, Int(value("-cmux-mobile-permissions-macs") ?? "2") ?? 2))
        let macs = [
            MacDevice(id: "demo-permissions-mbp", name: "Aziz's MacBook Pro", isOnline: true),
            MacDevice(id: "demo-permissions-studio", name: "Studio Mac", isOnline: true),
        ].prefix(macCount)
        let team = Team(id: "personal-demo", name: "Personal", macs: Array(macs))
        let store = AppStore(teams: [team], activeTeamID: team.id, workspaces: [], feed: [], tabMemory: .inMemory())
        let start = (
            notifications: value("-cmux-mobile-permissions-notifications").flatMap(PermissionAnswer.init(rawValue:)) ?? .notAsked,
            localNetwork: value("-cmux-mobile-permissions-local-network").flatMap(PermissionAnswer.init(rawValue:)) ?? .notAsked,
            autoAnswer: value("-cmux-mobile-permissions-answer").map { $0 == "allow" }
        )
        let fresh = PermissionsOnboardingDemoFixture.fresh(
            variant: variant, macs: MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID), start: start)
        self.variant = variant
        self.store = store
        self.start = start
        folders = fresh.0
        signIns = fresh.1
        system = fresh.2
        model = fresh.3
    }

    /// Start Over: cleared defaults, iOS's answers as at launch, a new page.
    func restart() {
        let fresh = Self.fresh(variant: variant, macs: macs, start: start)
        folders = fresh.0
        signIns = fresh.1
        system = fresh.2
        model = fresh.3
        applied = nil
        run += 1
    }

    private static func fresh(
        variant: PermissionsOnboardingVariant, macs: [MacDevice],
        start: (notifications: PermissionAnswer, localNetwork: PermissionAnswer, autoAnswer: Bool?)
    ) -> (MacFolderAccess, MacSignIns, PermissionsDemoSystem, PermissionsOnboardingModel) {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let folders = MacFolderAccess(defaults: defaults)
        // Folders start off here, as on a phone whose person turned Allow All Macs off: a new phone has
        // every Mac's folders on already (T99), and this prototype shows what its folders switch writes.
        folders.setAllowsAllMacs(false)
        let signIns = MacSignIns(defaults: defaults)
        let system = PermissionsDemoSystem(notifications: start.notifications, localNetwork: start.localNetwork, autoAnswer: start.autoAnswer)
        let model = PermissionsOnboardingModel(variant: variant, macs: macs, folders: folders, signIns: signIns, system: system.system)
        return (folders, signIns, system, model)
    }
}

/// After the page: what it wrote, read back from the fixture's stores (each row's accessibility value is the raw
/// state the UI tests check).
private struct PermissionsOnboardingDemoResult: View {
    let fixture: PermissionsOnboardingDemoFixture
    let applied: PermissionsOnboardingModel.Applied

    var body: some View {
        List {
            Section {
                row("All folders on your Macs", fixture.folders.allowsAllMacs ? "On" : "Off",
                    id: "permissions.demo.folders", raw: "allowsAllMacs=\(fixture.folders.allowsAllMacs)")
                // visible-only: the fixture's two Macs.
                ForEach(fixture.macs) { mac in
                    let choice = fixture.signIns.choice(for: mac.id)
                    row("Sign-ins from \(mac.name)", choice.title, id: "permissions.demo.signin.\(mac.id)", raw: choice.rawValue)
                }
                row("Notifications", Self.shown(fixture.system.notifications), id: "permissions.demo.notifications",
                    raw: fixture.system.notifications.rawValue)
                row("Local network", Self.shown(fixture.system.localNetwork), id: "permissions.demo.local-network",
                    raw: fixture.system.localNetwork.rawValue)
                let asked = fixture.system.asked.map(\.rawValue).joined(separator: ",")
                row("iOS alerts shown", fixture.system.asked.isEmpty ? "None" : fixture.system.asked.map(\.title).joined(separator: ", "),
                    id: "permissions.demo.asked", raw: asked.isEmpty ? "none" : asked)
            } header: {
                Text(verbatim: applied.wrote ? "The page wrote" : "Skipped: nothing written")
            }
            Section {
                Button(String(localized: "Start Over", bundle: .module)) { fixture.restart() }
                    .accessibilityIdentifier("permissions.demo.again")
            }
        }
        .navigationTitle(Text(verbatim: "Setup goes on"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permissions.demo.result")
    }

    /// An iOS answer as the row shows it (its accessibility value stays the raw state).
    private static func shown(_ answer: PermissionAnswer) -> String {
        switch answer {
        case .notAsked: "Not asked"
        case .asking: "Asking"
        case .on: "On"
        case .off: "Off"
        case .unavailable: "Unavailable"
        }
    }

    private func row(_ title: String, _ value: String, id: String, raw: String) -> some View {
        LabeledContent {
            Text(verbatim: value)
        } label: {
            Text(verbatim: title)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: raw))
        .accessibilityIdentifier(id)
    }
}
#endif

import AppKit
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDevices
import CmuxNextRemote
import CmuxNextCompat
import CmuxNextServer
import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// This Mac's join consent in the app (contract §5): the join status from the bundled cmux-tui's acpmux
/// (`acp host join --status --json`), and the consent record over a person-proof acpmux line
/// (`_acpmux/machine_consent_get` and `_set`, under `machine-consent-v1`). acpmux changes the record only
/// for a connection proven as the person on its local socket (the Full access pattern); no command line
/// can, so the app calls it directly.
extension JoinConsentServices {
    static let askShownKey = "cmux.join.consentAskShown"

    static func app(_ services: AppServices) -> JoinConsentServices {
        let cli = SSHService.bundledCLI?.onPlatform(of: services.environment.terminalEnvironment), session = AcpmuxPersonSession()
        #if DEBUG
        let fixtures = services.debugFixtures
        #endif
        return JoinConsentServices(
            status: {
                #if DEBUG
                if let fixture = fixtures.joinStatus { return fixture }
                #endif
                return (await cli?.json(["acp", "host", "join", "--status", "--json"], deadline: .seconds(10), label: "join status")).flatMap(JoinStatus.parse)
            },
            enabled: { [weak services] in services?.settings?.snapshot.machineJoin == true },
            settingsEpoch: { [weak services] in services?.settings?.loadCount ?? -1 },
            confirmOwner: { surface in
                // Touch ID or the login password, every grant (LocalDeviceOwnerAuthenticator, as the
                // password store's reveal); a Mac that can't ask grants nothing.
                await .deviceOwner(reason: JoinConsentStrings.confirmReason(surface)) { await LocalDeviceOwnerAuthenticator().authenticate(reason: $0) }
            },
            askShown: { UserDefaults.standard.bool(forKey: askShownKey) },
            markAskShown: { UserDefaults.standard.set(true, forKey: askShownKey) },
            open: { [weak services] in
                #if DEBUG
                if fixtures.joinStatus != nil { return .line(fixtures.joinLine) }
                #endif
                return await JoinConsentPersonLine.open(services.flatMap(QuitAgents.environment), session: session)
            })
    }
}

/// ``JoinConsentLine`` over the app's ``AcpmuxPersonLine``.
@MainActor
final class JoinConsentPersonLine: JoinConsentLine {
    static let capability = "machine-consent-v1"
    private let line: AcpmuxPersonLease

    init(_ line: AcpmuxPersonLease) { self.line = line }
    convenience init(_ line: AcpmuxPersonLine) { self.init(AcpmuxPersonLease(line)) }

    static func open(_ environment: AcpmuxEnvironment?, session: AcpmuxPersonSession = AcpmuxPersonSession()) async -> JoinConsentOpen {
        guard let environment else { return .failed(.notRunning(path: nil)) }
        return switch await session.connectEnrolling(environment) {
        case .success(let line): .line(JoinConsentPersonLine(line))
        case .failure(.noSocket(let path)): .failed(.notRunning(path: path))
        case .failure(.refused(let why)): .failed(.refused(why))
        case .failure(.noAnswer): .failed(.noAnswer)
        case .failure(.olderDaemon(let path)): .failed(.olderDaemon(path: path))
        }
    }
    var isPerson: Bool { line.isPerson }
    var supportsConsent: Bool { line.capabilities.contains(Self.capability) }
    var notProven: JoinConsentUnread? { line.notPersonReason.map { .notProven(foreignPath: line.foreignPeerPath, why: $0.description) } }
    var readError: String? { line.lastError }

    func read() async -> JoinConsentRecord? {
        (await line.call("_acpmux/machine_consent_get", [:])).flatMap(JoinConsentRecord.parse)
    }

    func set(_ surface: JoinConsentSurface, granted: Bool, ticket: JoinConsentGrantTicket?) async -> JoinConsentRecord? {
        // SECURITY: a grant's ticket is checked on the line's queue, under the gate's lock, as it writes.
        var gate: (@Sendable (() -> Void) -> Bool)?
        if let ticket { gate = { @Sendable bytes in ticket.write(bytes) } }
        return (await line.call("_acpmux/machine_consent_set", ["surface": surface.rawValue, "granted": granted], through: gate))
            .flatMap(JoinConsentRecord.parse)
    }

    func close() { line.close() }
}

extension JoinConsentModel {
    /// The model with its one-time sheet's panel, made on the first show. The app's activation loop reads
    /// it again each time the app comes forward (AppDelegate), so a refusal acpmux recorded meanwhile shows
    /// the sheet.
    static func app(_ services: AppServices) -> JoinConsentModel {
        var gate = JoinConsentServices.app(services); gate.machines = { [weak services] in services?.joinedMachines.machines ?? [] }; let model = JoinConsentModel(services: gate)
        #if DEBUG
        model.fixtureActive = { [fixtures = services.debugFixtures] in fixtures.joinStatus != nil }
        #endif
        var panel: JoinConsentAskPanel?
        let person = PersonInputCheck(sources: services.personInput.sources)
        model.present = { [weak model] shown in
            guard let model else { return }
            if shown, panel == nil {
                let made = JoinConsentAskPanel(model: model)
                made.isPersonEvent = { person.isPerson($0) }
                panel = made
            }
            panel?.setShown(shown)
        }
        model.openSettings = { [weak services] in try? services?.settingsWindow.show(section: nil, setting: "devices.join.\($0.rawValue)") }
        model.redraw = { [weak model] in
            guard let model, model.ask != nil else { return }
            panel?.setShown(true)
        }
        return model
    }

    /// Mac Screen's gate (``MacScreenHubHost/consentGate``): a fresh read, then what it allows.
    func macScreenGate(_ ticket: SessionTicket) async -> Bool {
        guard enabled else { return true }
        // SECURITY: a capture fixture (debug.join_consent) never authorizes a live session.
        // Checked again after the read: a fixture set while it ran never authorizes either.
        if fixtureActive() { return false }
        let allowed = await allowsMacScreen(control: ticket.scope == .full, requester: ticket.peer.name)
        return allowed && !fixtureActive()
    }

    /// What the last read allows a running Mac Screen session of `scope`.
    func macScreenPermits(_ scope: SessionScope) -> Bool {
        guard enabled else { return true }
        return !fixtureActive() && permitsMacScreen(control: scope == .full)
    }
}

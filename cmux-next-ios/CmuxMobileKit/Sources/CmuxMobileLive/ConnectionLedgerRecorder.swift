import CmuxTelemetryUplink
import Foundation

/// Runs ``ConnectionLedger`` for the signed-in account and hands each window to the telemetry uplink
/// (`TelemetryUplink.shared.submit`), which decides whether and where it goes.
///
/// It is fed by ``ConnectivityIncidentReporter`` (the same foreground, network, link and drop events as
/// the incident detector, so the two never disagree about what happened) and the coordinator (the
/// dial error code and the link's path). It owns no timer: the reporter's 5 s foreground tick calls
/// ``tick()``, so nothing runs in the background. It runs for everyone; the incident reporter's team
/// gate does not apply.
@MainActor
public final class ConnectionLedgerRecorder {
    /// Whether the phone reaches the internet at large and the cmux service
    /// (``ConnectivityIncidentReporter/liveCheck(serviceBase:)``).
    public typealias Check = ConnectivityIncidentReporter.Check

    private var ledger: ConnectionLedger
    private var liveness: MacLivenessTracker
    private let now: @Sendable () -> ContinuousClock.Instant
    private let wall: @Sendable () -> Date
    private let submit: @Sendable (TelemetryRecord) -> Void
    private let check: Check
    /// Developer network simulations that are on now (`relay_only`, `block_udp`).
    public var simulations: [String] = [] {
        didSet {
            ledger.relayOnly = simulations.contains("relay_only")
            ledger.blockUDP = simulations.contains("block_udp")
        }
    }

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                wall: @escaping @Sendable () -> Date = { Date() },
                rules: ConnectionLedger.Rules = .init(),
                livenessRules: MacLivenessTracker.Rules = .init(),
                makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
                check: @escaping Check,
                submit: @escaping @Sendable (TelemetryRecord) -> Void = { TelemetryUplink.shared.submit($0) }) {
        self.now = now
        self.wall = wall
        self.check = check
        self.submit = submit
        ledger = ConnectionLedger(epoch: now(), rules: rules, makeID: makeID)
        liveness = MacLivenessTracker(rules: livenessRules)
    }

    // MARK: Inputs

    public func appActive(_ active: Bool) {
        handle(ledger.appActive(active, at: now()))
    }

    /// The phone's network (nil: none). `changed: false` is a report of the current network.
    public func network(_ kind: String?, changed: Bool = true) {
        handle(ledger.network(kind, at: now(), changed: changed))
    }

    public func path(_ flags: ConnectionLedger.PathFlags) {
        ledger.path(flags)
    }

    public func link(macID: String, _ state: ConnectivityIncidentDetector.LinkState, path: String? = nil) {
        handle(ledger.link(macID: macID, state, path: path, at: now()))
    }

    public func dropped(macID: String) {
        handle(ledger.dropped(macID: macID, at: now()))
    }

    public func dialFailed(macID: String, code: String) {
        handle(ledger.dialFailed(macID: macID, code: code, at: now()))
    }

    /// The hub's verdict on the Mac's last stretch (it may come long after it).
    public func macLiveness(macID: String, verdict: ConnectionLedger.Verdict) {
        handle(ledger.macLiveness(macID: macID, verdict: verdict, at: now()))
    }

    /// What the service says about a Mac's liveness in a Mac list or a `presence` frame (`LiveAPI.Mac.awake`). A Mac the
    /// service says is asleep excuses its not-connected time until the service says otherwise or the verdict goes stale
    /// (``MacLivenessTracker``). Nothing here while the link is connected: the verdict explains no down time then.
    public func macPresence(macID: String, online: Bool, awake: Bool?) {
        let instant = now()
        guard let verdict = liveness.observe(macID: macID, online: online, awake: awake, at: instant) else { return }
        feed(macID: macID, verdict: verdict)
    }

    /// The foreground tick (the incident reporter's 5 s tick).
    public func tick() {
        // A held verdict is said again first, so the ledger's time up to now is judged by it.
        for (macID, verdict) in liveness.tick(at: now()) { feed(macID: macID, verdict: verdict) }
        handle(ledger.tick(at: now()))
    }

    private func feed(macID: String, verdict: ConnectionLedger.Verdict) {
        guard !ledger.isConnected(macID: macID) else { return }
        macLiveness(macID: macID, verdict: verdict)
    }

    /// Sign-out and the coordinator stopping: every window is sent now and every link session ends.
    public func stop() {
        liveness.reset()
        handle(ledger.stop(at: now()))
    }

    /// What the Mac's open window holds now (tests, diagnostics).
    public func openWindow(macID: String) -> ConnectionLedger.Window? {
        ledger.openWindow(macID: macID)
    }

    // MARK: Outputs

    private func handle(_ outputs: [ConnectionLedger.Output]) {
        for output in outputs {
            switch output {
            case .window(let window):
                submit(window.record(at: wall()))
            case .check(let id):
                let check = check
                Task { [weak self] in
                    let result = await check()
                    guard let self else { return }
                    self.handle(self.ledger.reachability(checkID: id, internet: result.internet, service: result.service, at: self.now()))
                }
            }
        }
    }
}

import AppKit
package import CmuxNextDaemon
import CmuxNextWakeups
import Observation

/// The pool is a machine in this cmux session. Its layout is local so opening
/// a chat, selecting another workspace and closing a view don't need the link.
/// Socket, account, PTY, history and agent ownership stay on the Go side.
@MainActor @Observable
package final class StudioDevice {
    package enum Link: Equatable {
        case starting, offline, online, signin, unpaired, missing, recovery
    }

    package let name = "Cloud"
    package let machineID: String
    weak var host: (any StudioHost)?
    let store: DaemonStore
    package internal(set) var link = Link.starting
    package internal(set) var detail = ""
    @ObservationIgnored var terminals: [String: StudioTerminal] = [:]
    @ObservationIgnored var renewal = DemandTimer(owner: "workspaceDevice.renew")
    @ObservationIgnored var layout = StudioLayout()
    @ObservationIgnored var scope = ""
    @ObservationIgnored var projection = StudioProjection()
    @ObservationIgnored var bridge: any StudioTransport = StudioBridge()
    @ObservationIgnored var bridgeAlive = false
    @ObservationIgnored var generation = 0
    @ObservationIgnored var offers = [StudioWarmFrame]()
    @ObservationIgnored var spare: StudioSpare?
    @ObservationIgnored var refill: Task<Void, Never>?
    @ObservationIgnored var offersUsed = [String: StudioWarmFrame]()
    @ObservationIgnored var gestures = [String: StudioLaunch.Gesture]()
    @ObservationIgnored var launches = StudioLaunch()
    @ObservationIgnored var pages = [String: StudioPage]()
    @ObservationIgnored var foreground = [String: String]()
    @ObservationIgnored var history = StudioHistory()
    @ObservationIgnored var samples = [String: [Double]]()
    @ObservationIgnored var saveTask = DemandTimer(owner: "workspaceDevice.save")
    @ObservationIgnored var saving: StudioSave?
    @ObservationIgnored var stagedTurns = [String: String]()
    @ObservationIgnored var requests = [String: (String, (StudioMessage) -> Void)]()
    @ObservationIgnored var accountRequest: String?
    @ObservationIgnored var warning = ""
    /// Why the helper said it would stop. Its exit follows, and must not hide the reason.
    @ObservationIgnored var helperRefusal = ""
    @ObservationIgnored var pressure = ""
    @ObservationIgnored var lastIntent: TimeInterval = 0
    @ObservationIgnored var outstandingChanges = false
    @ObservationIgnored var metricsTask = DemandTimer(owner: "workspaceDevice.metrics")
    @ObservationIgnored var launchesInFlight = Set<String>()
    @ObservationIgnored var menuTarget: StudioCommands?

    package init(host: any StudioHost, machineID: String, store: DaemonStore) {
        self.host = host
        self.machineID = machineID
        self.store = store
        launches.emit = { [weak self] key, value in self?.sample(key, value) }
    }

    package func stop() {
        interruptSaves()
        flush()
        renewal.cancel()
        saveTask.cancel()
        metricsTask.cancel()
        discardSpare()
        launches.stop()
        for page in pages.values { page.shutdown() }
        bridgeAlive = false
        bridge.stop()
    }

    package func start() {
        guard !bridgeAlive, link != .recovery, host?.workspaceDeviceEnabled == true else { return }
        generation += 1
        if generation > 1 { bridge = StudioBridge() }
        bridgeAlive = true
        helperRefusal = ""
        let id = generation
        let channel = bridge
        channel.start(receive: { [weak self] packet in
            guard let self, self.generation == id, self.bridgeAlive,
                  let message = try? JSONSerialization.jsonObject(with: packet) as? StudioMessage else { return }
            self.receive(message)
        }, ended: { [weak self] in
            guard let self, self.generation == id else { return }
            self.bridgeAlive = false
            self.bridge.stop()
            self.accountRequest = nil
            self.interruptSaves()
            guard self.link != .recovery else { return }
            self.disconnected(.missing, message: self.helperRefusal.isEmpty
                ? "Cloud helper unavailable. Reconnect to retry." : self.helperRefusal)
        })
        if menuTarget == nil {
            menuTarget = StudioCommands(device: self)
            menuTarget?.install()
        }
    }

    func restore(_ message: StudioMessage) {
        guard let id = message["id"] as? String, StudioKey.valid(id) else { return }
        if message["state"] as? String == "busy" {
            helperRefusal = "Cloud is already open in another copy of this app. Close that copy, then reconnect."
            disconnected(.missing, message: helperRefusal)
            return
        }
        let needsRecovery = message["state"] as? String == "unreadable"
        guard (scope.isEmpty || scope == id), !needsRecovery else {
            link = .recovery
            detail = needsRecovery ? "The saved layout couldn’t be read. Its file is unchanged." : "This pairing changed. Reopen cmux to use the new pool."
            bridgeAlive = false
            bridge.stop()
            refreshPages()
            return
        }
        if scope.isEmpty {
            scope = id
            if let text = message["text"] as? String, !text.isEmpty {
                guard let restored = StudioLayout.restoring(text) else {
                    link = .recovery
                    detail = "The saved layout uses a different format. Its file is unchanged."
                    bridgeAlive = false
                    bridge.stop()
                    refreshPages()
                    return
                }
                let early = layout.works
                layout = restored
                layout.identifyClosedTabs()
                if !early.isEmpty { layout.works.insert(contentsOf: early, at: 0) }
            }
        }
        if message["state"] as? String == "unpaired" {
            link = .unpaired
            detail = "Pair this Mac with a pool to use Cloud."
        }
        publish(save: false)
        if outstandingChanges { flush() }
    }

    package var online: Bool { link == .online && bridgeAlive && host?.workspaceDeviceEnabled == true }

    package func reconnect() {
        if !bridgeAlive { start() }
        else if link == .signin { account("login") }
        else { bridge.send(["op": "retry"]) }
    }

    func disconnected(_ state: Link, message: String) {
        link = state
        detail = message
        restoreStagedDrafts()
        launches.stop()
        discardSpare()
        offers.removeAll()
        offersUsed.removeAll()
        renewal.cancel()
        gestures.removeAll()
        for terminal in terminals.values { terminal.lostConnection() }
        for page in pages.values { page.disconnect() }
        let prior = requests
        requests.removeAll()
        for (_, callback) in prior.values { callback(["type":"error", "text":message, "interrupted":true]) }
        if state == .signin || state == .recovery {
            history.reset()
            foreground.removeAll()
            publish(save: false)
        }
        refreshPages()
    }

    func publish(save: Bool = true, adopting prepared: WorkspaceModel? = nil) {
        projection.publish(layout, scope: scope, into: store, adopting: prepared, title: title)
        if save { persist() }
    }

    func sample(_ key: String, _ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        samples[key, default: []].append(value)
        if let count = samples[key]?.count, count > 200 { samples[key]?.removeFirst(count - 200) }
        metricsTask.scheduleIfIdle(after: .milliseconds(600)) { @MainActor [weak self] in
            guard let self else { return }
            if self.bridgeAlive, let data = try? JSONSerialization.data(withJSONObject: self.samples) {
                self.bridge.send(["op": "metrics", "text":String(decoding: data, as: UTF8.self)])
            }
        }
    }
}

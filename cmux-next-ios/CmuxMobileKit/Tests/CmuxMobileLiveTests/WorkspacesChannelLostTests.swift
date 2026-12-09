#if os(iOS)
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation
import Testing
@testable import CmuxMobileLive

/// A `daemon` channel the Mac's side can end while its link stays up: its daemon dropping the
/// connection, as it does when a write to it stalls 2 s (`STREAM_WRITE_TIMEOUT`).
final class MacClosableChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    private let inner: any LinkChannel
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator
    private let pump: Task<Void, Never>
    private let sent: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var wrote = 0
    private var read = 0
    private var closedHere = false
    /// cmux on the Mac is still starting (``ClosingDaemonDialer/startsDaemon``): what the phone writes waits
    /// here, and the Mac's host says so (`mac-starting`), until ``finishStarting()``.
    private var held: [Data]?
    /// What the Mac sent that a slow path has not delivered yet (``ClosingDaemonDialer/dripsDaemon``).
    private let slowPath: SlowPath

    /// Holds what the Mac sends until the test lets it through, a few bytes at a time: a path that
    /// delivers a large list slowly (cellular, a relay).
    final class SlowPath: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: Data?
        private var output: AsyncStream<Data>.Continuation?
        private var released = 0

        init(dripping: Bool) { pending = dripping ? Data() : nil }

        func attach(_ output: AsyncStream<Data>.Continuation) { lock.withLock { self.output = output } }

        /// The Mac's bytes: through at once, or held while the path drips.
        func arrived(_ data: Data) {
            let through = lock.withLock { () -> Bool in
                guard pending != nil else { released += data.count; return true }
                pending?.append(data)
                return false
            }
            if through { lock.withLock { output }?.yield(data) }
        }

        /// Held bytes not delivered yet.
        var held: Int { lock.withLock { pending?.count ?? 0 } }
        /// Bytes this path let through to the phone, held or not.
        var delivered: Int { lock.withLock { released } }

        /// Delivers the held bytes up to and including the next newline (one whole line).
        func deliverLine() {
            let count = lock.withLock { () -> Int? in
                guard let pending, let newline = pending.firstIndex(of: 0x0A) else { return nil }
                return pending.distance(from: pending.startIndex, to: newline) + 1
            }
            if let count { deliver(count) }
        }

        /// Delivers the next `count` held bytes (all of them when `count` is nil); with `all`, the
        /// path stops dripping.
        func deliver(_ count: Int? = nil, all: Bool = false) {
            let (chunk, output) = lock.withLock { () -> (Data, AsyncStream<Data>.Continuation?) in
                let held = pending ?? Data()
                let n = min(count ?? held.count, held.count)
                let chunk = Data(held.prefix(n))
                pending = all ? nil : Data(held.dropFirst(n))
                released += chunk.count
                return (chunk, self.output)
            }
            if !chunk.isEmpty { output?.yield(chunk) }
        }
    }

    /// Bytes the phone wrote on it (a bound channel's setup is its first).
    var bytesSent: Int { lock.withLock { wrote } }
    /// The phone closed it.
    var closedByPhone: Bool { lock.withLock { closedHere } }

    init(_ inner: any LinkChannel, starting: Bool = false, dripping: Bool = false, sent: @escaping @Sendable (Data) -> Void) {
        id = inner.id
        held = starting ? [] : nil
        self.inner = inner
        self.sent = sent
        let (inbox, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        iterator = inbox.makeAsyncIterator()
        let slowPath = SlowPath(dripping: dripping)
        slowPath.attach(continuation)
        self.slowPath = slowPath
        pump = Task {
            while let data = try? await inner.receive() { slowPath.arrived(data) }
            continuation.finish()
        }
    }

    /// What the Mac sent that the slow path still holds.
    var heldBytes: Int { slowPath.held }
    /// The slow path delivers the next `count` bytes it holds.
    func deliver(_ count: Int) { slowPath.deliver(count) }
    /// The slow path delivers the next whole line it holds.
    func deliverLine() { slowPath.deliverLine() }
    /// The slow path delivers all it holds, and what comes after at once.
    func deliverAll() { slowPath.deliver(all: true) }
    /// The Mac sends an event on this channel now (a tree delta), past any slow path.
    func sendEvent(_ line: String) { continuation.yield(Data(line.utf8) + Data([0x0A])) }

    func send(_ data: Data) async throws {
        let holds = lock.withLock { () -> Bool in
            wrote += data.count
            held?.append(data)
            return held != nil
        }
        sent(data)
        if holds {
            continuation.yield(Data(#"{"event":"mac-starting","state":"restoring","waited_ms":5000}"#.utf8) + Data([0x0A]))
            return
        }
        try await inner.send(data)
    }

    /// The Mac's daemon is up: what the phone wrote meanwhile reaches it.
    func finishStarting() async throws {
        let pending = lock.withLock { () -> [Data] in
            defer { held = nil }
            return held ?? []
        }
        for data in pending { try await inner.send(data) }
    }

    func receive() async throws -> Data? {
        let data = await iterator.next()
        if let data { lock.withLock { read += data.count } }
        return data
    }

    /// The phone has taken every byte the slow path let through (events sent past it aside).
    var readAllDelivered: Bool {
        let delivered = slowPath.delivered
        return lock.withLock { read } >= delivered
    }

    func close(code: String, reason: String) async {
        lock.withLock { closedHere = true }
        continuation.finish()
        pump.cancel()
        await inner.close(code: code, reason: reason)
    }

    /// The Mac's side ends the channel.
    func closeFromMac() { continuation.finish() }

    private var refusal: LinkError?
    /// The Mac's host refuses the channel after it opened, with `code`, as a real link does.
    func refuseFromMac(_ code: String) {
        lock.withLock { refusal = LinkError(code: code, message: "the Mac refused the daemon channel") }
        continuation.finish()
    }
    var closedBy: LinkError? { lock.withLock { refusal } }
}

/// Dials links to one Mac with one workspace in a group. Its `daemon` channels can be ended from
/// the Mac's side, and the Mac can refuse new ones, hold their opens, drop each new one in its
/// setup, or leave what is asked on them unanswered. Records each link's opens and each
/// `workspace_group.update` the Mac gets.
final class ClosingDaemonDialer: MacLinkDialer, @unchecked Sendable {
    private struct State {
        var channels: [(link: ObjectIdentifier, channel: MacClosableChannel)] = []
        var opens: [ObjectIdentifier: Int] = [:]
        var updates: [ObjectIdentifier: Int] = [:]
        var refusesDaemon = false
        var refusalCode = "refused"
        var refusesAfterOpen: String?
        var dropsDaemonOpens = false
        var holdsDaemon = false
        var closesNewDaemonChannels = false
        var mutesDaemon = false
        var startsDaemon = false
        var dripsDaemon = false
        var pagedWorkspaces = 0
        var pagesAfter: [Int] = []
        var syncWorkspaces = 0
        var syncAsked: [[Int]] = []
        var silent = false
        var holdsDials = false
        var heldOpens: [CheckedContinuation<Void, Never>] = []
        var heldDials: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = NSLock()
    private var state = State()

    private func locked<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

    /// The Mac refuses each new `daemon` channel.
    var refusesDaemon: Bool {
        get { locked { $0.refusesDaemon } }
        set { locked { $0.refusesDaemon = newValue } }
    }
    /// The code the Mac's host refuses a `daemon` channel with (``refusesDaemon``): `unpaired`, `unavailable`, ...
    var refusalCode: String {
        get { locked { $0.refusalCode } }
        set { locked { $0.refusalCode = newValue } }
    }
    /// Each new `daemon` channel opens, then the Mac's host refuses it with this code (`closedBy`), as a real link
    /// does: the refusal comes as the channel's loss, not as a failed open.
    var refusesAfterOpen: String? {
        get { locked { $0.refusesAfterOpen } }
        set { locked { $0.refusesAfterOpen = newValue } }
    }
    /// Each new `daemon` open fails on the way (a timeout), with no word from the Mac.
    var dropsDaemonOpens: Bool {
        get { locked { $0.dropsDaemonOpens } }
        set { locked { $0.dropsDaemonOpens = newValue } }
    }
    /// Each new `daemon` open waits for ``releaseHeld()``.
    var holdsDaemon: Bool {
        get { locked { $0.holdsDaemon } }
        set { locked { $0.holdsDaemon = newValue } }
    }
    /// The Mac drops each new `daemon` channel at once, before its setup is answered.
    var closesNewDaemonChannels: Bool {
        get { locked { $0.closesNewDaemonChannels } }
        set { locked { $0.closesNewDaemonChannels = newValue } }
    }
    /// The Mac's daemon answers nothing on its channels (busy or wedged, or a splice its host holds):
    /// a new channel opens, and its setup is never answered.
    var mutesDaemon: Bool {
        get { locked { $0.mutesDaemon } }
        set { locked { $0.mutesDaemon = newValue } }
    }
    /// cmux on the Mac is still starting: each new `daemon` channel opens, its host says `mac-starting`, and
    /// what is asked on it waits for ``MacClosableChannel/finishStarting()`` (the cold Mac app, T16).
    var startsDaemon: Bool {
        get { locked { $0.startsDaemon } }
        set { locked { $0.startsDaemon = newValue } }
    }
    /// New `daemon` channels come over a slow path: what the Mac sends waits until the test delivers
    /// it (``MacClosableChannel/deliver(_:)``).
    var dripsDaemon: Bool {
        get { locked { $0.dripsDaemon } }
        set { locked { $0.dripsDaemon = newValue } }
    }
    /// The Mac holds this many workspaces and pages its list (`list-workspaces-page-v1`), one
    /// workspace a page; 0: one workspace, read whole.
    var pagedWorkspaces: Int {
        get { locked { $0.pagedWorkspaces } }
        set { locked { $0.pagedWorkspaces = newValue } }
    }
    /// The Mac holds this many workspaces and serves `workspace-list-sync-v1`, 50 rows a reply; 0: off.
    var syncWorkspaces: Int {
        get { locked { $0.syncWorkspaces } }
        set { locked { $0.syncWorkspaces = newValue } }
    }
    /// The ids each rows request named, in order.
    var syncAsked: [[Int]] { locked { $0.syncAsked } }
    fileprivate func noteSyncAsked(_ ids: [Int]) { locked { $0.syncAsked.append(ids) } }

    /// A `workspace-list-sync-v1` answer for a Mac of `count` workspaces that never changes: one
    /// cursor (`e`, 1); a `since` from it finds nothing, any other is `too_old` with the first rows.
    fileprivate func syncAnswer(_ id: String, since: [String: Any], count: Int) -> String {
        let row = { (n: Int) in
            #"{"id":\#(n),"key":"ws-\#(n)","name":"W\#(n)","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":\#(n),"kind":"pty","title":"zsh"}]}]}]}"#
        }
        let perReply = 50
        let order = Array(1...count)
        var parts = [#""registry_id":"reg","generation":"g1","workspace_revision":1,"groups":[],"tree_revision":"t1","epoch":"e","seq":1,"workspaces":[]"#,
                     #""sidebar_order":[\#(order.map(String.init).joined(separator: ","))]"#]
        if let ids = since["ids"] as? [Int] {
            noteSyncAsked(ids)
            parts.append(#""rows":[\#(ids.prefix(perReply).map(row).joined(separator: ","))]"#)
            parts.append(#""rest":[\#(ids.dropFirst(perReply).map(String.init).joined(separator: ","))],"closed":[]"#)
        } else if since["epoch"] as? String == "e", since["seq"] as? Int == 1 {
            parts.append(#""delta":true,"changed":[],"stale":[],"removed":[]"#)
        } else if since["epoch"] as? String == "e", since["seq"] as? Int == 0 {
            // Held from before every row changed, past what a reply carries: all stale.
            parts.append(#""delta":true,"changed":[],"stale":[\#(order.map(String.init).joined(separator: ","))],"removed":[]"#)
        } else {
            parts.append(#""too_old":true,"rows":[\#(order.prefix(perReply).map(row).joined(separator: ","))]"#)
        }
        return #"{"id":"\#(id)","ok":true,"data":{\#(parts.joined(separator: ","))}}"#
    }

    /// A page of a Mac read by id: 50 rows from `after`, the first page with the ring's cursor
    /// (`e`, 1), read before its rows, as the daemon sends it.
    fileprivate func syncPage(_ id: String, after: Int, count: Int) -> String {
        notePage(after: after)
        let end = min(count, after + 50)
        let rows = (after..<end).map { n in Self.syncRow(n + 1) }.joined(separator: ",")
        let next = end < count ? #","next":\#(end)"# : ""
        let cursor = after == 0 ? #","epoch":"e","seq":1"# : ""
        return #"{"id":"\#(id)","ok":true,"data":{"registry_id":"reg","generation":"g1","workspace_revision":1,"total":\#(count),"workspaces":[\#(rows)]\#(next)\#(cursor)}}"#
    }

    static func syncRow(_ n: Int) -> String {
        #"{"id":\#(n),"key":"ws-\#(n)","name":"W\#(n)","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":\#(n),"kind":"pty","title":"zsh"}]}]}]}"#
    }

    /// The `after` of each page asked for, in order (0 for a first page).
    var pagesAfter: [Int] { locked { $0.pagesAfter } }
    fileprivate func notePage(after: Int) { locked { $0.pagesAfter.append(after) } }
    /// The links stop answering probes.
    var silent: Bool {
        get { locked { $0.silent } }
        set { locked { $0.silent = newValue } }
    }
    /// Each new dial waits for ``releaseDials()`` (or ``releaseAll()``).
    var holdsDials: Bool {
        get { locked { $0.holdsDials } }
        set { locked { $0.holdsDials = newValue } }
    }

    /// `daemon` opens asked for, on every link (refused and held ones too).
    var daemonOpens: Int { locked { $0.opens.values.reduce(0, +) } }
    func daemonOpens(on link: (any MacLink)?) -> Int {
        guard let link else { return 0 }
        return locked { $0.opens[ObjectIdentifier(link), default: 0] }
    }
    var heldOpens: Int { locked { $0.heldOpens.count } }
    func channels(on link: any MacLink) -> [MacClosableChannel] {
        locked { state in state.channels.filter { $0.link == ObjectIdentifier(link) }.map(\.channel) }
    }
    func groupUpdates(on link: (any MacLink)?) -> Int {
        guard let link else { return 0 }
        return locked { $0.updates[ObjectIdentifier(link), default: 0] }
    }

    /// Every `daemon` channel opened so far ends from the Mac's side; the link stays up.
    func closeDaemonChannels() {
        for channel in locked({ $0.channels.map(\.channel) }) { channel.closeFromMac() }
    }

    /// The held opens go on.
    func releaseHeld() {
        let held = locked { state in
            defer { state.heldOpens = [] }
            return state.heldOpens
        }
        held.forEach { $0.resume() }
    }

    /// The held dials go on, and new ones are not held; held opens stay held.
    func releaseDials() {
        holdsDials = false
        let dials = locked { state in
            defer { state.heldDials = [] }
            return state.heldDials
        }
        dials.forEach { $0.resume() }
    }

    /// Everything held goes on (the end of a test).
    func releaseAll() {
        holdsDaemon = false
        releaseHeld()
        releaseDials()
    }

    final class Link: MacLink, @unchecked Sendable {
        let inner: MockMacLink
        weak var dialer: ClosingDaemonDialer?
        init(_ inner: MockMacLink, dialer: ClosingDaemonDialer) {
            self.inner = inner
            self.dialer = dialer
        }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            guard service == "daemon", let dialer else { return try await inner.openChannel(service: service, args: args) }
            return try await dialer.openDaemon(on: self)
        }
        func ping() async throws -> UInt32 {
            if dialer?.silent == true { throw LinkError(code: "timeout", message: "no pong") }
            return try await inner.ping()
        }
        func close() async { await inner.close() }
    }

    fileprivate func openDaemon(on link: Link) async throws -> any LinkChannel {
        let key = ObjectIdentifier(link)
        let (refuses, holds, drops, code) = locked { state -> (Bool, Bool, Bool, String) in
            state.opens[key, default: 0] += 1
            return (state.refusesDaemon, state.holdsDaemon, state.dropsDaemonOpens, state.refusalCode)
        }
        if holds { await withCheckedContinuation { continuation in locked { $0.heldOpens.append(continuation) } } }
        if drops { throw LinkError(code: "timeout", message: "the daemon channel's open timed out") }
        if refuses { throw LinkError(code: code, message: "the Mac refused the daemon channel") }
        let channel = try await link.inner.openChannel(service: "daemon", args: [:])
        let closable = MacClosableChannel(channel, starting: startsDaemon, dripping: dripsDaemon) { [weak self] data in self?.saw(data, on: key) }
        let closes = locked { state -> Bool in
            state.channels.append((key, closable))
            return state.closesNewDaemonChannels
        }
        if closes { closable.closeFromMac() }
        if let code = locked({ $0.refusesAfterOpen }) { closable.refuseFromMac(code) }
        return closable
    }

    private func saw(_ data: Data, on link: ObjectIdentifier) {
        for line in data.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["operation"] as? String == "workspace_group.update" else { continue }
            locked { $0.updates[link, default: 0] += 1 }
        }
    }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        if holdsDials { await withCheckedContinuation { continuation in locked { $0.heldDials.append(continuation) } } }
        let mock = MockMacLink(transport: transport) { [weak self] service, data in
            guard service == "daemon", self?.mutesDaemon != true else { return [] }
            return data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                let line: String
                let paged = self?.pagedWorkspaces ?? 0
                let synced = self?.syncWorkspaces ?? 0
                if object["operation"] != nil {
                    line = #"{"id":"\#(id)","ok":true,"result":{}}"#
                } else if synced > 0, object["cmd"] as? String == "identify" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"capabilities":["\#(WorkspaceSync.syncCapability)","\#(WorkspaceSync.pagesCapability)"]}}"#
                } else if synced > 0, object["cmd"] as? String == "list-workspaces", let since = object["since"] as? [String: Any],
                          let self {
                    line = self.syncAnswer(id, since: since, count: synced)
                } else if synced > 0, object["cmd"] as? String == "list-workspaces", object["limit"] != nil, let self {
                    line = self.syncPage(id, after: object["after"] as? Int ?? 0, count: synced)
                } else if paged > 0, object["cmd"] as? String == "identify" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"capabilities":["\#(WorkspaceSync.pagesCapability)"]}}"#
                } else if paged > 0, object["cmd"] as? String == "list-workspaces", object["limit"] != nil {
                    let after = object["after"] as? Int ?? 0
                    self?.notePage(after: after)
                    let end = min(paged, after + 1)
                    let rows = (after..<end).map { n in
                        #"{"id":\#(n + 1),"key":"ws-\#(n + 1)","name":"W\#(n + 1)","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":\#(n + 1),"kind":"pty","title":"zsh"}]}]}]}"#
                    }.joined(separator: ",")
                    let next = end < paged ? #","next":\#(end)"# : ""
                    line = #"{"id":"\#(id)","ok":true,"data":{"registry_id":"reg","generation":"g1","workspace_revision":1,"total":\#(paged),"workspaces":[\#(rows)]\#(next)}}"#
                } else if object["cmd"] as? String == "list-workspaces" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"ws-one","name":"One","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":1,"kind":"pty","title":"zsh"}]}]}]}]}}"#
                } else if object["cmd"] as? String == "list-agents" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                } else {
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
        return Link(mock, dialer: self)
    }
}

#if DEBUG
/// Reads, in the first main-actor turn after the Mac's list goes live, whether it is held from that
/// moment (`MacSession.workspacesRebindHeldSince` is now; the test clock does not move meanwhile). The
/// turn that marks the list live queues this read, so it runs before the steps that turn starts (the
/// rebind loop's own, a few hops later): a loss of the channel in this turn is judged by what it sees
/// (`LiveCoordinator.workspacesChannelLost`).
@MainActor final class HeldWhenLive {
    /// Nil until the list went live; then whether it was held from then, and from when.
    private(set) var read: (heldFromNow: Bool, since: String)?
    private let rig: WorkspacesChannelLostTests.Rig

    init(_ rig: WorkspacesChannelLostTests.Rig) {
        self.rig = rig
        watch()
    }

    private func watch() {
        withObservationTracking { _ = rig.store.macData["m1"] } onChange: { [weak self] in
            Task { @MainActor in self?.check() }
        }
    }

    private func check() {
        guard rig.store.macData["m1"]?.source == .live else { return watch() }
        let since = rig.session.workspacesRebindHeldSince
        read = (since == rig.live.instants.now(), since.map { "\($0)" } ?? "never")
    }
}
#endif

/// The workspace list's `daemon` channel closed under a link that stayed up (2026-11-28: the Mac's
/// daemon dropped the phone's connection while a 505 KB list could not drain over a stalled TURN
/// link). Nothing bound the list again: it stopped updating while it still read as live, and every
/// folder tap failed at once on the closed channel ("Couldn't expand Pressure agents (Nov 28)").
///
/// The coordinator tests run on a ``LinkTestClock`` (no try runs unless the test moves it) and
/// assert what the screens read: the store's phase for the list (Offline once the last try says
/// so) and its view's Retry. They use only what builds without the fix, so they can be shown red there.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct WorkspacesChannelLostTests {
    /// The rebind's tries after a loss (`RetryBounds.workspacesRebindDelay`, written out).
    static let tries: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    /// How long the list, and each try, waits for the Mac's answer (`LiveCoordinator.workspacesDeadline`).
    static let deadline: Duration = .seconds(10)
    /// How long a failed bind waits before it says Offline (`QuietStatusGate.threshold`, written out).
    static let quietBound: Duration = .seconds(10)
    static let mac = MacDevice(id: "m1", name: "Aziz's MacBook Pro", isOnline: true)

    @MainActor struct Rig {
        let live: LiveCoordinator
        let store: AppStore
        let dialer: ClosingDaemonDialer
        let clock: LinkTestClock
        let session: MacSession
        let pick: String

        var phase: MacDataMachine.Phase { store.macDataPhase("m1") }
        /// The list's last try said cmux on the Mac is not answering: Offline over the last-known rows.
        var saidNotAnswering: Bool { phase == .cached(.failed("Offline")) }
        /// The Mac's view offers Retry (its list failed).
        var offersRetry: Bool {
            if case .cached(.failed) = phase { return true }
            return false
        }

        func stop() {
            live.stop()
            clock.stop()
            dialer.releaseAll()
            UserDefaults.standard.removeObject(forKey: pick)
        }
    }

    /// A coordinator linked to one Mac whose list is live on its first link. With `untilLive` false,
    /// returned once the link is up and the Mac's session made, its list still coming; `before` sets
    /// up the Mac's dialer before the first link.
    func rig(untilLive: Bool = true, cached: [Workspace] = [], before: (ClosingDaemonDialer) -> Void = { _ in }) async throws -> Rig {
        let userID = "user-\(UUID().uuidString)"
        let teamID = "t-wslost-\(UUID().uuidString.prefix(8).lowercased())"
        let pick = "cmuxMobile.live.mac.\(teamID)"
        let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-wslost-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        snapshots.save(LiveSnapshot(
            teamID: teamID, teamName: "One", macs: [Self.mac], linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: cached, savedAt: Date(timeIntervalSince1970: 1_000))]
        ), accountID: userID)
        snapshots.flush()
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let dialer = ClosingDaemonDialer()
        before(dialer)
        // No heartbeat, deadline or try fires unless the test moves this clock.
        let clock = LinkTestClock()
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []), snapshots: snapshots, clock: clock
        )
        do {
            if untilLive {
                try await eventually("the first link's list") {
                    store.macConnection["m1"] == .connected && store.macDataPhase("m1") == .live
                        && live.sessions["m1"]?.workspaces.daemon != nil
                }
            } else {
                try await eventually("the first link's list channel", within: .seconds(30)) {
                    store.macConnection["m1"] == .connected && live.sessions["m1"]?.currentLink != nil
                        && dialer.daemonOpens > 0
                }
            }
            let session = try #require(live.sessions["m1"])
            return Rig(live: live, store: store, dialer: dialer, clock: clock, session: session, pick: pick)
        } catch {
            live.stop()
            clock.stop()
            dialer.releaseAll()
            UserDefaults.standard.removeObject(forKey: pick)
            throw error
        }
    }

    func eventually(_ what: String, within: Duration = .seconds(10), _ done: () -> Bool) async throws {
        var watchdog = AwakeDeadline(within)
        while !done(), watchdog.hasTimeLeft() { try await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
        try #require(done(), "timed out waiting for \(what)")
    }

    /// Waits until the rebind sleeps until its next try, `delay` from now, then moves the clock there.
    func nextTry(_ rig: Rig, in delay: Duration, _ what: String) async throws {
        let deadline = rig.clock.now.advanced(by: delay)
        try await eventually("the rebind to wait for \(what), \(delay) from now", within: .seconds(30)) { rig.clock.isSleeping(until: deadline) }
        rig.clock.advance(by: delay)
    }

    /// Lets whatever a clock move woke run, for a check that nothing happened.
    func letWokenTasksRun() async throws {
        try await Task.sleep(for: .milliseconds(100)) // test: a negative check has no event to wait for
    }

    /// The slow path delivers its next whole line, and the phone has read it: the channel took it,
    /// and its client counted what it took.
    func deliverLineRead(on channel: MacClosableChannel, _ rig: Rig) async throws {
        channel.deliverLine()
        try await eventually("the phone to read the delivered line", within: .seconds(30)) { channel.readAllDelivered }
        _ = await replyBytes(rig) // the client's turn that took the line has counted it
    }

    /// Moves the clock through `steps` one at a time, as time passes: before each, a timer due at its
    /// end (a rebind's next try, when one sleeps there) gets the moment to start waiting.
    func pass(_ rig: Rig, through steps: [Duration]) async throws {
        for step in steps {
            let end = rig.clock.now.advanced(by: step)
            var watchdog = AwakeDeadline(.milliseconds(500))
            while !rig.clock.isSleeping(until: end), watchdog.hasTimeLeft() { try await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
            rig.clock.advance(by: step)
            try await letWokenTasksRun()
        }
    }

    /// A folder tap now: whether the phone refused it before sending it.
    func folderTapRefused(_ rig: Rig) async -> Bool {
        let group = MacWorkspaceGroup(id: "grp_p", name: "Pressure agents", color: "blue")
        do {
            try await rig.session.creation.updateGroup(group, on: "m1", name: nil, color: nil, collapsed: true)
            return false
        } catch {
            return true
        }
    }

    /// The sync itself: a channel the Mac closes leaves it unbound (the Mac no longer reads as
    /// connected for edits), its rows still there, and it says the channel was lost.
    @Test func aChannelTheMacClosesUnbindsTheSync() async throws {
        let channel = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var lost: [any MacLink] = []
        sync.onChannelLost = { lost.append($0) }
        let owner = MockMacLink()
        await sync.bind(channel, macID: "mac", owner: owner)
        #expect(sync.tree?.workspaces.count == 3)
        #expect(sync.daemon != nil)

        channel.finish()
        // `daemon` clears before the close is awaited; the loss is said after it.
        try await eventually("the loss") { !lost.isEmpty }
        #expect(lost.count == 1)
        // Said with what the line was bound with (the coordinator's link: review L4 of #66704).
        #expect(lost.first.map { $0 === owner } ?? false, "the loss was not credited to the line's owner")
        #expect(sync.daemon == nil)
        #expect(sync.tree?.workspaces.count == 3, "the rows went with the channel")

        // Its own unbind is not a loss.
        let next = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        await sync.bind(next, macID: "mac", owner: MockMacLink())
        #expect(sync.daemon != nil)
        await sync.unbind()
        next.finish()
        // A loss is said a hop after its stream ends (as the first one above was): give one the time.
        try await letWokenTasksRun()
        #expect(lost.count == 1, "its own unbind was said as a loss")
    }

    /// Review of #71359: the setup's own failure (no transport reply to its batch, the channel still
    /// open) is a loss too, and it is said with the line's owner, as a close is. Said with none, the
    /// coordinator would ignore it and leave the list unbound on a link that is up.
    @Test func aSetupWithNoTransportReplyIsALossOfItsOwnersLine() async throws {
        let channel = UnwritableDaemonChannel()
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var lost: [any MacLink] = []
        sync.onChannelLost = { lost.append($0) }
        let owner = MockMacLink()
        await sync.bind(channel, macID: "mac", owner: owner)
        // Said by the time the bind returns, while the channel's stream had not ended (it ends only at
        // `finish()`): the setup said it. Its close came after it cleared the line, so it says nothing.
        #expect(lost.count == 1, "the setup's failure was not said as a loss")
        #expect(lost.first.map { $0 === owner } ?? false, "the setup's failure was not credited to the line's owner")
        #expect(sync.daemon == nil)
        #expect(channel.closedByPhone, "the failed line was left open")
        // The stream ending from the Mac's side now is no second loss: the line was already let go.
        channel.finish()
        try await letWokenTasksRun()
        #expect(lost.count == 1, "the line was said lost twice")
    }

    /// Review L4 of #66704: a loss is credited to the link its channel was on. A standby link's
    /// channel can end after a new link is served and before the new link's bind binds; that loss
    /// is not the served link's, so it neither cancels the new bind's deadline nor starts a rebind
    /// beside it. The same loss said for the served link does both.
    @Test func aLossOfAnotherLinksChannelIsNotTheServedLinks() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.servedLink)
        // Unbound by the list's own hand (not a loss), as in the window before a new link's bind binds.
        await rig.session.workspaces.unbind()
        #expect(rig.session.workspaces.daemon == nil)
        let deadline = Task<Void, Never> {}
        rig.session.workspacesTimeout = deadline

        rig.live.workspacesChannelLost(rig.session, lostOn: MockMacLink())
        #expect(!rig.session.workspacesLost, "another link's loss was credited to the served link")
        #expect(rig.session.workspacesRebind == nil, "another link's loss started a rebind")
        #expect(rig.session.workspacesTimeout != nil, "another link's loss cancelled the served link's bind deadline")

        rig.live.workspacesChannelLost(rig.session, lostOn: link)
        #expect(rig.session.workspacesLost)
        #expect(rig.session.workspacesRebind != nil)
        #expect(rig.session.workspacesTimeout == nil)
    }

    /// Review H1: the loss moves the list off live at once (one owner decides it), so the rows read
    /// as last-known while it binds again, with nothing to retry yet; the next try binds it, and a
    /// folder tap then reaches the Mac.
    @Test func aLostListIsLastKnownUntilItBindsAgainAndAFolderTapReachesTheMac() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let first = try #require(rig.session.workspaces.daemon)
        let opened = rig.dialer.daemonOpens
        #expect(!rig.offersRetry)

        // The Mac's daemon drops the list's channel; the link stays up.
        rig.dialer.closeDaemonChannels()
        try await eventually("the list to read as last-known, updating") { rig.phase == .cached(.connecting) }
        #expect(rig.phase.isStale)
        #expect(!rig.session.creation.canManage(on: "m1"), "edits wait for a channel")
        #expect(!rig.saidNotAnswering, "nothing failed yet")
        #expect(!rig.offersRetry, "a try under way offers no Retry")
        #expect(rig.store.macConnection["m1"] == .connected, "the link is fine")
        #expect(rig.dialer.daemonOpens == opened, "an open before the first try")

        try await nextTry(rig, in: Self.tries[0], "its first try")
        try await eventually("the list to bind again") { rig.phase == .live }
        #expect(rig.dialer.daemonOpens == opened + 1)
        #expect(rig.session.workspaces.daemon.map { $0 !== first } ?? false)
        #expect(!rig.saidNotAnswering)
        #expect(rig.session.creation.canManage(on: "m1"))
        // A folder tap now reaches the Mac on the new channel instead of failing on the closed one.
        let group = MacWorkspaceGroup(id: "grp_p", name: "Pressure agents", color: "blue")
        try await rig.session.creation.updateGroup(group, on: "m1", name: nil, color: nil, collapsed: true)
        #expect(rig.dialer.groupUpdates(on: rig.session.currentLink) == 1)
    }

    /// Review H1: Retry (the Mac's view, Recovery) binds a lost list at once, without waiting for
    /// the next try. Before, the store still said live, so Retry only touched a link that was fine.
    @Test func retryBindsALostListAtOnce() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.refusesDaemon = true
        rig.dialer.closeDaemonChannels()
        let firstTry = rig.clock.now.advanced(by: Self.tries[0])
        try await eventually("the rebind to wait for its first try") { rig.clock.isSleeping(until: firstTry) }
        #expect(rig.phase == .cached(.connecting))

        rig.dialer.refusesDaemon = false
        let opened = rig.dialer.daemonOpens
        rig.live.retry(macID: "m1")
        try await eventually("Retry's bind") { rig.phase == .live }
        #expect(rig.dialer.daemonOpens == opened + 1)
        #expect(!rig.clock.isSleeping(until: firstTry), "Retry's bind leaves the rebind running")
        #expect(!rig.saidNotAnswering)
        #expect(rig.session.creation.canManage(on: "m1"))
    }

    /// Review M3 (the backoff stays bounded, the last try says so) and L4 (only the last try says
    /// cmux is not answering): a Mac that refuses every new channel gets exactly one open per try,
    /// 0.25 s, 1 s, 2 s, 4 s, 8 s and 15 s apart, with nothing said until the last; then its rows
    /// stay, its view says cmux on it is not answering and offers Retry, nothing tries again by
    /// itself, and Retry binds the list.
    @Test func aListThatNeverBindsSaysSoOnlyAfterItsLastTryAndRetryBindsIt() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        for (index, delay) in Self.tries.enumerated() {
            let deadline = rig.clock.now.advanced(by: delay)
            try await eventually("the rebind to wait for try \(index + 1)") { rig.clock.isSleeping(until: deadline) }
            #expect(rig.dialer.daemonOpens == opened + index, "one open per try (before try \(index + 1))")
            #expect(!rig.saidNotAnswering, "said before the last try (before try \(index + 1))")
            #expect(rig.phase == .cached(.connecting), "before try \(index + 1)")
            #expect(!rig.offersRetry, "Retry offered before the last try (before try \(index + 1))")
            rig.clock.advance(by: delay)
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
        }

        try await eventually("the last try's failure") { rig.saidNotAnswering }
        #expect(rig.phase == .cached(.failed("Offline")), "the rows stay, last-known")
        #expect(rig.session.daemonError != nil)
        #expect(rig.offersRetry)
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count)

        // Nothing tries again by itself.
        rig.clock.advance(by: .seconds(60))
        try await letWokenTasksRun()
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count, "a try after the last")

        rig.dialer.refusesDaemon = false
        rig.live.retry(macID: "m1")
        try await eventually("Retry's bind") { rig.phase == .live }
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count + 1)
        #expect(!rig.saidNotAnswering)
        #expect(!rig.offersRetry)
    }

    /// Review M3 (single flight): a Mac that drops each new channel in its setup says a loss during
    /// each try. Each is the running rebind's own: still one open per try, on the same schedule,
    /// and the same end after the last.
    @Test func channelsTheMacDropsInTheirSetupGetOneTryAtATime() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.closesNewDaemonChannels = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        for (index, delay) in Self.tries.enumerated() {
            let deadline = rig.clock.now.advanced(by: delay)
            try await eventually("the rebind to wait for try \(index + 1) alone") { rig.clock.isSleeping(until: deadline) }
            #expect(rig.dialer.daemonOpens == opened + index, "one open per try (before try \(index + 1))")
            #expect(!rig.saidNotAnswering, "said before the last try (before try \(index + 1))")
            rig.clock.advance(by: delay)
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
        }

        try await eventually("the last try's failure") { rig.saidNotAnswering }
        #expect(rig.phase == .cached(.failed("Offline")))
        #expect(rig.offersRetry)
        rig.clock.advance(by: .seconds(60))
        try await letWokenTasksRun()
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count, "a second rebind's tries")
    }

    /// Review M3 (cancel on the Mac's removal): a Mac removed while its link proves itself (a missed
    /// probe keeps it as standby, and no close is said for it) ends its rebind at once.
    @Test func aMacRemovedWhileItsLinkProvesItselfEndsItsRebindAtOnce() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "its first try")
        try await eventually("the first try's open") { rig.dialer.daemonOpens == opened + 1 }
        let secondTry = rig.clock.now.advanced(by: Self.tries[1])
        try await eventually("the rebind to wait for its second try") { rig.clock.isSleeping(until: secondTry) }

        // The link misses a probe and stops answering: it is kept as standby beside a redial that
        // does not come back.
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let link = rig.session.link
        link.send(.probeFailed(generation: link.dialGeneration, reason: "probe timed out"))
        #expect(rig.clock.isSleeping(until: secondTry), "the rebind waits while the link proves itself")

        rig.live.forgetMac("m1")
        #expect(rig.live.sessions["m1"] == nil)
        #expect(!rig.clock.isSleeping(until: secondTry), "the removed Mac's rebind still waits for its next try")
        rig.clock.advance(by: Self.tries[1])
        try await letWokenTasksRun()
        #expect(rig.dialer.daemonOpens == opened + 1, "a removed Mac's list was opened again")
    }

    /// Review M2 (lost wakeup): the old link's rebind ends with it, so a loss on the next link starts
    /// that link's own rebind. Before, the old loop, still stored, turned the new loss away.
    @Test func aLossOnTheNextLinkBindsItsListAgain() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let first = try #require(rig.session.currentLink)
        rig.dialer.refusesDaemon = true
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first link's first try")
        try await eventually("the first link's try") { rig.dialer.daemonOpens(on: first) == 2 }
        let oldTry = rig.clock.now.advanced(by: Self.tries[1])
        try await eventually("the first link's rebind to wait for its next try") { rig.clock.isSleeping(until: oldTry) }

        // The link drops; the next one comes up with the Mac answering again.
        rig.dialer.refusesDaemon = false
        let link = rig.session.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        #expect(!rig.clock.isSleeping(until: oldTry), "the first link's rebind outlived it")
        try await eventually("the next link's list") {
            rig.session.currentLink.map { $0 !== first } ?? false && rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        let second = try #require(rig.session.currentLink)
        let opened = rig.dialer.daemonOpens(on: second)

        // Its list's channel is lost too: its own rebind binds it again.
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the next link's first try")
        try await eventually("the next link's list to bind again") { rig.phase == .live && rig.session.workspaces.daemon != nil }
        #expect(rig.dialer.daemonOpens(on: second) == opened + 1)
        #expect(rig.dialer.daemonOpens(on: first) == 2, "the first link was tried after it closed")
        #expect(!rig.saidNotAnswering)
    }

    /// Review M2 (late open): a try's channel the old link opens after the next link bound its list
    /// is closed, never bound over the next link's.
    @Test func aChannelTheOldLinkOpensLateNeverBindsOverTheNextLinksList() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let first = try #require(rig.session.currentLink)
        rig.dialer.holdsDaemon = true
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "its first try")
        try await eventually("the try's open, held by the Mac") { rig.dialer.heldOpens == 1 }

        // The link drops; the next one binds its list.
        rig.dialer.holdsDaemon = false
        let link = rig.session.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        try await eventually("the next link's list") {
            rig.session.currentLink.map { $0 !== first } ?? false && rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        let second = try #require(rig.session.currentLink)
        let bound = try #require(rig.session.workspaces.daemon)

        // The old link's open comes back now.
        rig.dialer.releaseHeld()
        try await eventually("the old link's late channel to be closed or bound") {
            guard let late = rig.dialer.channels(on: first).dropFirst().first else { return false }
            return late.closedByPhone || late.bytesSent > 0
        }
        let late = try #require(rig.dialer.channels(on: first).dropFirst().first)
        #expect(late.closedByPhone, "the late channel was left open")
        #expect(late.bytesSent == 0, "the late channel was bound (its setup went out)")
        #expect(rig.session.workspaces.daemon === bound, "the list's channel is no longer the next link's")
        #expect(rig.phase == .live)
        let group = MacWorkspaceGroup(id: "grp_p", name: "Pressure agents", color: "blue")
        try await rig.session.creation.updateGroup(group, on: "m1", name: nil, color: nil, collapsed: true)
        #expect(rig.dialer.groupUpdates(on: second) == 1, "the folder tap went to the old link")
    }

    /// The tries are the link's: a list lost again soon after a try brought it back keeps counting
    /// them (a Mac that drops each new channel soon after its list never has it loaded over and
    /// over); one that held 30 s gets them over. The 30 s run from the step that marks the list live:
    /// since each try runs in its own task (review M1), the rebind's loop sees the return a few steps
    /// later, and a stamp taken there left a loss in between judged by an older return or by none.
    @Test func aListLostAgainSoonKeepsCountingItsTries() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.closeDaemonChannels()
        let firstTry = rig.clock.now.advanced(by: Self.tries[0])
        try await eventually("the rebind to wait for its first try") { rig.clock.isSleeping(until: firstTry) }
        #if DEBUG
        let first = HeldWhenLive(rig)
        #endif
        rig.clock.advance(by: Self.tries[0])
        try await eventually("the list to bind again") { rig.phase == .live && rig.session.workspaces.daemon != nil }
        #if DEBUG
        try await eventually("the turn after the list went live") { first.read != nil }
        #expect(first.read?.heldFromNow == true,
                "the list came back, but is held since \(first.read?.since ?? "-"): a loss in the next step is judged by that")
        #endif

        // Lost again at once: the next try is the second's delay away, not the first's.
        rig.dialer.closeDaemonChannels()
        let again = rig.clock.now.advanced(by: Self.tries[1])
        try await eventually("the rebind to wait for its second try") { rig.clock.isSleeping(until: again) }
        #expect(!rig.clock.isSleeping(until: rig.clock.now.advanced(by: Self.tries[0])), "the tries started over")
        #if DEBUG
        let second = HeldWhenLive(rig)
        #endif
        rig.clock.advance(by: Self.tries[1])
        try await eventually("the list to bind again") { rig.phase == .live && rig.session.workspaces.daemon != nil }
        #if DEBUG
        try await eventually("the turn after the list went live") { second.read != nil }
        #expect(second.read?.heldFromNow == true,
                "the list came back, but is held since \(second.read?.since ?? "-"): a loss in the next step is judged by that")
        #endif

        // Held 30 s from the step it went live: a loss now starts over. The clock moves at once, with
        // no wait for the rebind's own steps after its try.
        rig.clock.advance(by: .seconds(30))
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "a first try again")
        try await eventually("the list to bind again") { rig.phase == .live && rig.session.workspaces.daemon != nil }
        #expect(!rig.saidNotAnswering)
    }

    /// A tree for a line that is no longer the bound one (an answer on its way when its channel was
    /// replaced) arrives while a rebind's try waits for its setup. It draws nothing: the list stays
    /// last-known, is not marked held, and the tries keep counting. Taken, it marked the list live
    /// with no answered channel under it and held a rebind that never brought the list back, so a
    /// Mac that drops each new channel could have its tries started over by stale answers.
    @Test func aTreeFromALineNoLongerBoundNeitherDrawsNorHoldsTheList() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.mutesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "its first try")
        try await eventually("the first try's open") { rig.dialer.daemonOpens == opened + 1 }
        try await eventually("the try's line, its setup unanswered") { rig.session.workspaces.daemon != nil }
        #expect(!rig.session.creation.canManage(on: "m1"), "edits went to the try's unanswered setup")

        let stale = try DaemonTree(reply: Data(#"{"ok":true,"data":{"workspaces":[]}}"#.utf8), macID: "m1")
        rig.session.workspaces.onTree?(stale)
        try await letWokenTasksRun()
        #expect(rig.session.workspacesRebindHeldSince == nil, "a stale line's tree held the rebind")
        #expect(rig.phase == .cached(.connecting), "a stale line's tree marked the list live")
        #expect(rig.session.workspacesRebind != nil, "a stale line's tree ended the rebind")

        // The tries keep counting: this one ends at its deadline, and the next is the second's delay away.
        try await nextTry(rig, in: Self.deadline, "the first try's deadline")
        let second = rig.clock.now.advanced(by: Self.tries[1])
        try await eventually("the rebind to wait for its second try") { rig.clock.isSleeping(until: second) }
        #expect(!rig.saidNotAnswering)
    }

    /// Review M1 (2c70176b): the Mac's daemon takes each new channel and never answers its setup (busy,
    /// wedged, or a splice its host holds). Each try ends at the list's 10 s deadline, its channel
    /// closed, and counts; while a try waits, the list is not bound, so a folder tap is not sent into
    /// it. After the last, Offline with Retry: 30.25 s of waits and 6 × 10 s after the loss. Before,
    /// each try bound the channel at once and waited out the setup's 210 s pairing grace (about 21
    /// minutes of "updating" with no Retry), and every folder tap went into it and failed.
    @Test func aSetupTheMacNeverAnswersEndsEachTryAtTheDeadlineAndNoFolderTapGoesIntoIt() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.mutesDaemon = true
        let opened = rig.dialer.daemonOpens
        let lostAt = rig.clock.now
        rig.dialer.closeDaemonChannels()
        for (index, delay) in Self.tries.enumerated() {
            try await nextTry(rig, in: delay, "try \(index + 1)")
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
            let channel = try #require(rig.dialer.channels(on: link).last)
            try await eventually("try \(index + 1)'s setup to go out") { channel.bytesSent > 0 }
            // The list is not bound while its setup is unanswered: a folder tap is not sent into it.
            try #require(!rig.session.creation.canManage(on: "m1"), "edits went to try \(index + 1)'s unanswered setup")
            #expect(await folderTapRefused(rig), "a folder tap was sent during try \(index + 1)")
            #expect(rig.dialer.groupUpdates(on: link) == 0, "a folder tap reached the Mac during try \(index + 1)")
            #expect(!rig.saidNotAnswering, "said before the last try (during try \(index + 1))")
            #expect(rig.phase == .cached(.connecting), "during try \(index + 1)")
            #expect(!rig.offersRetry, "Retry offered before the last try (during try \(index + 1))")
            try await nextTry(rig, in: Self.deadline, "try \(index + 1)'s deadline")
            try await eventually("try \(index + 1)'s channel to close at its deadline") { channel.closedByPhone }
        }

        try await eventually("the last try's failure") { rig.saidNotAnswering }
        #expect(lostAt.duration(to: rig.clock.now) == Self.tries.reduce(.zero, +) + Self.deadline * Self.tries.count)
        #expect(rig.phase == .cached(.failed("Offline")), "the rows stay, last-known")
        #expect(rig.offersRetry)
        #expect(rig.store.macLinkDiagnostics["m1"]?.contains("the Mac didn't send its workspaces") == true)
        rig.clock.advance(by: .seconds(60))
        try await letWokenTasksRun()
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count, "a try after the last")

        rig.dialer.mutesDaemon = false
        rig.live.retry(macID: "m1")
        try await eventually("Retry's bind") { rig.phase == .live }
        #expect(rig.session.creation.canManage(on: "m1"))
        #expect(!(await folderTapRefused(rig)))
        #expect(rig.dialer.groupUpdates(on: rig.session.currentLink) == 1)
    }

    /// Review M2 (2c70176b): the Mac's daemon drops the list's channel and the link misses a probe, so
    /// it is held as standby while it proves itself (up to 45 s). No try is spent while the link is
    /// not connected, and nothing says cmux isn't answering; when the standby answers (the same link
    /// back: no new link, no `linkChanged`), the list binds on it at its first try, with nothing to
    /// retry. Before, all six tries went by in 30.25 s with nothing opened, the Mac's view said cmux
    /// wasn't responding, and the list stayed unbound on a link that was fine until Retry.
    @Test func aMissedProbeSpendsNoTryAndTheSameLinkBackBindsTheList() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let opened = rig.dialer.daemonOpens(on: link)
        rig.dialer.closeDaemonChannels()
        let firstTry = rig.clock.now.advanced(by: Self.tries[0])
        try await eventually("the rebind to wait for its first try") { rig.clock.isSleeping(until: firstTry) }

        // The link misses a probe: it is kept as standby beside a redial that does not come back.
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let kept = rig.session.link.dialGeneration
        rig.session.link.send(.probeFailed(generation: kept, reason: "probe timed out"))
        // 31 s go by, step by step over the tries' schedule.
        try await pass(rig, through: Self.tries + [.seconds(1)])
        #expect(rig.session.currentLink === link, "the link was replaced")
        #expect(rig.dialer.daemonOpens(on: link) == opened, "a try was spent on a link proving itself")
        #expect(!rig.saidNotAnswering, "said cmux isn't responding, though nothing asked it")

        // The standby answers: the same link is connected again, and the list's tries start over.
        rig.dialer.silent = false
        rig.session.link.send(.standbyAlive(generation: kept, path: .direct, rttMillis: 9))
        try await nextTry(rig, in: Self.tries[0], "a first try on the link that came back")
        try await eventually("the list to bind on the link that came back") {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        #expect(rig.session.currentLink === link)
        #expect(rig.dialer.daemonOpens(on: link) == opened + 1)
        #expect(!rig.saidNotAnswering)
        #expect(!rig.offersRetry)
        #expect(rig.session.creation.canManage(on: "m1"))
    }

    /// Review M2, at the last try: a try whose link stops answering under it (its setup unanswered at
    /// the deadline while a missed probe holds the link as standby) failed for the link, not for cmux.
    /// Nothing says cmux isn't responding, and the link's return binds the list, its tries over.
    @Test func aLastTryTheLinkDropsUnderIsNotCountedAndTheLinkBackBindsTheList() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        // Five tries the Mac refuses.
        for (index, delay) in Self.tries.dropLast().enumerated() {
            try await nextTry(rig, in: delay, "try \(index + 1)")
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
        }
        // The last opens, its setup goes unanswered, and the link misses a probe meanwhile.
        rig.dialer.refusesDaemon = false
        rig.dialer.mutesDaemon = true
        try await nextTry(rig, in: Self.tries[5], "the last try")
        try await eventually("the last try's open") { rig.dialer.daemonOpens == opened + 6 }
        let channel = try #require(rig.dialer.channels(on: link).last)
        try await eventually("the last try's setup to go out") { channel.bytesSent > 0 }
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let kept = rig.session.link.dialGeneration
        rig.session.link.send(.probeFailed(generation: kept, reason: "probe timed out"))
        try await nextTry(rig, in: Self.deadline, "the last try's deadline")
        try await eventually("the last try's channel to close at its deadline") { channel.closedByPhone }
        try await letWokenTasksRun()
        #expect(!rig.saidNotAnswering, "said cmux isn't responding after a try its link dropped")
        #expect(rig.phase == .cached(.connecting))

        rig.dialer.mutesDaemon = false
        rig.dialer.silent = false
        rig.session.link.send(.standbyAlive(generation: kept, path: .direct, rttMillis: 9))
        try await nextTry(rig, in: Self.tries[0], "a first try on the link that came back")
        try await eventually("the list to bind on the link that came back") {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        #expect(rig.dialer.daemonOpens == opened + 7)
        #expect(!rig.saidNotAnswering)
        #expect(!rig.offersRetry)
    }

    /// The first steps of the redial race in review L1 of #71359 (round 2), through the link. The link
    /// misses a probe and is kept as standby beside a redial the test holds, so the list goes
    /// last-known once the redial's grace is over (#75192: a list stays live for it, as the header
    /// line and the banner do). Then the standby's line publishes a whole tree (a topology change on
    /// the Mac), and the list reads live again on that line.
    func keepAsStandbyWithItsListLive(_ rig: Rig) async throws {
        // On the 11-22 tree the bind's follow-up refresh (the Mac's order and pins, then the list again)
        // runs in its own task after the list first reads live. A tree it publishes after the missed
        // probe draws the list live again on the standby's line before the first wait below can see it
        // last-known (2 of 3 runs timed out there). Let it land first.
        try await eventually("the bind's follow-up refresh") { rig.session.workspaces.arrangement != nil }
        await rig.session.workspaces.waitForUpdates()
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        rig.session.link.send(.probeFailed(generation: rig.session.link.dialGeneration, reason: "probe timed out"))
        // Live through the redial's grace (`LiveCoordinator.reconnectQuietLeft`), last-known past it.
        let graceEnd = rig.clock.now.advanced(by: LinkNoticeGrace.delay)
        try await eventually("the redial's grace to wait until \(LinkNoticeGrace.delay) after the missed probe") {
            rig.clock.isSleeping(until: graceEnd)
        }
        #expect(rig.phase == .live, "the list went last-known within the redial's grace")
        rig.clock.advance(by: LinkNoticeGrace.delay)
        try await eventually("the list to go last-known while the link proves itself") { rig.phase != .live }
        await rig.session.workspaces.refresh()
        try await eventually("the standby's line to draw the list live again") { rig.phase == .live }
    }

    /// Review L1 of #71359 (round 2), in its order. After the steps above, the redial wins, and the
    /// Mac refuses the first `daemon` channel it opens in the dial step. Then the standby's channel
    /// goes. That loss is the old link's and is not taken. The list read live with no channel under
    /// it, so the bind's failure and its deadline said nothing: edits off, nothing binding it, and
    /// Retry only probing the link. Now the deadline says cmux isn't answering, and Retry binds the
    /// list on the new link.
    @Test func aListTheStandbyDrewThatGoesAfterTheNewLinksOpenFailedIsSaidAtTheDeadline() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let standby = try #require(rig.session.currentLink)
        try await keepAsStandbyWithItsListLive(rig)

        rig.dialer.refusesDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await eventually("the redial's link served, its first open refused") {
            rig.session.servedLink.map { $0 !== standby } ?? false && rig.dialer.daemonOpens(on: rig.session.servedLink) == 1
        }
        let next = try #require(rig.session.servedLink)
        try await letWokenTasksRun()
        // The standby's line still holds the list: a failed open does not fail a list live on a channel.
        #expect(rig.phase == .live)
        #expect(rig.session.daemonError == nil)

        for channel in rig.dialer.channels(on: standby) { channel.closeFromMac() }
        try await eventually("the standby's line to go") { rig.session.workspaces.daemon == nil }
        #expect(!rig.session.creation.canManage(on: "m1"))

        try await nextTry(rig, in: Self.deadline, "the new link's bind deadline")
        try await eventually("the deadline to say the list is offline") { rig.saidNotAnswering }
        #expect(rig.session.daemonError == LiveCoordinator.workspacesLate)
        #expect(rig.offersRetry)

        rig.dialer.refusesDaemon = false
        rig.live.retry(macID: "m1")
        try await eventually("Retry's bind on the new link") {
            rig.phase == .live && rig.session.workspaces.daemon != nil && rig.session.creation.canManage(on: "m1")
        }
        #expect(rig.dialer.daemonOpens(on: next) == 2)
        #expect(!(await folderTapRefused(rig)))
        #expect(rig.dialer.groupUpdates(on: next) == 1)
    }

    /// Review L1 of #71359 (round 2), the bind's failure itself. Here the new link opens its
    /// `daemon` channel once served (no dial-step open), and the standby's line goes while the Mac
    /// holds that open. The open then fails on a list that reads live with no channel: it goes
    /// last-known at once, with the failure, and says Offline past the shared quiet bound (the
    /// 11-22 tree's failure model: a bind's failure is held `QuietStatusGate.threshold`).
    @Test func aNewLinksOpenThatFailsAfterTheStandbysLineWentGoesLastKnownAtOnce() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let standby = try #require(rig.session.currentLink)
        // Read when the redial starts: before the probe is missed.
        rig.session.link.prepare = nil
        try await keepAsStandbyWithItsListLive(rig)

        rig.dialer.holdsDaemon = true
        rig.dialer.refusesDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await eventually("the redial's link served, its open held") {
            rig.session.servedLink.map { $0 !== standby } ?? false && rig.dialer.heldOpens == 1
        }
        for channel in rig.dialer.channels(on: standby) { channel.closeFromMac() }
        try await eventually("the standby's line to go") { rig.session.workspaces.daemon == nil }
        #expect(rig.phase == .live, "the list no longer read live once its line went")
        #expect(rig.session.daemonError == nil)

        rig.dialer.releaseHeld()
        try await eventually("the failed open to move the list last-known") {
            rig.session.daemonError != nil && rig.phase.isStale
        }
        #expect(!rig.saidNotAnswering, "said Offline before the shared quiet bound")
        try await nextTry(rig, in: Self.quietBound, "the shared quiet bound")
        try await eventually("the list to say it is offline") { rig.saidNotAnswering }
        #expect(rig.offersRetry)
    }

    /// Review L4 of #71359 (round 2): the race behind review L4 of #66704, through the link. The
    /// standby's channel ends after the new link is served and before its bind binds. That loss is
    /// the old link's: it neither ends the new bind's deadline nor starts a rebind beside it, and the
    /// new link's one open binds the list.
    @Test func aStandbysChannelThatEndsBeforeTheNewLinksBindBindsIsNotTheNewLinksLoss() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let standby = try #require(rig.session.currentLink)
        rig.session.link.prepare = nil
        try await keepAsStandbyWithItsListLive(rig)

        rig.dialer.holdsDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await eventually("the redial's link served, its open held") {
            rig.session.servedLink.map { $0 !== standby } ?? false && rig.dialer.heldOpens == 1
        }
        let next = try #require(rig.session.servedLink)
        for channel in rig.dialer.channels(on: standby) { channel.closeFromMac() }
        try await eventually("the standby's line to go") { rig.session.workspaces.daemon == nil }
        try await letWokenTasksRun()
        #expect(!rig.session.workspacesLost, "the standby's loss was credited to the new link")
        #expect(rig.session.workspacesRebind == nil, "the standby's loss started a rebind beside the new bind")
        #expect(rig.session.workspacesTimeout != nil, "the standby's loss ended the new bind's deadline")

        rig.dialer.holdsDaemon = false
        rig.dialer.releaseHeld()
        try await eventually("the new link's list") {
            rig.phase == .live && rig.session.workspaces.daemon != nil && rig.session.creation.canManage(on: "m1")
        }
        #expect(rig.dialer.daemonOpens(on: next) == 1, "a second open beside the new bind")
        #expect(rig.session.daemonError == nil)
    }

    // MARK: A list judged by what arrives, not by how long all of it takes (2026-12-07)

    /// Reply bytes the list's current channel has delivered to the phone.
    func replyBytes(_ rig: Rig) async -> UInt64 {
        await rig.session.workspaces.daemon?.replyBytes ?? 0
    }

    /// The slow path delivers `count` more bytes, and the phone has read them.
    func deliver(_ count: Int, on channel: MacClosableChannel, _ rig: Rig) async throws {
        let before = await replyBytes(rig)
        channel.deliver(count)
        var watchdog = AwakeDeadline(.seconds(10))
        while await replyBytes(rig) <= before, watchdog.hasTimeLeft() { try await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
        try #require(await replyBytes(rig) > before, "the phone never read the delivered reply bytes")
    }

    /// A user switched from Wi-Fi to cellular with 1,280 workspaces (about 5.6 MB, 88 pages): the
    /// list kept arriving, slowly, and the fixed 10 s bound failed it every time ("workspaces did not
    /// arrive in time" exactly 10 s after the link was served), so its rows went dimmed while the Mac
    /// showed online. A list still arriving is never failed, however long it takes: four windows of
    /// the bound (four times the old deadline) with bytes in each, then the rest, and it goes live
    /// on its one try.
    @Test func aListStillArrivingOverASlowPathIsNeverFailedAndGoesLive() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.dripsDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let channel = try #require(rig.dialer.channels(on: link).last)
        try await eventually("the try's channel to be the list's") { rig.session.workspaces.daemon != nil }
        try await eventually("the Mac's answers to wait on the slow path") { channel.heldBytes > 0 }
        for window in 1...4 {
            try await deliver(16, on: channel, rig)
            try await nextTry(rig, in: Self.deadline, "window \(window) of the list's bound")
            try await letWokenTasksRun()
            #expect(!channel.closedByPhone, "a list still arriving was cut in window \(window)")
            #expect(!rig.saidNotAnswering, "said Offline in window \(window)")
            #expect(rig.phase == .cached(.connecting), "window \(window)")
        }
        channel.deliverAll()
        try await eventually("the list to go live") { rig.phase == .live && rig.session.workspaces.daemon != nil }
        #expect(rig.dialer.daemonOpens == opened + 1, "the list was asked for again")
        #expect(!rig.offersRetry)
    }

    /// A slow path that stops delivering is still a list that does not come: the try ends one bound
    /// after the last bytes arrived, as a Mac that never answers does.
    @Test func aSlowPathThatGoesSilentEndsTheTryOneBoundAfterItsLastBytes() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.dripsDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let channel = try #require(rig.dialer.channels(on: link).last)
        try await eventually("the try's channel to be the list's") { rig.session.workspaces.daemon != nil }
        try await eventually("the Mac's answers to wait on the slow path") { channel.heldBytes > 0 }
        try await deliver(16, on: channel, rig)
        try await nextTry(rig, in: Self.deadline, "the first window, with bytes")
        try await letWokenTasksRun()
        #expect(!channel.closedByPhone, "cut while bytes still came")
        try await nextTry(rig, in: Self.deadline, "a window with nothing")
        try await eventually("the silent try's channel to close") { channel.closedByPhone }
        #expect(!rig.saidNotAnswering, "one failed try is not the last")
    }

    /// Review of cmux#76945: a busy Mac keeps sending tree deltas (a spinner's title) on the list's
    /// channel while its setup, list included, is never answered. Events are not the list: the try
    /// ends at the list's bound, as for a Mac that sends nothing, instead of waiting out the setup's
    /// own bound (about 31 min) on every try.
    @Test func eventsOnAChannelWhoseListNeverComesDoNotHoldTheTry() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.mutesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let channel = try #require(rig.dialer.channels(on: link).last)
        try await eventually("the try's setup to go out") { channel.bytesSent > 0 }
        let deadline = rig.clock.now.advanced(by: Self.deadline)
        try await eventually("the try's bound to wait") { rig.clock.isSleeping(until: deadline) }
        for title in ["⠋ thinking", "⠙ thinking", "⠹ thinking"] {
            channel.sendEvent(#"{"event":"tree","delta":{"surface":1,"title":"\#(title)"}}"#)
        }
        try await letWokenTasksRun()
        rig.clock.advance(by: Self.deadline)
        try await eventually("the try to end at the list's bound") { channel.closedByPhone }
        #expect(await replyBytes(rig) == 0)
        #expect(!rig.saidNotAnswering, "one failed try is not the last")
    }

    /// The link's path flickers to no route and back (a path monitor's blip) after the tries ran out:
    /// not a drop, so the six tries do not start over at each flicker. A route lost for longer than
    /// the bound is a network switch, and its return binds the list.
    @Test func aRouteFlickerIsNotADropButASwitchIs() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        for (index, delay) in Self.tries.enumerated() {
            try await nextTry(rig, in: delay, "try \(index + 1)")
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
        }
        try await eventually("the last try's failure") { rig.saidNotAnswering }
        rig.dialer.refusesDaemon = false
        let generation = rig.session.link.dialGeneration
        func path(_ path: LinkPathKind) {
            rig.session.link.send(.linkUpdated(generation: generation, path: path, rttMillis: 9))
        }
        // A flicker: no route, and back before the bound.
        path(.noPath)
        try await eventually("the coordinator to see no route") { rig.session.workspacesNoPathSince != nil }
        path(.direct)
        try await eventually("the coordinator to see the route back") { rig.session.workspacesNoPathSince == nil }
        try await letWokenTasksRun()
        #expect(rig.session.workspacesRebind == nil, "a flicker started the tries over")
        #expect(rig.session.workspacesAwaitLinkDrop)
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count)

        // A switch: no route for the bound, then a route.
        path(.noPath)
        try await eventually("the coordinator to see no route") { rig.session.workspacesNoPathSince != nil }
        rig.clock.advance(by: LiveCoordinator.noPathDrop)
        path(.direct)
        try await nextTry(rig, in: Self.tries[0], "a first try after the switch")
        try await eventually("the list to bind after the switch") {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
    }

    /// The real-link rig (2026-12-08): 1,492 workspaces, 110 pages at about 2 s each over TURN. The list
    /// must go live however long that takes while pages keep coming: one channel, every page asked once,
    /// never said Offline, never asked again from the first page.
    @Test(.timeLimit(.minutes(3))) func aHundredAndTenPagesTwoSecondsApartGoLiveWithNoGiveUp() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        WorkspaceSync.notePages(true, macID: "m1")
        defer { WorkspaceSync.forgetPages(macID: "m1") }
        let link = try #require(rig.session.currentLink)
        let pages = 110
        rig.dialer.pagedWorkspaces = pages
        rig.dialer.dripsDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let channel = try #require(rig.dialer.channels(on: link).last)
        var steps = 0
        while !(rig.phase == .live && rig.store.workspaces.filter({ $0.macID == "m1" }).count == pages) {
            try await eventually("the Mac's next answer on the slow path (step \(steps))") {
                channel.heldBytes > 0 || rig.phase == .live
            }
            // The list says "Updating…" the whole time it is read (the TURN rig: 70 s of dimmed rows
            // with nothing said before the list was whole).
            // Rows short of the whole list say so; once every row is in, "Updating…" may end before the
            // phase reads live (they publish apart: kit run on 0960d597, step 114 of 110 pages).
            let rows = rig.store.workspaces.filter { $0.macID == "m1" }.count
            if rows < pages {
                #expect(rig.store.macListReading.contains("m1"), "\(rows) of \(pages) rows with nothing said the list was updating at step \(steps)")
            }
            try await deliverLineRead(on: channel, rig)
            // About 2 s a page: the list's bound passes every five pages. The clock moves only once the
            // phone has the line: on a slow simulator, time moved over unread lines (several held at
            // once after the setup) read as a silent channel (kit run 48074965183).
            rig.clock.advance(by: .seconds(2))
            await Task.yield()
            #expect(!rig.saidNotAnswering, "said Offline at step \(steps)")
            #expect(!channel.closedByPhone, "the read was cut at step \(steps)")
            steps += 1
            try #require(steps < pages * 3, "the list never went live")
        }
        try await eventually("the list's updating to end once whole") { !rig.store.macListReading.contains("m1") }
        #expect(rig.dialer.daemonOpens == opened + 1, "the list was asked for again on a new channel")
        let firstReadPages = rig.dialer.pagesAfter.prefix(pages)
        #expect(Array(firstReadPages) == Array(0..<pages), "a page was asked for twice, or the read started over")
        #expect(!rig.offersRetry)
    }

    /// A long read that stalls part of the way (the relay stops delivering) goes on from the page where it
    /// stopped, on the rebind's next channel, never from the first: on a slow relay that cuts it again
    /// and again, each cut costs one page, not the whole list.
    @Test(.timeLimit(.minutes(2))) func aLongReadThatStallsGoesOnWhereItStopped() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        WorkspaceSync.notePages(true, macID: "m1")
        defer { WorkspaceSync.forgetPages(macID: "m1") }
        let link = try #require(rig.session.currentLink)
        let pages = 20
        rig.dialer.pagedWorkspaces = pages
        rig.dialer.dripsDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let first = try #require(rig.dialer.channels(on: link).last)
        // The setup's answers (its first page among them), then more pages, one line at a time, until
        // ten pages are read.
        var lines = 0
        while (rig.session.workspaces.listResume?.count ?? 0) < 10 {
            try await eventually("answer \(lines) on the slow path") { first.heldBytes > 0 }
            first.deliverLine()
            try await letWokenTasksRun()
            lines += 1
            try #require(lines < 40, "ten pages never read")
        }
        #expect(rig.session.workspaces.listResume?.count == 10)
        // The relay stops: the list's bound passes with nothing. Its first pass saw the pages above
        // (progress, so it waits again); the second sees nothing.
        try await nextTry(rig, in: Self.deadline, "the bound after the pages")
        try await nextTry(rig, in: Self.deadline, "the bound with nothing")
        try await eventually("the stalled channel to close") { first.closedByPhone }
        // The rebind's next try, at once (the stalled try read pages: its tries start over), on a
        // path that delivers again.
        rig.dialer.dripsDaemon = false
        try await nextTry(rig, in: Self.tries[0], "the try after the stall")
        try await eventually("the list to go live after the stall") {
            rig.phase == .live && rig.store.workspaces.filter({ $0.macID == "m1" }).count == pages
        }
        // The new channel asked its setup's first page, then went on after page 10.
        let asked = rig.dialer.pagesAfter
        // The first channel asked pages 0 through 10 (page 10's answer never came).
        let second = Array(asked.dropFirst(11))
        #expect(second.first == 0, "the new channel's setup asks the first page: \(asked)")
        #expect(second.dropFirst().first == 10, "the read did not go on where it stopped: \(asked)")
        #expect(second.filter { $0 > 0 && $0 < 10 }.isEmpty, "pages read before the stall were read again: \(asked)")
        #expect(!rig.saidNotAnswering)
    }

    /// A Mac read by id (`workspace-list-sync-v1`) whose held list is behind on every row: its delta
    /// read takes the rows again by id and stalls at 600 of 1,500 (the relay stops). The stalled try
    /// is ended, the rebind's next try goes on from the held rows (a `since` from their cursor, then
    /// only the rows still to read), and the list goes live with no Offline and no Retry (merge
    /// review of #77177). A cold load reads pages (`aNewLargeMacWhosePagesStallIsNotLeftPartAndLive`).
    @Test(.timeLimit(.minutes(2))) func aDeltaReadThatStallsGoesOnFromItsHeldRows() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        WorkspaceSync.heldLists.forget("m1")
        WorkspaceSync.noteSync(true, macID: "m1")
        defer {
            WorkspaceSync.noteSync(false, macID: "m1")
            WorkspaceSync.heldLists.forget("m1")
        }
        let link = try #require(rig.session.currentLink)
        let total = 1_500
        rig.dialer.syncWorkspaces = total
        // Held at (e, 0), from before the Mac changed every row.
        let rows = (1...total).map(ClosingDaemonDialer.syncRow).joined(separator: ",")
        let tree = Data(#"{"ok":true,"data":{"registry_id":"reg","generation":"g1","workspace_revision":1,"epoch":"e","seq":0,"workspaces":[\#(rows)]}}"#.utf8)
        WorkspaceSync.heldLists.hold(try #require(WorkspaceListLoad(paged: tree)), for: "m1")
        rig.dialer.dripsDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await nextTry(rig, in: Self.tries[0], "the first try")
        try await eventually("the try's open") { rig.dialer.daemonOpens == opened + 1 }
        let first = try #require(rig.dialer.channels(on: link).last)
        // The setup's answers (the delta that marks every row stale among them), then rows, one
        // line at a time, until 600 are read again.
        func readAgain() -> Int {
            guard let load = WorkspaceSync.heldLists.load(for: "m1"), load.cursor?.seq == 1 else { return 0 }
            return total - load.staleIDs.count
        }
        var lines = 0
        while readAgain() < 600 {
            try await eventually("answer \(lines) on the slow path") { first.heldBytes > 0 }
            first.deliverLine()
            try await letWokenTasksRun()
            lines += 1
            try #require(lines < 80, "600 rows never read again")
        }
        let stillStale = try #require(WorkspaceSync.heldLists.load(for: "m1")).staleIDs
        let read = Set(1...total).subtracting(stillStale)
        let askedBefore = rig.dialer.syncAsked.count
        // The relay stops: the bound passes once with the rows above (progress), then with nothing.
        try await nextTry(rig, in: Self.deadline, "the bound after the rows")
        try await nextTry(rig, in: Self.deadline, "the bound with nothing")
        try await eventually("the stalled channel to close") { first.closedByPhone }
        rig.dialer.dripsDaemon = false
        try await nextTry(rig, in: Self.tries[0], "the try after the stall")
        try await eventually("the list to go live after the stall") {
            rig.phase == .live && rig.store.workspaces.filter({ $0.macID == "m1" }).count == total
        }
        // From the stall on, only rows still stale were asked (the stalled channel's last asks were
        // for rows it never got; the new channel asks only what the stall left).
        let askedAfter = rig.dialer.syncAsked.dropFirst(askedBefore).flatMap { $0 }
        let again = Set(askedAfter).intersection(read)
        #expect(again.isEmpty, "\(again.count) rows read again")
        #expect(Set(askedAfter).union(read).isSuperset(of: Set(1...total)))
        #expect(rig.dialer.pagesAfter.isEmpty, "a held list's read went to pages")
        #expect(!rig.saidNotAnswering)
        #expect(!rig.store.listsLoadingMore.contains("m1"))
    }

    /// A Mac read by id that the phone shows nothing of, its sidebar arrangement not known yet (a
    /// cold load): its first rows, which come with the order in the setup's own reply, wait for the
    /// Mac's sidebar document, so they first draw in their groups and pins and never regroup
    /// (DaemonTree.apply(nil) draws flat); they show as soon as it comes, before any more rows, with
    /// the loading line under them.
    @Test(.timeLimit(.minutes(3))) func aNewSyncMacShowsItsFirstRowsInTheirArrangement() async throws {
        WorkspaceSync.heldLists.forget("m1")
        WorkspaceSync.noteSync(true, macID: "m1")
        defer {
            WorkspaceSync.noteSync(false, macID: "m1")
            WorkspaceSync.heldLists.forget("m1")
        }
        let total = 1_500
        // A cold load: the Mac's first bind, no tree and no arrangement on this line yet.
        let rig = try await rig(untilLive: false) { dialer in
            dialer.syncWorkspaces = total
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let channel = try #require(rig.dialer.channels(on: link).last)
        #expect(rig.session.workspaces.tree == nil, "the Mac's list was read before the test")
        #expect(rig.session.workspaces.arrangement == nil)
        // The setup's five answers, the last with the order and its first 50 rows: no row yet, the
        // arrangement is still to come.
        for line in 0..<5 {
            try await eventually("setup answer \(line)", within: .seconds(30)) { channel.heldBytes > 0 }
            channel.deliverLine()
            try await letWokenTasksRun()
        }
        try await letWokenTasksRun()
        #expect(rig.store.workspaces.filter { $0.macID == "m1" }.isEmpty, "rows drawn before their arrangement")
        // While the document comes, the list says it is loading: never a bare skeleton.
        try await eventually("the loading line while the document comes") {
            rig.store.listsLoadingMore.contains("m1") && rig.store.macListReading.contains("m1")
        }
        // The sidebar document: the first rows show now, before any more rows come.
        try await eventually("the sidebar document's answer", within: .seconds(30)) { channel.heldBytes > 0 }
        channel.deliverLine()
        try await eventually("the first rows to show with the arrangement") {
            rig.store.workspaces.filter { $0.macID == "m1" }.count == 50
        }
        #expect(rig.store.listsLoadingMore.contains("m1"), "the loading line under them")
        // The rest come: the list goes live whole.
        channel.deliverAll()
        try await eventually("the whole list") {
            rig.phase == .live && !rig.session.showsFirstRows
                && rig.store.workspaces.filter({ $0.macID == "m1" }).count == total
        }
        #expect(!rig.store.listsLoadingMore.contains("m1"))
        #expect(!rig.saidNotAnswering)
    }

    /// A cold bind's sidebar document that comes slowly while its bytes keep coming is waited for:
    /// its first rows never draw before it (the rig, 2026-12-08: on a 256 kbit relay the document's
    /// fixed 10 s bound passed 10.1 to 10.6 s after the setup in every slow cold run, and the first
    /// part drew flat, with no Pinned or Workspaces header, then every row moved at live).
    @Test(.timeLimit(.minutes(3))) func aColdMacsSlowDocumentIsWaitedForWhileItsBytesCome() async throws {
        WorkspaceSync.heldLists.forget("m1")
        WorkspaceSync.noteSync(true, macID: "m1")
        defer {
            WorkspaceSync.noteSync(false, macID: "m1")
            WorkspaceSync.heldLists.forget("m1")
        }
        let rig = try await rig(untilLive: false) { dialer in
            dialer.syncWorkspaces = 1_500
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        // The bound on the document's silence, shortened: a fixed bound this long fails the read below.
        rig.session.workspaces.arrangementStall = .milliseconds(300)
        let link = try #require(rig.session.currentLink)
        let channel = try #require(rig.dialer.channels(on: link).last)
        for line in 0..<5 {
            try await eventually("setup answer \(line)", within: .seconds(30)) { channel.heldBytes > 0 }
            channel.deliverLine()
            try await letWokenTasksRun()
        }
        try await eventually("the sidebar document's answer", within: .seconds(30)) { channel.heldBytes > 0 }
        // Its bytes come a few at a time, each well within the bound, in all four times past it.
        for _ in 0..<8 {
            channel.deliver(4)
            try await Task.sleep(for: .milliseconds(150)) // test: real time, the client's own bound runs on it
            #expect(rig.store.workspaces.filter { $0.macID == "m1" }.isEmpty, "rows drawn before their arrangement")
        }
        #expect(rig.store.listsLoadingMore.contains("m1") && rig.store.macListReading.contains("m1"))
        channel.deliverLine()
        try await eventually("the first rows to show after the document") {
            rig.store.workspaces.filter { $0.macID == "m1" }.count == 50
        }
        channel.deliverAll()
        try await eventually("the whole list") {
            rig.phase == .live && rig.store.workspaces.filter({ $0.macID == "m1" }).count == 1_500
        }
    }

    /// The list's bound passes while the link redials under a part of the list (a missed probe, its
    /// standby kept with the list's channel on it): that silence is the link's, not cmux's, and the
    /// list never says it did not arrive (the rig, 2026-12-08: "workspaces did not arrive in time"
    /// four times in one slow cold run, each 2 to 7 s into a redial, the list still coming).
    @Test(.timeLimit(.minutes(3))) func theListsBoundWhileItsLinkRedialsIsNotAFailure() async throws {
        WorkspaceSync.heldLists.forget("m1")
        WorkspaceSync.noteSync(true, macID: "m1")
        defer {
            WorkspaceSync.noteSync(false, macID: "m1")
            WorkspaceSync.heldLists.forget("m1")
        }
        let rig = try await rig(untilLive: false) { dialer in
            dialer.syncWorkspaces = 1_500
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let channel = try #require(rig.dialer.channels(on: link).last)
        for line in 0..<6 {
            try await eventually("answer \(line)", within: .seconds(30)) { channel.heldBytes > 0 }
            channel.deliverLine()
            try await letWokenTasksRun()
        }
        try await eventually("the first rows") {
            rig.store.workspaces.filter { $0.macID == "m1" }.count == 50 && rig.session.showsFirstRows
        }
        let bound = rig.clock.now.advanced(by: Self.deadline)
        try await eventually("the list's bound", within: .seconds(30)) { rig.clock.isSleeping(until: bound) }
        // A missed probe: the link redials, its standby kept, and the redial does not land.
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        rig.session.link.send(.probeFailed(generation: rig.session.link.dialGeneration, reason: "probe timed out"))
        try await eventually("the link to redial") { !rig.session.link.phase.isConnected }
        rig.clock.advance(by: Self.deadline)
        try await letWokenTasksRun()
        try await letWokenTasksRun()
        #expect(!rig.offersRetry, "the list said it did not arrive while its link redialed")
        #expect(rig.session.daemonError != LiveCoordinator.workspacesLate)
    }

    /// A large Mac the phone holds nothing of (no cache, no tree): its first list reads live from its
    /// first pages, so the person sees rows at once, but those are not the whole list. A first read
    /// that stalls at page 20 of 110 is still a list coming: its deadline closes the stalled channel,
    /// and the rebind goes on from page 20 and finishes (review B1 at 6832b5ac: 64 of 1,492 rows
    /// stayed, marked live, and nothing went on). Also the first load's resume (`loadWorkspaces`).
    @Test(.timeLimit(.minutes(3))) func aNewLargeMacWhosePagesStallIsNotLeftPartAndLive() async throws {
        WorkspaceSync.notePages(true, macID: "m1")
        defer { WorkspaceSync.forgetPages(macID: "m1") }
        let pages = 110
        let rig = try await rig(untilLive: false) { dialer in
            dialer.pagedWorkspaces = pages
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let first = try #require(rig.dialer.channels(on: link).last)
        #expect(rig.session.workspaces.tree == nil, "the Mac's list was read before the test")
        var lines = 0
        while (rig.session.workspaces.listResume?.count ?? 0) < 20 {
            try await eventually("answer \(lines) on the slow path", within: .seconds(30)) { first.heldBytes > 0 }
            first.deliverLine()
            try await letWokenTasksRun()
            lines += 1
            try #require(lines < 60, "twenty pages never read")
        }
        // The first pages show, live: the person sees rows while the rest come.
        try await eventually("the first pages to show", within: .seconds(30)) { rig.phase == .live }
        #expect(rig.session.showsFirstRows)
        #expect(rig.store.workspaces.filter { $0.macID == "m1" }.count < pages)
        #expect(rig.store.macListReading.contains("m1"), "first rows hid that the list is still coming")
        // Page 20 stalls: the bound sees the pages above, then nothing, and the read goes on from there.
        try await nextTry(rig, in: Self.deadline, "the bound after the pages")
        try await nextTry(rig, in: Self.deadline, "the bound with nothing")
        try await eventually("the stalled channel to close", within: .seconds(30)) { first.closedByPhone }
        #expect(rig.store.macListReading.contains("m1"), "the resume after the stall said nothing")
        rig.dialer.dripsDaemon = false
        try await nextTry(rig, in: Self.tries[0], "the rebind's first try")
        try await eventually("the whole list", within: .seconds(30)) {
            rig.phase == .live && !rig.session.showsFirstRows
                && rig.store.workspaces.filter({ $0.macID == "m1" }).count == pages
        }
        try await eventually("the list's updating to end once whole") { !rig.store.macListReading.contains("m1") }
        let asked = rig.dialer.pagesAfter
        // The first channel asked pages 0 through 20 (page 20's answer never came).
        let second = Array(asked.dropFirst(21))
        #expect(second.first == 0, "the new channel's setup asks the first page: \(asked)")
        #expect(second.dropFirst().first == 20, "the read did not go on where it stopped: \(asked)")
        #expect(second.filter { $0 > 0 && $0 < 20 }.isEmpty, "pages read before the stall were read again: \(asked)")
        #expect(!rig.saidNotAnswering)
    }

    /// The rig on 3ba77076 (cellular, 1,488 workspaces): a cold load showed its first rows, then the
    /// link dropped every packet for 15 s with its phase still connected. The list's bound said it did
    /// not arrive, the read's channel stayed open, and once packets flowed again nothing read the rest:
    /// for two minutes the partial rows showed undimmed, with no Retry and no "Updating…". Now a partial
    /// list that stops goes on on a new channel through the rebind, and at no step is a part shown as
    /// the whole list (live with nothing saying it is still coming).
    @Test(.timeLimit(.minutes(3))) func aColdLoadCutBySilentDropGoesWholeAndNeverShowsAPartAsTheList() async throws {
        WorkspaceSync.notePages(true, macID: "m1")
        defer { WorkspaceSync.forgetPages(macID: "m1") }
        let pages = 60
        let rig = try await rig(untilLive: false) { dialer in
            dialer.pagedWorkspaces = pages
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let first = try #require(rig.dialer.channels(on: link).last)
        func rows() -> Int { rig.store.workspaces.filter { $0.macID == "m1" }.count }
        /// Never a part shown as the list: live with fewer rows than the Mac has, and nothing saying
        /// it is still coming.
        /// Through the drop, the stall's resume and the channel swap: rows on screen that are not the
        /// whole list always say so ("Updating…" at once: reading and partial), and the list is never
        /// said not to have arrived (the rig on bfdc3688: 10 s with no toast right after the swap,
        /// and "did not arrive" over the partial rows).
        func checkHonest(_ when: String) {
            guard rows() > 0, rows() < pages else { return }
            #expect(rig.store.macListReading.contains("m1"), "\(rows()) of \(pages) rows with nothing said \(when)")
            #expect(rig.store.macListPartial.contains("m1"), "\(rows()) of \(pages) rows not said to be a part \(when)")
            #expect(!rig.offersRetry, "a partial list said not to have arrived \(when)")
        }
        // The setup's answers and a few pages: the first rows show.
        var lines = 0
        while !(rig.phase == .live && rig.session.showsFirstRows) {
            try await eventually("answer \(lines) on the slow path", within: .seconds(30)) { first.heldBytes > 0 }
            first.deliverLine()
            try await letWokenTasksRun()
            lines += 1
            try #require(lines < 30, "the first rows never showed")
        }
        checkHonest("once the first rows show")
        let opensBefore = rig.dialer.daemonOpens
        let askedBefore = rig.dialer.pagesAfter.count
        #expect(rig.session.workspaces.listResume == nil, "the cut must come before any page is kept (the rig's case)")
        // The drop: nothing goes through for 15 s, and the link's phase never says so. New channels
        // open into nothing.
        rig.dialer.holdsDaemon = true
        for second in 1...15 {
            rig.clock.advance(by: .seconds(1))
            try await letWokenTasksRun()
            checkHonest("\(second) s into the drop")
        }
        #expect(rig.session.link.phase.isConnected, "the drop must be one the link never reports")
        // The stopped read's channel is closed, not left open to finish a part later (3ba77076 failed
        // the list and kept the channel), and a new one is asked for.
        try await eventually("the stalled channel to close", within: .seconds(30)) { first.closedByPhone }
        try await eventually("a new channel for the rest", within: .seconds(30)) { rig.dialer.daemonOpens > opensBefore }
        // Packets flow again: held opens go on, and the Mac answers at once.
        rig.dialer.dripsDaemon = false
        rig.dialer.holdsDaemon = false
        rig.dialer.releaseHeld()
        first.deliverAll()
        var steps = 0
        while !(rig.phase == .live && rows() == pages && !rig.session.showsFirstRows) {
            rig.clock.advance(by: .seconds(1))
            try await letWokenTasksRun()
            checkHonest("\(steps) s after the drop")
            steps += 1
            try #require(steps < 120, "the list never went whole after the drop (phase \(rig.phase), \(rows()) rows)")
        }
        try await eventually("the list's updating to end once whole") { !rig.store.macListReading.contains("m1") }
        #expect(!rig.offersRetry)
        // The rest came on the new channel: its setup asked the first page again and its read went on.
        let after = Array(rig.dialer.pagesAfter.dropFirst(askedBefore))
        #expect(after.first == 0, "the new channel's setup did not ask: \(after)")
        #expect(after.max() == pages - 1, "the rest of the pages did not come on the new channel: \(after)")
        #expect(rig.dialer.channels(on: link).count >= 2)
    }

    /// The rig on bfdc3688 (cold load, cellular): the partial list showed for 16.6 s and "Updating…" for
    /// 2.1 s of it: nothing for the slow-refresh wait, then gone when a missed probe redialed the link.
    /// A part says it is a part at once (`macListPartial`, the toast's no-wait case) and keeps saying
    /// so through the link's redial, until the list is whole.
    @Test(.timeLimit(.minutes(2))) func aPartOfTheListSaysUpdatingAtOnceAndThroughALinkBlip() async throws {
        WorkspaceSync.notePages(true, macID: "m1")
        defer { WorkspaceSync.forgetPages(macID: "m1") }
        let pages = 8
        let rig = try await rig(untilLive: false) { dialer in
            dialer.pagedWorkspaces = pages
            dialer.dripsDaemon = true
        }
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        let first = try #require(rig.dialer.channels(on: link).last)
        var lines = 0
        while !(rig.phase == .live && rig.session.showsFirstRows) {
            try await eventually("answer \(lines) on the slow path", within: .seconds(30)) { first.heldBytes > 0 }
            first.deliverLine()
            try await letWokenTasksRun()
            lines += 1
            try #require(lines < 20, "the first rows never showed")
        }
        // At once: no clock moved since the first rows.
        #expect(rig.store.macListPartial.contains("m1"), "the part was not said to be a part")
        #expect(rig.store.macListReading.contains("m1"))
        // A missed probe redials the link (its standby kept): the part is still a part.
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let generation = rig.session.link.dialGeneration
        rig.session.link.send(.probeFailed(generation: generation, reason: "probe timed out"))
        try await eventually("the link to redial") { !rig.session.link.phase.isConnected }
        let graceEnd = rig.clock.now.advanced(by: LinkNoticeGrace.delay)
        try await eventually("the redial's grace to wait", within: .seconds(30)) { rig.clock.isSleeping(until: graceEnd) }
        try await letWokenTasksRun()
        #expect(rig.store.macListReading.contains("m1"), "the link's redial hid that the list is still coming")
        #expect(rig.store.macListPartial.contains("m1"))
        // Past the redial's quiet grace the Mac says Offline: "Updating…" beside it would be a lie
        // (review of f96f7aeb).
        rig.clock.advance(by: LinkNoticeGrace.delay)
        try await eventually("the read's updating to end past the grace", within: .seconds(30)) {
            !rig.store.macListReading.contains("m1")
        }
        try await eventually("the list to go last-known, the Mac not reached", within: .seconds(30)) {
            rig.phase.isStale && rig.store.macConnection["m1"] != .connected
        }
    }

    /// The list's bound passes over a part of the list whose channel is gone on a link not served
    /// (a pairing again): nothing would read the rest, so the part is failed with Retry, not left
    /// standing as the list (review of f96f7aeb).
    @Test func aPartWithNoChannelOnALinkNotServedIsFailedAtTheBound() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        await rig.session.workspaces.unbind()
        rig.session.showsFirstRows = true
        rig.store.setMacListPartial(true, macID: "m1")
        rig.session.servedLink = nil
        rig.live.armWorkspacesDeadlineForTests(rig.session, link)
        // The bound's task reads the list's progress before it sleeps: the clock moves once it sleeps
        // (moved before, a slow simulator's bound slept from the new time and never passed; kit run
        // 48074965183).
        try await nextTry(rig, in: Self.deadline, "the list's bound")
        try await eventually("the part to be failed", within: .seconds(30)) { rig.offersRetry }
        #expect(!rig.store.macListReading.contains("m1"))
    }

    /// First rows a read shows on a bound line with no bound armed (a refresh whose line had no tree:
    /// its setup's list failed) say the list is still coming and arm the list's bound, so a part is
    /// never left on screen as if it were the list (review of bfdc3688).
    @Test func firstRowsWithNoBoundArmedSayUpdatingAndArmIt() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        rig.session.workspacesTimeout?.cancel()
        rig.session.workspacesTimeout = nil
        rig.store.replaceWorkspaces(macID: "m1", with: [])
        rig.store.setMacListReading(false, macID: "m1")
        let reply = Data(#"{"ok":true,"data":{"workspaces":[{"id":1,"key":"ws-1","name":"W1","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":1,"kind":"pty","title":"zsh"}]}]}]}]}}"#.utf8)
        let part = try DaemonTree(reply: reply, macID: "m1")
        let show = try #require(rig.session.workspaces.onFirstRows)
        show(part)
        #expect(rig.session.showsFirstRows)
        #expect(rig.store.macListReading.contains("m1"), "first rows said nothing of the rest")
        #expect(rig.session.workspacesTimeout != nil, "no bound watches the rest of the list")
    }

    /// The list's channel is lost while the link says no route and nothing reaches the Mac (opens
    /// time out: a network switch that takes minutes). Those tries are not counted, so nothing says
    /// Offline, and they back off to every 30 s instead of spinning; once the route is back the list
    /// binds (review B2 at 6832b5ac; re-review of 2a367dd2: uncounted tries kept a 3 s cadence).
    @Test func aListLostInALongNoRouteGapBacksOffAndBindsWhenTheRouteComesBack() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let generation = rig.session.link.dialGeneration
        func path(_ path: LinkPathKind) {
            rig.session.link.send(.linkUpdated(generation: generation, path: path, rttMillis: 9))
        }
        path(.noPath)
        try await eventually("the link to say no route") {
            if case .connected(_, .noPath, _) = rig.session.link.phase { return true }
            return false
        }
        rig.dialer.dropsDaemonOpens = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await eventually("the list's loss") { rig.session.workspacesLost }
        // Each uncounted try waits the rebind's first delay, then its own backoff step.
        let steps = (0..<10).map { LiveCoordinator.uncountedRebindDelay(attempt: $0) }
        for (index, step) in steps.enumerated() {
            try await nextTry(rig, in: Self.tries[0], "the loop's turn before uncounted try \(index + 1)")
            try await nextTry(rig, in: step, "uncounted try \(index + 1)")
            try await eventually("uncounted try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
            // The loop notes the try once its attempt ended, a step after the open.
            try await eventually("uncounted try \(index + 1) noted", within: .seconds(30)) {
                rig.session.workspacesUncountedTries == index + 1
            }
            #expect(rig.session.workspacesRebindTries == 0, "try \(index + 1) was counted with no word from the Mac")
        }
        #expect(LiveCoordinator.uncountedRebindDelay(attempt: 9) == .seconds(30), "the backoff is not capped at 30 s")
        #expect(rig.session.workspacesRebind != nil, "the loop ended in the gap")
        #expect(!rig.saidNotAnswering)
        // The route is back, and the Mac answers.
        rig.dialer.dropsDaemonOpens = false
        path(.direct)
        // The loop's next turn has a route: a counted try, at once.
        try await nextTry(rig, in: Self.tries[0], "the loop's turn once the route is back")
        try await eventually("the list to bind once the route is back", within: .seconds(30)) {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        #expect(!rig.saidNotAnswering)
    }

    /// A Mac that refuses the list's channel on a link that says no route has answered: the route is
    /// there, so each refusal counts, and the six tries end in the Mac's view saying so.
    @Test func aMacThatRefusesOnALinkThatSaysNoRouteCountsToOffline() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let generation = rig.session.link.dialGeneration
        rig.session.link.send(.linkUpdated(generation: generation, path: .noPath, rttMillis: 9))
        try await eventually("the link to say no route") {
            if case .connected(_, .noPath, _) = rig.session.link.phase { return true }
            return false
        }
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await eventually("the list's loss") { rig.session.workspacesLost }
        // Each turn: the rebind's delay, the no-route wait (the first uncounted step: no try went
        // uncounted), then a try the Mac refuses, which counts.
        for (index, delay) in Self.tries.enumerated() {
            try await nextTry(rig, in: delay, "turn \(index + 1)")
            try await nextTry(rig, in: LiveCoordinator.uncountedRebindDelay(attempt: 0), "turn \(index + 1)'s no-route wait")
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
            try await eventually("try \(index + 1) counted", within: .seconds(30)) { rig.session.workspacesRebindTries == index + 1 }
        }
        try await eventually("the last try's failure", within: .seconds(30)) { rig.saidNotAnswering }
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count, "each refusal is one counted try")
        #expect(rig.session.workspacesRebindTries == Self.tries.count)
        #expect(rig.session.workspacesUncountedTries == 0)
    }

    /// A link up and answering whose phase says no route (a standby promoted with no path noted, and
    /// probes that re-send it): the list's loss on it binds again on its own, with no Retry (re-review
    /// B2 at 7c5d21eb: the loop ended on `.noPath` and the list stayed dimmed).
    @Test func aListLostOnAWorkingLinkThatSaysNoRouteBindsAgain() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let generation = rig.session.link.dialGeneration
        rig.session.link.send(.linkUpdated(generation: generation, path: .noPath, rttMillis: 9))
        try await eventually("the link to say no route") {
            if case .connected(_, .noPath, _) = rig.session.link.phase { return true }
            return false
        }
        rig.dialer.closeDaemonChannels()
        try await eventually("the list's loss") { rig.session.workspacesLost }
        try await nextTry(rig, in: Self.tries[0], "the rebind's first turn")
        try await nextTry(rig, in: LiveCoordinator.uncountedRebindDelay(attempt: 0), "its no-route wait")
        try await eventually("the list to bind on the working link", within: .seconds(30)) {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        if case .connected(_, .noPath, _) = rig.session.link.phase {} else {
            Issue.record("the link's phase moved off no route: the test no longer covers it")
        }
        #expect(!rig.saidNotAnswering)
        #expect(!rig.offersRetry)
    }

    /// The tries ran out on a link that stayed up: nothing tries again while that link stays up, but
    /// once it drops and comes back the list binds again by itself. Before, running out switched the
    /// link's return off (`workspacesLost` cleared), so only Retry brought the list back, and its rows
    /// stayed dimmed while the Mac showed online.
    @Test func aListWhoseTriesRanOutBindsAgainWhenItsLinkComesBack() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        for (index, delay) in Self.tries.enumerated() {
            try await nextTry(rig, in: delay, "try \(index + 1)")
            try await eventually("try \(index + 1)'s open") { rig.dialer.daemonOpens == opened + index + 1 }
        }
        try await eventually("the last try's failure") { rig.saidNotAnswering }
        #expect(rig.session.workspacesLost, "a list whose tries ran out is still lost")
        rig.clock.advance(by: .seconds(60))
        try await letWokenTasksRun()
        #expect(rig.dialer.daemonOpens == opened + Self.tries.count, "a try while the link stayed up")

        // The Mac's daemon is back; the link drops (a missed probe) and comes back.
        rig.dialer.refusesDaemon = false
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let kept = rig.session.link.dialGeneration
        rig.session.link.send(.probeFailed(generation: kept, reason: "probe timed out"))
        try await eventually("the link to drop") { !rig.session.link.phase.isConnected }
        // The coordinator hears phase changes one observation hop later: the drop is its once it
        // stops waiting for one (a return before that would be a link it never saw go).
        try await eventually("the coordinator to see the drop") { !rig.session.workspacesAwaitLinkDrop }
        rig.dialer.silent = false
        rig.session.link.send(.standbyAlive(generation: kept, path: .direct, rttMillis: 9))
        try await nextTry(rig, in: Self.tries[0], "a first try on the link that came back")
        try await eventually("the list to bind on the link that came back") {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        #expect(rig.session.currentLink === link)
        #expect(!rig.offersRetry)
    }
}


/// A `daemon` channel that takes no write (each `send` fails) and stays open: the setup's batch gets no
/// transport reply, and nothing ends the channel's stream, so only the setup can say the loss.
private final class UnwritableDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var closedHere = false
    var sentBytes: UInt64? { nil }
    /// The phone closed it (its stream still ends only at ``finish()``).
    var closedByPhone: Bool { lock.withLock { closedHere } }

    func send(_ data: Data) async throws { throw LinkError(code: "closed", message: "the link took no write") }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if finished { continuation.resume(returning: nil) } else { waiter = continuation }
            }
        }
    }

    func close(code: String, reason: String) async { lock.withLock { closedHere = true } }

    func finish() {
        lock.withLock {
            finished = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }
}
#endif

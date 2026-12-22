public import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Observation

/// One any-content pane's helper: it starts (or reaches) the helper, keeps the socket to it, and turns what happens to
/// the helper into the pane's states. A helper is another process, so nothing it does reaches cmux's own: a crash is an
/// exit the kernel reports, a hang is input it stops acknowledging, a flood or a broken message ends the connection.
/// In every case the pane shows what happened and offers to start it again; cmux keeps running.
@MainActor @Observable
public final class RemoteLayerPaneSession {
    public enum Phase: Equatable, Sendable {
        /// No helper chosen (an empty pane).
        case empty
        /// Restored after a relaunch: the helper starts only when the person asks (a route from the store never
        /// starts a program by itself).
        case paused
        /// Started, no picture yet. A helper that has not said `ready` stays here, never not responding, until
        /// ``readyTimeout``.
        case starting
        case running
        /// Input has gone unacknowledged for ``hangTimeout``.
        case notResponding
        /// The helper ended: `crashed` when it did not end on its own cleanly.
        case ended(reason: String, crashed: Bool)
        /// cmux does not show this code: not a helper the person added, changed since, or unsigned.
        case blocked(RemoteLayerHelperBlock)
    }

    /// How long input may go unacknowledged before the pane says the helper is not responding.
    public static let hangTimeout: Duration = .seconds(3)
    /// How long a helper that was sent `quit` has before it is killed.
    public static let quitGrace: Duration = .seconds(2)
    /// How long a started or reached helper has to say `ready` before cmux ends it as one that never connected: an
    /// ordinary app opened as a helper never speaks the protocol, and its pane spun in Starting for good. The slowest
    /// real start measured is a whole embedded cmux, about 2 to 5 seconds from its launch to listening (and about 1
    /// second from its socket to its first picture; fleet runs of 2026-12-15); an SDK helper says `ready` as it
    /// connects, before it draws. 30 seconds leaves six times that for a cold launch on a loaded Mac.
    public static let readyTimeout: Duration = .seconds(30)

    public private(set) var phase: Phase
    public private(set) var source: RemoteLayerHelperSource?
    /// The helper's own name (``RemoteLayerMessage/Ready``), else the source's.
    public private(set) var name: String
    public private(set) var title: String?
    public internal(set) var pid: pid_t = 0
    public private(set) var contextID: UInt32 = 0
    public internal(set) var lastError: String?
    /// Why cmux ended the helper (a broken protocol, Force Quit): its end is then a crash whatever its exit status.
    private var endedByCmux: String?
    public private(set) var starts = 0
    public private(set) var exits: [String] = []
    /// The pane's view; one for every helper the session starts.
    public let view: RemoteLayerPaneView
    /// The tab's title changed (the helper named itself or set a title).
    public var onTitle: ((String) -> Void)?
    /// The count the running helper shows on its tab and its Settings row (``RemoteLayerMessage/Badge``), 0 for none.
    /// It is the running helper's: it goes when the helper ends.
    public private(set) var badge = 0
    /// ``badge`` changed.
    public var onBadge: ((Int) -> Void)?
    /// The helper posted a notification (`title`, `body`): the app posts it as `cmux notify` does, on the tab. Never
    /// called for a build in Preview (``preview``).
    public var onNotify: ((_ title: String, _ body: String) -> Void)?
    /// A helper started or was reached, and its code is an app (``RemoteLayerHelperHandle/app``): its icon is the tab's.
    public var onApp: ((String) -> Void)?
    /// The person pressed Add or Show Once on the pane of a refused start (``Phase/blocked``): the app asks them on the
    /// card. A refused start alone asks nothing: any program can restart a tab, and the card it raised said the person
    /// asked, after each decline (review of #79207).
    public var onBlocked: ((RemoteLayerHelperBlock) -> Void)?
    /// The build shown in Preview: a new build of a helper built on this Mac that the person has not chosen to use.
    /// None of the person's input reaches it (``send(_:)``); an agent's does (``agentDriving``).
    public internal(set) var preview: RemoteLayerHelperSigner?
    /// When the Preview strip showed, in system uptime: a click begun within the double-click interval is not taken.
    var previewShownAt: TimeInterval = 0
    /// Input the app's agent methods send now (`debug.remote_layer input`), which Preview lets through.
    var agentDriving = false
    /// Use This Build on the Preview strip, with the event that pressed it: the app checks it is the person's click.
    public var onUseBuild: ((RemoteLayerHelperSigner, NSEvent?) -> Void)?

    let launcher: any RemoteLayerHelperLaunching
    /// When present, this session is one surface of a shared helper runtime.
    var runtime: RemoteLayerHelperRuntime?
    weak var owner: RemoteLayerPanes?
    var surfaceID: RemoteLayerSurfaceID?
    @ObservationIgnored let access = RemoteLayerPaneAccess()
    var channel: (any RemoteLayerSessionChannel)?
    /// Bumped per start, so late callbacks of an earlier helper change nothing.
    var generation = 0
    var sentSeq: UInt64 = 0
    private(set) var ackedSeq: UInt64 = 0
    private let clock: any Clock<Duration>
    let hangTimer: DemandTimer
    @ObservationIgnored var hangWaitsFor: UInt64?
    let readyTimer: DemandTimer
    var readySeen = false
    var surfaceHidden = false
    var visibility: RemoteLayerMessage.SurfaceState?
    @ObservationIgnored private var ending: RemoteLayerHelperEnding?
    var helloSent = false
    @ObservationIgnored var launching: Task<Void, Never>?
    /// Screenshots waiting for the helper's picture (``picture(timeout:)``).
    @ObservationIgnored let pictures: RemoteLayerPictureRequests
    /// Resizes in step with the running helper (``RemoteLayerPaneResizing``).
    @ObservationIgnored let resizing: RemoteLayerPaneResizing
    /// Holds the helper's context until it drew the pane's size (``RemoteLayerFirstPicture``).
    @ObservationIgnored let firstPicture: RemoteLayerFirstPicture

    public init(source: RemoteLayerHelperSource?, restored: Bool = false, launcher: any RemoteLayerHelperLaunching,
                clock: any Clock<Duration> = ContinuousClock(), once: RemoteLayerHelperSigner? = nil,
                runtime: RemoteLayerHelperRuntime? = nil, owner: RemoteLayerPanes? = nil) {
        self.source = source
        self.launcher = launcher
        self.runtime = runtime
        self.owner = owner
        self.clock = clock
        pictures = RemoteLayerPictureRequests(clock: clock)
        resizing = RemoteLayerPaneResizing(clock: clock)
        firstPicture = RemoteLayerFirstPicture(clock: clock)
        hangTimer = DemandTimer(owner: "remote-layer.hang-check", clock: clock)
        readyTimer = DemandTimer(owner: "remote-layer.ready-wait", clock: clock)
        name = source?.displayName ?? RemoteLayerStrings.emptyTitle
        phase = source == nil ? .empty : (restored ? .paused : .starting)
        view = RemoteLayerPaneView(frame: .zero)
        view.session = self
        view.showPhase(phase, name: name)
        firstPicture.onShow = { [weak self] in self?.show(context: $0) }
        if source != nil, !restored { start(once: once) }
    }

    /// The tab's title.
    public var tabTitle: String { title ?? name }

    /// Starts the helper again (Reopen, Start), or `source` in place of the old one. `once` (also `init`'s, for the first
    /// start): the person's word on the card to show this added helper, whose code is not sealed, this time alone.
    public func start(_ newSource: RemoteLayerHelperSource? = nil, once: RemoteLayerHelperSigner? = nil) {
        if let newSource { source = newSource; name = newSource.displayName }
        guard let source else { return }
        stop(reason: nil)
        generation += 1
        let generation = generation
        starts += 1
        lastError = nil
        endedByCmux = nil
        set(.starting)
        if let owner {
            resolve(owner, source: source, once: once, generation: generation)
            return
        }
        if let runtime {
            startShared(runtime, source: source, once: once, generation: generation)
            return
        }
        // task-owner: one launch at a time; `stop` cancels it and a late result of an earlier start is discarded.
        // Off main: the launcher checks the file, spawns or connects; its one step on main is `launched`.
        launching = Task { [weak self, launcher] in
            let result: Result<RemoteLayerHelperHandle, any Error>
            do { result = .success(try await launcher.start(source, once: once)) } catch { result = .failure(error) }
            guard let self, self.generation == generation else {
                if case .success(let handle) = result { RemoteLayerPaneSession.discard(handle, launcher: launcher) }
                return
            }
            self.launching = nil
            self.launched(result, generation: generation)
        }
    }

    private func launched(_ result: Result<RemoteLayerHelperHandle, any Error>, generation: Int) {
        let handle: RemoteLayerHelperHandle
        switch result {
        case .success(let started): handle = started
        case .failure(let error):
            lastError = "\(error)"
            let block = RemoteLayerHelperBlock(error)
            set(block.map(Phase.blocked) ?? .ended(reason: "\(error)", crashed: true))
            return
        }
        pid = handle.pid
        setPreview(handle.preview)
        access.set(handle.standing, facts: handle.facts)
        if let app = handle.app { onApp?(app) }
        let peek = resizing.started()
        channel = RemoteLayerMainChannel(fd: handle.fd, label: "cmux.remote-layer.pane", peek: peek, onMessage: { [weak self] message in
            guard let self, self.generation == generation else { return }
            self.handle(message)
        }, onClose: { [weak self] reason in
            guard let self, self.generation == generation else { return }
            self.channelClosed(reason)
        })
        readyTimer.schedule(after: Self.readyTimeout) { @MainActor [weak self] in
            guard let self, self.generation == generation else { return }
            self.readyWaitEnded()
        }
        let ending = RemoteLayerHelperEnding(pid: handle.pid)
        self.ending = ending
        launcher.watchExit(of: handle.pid) { exit in
            ending.markEnded()
            MainDelivery().run { [weak self] in
                guard let self, self.generation == generation else { return }
                self.helperEnded(exit)
            }
        }
        sendHelloIfReady()
    }

    /// Ends the helper for good (the tab closed): it is asked to quit, then killed.
    public func close() {
        stop(reason: nil)
        set(source == nil ? .empty : .paused)
    }

    /// Kills the helper (Force Quit on a hung helper, or the crash check). Its pid, or 0 when cmux does not own one.
    @discardableResult
    public func forceQuit() -> pid_t {
        let killed = pid
        if endedByCmux == nil { endedByCmux = RemoteLayerStrings.forcedToQuit }
        if let runtime { runtime.forceQuit() }
        else if killed > 0 { Darwin.kill(killed, SIGKILL) }
        else { channel?.close() }
        return killed
    }

    func readyWaitEnded() {
        guard !readySeen, channel != nil else { return }
        lastError = RemoteLayerStrings.didNotConnect
        endedByCmux = lastError
        forceQuit()
    }

    private func stop(reason: String?) {
        launching?.cancel()
        launching = nil
        cancelHangCheck()
        readyTimer.cancel()
        readySeen = false
        visibility = nil
        surfaceID = nil
        surfaceHidden = false
        if let channel {
            channel.send(.quit)
            channel.close()
        }
        channel = nil
        pictures.failAll()
        resizing.end()
        firstPicture.reset()
        if pid > 0, let ending {
            let grace = DemandTimer(owner: "remote-layer.quit-grace", clock: clock)
            grace.schedule(after: Self.quitGrace) { [grace] in
                _ = grace
                ending.killUnlessEnded()
            }
        }
        ending = nil
        pid = 0
        helloSent = false
        (sentSeq, ackedSeq, contextID) = (0, 0, 0)
        view.show(contextID: 0)
        setPreview(nil)
        setBadge(0)
        access.ended()
        generation += 1
    }

    private func setBadge(_ count: Int) {
        let count = max(count, 0)
        guard count != badge else { return }
        badge = count
        onBadge?(count)
    }

    func set(_ phase: Phase) {
        guard phase != self.phase else { return }
        self.phase = phase
        view.showPhase(phase, name: name)
    }

    func handle(_ message: RemoteLayerMessage) {
        switch message {
        case .ready(let ready):
            guard supportedRemoteLayerProtocolVersions.contains(ready.version) else {
                lastError = "the helper speaks protocol \(ready.version), cmux \(remoteLayerProtocolVersion)"
                endedByCmux = lastError
                forceQuit()
                stop(reason: nil)
                set(.ended(reason: lastError ?? "", crashed: true))
                return
            }
            if let runtime, let handle = runtime.handle, pid == 0 {
                pid = handle.pid
                setPreview(handle.preview)
                access.set(handle.standing, facts: handle.facts)
            }
            readySeen = true
            readyTimer.cancel()
            // Input it had not answered before it was ready (the first ping) now has a deadline.
            if ackedSeq < sentSeq { armHangCheck() }
            if !ready.name.isEmpty { name = ready.name }
            // The pid the kernel reports for the socket's other end, which sent this `ready`; not `ready.pid`.
            if let runtime, ready.version == 1 { _ = resizing.started(answers: runtime.legacyAnswers) }
            // A v1 fence inbox has no way to distinguish two surfaces' fence numbers.
            resizing.ready(fenceInbox: runtime == nil || ready.version == 1 ? ready.fenceInbox : nil, peer: channel?.peerPID)
            onTitle?(tabTitle)
            view.showPhase(phase, name: name)
        case .context(let context):
            contextID = context.id
            firstPicture.context(context.id)
        case .ack(let ack):
            ackedSeq = max(ackedSeq, ack.seq)
            if ackedSeq >= sentSeq { cancelHangCheck() }
            if phase == .notResponding { set(view.contextID == 0 ? .starting : .running) }
        case .resized(let resized):
            guard !surfaceHidden else { return }
            resizing.resized(resized)
            view.pictureResized(width: resized.width, height: resized.height, fence: resized.fence, canvasHeight: resized.canvasHeight)
            firstPicture.drew(width: resized.width, height: resized.height)
        case .fenceReleased(let released): view.fenceReleased(released.fence)
        case .cursor(let cursor): view.applyCursor(cursor)
        case .textState(let state): view.textState = state
        case .dragReply(let reply): view.dragReply(reply)
        case .accessibilityTree(let tree):
            view.accessibility.update(tree.nodes, in: view)
        case .title(let title):
            self.title = title.text.isEmpty ? nil : title.text
            onTitle?(tabTitle)
        case .picture(let picture): pictures.answered(picture, maxPixels: view.pixelSize)
        case .frame:
            RemoteLayerLatencyTrace(pane: contextID).mark("cmux.frame")
            if !surfaceHidden { view.helperCommitted() }
        case .accessRequest(let request): access.onRequest?(request)
        case .badge(let badge): setBadge(badge.count)
        case .notify(let note):
            // SECURITY: the person's approval of this build is what lets a helper speak in cmux's notifications, as it is
            // what lets their input reach it: a build in Preview (not approved yet) posts nothing. No rate limit: an
            // approved helper is the person's own app (PROTOCOL.md, "Notifications and badges").
            guard preview == nil else { return }
            onNotify?(note.title, note.body)
        case .error(let report):
            lastError = report.message
            view.showError(report.message)
            if report.fatal {
                endedByCmux = report.message
                forceQuit()
            }
        default:
            break
        }
    }

    /// The helper's picture shows (``RemoteLayerFirstPicture``). Id 0: it has none (yet), and the pane keeps starting.
    private func show(context id: UInt32) {
        view.show(contextID: id)
        if phase == .starting, id != 0 { set(.running) }
    }

    func channelClosed(_ reason: RemoteLayerChannel.CloseReason) {
        cancelHangCheck()
        setBadge(0)  // the badge is the running helper's: it goes with its connection
        pictures.failAll()
        resizing.end()
        if let runtime {
            readySeen = false
            readyTimer.cancel()
            contextID = 0
            pid = 0
            (sentSeq, ackedSeq) = (0, 0)
            access.ended()
            view.show(contextID: 0)
            if runtime.supervising {
                set(.starting)
            } else {
                channel = nil
                helloSent = false
                ended(runtime.exit ?? .disconnected)
            }
            return
        }
        channel = nil
        switch reason {
        case .protocolError(let detail):
            lastError = "the helper broke the protocol: \(detail)"
            endedByCmux = lastError
            forceQuit()
        case .peerStoppedReading:
            lastError = "the helper stopped reading its input"
            endedByCmux = lastError
            forceQuit()
        default:
            break
        }
        if ending?.pid == 0 {
            ended(.disconnected)
        }
    }

    private func helperEnded(_ exit: RemoteLayerHelperExit) {
        channel?.close()
        channel = nil
        setBadge(0)
        pictures.failAll()
        resizing.end()
        pid = 0
        ended(exit)
    }

    func ended(_ exit: RemoteLayerHelperExit) {
        cancelHangCheck()
        readyTimer.cancel()
        exits.append(exit.description)
        contextID = 0
        firstPicture.reset()
        view.show(contextID: 0)
        helloSent = false
        // A helper that ended on its own with status 0 (or closed its socket) quit; any other end is a crash. A non-fatal
        // error it reported earlier does not make a clean quit a crash.
        let crashed = !exit.isClean || endedByCmux != nil
        set(.ended(reason: endedByCmux ?? exit.description, crashed: crashed))
    }
}

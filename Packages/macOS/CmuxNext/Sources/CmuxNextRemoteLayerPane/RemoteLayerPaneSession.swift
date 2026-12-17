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
    public private(set) var pid: pid_t = 0
    public private(set) var contextID: UInt32 = 0
    public private(set) var lastError: String?
    /// Why cmux ended the helper (a broken protocol, Force Quit): its end is then a crash whatever its exit status.
    private var endedByCmux: String?
    public private(set) var starts = 0
    public private(set) var exits: [String] = []
    /// The pane's view; one for every helper the session starts.
    public let view: RemoteLayerPaneView
    /// The tab's title changed (the helper named itself or set a title).
    public var onTitle: ((String) -> Void)?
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
    /// The helper asks for a level of access to cmux (``RemoteLayerPanes/accessRequested(_:session:)``).
    var onAccessRequest: ((RemoteLayerMessage.AccessRequest) -> Void)?
    /// What its helper may use of cmux itself (``RemoteLayerPaneSession/refreshAccess()``).
    @ObservationIgnored let access = RemoteLayerPaneAccess()
    private var channel: RemoteLayerMainChannel?
    /// Bumped per start, so late callbacks of an earlier helper change nothing.
    private var generation = 0
    private(set) var sentSeq: UInt64 = 0
    private(set) var ackedSeq: UInt64 = 0
    private let clock: any Clock<Duration>
    private let hangTimer: DemandTimer
    /// The input sequence the armed hang check waits for (nil: none armed).
    @ObservationIgnored private var hangWaitsFor: UInt64?
    /// Ends a helper that has not said `ready` by ``readyTimeout``.
    private let readyTimer: DemandTimer
    /// The helper said `ready` on this connection: it speaks the protocol.
    private var readySeen = false
    /// The running helper's end, which its exit watcher marks (pid 0: none).
    @ObservationIgnored private var ending: RemoteLayerHelperEnding?
    private var helloSent = false
    @ObservationIgnored private var launching: Task<Void, Never>?
    /// Screenshots waiting for the helper's picture (``picture(timeout:)``).
    @ObservationIgnored private let pictures: RemoteLayerPictureRequests
    /// Resizes in step with the running helper (``RemoteLayerPaneResizing``).
    @ObservationIgnored let resizing: RemoteLayerPaneResizing

    public init(source: RemoteLayerHelperSource?, restored: Bool = false, launcher: any RemoteLayerHelperLaunching,
                clock: any Clock<Duration> = ContinuousClock(), once: RemoteLayerHelperSigner? = nil) {
        self.source = source
        self.launcher = launcher
        self.clock = clock
        pictures = RemoteLayerPictureRequests(clock: clock)
        resizing = RemoteLayerPaneResizing(clock: clock)
        hangTimer = DemandTimer(owner: "remote-layer.hang-check", clock: clock)
        readyTimer = DemandTimer(owner: "remote-layer.ready-wait", clock: clock)
        name = source?.displayName ?? RemoteLayerStrings.emptyTitle
        phase = source == nil ? .empty : (restored ? .paused : .starting)
        view = RemoteLayerPaneView(frame: .zero)
        view.session = self
        view.showPhase(phase, name: name)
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

    /// A launch that finished after its pane moved on: its socket closes, its process is killed and reaped.
    private nonisolated static func discard(_ handle: RemoteLayerHelperHandle, launcher: any RemoteLayerHelperLaunching) {
        Darwin.close(handle.fd)
        guard handle.pid > 0 else { return }
        Darwin.kill(handle.pid, SIGKILL)
        launcher.watchExit(of: handle.pid) { _ in }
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
        if killed > 0 { Darwin.kill(killed, SIGKILL) } else { channel?.close() }
        return killed
    }

    /// No `ready` by ``readyTimeout``: the program never connected, so cmux ends it as Force Quit does (a started one
    /// is killed, an attached one's socket closed) and the pane shows why, with Reopen.
    private func readyWaitEnded() {
        guard !readySeen, channel != nil else { return }
        lastError = RemoteLayerStrings.didNotConnect
        endedByCmux = lastError
        forceQuit()
    }

    /// SIGSTOP / SIGCONT to the helper (the hang check without a helper that hangs on purpose).
    public func suspendForTesting(_ suspend: Bool) {
        if pid > 0 { Darwin.kill(pid, suspend ? SIGSTOP : SIGCONT) }
    }

    private func stop(reason: String?) {
        launching?.cancel()
        launching = nil
        cancelHangCheck()
        readyTimer.cancel()
        readySeen = false
        if let channel {
            channel.send(.quit)
            channel.close()
        }
        channel = nil
        pictures.failAll()
        resizing.end()
        if pid > 0, let ending {
            // The helper got `quit`; one that ignores it has a moment, then is killed, even when the pane is gone by
            // then (the timer keeps itself until it fires). One that exited is reaped and never signalled.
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
        access.ended()
        generation += 1
    }

    private func set(_ phase: Phase) {
        guard phase != self.phase else { return }
        self.phase = phase
        view.showPhase(phase, name: name)
    }

    // MARK: Messages

    /// Sends a message the view made; input messages get a sequence number and arm the hang check.
    @discardableResult
    func send(_ make: (UInt64) -> RemoteLayerMessage) -> Bool {
        guard let channel, helloSent else { return false }
        // SECURITY: a build in Preview gets no input of the person's: keys, text, clicks, scrolls, drags, paste and
        // VoiceOver presses all come here.
        if preview != nil, !agentDriving { return false }
        view.reportGeometry()  // the window may have moved since the last event (RemoteLayerPaneView.reportGeometry)
        sentSeq += 1
        let message = make(sentSeq)
        guard channel.send(message) else { return false }
        if message.inputSequence != nil { armHangCheck() }
        return true
    }

    /// Sends a state message (appearance, focus, activation).
    func sendState(_ message: RemoteLayerMessage) {
        guard helloSent else {
            sendHelloIfReady()
            return
        }
        channel?.send(message)
    }

    /// Sends the pane's new place and size. A new size of a running helper that takes fences goes with one, from
    /// `source` (the pane's window context), to draw by `deadline`: the window's frame with that size then shows
    /// together with the helper's picture of it (``RemoteLayerPaneFences``); not in a window's `liveResize`.
    func sendGeometry(_ geometry: RemoteLayerMessage.Geometry, sizeChanged: Bool, deadline: UInt64? = nil, liveResize: Bool = false, fenceSource: @autoclosure () -> (any RemoteLayerFenceSource)?) {
        pictures.forget()
        guard helloSent, let channel else { return sendHelloIfReady() }
        var geometry = geometry
        if sizeChanged, phase == .running, contextID != 0, let fence = resizing.fence(from: fenceSource(), deadline: deadline ?? DispatchTime.now().uptimeNanoseconds + 16_000_000, liveResize: liveResize) {
            geometry.fence = fence
            view.expectPicture(width: geometry.width, height: geometry.height, fence: fence)
        } else if sizeChanged { view.fenceReleased(nil) }
        channel.send(.geometry(geometry))
    }

    /// The first message, once the view knows its place and look.
    func sendHelloIfReady() {
        guard let channel, !helloSent, var hello = view.hello() else { return }
        hello.cmux = access.hello
        helloSent = channel.send(.hello(hello))
        // A ping right away: a helper that never answers is not responding, even before any input.
        if helloSent { send { .ping(.init(seq: $0)) } }
    }

    /// The helper's view as an image, for a screenshot of the window (the window server leaves the hosted context out
    /// of a window's image): asked of the helper (``RemoteLayerMessage/SnapshotRequest``), which draws it itself. Nil
    /// when the pane shows no running helper, or the helper gives none within `timeout` (an older or busy helper).
    public func picture(timeout: Duration = .seconds(2)) async -> CGImage? {
        guard phase == .running, let channel, helloSent else { return nil }
        return await pictures.request(timeout: timeout) { channel.send(.snapshot(.init(id: $0))) }
    }

    private func handle(_ message: RemoteLayerMessage) {
        switch message {
        case .ready(let ready):
            guard ready.version == remoteLayerProtocolVersion else {
                lastError = "the helper speaks protocol \(ready.version), cmux \(remoteLayerProtocolVersion)"
                endedByCmux = lastError
                forceQuit()
                stop(reason: nil)
                set(.ended(reason: lastError ?? "", crashed: true))
                return
            }
            readySeen = true
            readyTimer.cancel()
            // Input it had not answered before it was ready (the first ping) now has a deadline.
            if ackedSeq < sentSeq { armHangCheck() }
            if !ready.name.isEmpty { name = ready.name }
            // The pid the kernel reports for the socket's other end, which sent this `ready`; not `ready.pid`.
            resizing.ready(fenceInbox: ready.fenceInbox, peer: channel?.peerPID)
            onTitle?(tabTitle)
            view.showPhase(phase, name: name)
        case .context(let context):
            contextID = context.id
            view.show(contextID: context.id)
            // Id 0: the helper has no picture (yet); the pane keeps starting.
            if phase == .starting, context.id != 0 { set(.running) }
        case .ack(let ack):
            ackedSeq = max(ackedSeq, ack.seq)
            if ackedSeq >= sentSeq { cancelHangCheck() }
            if phase == .notResponding { set(contextID == 0 ? .starting : .running) }
        case .resized(let resized):
            resizing.resized(resized)
            view.pictureResized(width: resized.width, height: resized.height, fence: resized.fence, canvasHeight: resized.canvasHeight)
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
        case .frame: view.helperCommitted()
        case .accessRequest(let request): onAccessRequest?(request)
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

    private func armHangCheck() {
        guard hangWaitsFor == nil else { return }
        let waitingFor = sentSeq
        hangWaitsFor = waitingFor
        hangTimer.schedule(after: Self.hangTimeout) { @MainActor [weak self] in self?.hangCheckFired(waitingFor) }
    }

    private func hangCheckFired(_ waitingFor: UInt64) {
        // A cancel after the timer claimed its fire still runs this: only the armed check counts.
        guard hangWaitsFor == waitingFor else { return }
        hangWaitsFor = nil
        // Not ready yet: a helper still starting, or a program that never connects (``readyTimeout``), not a hang.
        guard readySeen else { return }
        if ackedSeq < waitingFor, channel != nil {
            set(.notResponding)
        } else if ackedSeq < sentSeq {
            armHangCheck()  // later input is still out: give it its own deadline
        }
    }

    private func cancelHangCheck() {
        hangWaitsFor = nil
        hangTimer.cancel()
    }

    private func channelClosed(_ reason: RemoteLayerChannel.CloseReason) {
        cancelHangCheck()
        channel = nil
        pictures.failAll()
        resizing.end()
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
            // Attached: no process to wait for. Not `pid == 0`, which a started helper's crash reaped first also reads.
            ended(.disconnected)
        }
    }

    private func helperEnded(_ exit: RemoteLayerHelperExit) {
        channel?.close()
        channel = nil
        pictures.failAll()
        resizing.end()
        pid = 0
        ended(exit)
    }

    private func ended(_ exit: RemoteLayerHelperExit) {
        cancelHangCheck()
        readyTimer.cancel()
        exits.append(exit.description)
        contextID = 0
        view.show(contextID: 0)
        helloSent = false
        // A helper that ended on its own with status 0 (or closed its socket) quit; any other end is a crash. A non-fatal
        // error it reported earlier does not make a clean quit a crash.
        let crashed = !exit.isClean || endedByCmux != nil
        set(.ended(reason: endedByCmux ?? exit.description, crashed: crashed))
    }
}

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
        /// Started, no picture yet.
        case starting
        case running
        /// Input has gone unacknowledged for ``hangTimeout``.
        case notResponding
        /// The helper ended: `crashed` when it did not end on its own cleanly.
        case ended(reason: String, crashed: Bool)
    }

    /// How long input may go unacknowledged before the pane says the helper is not responding.
    public static let hangTimeout: Duration = .seconds(3)
    /// How long a helper that was sent `quit` has before it is killed.
    public static let quitGrace: Duration = .seconds(2)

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

    private let launcher: any RemoteLayerHelperLaunching
    private var channel: RemoteLayerMainChannel?
    /// Bumped per start, so late callbacks of an earlier helper change nothing.
    private var generation = 0
    private var sentSeq: UInt64 = 0
    private var ackedSeq: UInt64 = 0
    private let clock: any Clock<Duration>
    private let hangTimer: DemandTimer
    /// The input sequence the armed hang check waits for (nil: none armed).
    @ObservationIgnored private var hangWaitsFor: UInt64?
    /// The running helper's end, which its exit watcher marks (pid 0: none).
    @ObservationIgnored private var ending: RemoteLayerHelperEnding?
    /// The helper was attached, not started: it has no process, so its socket closing is its end. Not `pid == 0`: a
    /// started helper's pid is 0 too once it is reaped, and the socket cmux closes then reports its close afterwards.
    @ObservationIgnored private var attached = false
    private var helloSent = false
    @ObservationIgnored private var launching: Task<Void, Never>?
    /// Screenshots waiting for the helper's picture (``picture(timeout:)``).
    @ObservationIgnored private let pictures: RemoteLayerPictureRequests
    /// Resizes in step with the running helper (``RemoteLayerPaneResizing``).
    @ObservationIgnored let resizing: RemoteLayerPaneResizing

    public init(source: RemoteLayerHelperSource?, restored: Bool = false,
                launcher: any RemoteLayerHelperLaunching,
                clock: any Clock<Duration> = ContinuousClock()) {
        self.source = source
        self.launcher = launcher
        self.clock = clock
        pictures = RemoteLayerPictureRequests(clock: clock)
        resizing = RemoteLayerPaneResizing(clock: clock)
        hangTimer = DemandTimer(owner: "remote-layer.hang-check", clock: clock)
        name = source?.displayName ?? RemoteLayerStrings.emptyTitle
        phase = source == nil ? .empty : (restored ? .paused : .starting)
        view = RemoteLayerPaneView(frame: .zero)
        view.session = self
        view.showPhase(phase, name: name)
        if source != nil, !restored { start() }
    }

    /// The tab's title.
    public var tabTitle: String { title ?? name }

    /// Starts the helper again (Reopen, Start), or `source` in place of the old one.
    public func start(_ newSource: RemoteLayerHelperSource? = nil) {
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
            do { result = .success(try await launcher.start(source)) } catch { result = .failure(error) }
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
            set(.ended(reason: "\(error)", crashed: true))
            return
        }
        pid = handle.pid
        attached = handle.pid == 0
        let peek = resizing.started()
        channel = RemoteLayerMainChannel(fd: handle.fd, label: "cmux.remote-layer.pane", peek: peek, onMessage: { [weak self] message in
            guard let self, self.generation == generation else { return }
            self.handle(message)
        }, onClose: { [weak self] reason in
            guard let self, self.generation == generation else { return }
            self.channelClosed(reason)
        })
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

    /// SIGSTOP / SIGCONT to the helper (the hang check without a helper that hangs on purpose).
    public func suspendForTesting(_ suspend: Bool) {
        if pid > 0 { Darwin.kill(pid, suspend ? SIGSTOP : SIGCONT) }
    }

    private func stop(reason: String?) {
        launching?.cancel()
        launching = nil
        cancelHangCheck()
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
        attached = false
        helloSent = false
        sentSeq = 0
        ackedSeq = 0
        contextID = 0
        view.show(contextID: 0)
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
    /// together with the helper's picture of it (``RemoteLayerPaneFences``).
    func sendGeometry(_ geometry: RemoteLayerMessage.Geometry, sizeChanged: Bool, deadline: UInt64? = nil, fenceSource: @autoclosure () -> (any RemoteLayerFenceSource)?) {
        pictures.forget()
        guard helloSent, let channel else { return sendHelloIfReady() }
        var geometry = geometry
        if sizeChanged, phase == .running, contextID != 0, let fence = resizing.fence(from: fenceSource(), deadline: deadline ?? DispatchTime.now().uptimeNanoseconds + 16_000_000) {
            geometry.fence = fence
            view.expectPicture(width: geometry.width, height: geometry.height, fence: fence)
        } else if sizeChanged { view.fenceReleased(nil) }
        channel.send(.geometry(geometry))
    }

    /// The first message, once the view knows its place and look.
    func sendHelloIfReady() {
        guard let channel, !helloSent, let hello = view.hello() else { return }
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
        if attached {
            // There is no process to wait for. A started helper's end is its exit (`helperEnded`), even when its
            // socket's close comes after it: a crash reaped first must not be recorded again as a clean disconnect
            // (2026-12-11: a helper that aborted showed the "quit" card).
            attached = false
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
        exits.append(exit.description)
        contextID = 0
        view.show(contextID: 0)
        helloSent = false
        // A helper that ended on its own with status 0 (or closed its socket) quit; any other end is a crash. A non-fatal
        // error it reported earlier does not make a clean quit a crash.
        let crashed = !exit.isClean || endedByCmux != nil
        set(.ended(reason: endedByCmux ?? exit.description, crashed: crashed))
    }

    /// State for `remoteLayer.state` (tests, the report).
    public var report: [String: Any] {
        let phaseText: String = switch phase {
        case .empty: "empty"
        case .paused: "paused"
        case .starting: "starting"
        case .running: "running"
        case .notResponding: "not_responding"
        case .ended(let reason, let crashed): (crashed ? "crashed: " : "ended: ") + reason
        }
        let state: [String: Any] = ["phase": phaseText, "name": name, "title": tabTitle, "pid": Int(pid), "context_id": Int(contextID),
                "shown_context_id": Int(view.contextID), "starts": starts, "exits": exits, "error": lastError ?? "",
                "sent_seq": Int(sentSeq), "acked_seq": Int(ackedSeq), "route": source?.route ?? "", "picture_pinned_top": view.pinsPictureTop,
                "text_accepts": view.textState.accepts, "marked": view.hasMarkedText(),
                "cursor": view.cursorName, "ax_nodes": view.accessibility.count, "focused": view.window?.firstResponder === view,
                "size": [view.bounds.width, view.bounds.height], "scale": view.window?.backingScaleFactor ?? 0,
                "dark": view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                "frames_seen": view.frameNudge.framesSeen, "frame_steps": view.frameNudge.steps]
        return state.merging(resizing.report) { mine, _ in mine }
    }
}

public import AppKit
public import CmuxRemoteLayerWire
import Dispatch

/// What the pane sends its helper.
extension RemoteLayerPaneSession {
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
        if case .mouse(let mouse) = message, mouse.kind == .down || mouse.kind == .up {
            RemoteLayerLatencyTrace(pane: contextID).mark("cmux.sent", seq: mouse.seq)
        }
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
        if case .focus(let focus) = message { reportVisibility(focused: focus.focused) }
    }

    /// Updates the helper-owned lifecycle state for this pane. Hidden panes
    /// stop frame and resize traffic in the helper SDK while they remain open.
    public func setSurfaceState(_ state: RemoteLayerMessage.SurfaceStateValue,
                                reason: RemoteLayerMessage.SurfaceStateReason? = nil) {
        guard let channel, let surfaceID else { return }
        let value = RemoteLayerMessage.SurfaceState(id: surfaceID, state: state, reason: reason)
        guard visibility != value else { return }
        visibility = value
        let wasHidden = surfaceHidden
        surfaceHidden = state == .hidden || state == .closed || state == .unknown
        channel.send(.surfaceState(value))
        if wasHidden != surfaceHidden { view.pauseDrawing(surfaceHidden) }
    }

    /// Sends the pane's new place and size. A new size of a running helper that takes fences goes with one, from
    /// `source` (the pane's window context), to draw by `deadline`: the window's frame with that size then shows
    /// together with the helper's picture of it (``RemoteLayerPaneFences``); not in a window's `liveResize`.
    func sendGeometry(_ geometry: RemoteLayerMessage.Geometry, sizeChanged: Bool, deadline: UInt64? = nil, liveResize: Bool = false, fenceSource: @autoclosure () -> (any RemoteLayerFenceSource)?) {
        pictures.forget()
        guard !surfaceHidden else { return }
        guard helloSent, let channel else { return sendHelloIfReady() }
        var geometry = geometry
        if sizeChanged, phase == .running, contextID != 0, let fence = resizing.fence(from: fenceSource(), deadline: deadline ?? DispatchTime.now().uptimeNanoseconds + 16_000_000, liveResize: liveResize) {
            geometry.fence = fence
            view.expectPicture(width: geometry.width, height: geometry.height, fence: fence)
        } else if sizeChanged { view.fenceReleased(nil) }
        channel.send(.geometry(geometry))
        firstPicture.sent(width: geometry.width, height: geometry.height)
    }

    /// The first message, once the view knows its place and look.
    func sendHelloIfReady() {
        guard let channel, !helloSent, var hello = view.hello() else { return }
        hello.cmux = access.hello
        hello.links = true
        // A session without a shared runtime is the compatibility path. Its
        // v1 hello lets old one-pane helpers negotiate down while v2 helpers
        // still answer with a supported ready version.
        if runtime == nil { hello.version = 1 }
        helloSent = channel.send(.hello(hello))
        firstPicture.sent(width: hello.geometry.width, height: hello.geometry.height)
        // A ping right away: a helper that never answers is not responding, even before any input.
        if helloSent {
            reportVisibility()
            if runtime != nil { channel.send(.activation(.init(active: hello.active))) }
            send { .ping(.init(seq: $0)) }
        }
    }

    /// The helper's view as an image, for a screenshot of the window (the window server leaves the hosted context out
    /// of a window's image): asked of the helper (``RemoteLayerMessage/SnapshotRequest``), which draws it itself. Nil
    /// when the pane shows no running helper, or the helper gives none within `timeout` (an older or busy helper).
    public func picture(timeout: Duration = .seconds(2)) async -> CGImage? {
        guard !surfaceHidden, phase == .running, let channel, helloSent else { return nil }
        return await pictures.request(timeout: timeout) { channel.send(.snapshot(.init(id: $0))) }
    }

    /// Offers the helper the pane as the place of its own elements in cmux's accessibility tree, each time it shows a
    /// new context (it started, or started again) and when the pane is in another window.
    func offerAccessibilityHost() {
        guard helloSent, contextID != 0, let host = view.accessibilityHost() else { return }
        channel?.send(.accessibilityHost(host))
    }

    /// An assistive app is about to read the helper's own elements, which cmux hears nothing of: a helper that hangs
    /// is found by this, and cmux's copy takes over (``RemoteLayerPaneView/ownElement``). One question at a time: while
    /// the helper owes an answer its hang check runs already.
    func checkAnswering() {
        guard ackedSeq >= sentSeq else { return }
        send { .ping(.init(seq: $0)) }
    }
}

public import AppKit
import CmuxRemoteLayerWire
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
        firstPicture.sent(width: geometry.width, height: geometry.height)
    }

    /// The first message, once the view knows its place and look.
    func sendHelloIfReady() {
        guard let channel, !helloSent, var hello = view.hello() else { return }
        hello.cmux = access.hello
        helloSent = channel.send(.hello(hello))
        firstPicture.sent(width: hello.geometry.width, height: hello.geometry.height)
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
}

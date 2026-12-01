#if os(iOS)
import CmuxDeviceHub
import CmuxMobileTransport
import CmuxScreenKit
import Foundation
import Testing
@testable import CmuxMobileScreenSharing

/// A screen that is not seen streams nothing (Leo, 2026-12-01, after 50 GB of cellular data:
/// "I know we regressed this so we need to be responsible for bringing it back"). In the
/// background the stream stops at once and the approved session waits, asking the hub nothing;
/// back in the foreground it streams again in the same view. Before, `MacScreenRdConnection`'s
/// `setVisible` did nothing and the viewer never heard the background, so the Mac kept sending
/// video until iOS suspended the app.
extension ScreenSharingViewerTests {
    @Test func aBackgroundedScreenStopsStreamingAndStreamsAgainOnReturn() async throws {
        let (service, ends) = makeService()
        let viewer = try #require(service.connect(to: mac(), scope: .full))
        viewer.requestAnswered(.success(HubSession(id: "h1", state: .approved, scope: .full)), scope: .full)
        service.route(.sessionTicket(ticket("h1", scope: .full)))
        let screen = try #require(viewer.screen)
        let calls = HiddenReattachCount()
        viewer.reattachSession = { _, id in
            calls.count += 1
            return self.ticket(id, scope: .full)
        }

        viewer.setAppActive(false)
        #expect(viewer.phase == .reconnecting(sessionID: "h1", scope: .full))
        #expect(viewer.pausedHidden)
        #expect(viewer.screen === screen, "the last picture stays for the return")
        if case .connecting = screen.phase {} else { Issue.record("the WebRTC connection is closed (prepareForReconnect)") }
        #expect(viewer.takeSignaling() == nil)
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(calls.count == 0, "hidden, the session asks the hub for no ticket")
        // A ticket that lands while hidden starts nothing.
        service.route(.sessionTicket(ticket("h1", scope: .full)))
        #expect(viewer.phase == .reconnecting(sessionID: "h1", scope: .full))

        let returnedAt = ContinuousClock.now
        viewer.setAppActive(true)
        #expect(!viewer.pausedHidden)
        for _ in 0 ..< 500 where viewer.phase != .streaming(sessionID: "h1", scope: .full) { await Task.yield() }
        #expect(viewer.phase == .streaming(sessionID: "h1", scope: .full))
        #expect(ContinuousClock.now - returnedAt < .seconds(2))
        #expect(calls.count == 1)
        #expect(viewer.screen === screen)
        #expect(ends.calls.isEmpty, "a background never ends the session")
        viewer.close(reason: .viewerDisconnected)
    }

    /// A `cmux.rd/1` screen: the model hides (its connection closes the link), the link's
    /// `hidden` close parks the session instead of reattaching, and the return opens it again.
    @Test func aBackgroundedRdScreenClosesItsLinkAndWaitsForTheReturn() async throws {
        let (service, ends) = makeService()
        service.demoDiscovery = .listed
        service.demoMacs = [mac()]
        service.open(deviceID: hostID, name: nil, scope: .view, display: "69733382")
        let viewer = try #require(service.viewer)
        viewer.requestAnswered(.success(HubSession(id: "r1", state: .pending, scope: .view)), scope: .view)
        service.route(.sessionTicket(ticket("r1", scope: .view)))
        let model = try #require(viewer.rdScreen)
        let calls = HiddenReattachCount()
        viewer.reattachSession = { _, id in
            calls.count += 1
            return self.ticket(id, scope: .view)
        }

        viewer.setAppActive(false)
        #expect(viewer.phase == .reconnecting(sessionID: "r1", scope: .view))
        #expect(viewer.rdScreen === model)
        // The link's own close, as MacScreenRdConnection reports it when hidden: no reattach.
        viewer.rdClosed(sessionID: "r1", code: MacScreenRdSink.hiddenCode, reason: "")
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(calls.count == 0)
        #expect(viewer.phase == .reconnecting(sessionID: "r1", scope: .view))

        viewer.setAppActive(true)
        for _ in 0 ..< 500 where viewer.phase != .streaming(sessionID: "r1", scope: .view) { await Task.yield() }
        #expect(viewer.phase == .streaming(sessionID: "r1", scope: .view))
        #expect(calls.count == 1)
        #expect(viewer.rdScreen === model, "the same view streams again")
        #expect(ends.calls.isEmpty)

        // Hidden by the view (not the app): the link's `hidden` close parks it too.
        viewer.rdClosed(sessionID: "r1", code: MacScreenRdSink.hiddenCode, reason: "")
        #expect(viewer.phase == .reconnecting(sessionID: "r1", scope: .view))
        #expect(viewer.pausedHidden)
        viewer.close(reason: .viewerDisconnected)
    }

    #if canImport(CmuxMobileLinkFFI)
    /// `setVisible(false)` closes the link and tells the sink `hidden`, once; `true` does nothing
    /// (the model opens a new connection).
    @Test func anRdConnectionHiddenClosesItsLinkAndSaysHidden() throws {
        let connection = try MacScreenRdConnection(control: false, signaling: OpenSignaling(), sessionID: "s", displayID: nil)
        let sink = HiddenRecordingSink()
        connection.start(sink: sink)
        connection.setVisible(true)
        #expect(sink.closes.isEmpty)
        connection.setVisible(false)
        connection.setVisible(false)
        #expect(sink.closes == [MacScreenRdSink.hiddenCode])
    }
    #endif
}

/// Signaling whose socket stays open (FakeSignaling's ends at once, which closes the connection).
final class OpenSignaling: ScreenSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [AsyncThrowingStream<ScreenSignal, any Error>.Continuation] = []
    func messages() -> AsyncThrowingStream<ScreenSignal, any Error> {
        AsyncThrowingStream { continuation in lock.withLock { held.append(continuation) } }
    }
    func send(_: ScreenSignal) async throws {}
    func iceServers() async throws -> [ICEServerConfig] { [] }
    func close() { for c in lock.withLock({ held }) { c.finish() } }
    var endsSessionOnClose: Bool { true }
}

@MainActor final class HiddenReattachCount {
    var count = 0
}

final class HiddenRecordingSink: BrowserStreamSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var closes: [String] { lock.withLock { recorded } }
    func browserFrame(_: BrowserStreamFrame) {}
    func browserMessage(_: Data) {}
    func browserClosed(code: String, reason _: String) { lock.withLock { recorded.append(code) } }
}
#endif

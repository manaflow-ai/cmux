import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A multiplexed session channel is one session's filtered view of the host's
/// shared control stream. Most events carry a pane or window id and are fanned
/// out only to the session that owns them. Reconnect readiness carries neither:
/// it fires once per shared stream after reconnect attach drainage, and every
/// session's mirror listens for it to schedule its post-reconnect force-resize.
/// A channel that drops it leaves every mirror on the host at its pre-reconnect
/// size until some unrelated event repaints it.
@MainActor
@Suite struct RemoteTmuxSessionChannelTests {
    @Test func channelFansReconnectReadyToItsObservers() {
        let source = ReconnectFanOutFakeSource()
        let channel = RemoteTmuxSessionChannel(
            underlying: source, sessionName: "alpha", sessionId: 1, windowIds: [10]
        )

        var readyCount = 0
        _ = channel.addObserver(RemoteTmuxSessionObservers(
            onPaneOutput: nil, onPaneSeed: nil, onPaneCwd: nil, onPaneReflow: nil, onPaneTitleChanged: nil,
            onActivePaneChanged: nil, onSessionChanged: nil, onPaneAgent: nil, onTopologyChanged: nil,
            onReconnectReady: { readyCount += 1 }, onExit: nil,
            onConnectionStateChanged: nil, onAuthRequired: nil
        ))

        source.fireReconnectReady()
        #expect(
            readyCount == 1,
            "the shared stream's reconnect-ready must reach the channel's observers"
        )

        channel.detach()
        source.fireReconnectReady()
        #expect(readyCount == 1, "a detached channel forwards nothing")
    }

    /// The mirror identity (issue #833) belongs in the channel's REAL session. The
    /// shared stream's own push targets the hidden view session, so a channel that
    /// forwarded to it would publish every session's identity into the wrong place.
    @Test func channelPublishesMirrorIdentityToItsOwnSessionAndAgainAfterReconnect() {
        let source = ReconnectFanOutFakeSource()
        let channel = RemoteTmuxSessionChannel(
            underlying: source, sessionName: "alpha", sessionId: 7, windowIds: [10]
        )
        let expected = RemoteTmuxControlConnection.mirrorEnvironmentCommands(
            target: "$7",
            pairs: [
                RemoteTmuxControlConnection.mirrorMarkerEnvironmentKey: "1",
                "CMUX_WORKSPACE_ID": "workspace-1",
            ]
        )
        #expect(expected.count == 2)

        channel.setMirrorEnvironment(["CMUX_WORKSPACE_ID": "workspace-1"])
        let identityCommands = source.sentCommands.filter { $0.hasPrefix("set-environment ") }
        #expect(identityCommands == expected, "setting the identity on a connected stream publishes it")

        source.sentCommands.removeAll()
        source.fireReconnectReady()
        #expect(source.sentCommands.filter { $0.hasPrefix("set-environment ") } == expected,
                "a reconnect republishes the identity")

        channel.detach()
        source.sentCommands.removeAll()
        source.fireReconnectReady()
        #expect(source.sentCommands.isEmpty, "a detached channel publishes nothing")
    }

    @Test func channelScopesPaneAgentStatusToItsSession() {
        let source = ReconnectFanOutFakeSource()
        source.windowsByID[10] = RemoteTmuxWindow(
            id: 10, width: 80, height: 24,
            layout: RemoteTmuxLayoutNode(
                width: 80, height: 24, x: 0, y: 0, content: .pane(7)
            )
        )
        let channel = RemoteTmuxSessionChannel(
            underlying: source, sessionName: "alpha", sessionId: 1, windowIds: [10]
        )
        var received: [(Int, String)] = []
        _ = channel.addObserver(RemoteTmuxSessionObservers(
            onPaneOutput: nil, onPaneSeed: nil, onPaneCwd: nil, onPaneReflow: nil,
            onPaneTitleChanged: nil, onActivePaneChanged: nil, onSessionChanged: nil,
            onPaneAgent: { received.append(($0, $1)) }, onTopologyChanged: nil,
            onReconnectReady: nil, onExit: nil, onConnectionStateChanged: nil,
            onAuthRequired: nil
        ))

        source.firePaneAgent(7, #"{"agent":"codex","state":"working"}"#)
        source.firePaneAgent(8, #"{"agent":"claude","state":"working"}"#)
        #expect(received.count == 1)
        #expect(received.first?.0 == 7)
        #expect(RemoteTmuxAgentStatus.parse(received.first?.1 ?? "")?.agent.rawValue == "codex")
    }

    /// A mirror rebuild reads one window and its panes at a time through these lookups;
    /// they must answer exactly what the channel's filtered maps answer, so a window or
    /// pane of another session on the shared stream stays invisible.
    @Test func pointLookupsAnswerWhatTheFilteredMapsAnswer() {
        let source = ReconnectFanOutFakeSource()
        for (windowId, paneId) in [(10, 7), (20, 8)] {
            source.windowsByID[windowId] = RemoteTmuxWindow(
                id: windowId, width: 80, height: 24,
                layout: RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(paneId))
            )
            source.activePaneByWindow[windowId] = paneId
            source.paneHeaderLabels[paneId] = "label \(paneId)"
            source.windowTitleRowPlacements[windowId] = .top
        }
        let channel = RemoteTmuxSessionChannel(
            underlying: source, sessionName: "alpha", sessionId: 1, windowIds: [10]
        )
        for windowId in [10, 20, 30] {
            #expect(channel.window(id: windowId) == channel.windowsByID[windowId])
            #expect(channel.activePane(windowId: windowId) == channel.activePaneByWindow[windowId])
            #expect(channel.titleRowPlacement(windowId: windowId) == channel.windowTitleRowPlacements[windowId])
        }
        for paneId in [7, 8, 9] {
            #expect(channel.paneHeaderLabel(paneId: paneId) == channel.paneHeaderLabels[paneId])
            #expect(channel.paneTitleMetadata(paneId: paneId) == channel.paneTitleMetadataByPane[paneId])
        }
        #expect(channel.window(id: 10) != nil)
        #expect(channel.window(id: 20) == nil)
        #expect(channel.paneHeaderLabel(paneId: 8) == nil)
    }
}

/// Inert `RemoteTmuxSessionSource` that only records observers, so a test can
/// fire shared-stream events and watch what the channel forwards.
@MainActor
private final class ReconnectFanOutFakeSource: RemoteTmuxSessionSource {
    var connectionState: RemoteTmuxConnectionState = .connected
    var exited = false
    var sessionId: Int? = 1
    var windowsByID: [Int: RemoteTmuxWindow] = [:]
    var windowOrder: [Int] = []
    var activePaneByWindow: [Int: Int] = [:]
    var paneForegroundStates: [Int: RemoteTmuxPaneForegroundState] = [:]
    var paneAgentStatuses: [Int: RemoteTmuxAgentStatus] = [:]
    var paneIDsRetainedUntilWindowList: Set<Int> = []
    var pendingLayouts: [Int: RemoteTmuxPendingLayout] = [:]
    var publishedWindowIdByPane: [Int: Int] = [:]
    var paneHeaderLabels: [Int: String] = [:]
    var paneTitleMetadataByPane: [Int: RemoteTmuxPaneTitleMetadata] = [:]
    var windowTitleRowPlacements: [Int: RemoteTmuxPaneTitleRowPlacement] = [:]
    var lastWindowSizes: [Int: (Int, Int)] = [:]
    func hasPendingLayout(windowId: Int) -> Bool { false }

    private var observers: [UUID: RemoteTmuxSessionObservers] = [:]
    func addObserver(_ observers: RemoteTmuxSessionObservers) -> UUID {
        let token = UUID()
        self.observers[token] = observers
        return token
    }
    func removeObserver(_ token: UUID) { observers[token] = nil }
    func fireReconnectReady() {
        for o in Array(observers.values) { o.onReconnectReady?() }
    }
    func firePaneAgent(_ paneId: Int, _ rawValue: String) {
        for o in Array(observers.values) { o.onPaneAgent?(paneId, rawValue) }
    }

    func releaseMirror() {}
    func endSession(kill: Bool) {}
    var sentCommands: [String] = []
    @discardableResult func send(_ command: String) -> Bool {
        sentCommands.append(command)
        return true
    }
    @discardableResult func sendTracked(_ command: String, completion: @escaping (Bool) -> Void) -> Bool {
        completion(true)
        return true
    }
    @discardableResult func repaintPaneVisibleScreen(paneId: Int) -> UUID? { nil }
    func retainWindowSizeClaims(for liveWindowIDs: Set<Int>) {}
    func removeWindowSizeClaim(windowId: Int) {}
    @discardableResult func sendNewWindow(_ command: String, completion: @escaping (Int?) -> Void) -> Bool {
        completion(nil)
        return true
    }
    @discardableResult func sendNewPane(_ command: String, completion: @escaping (Int?) -> Void) -> Bool {
        completion(nil)
        return true
    }
    @discardableResult func sendWindowReorder(_ commands: [String], verification: ((Bool) -> Void)?) -> Bool {
        verification?(true)
        return true
    }
    @discardableResult func sendKeys(paneId: Int, data: Data) -> Bool { true }
    @discardableResult func sendKey(paneId: Int, key: RemoteTmuxKeyName) -> Bool { true }
    func beginReconnecting(preservingBackoff: Bool) {}
    func resumeAfterInteractiveAuth() {}
    @discardableResult func seedPane(paneId: Int, clearScrollback: Bool) -> UUID? { nil }
    func unsubscribePanePath(paneId: Int) {}
    func unsubscribePaneReflow(paneId: Int) {}
    func unsubscribePaneHeader(paneId: Int) {}
    func unsubscribePaneAgent(paneId: Int) {}
    func setPaneColors(_ colors: RemoteTmuxPaneColors, paneId: Int) {}
    func removePaneColors(paneId: Int) {}
    func setWindowSize(windowId: Int, columns: Int, rows: Int) {}
    func setSessionName(_ name: String) {}
    func applyWindowReorder(_ reordered: [Int]) {}
    func queryWindowActivity(windowId: Int, completion: @escaping ([Int: RemoteTmuxPaneForegroundState]?) -> Void) {
        completion(nil)
    }
    func queryPaneActivity(paneId: Int, completion: @escaping ([Int: RemoteTmuxPaneForegroundState]?) -> Void) {
        completion(nil)
    }
    @discardableResult func pastePane(paneId: Int, text: String) -> Bool { true }
    func record(_ event: String) {}
    func setMirrorEnvironment(_ pairs: [String: String]) {}
}

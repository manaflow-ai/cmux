import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Sidebar hover prefetch (`SidebarBridge.onHoverTab`) must still warm a hovered local chat when
/// the focused pane is remote, still connecting, parked behind a top page (Home / Settings / Apps),
/// or absent (empty workspace), must filter idle pages for connected/awake readers and thaw a
/// frozen reader before forwarding, and must cancel the prior reader when the active reader changes
/// or hover clears.
@Suite(.serialized)
@MainActor
struct AgentPaneHoverDispatcherTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func makeView(
        clientReady: Bool = false,
        remote: Bool = false,
        frozen: Bool = false,
        onThaw: (@MainActor () -> Void)? = nil,
        scripts: @escaping (String) -> Void = { _ in }
    ) async throws -> AgentPaneView {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: NoHost())
        model.remoteChat = remote
        let view = try #require(AgentPaneView(model: model, source: .bundled(URL(filePath: "/dev/null"))))
        view.evaluateScript = scripts
        if clientReady {
            _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.clientReady", "params": ["ready": true]]))
            try #require(view.model.clientReady)
        }
        if frozen {
            model.transport.beforePageWork = { [weak model] in
                model?.transport.beforePageWork = nil
                onThaw?()
            }
            try #require(view.pageIsFrozen)
        }
        return view
    }

    private static func prefetches(_ scripts: [String]) -> [String] {
        scripts.filter { $0.contains("chat.prefetch") }
    }

    @Test func connectedLocalShownWinsHotPathWithoutScanningIdle() async throws {
        let shown = try await Self.makeView(clientReady: true)
        let spare = try await Self.makeView(clientReady: true)
        var idleCalls = 0
        let picked = AgentPaneHoverDispatcher.reader(shown: shown, spares: [spare], idle: { _ in idleCalls += 1; return nil })
        #expect(picked === shown)
        #expect(idleCalls == 0, "hot path with connected local shown should not scan idle pages")
    }

    @Test func remoteShownFallsBackToConnectedLocalSpareAndNeverReturnsRemote() async throws {
        let remote = try await Self.makeView(clientReady: true, remote: true)
        let spare = try await Self.makeView(clientReady: true)
        let picked = AgentPaneHoverDispatcher.reader(shown: remote, spares: [spare])
        #expect(picked === spare, "remote focused chat must fall back to a connected local spare")

        let none = AgentPaneHoverDispatcher.reader(shown: remote, spares: [remote], idle: { _ in remote }, fallback: remote)
        #expect(none == nil, "remote views must never be chosen for local sidebar hover prefetch")
    }

    @Test func unconnectedShownAndWarmingSpareFallBackToConnectedSpareOrFilteredIdlePage() async throws {
        let loadingShown = try await Self.makeView(clientReady: false)
        let warmingSpare = try await Self.makeView(clientReady: false)
        let connectedSpare = try await Self.makeView(clientReady: true)
        let unconnectedIdle = try await Self.makeView(clientReady: false)
        let connectedIdle = try await Self.makeView(clientReady: true)

        var idleCalls = 0
        let fromSpares = AgentPaneHoverDispatcher.reader(
            shown: loadingShown,
            spares: [warmingSpare, connectedSpare],
            idle: { match in idleCalls += 1; return [unconnectedIdle, connectedIdle].first(where: match) }
        )
        #expect(fromSpares === connectedSpare, "should skip unconnected shown and warming spares.first")
        #expect(idleCalls == 0, "connected spare should avoid scanning idle pages")

        // Even when an unconnected idle page appears first in the store, the predicate finds the connected idle page.
        let fromIdle = AgentPaneHoverDispatcher.reader(
            shown: loadingShown,
            spares: [warmingSpare],
            idle: { match in idleCalls += 1; return [unconnectedIdle, connectedIdle].first(where: match) }
        )
        #expect(fromIdle === connectedIdle, "idle predicate must find connected idle page past an unconnected one")
        #expect(idleCalls == 1)
    }

    @Test func frozenIdleReaderPrefersAwakeConnectedPeerAndThawsBeforeForwarding() async throws {
        var events: [String] = []
        let frozenIdle = try await Self.makeView(
            clientReady: true,
            frozen: true,
            onThaw: { events.append("thaw") },
            scripts: { if $0.contains("chat.prefetch") { events.append("prefetch:\($0)") } }
        )
        let awakeIdle = try await Self.makeView(clientReady: true)

        // When both frozen and awake connected idle pages exist, the awake one wins without thawing.
        let pickedAwake = AgentPaneHoverDispatcher.reader(
            shown: nil,
            spares: [],
            idle: { match in [frozenIdle, awakeIdle].first(where: match) }
        )
        #expect(pickedAwake === awakeIdle)
        #expect(frozenIdle.pageIsFrozen, "must not thaw a frozen page when an awake connected reader exists")

        // When only a frozen connected idle page exists, forwarding thaws it BEFORE evaluating chat.prefetch.
        let dispatcher = AgentPaneHoverDispatcher()
        let chosen = dispatcher.forward(
            "s-cold",
            shown: nil,
            spares: [],
            idle: { match in [frozenIdle].first(where: match) }
        )
        #expect(chosen === frozenIdle)
        #expect(!frozenIdle.pageIsFrozen, "frozen idle reader must be thawed so its hover dwell timer can run")
        try #require(events.count == 2, "expected thaw then prefetch, got: \(events)")
        #expect(events[0] == "thaw")
        #expect(events[1].contains("\"sessionId\":\"s-cold\""))
    }

    @Test func topPagePrefersConnectedSpareOverParkedWorkspaceFallback() async throws {
        let spare = try await Self.makeView(clientReady: true)
        let parked = try await Self.makeView(clientReady: true)

        let withSpare = AgentPaneHoverDispatcher.reader(shown: nil, spares: [spare], fallback: parked)
        #expect(withSpare === spare, "on Home/Settings, the parked spare (which click adopts) should read ahead")

        let withoutSpare = AgentPaneHoverDispatcher.reader(shown: nil, spares: [], fallback: parked)
        #expect(withoutSpare === parked, "when no spare/idle page is ready, parked local workspace still warms tail cache")
    }

    @Test func switchingReaderCancelsPreviousReadersHoverDwell() async throws {
        var scriptsA: [String] = []
        var scriptsB: [String] = []
        let readerA = try await Self.makeView(clientReady: true, scripts: { scriptsA.append($0) })
        let readerB = try await Self.makeView(clientReady: true, scripts: { scriptsB.append($0) })
        let dispatcher = AgentPaneHoverDispatcher()

        let first = dispatcher.forward("s-1", shown: readerA, spares: [readerB])
        #expect(first === readerA)
        #expect(Self.prefetches(scriptsA).count == 1)
        #expect(Self.prefetches(scriptsA)[0].contains("\"sessionId\":\"s-1\""))

        // Same reader for next hover: replaces directly without a redundant cancel script.
        let same = dispatcher.forward("s-2", shown: readerA, spares: [readerB])
        #expect(same === readerA)
        #expect(Self.prefetches(scriptsA).count == 2)
        #expect(Self.prefetches(scriptsA)[1].contains("\"sessionId\":\"s-2\""))

        // Active reader switches to readerB: readerA receives a cancel before readerB reads s-3.
        let switched = dispatcher.forward("s-3", shown: readerB, spares: [])
        #expect(switched === readerB)
        let aAfterSwitch = Self.prefetches(scriptsA)
        try #require(aAfterSwitch.count == 3, "previous reader must be cancelled on reader switch")
        #expect(!aAfterSwitch[2].contains("sessionId"), "cancel must omit sessionId: \(scriptsA)")
        #expect(Self.prefetches(scriptsB).count == 1)
        #expect(Self.prefetches(scriptsB)[0].contains("\"sessionId\":\"s-3\""))
    }

    @Test func clearingHoverCancelsLastReaderEvenWithNoCurrentReaderAndIsIdleNoOp() async throws {
        var spareScripts: [String] = []
        let spare = try await Self.makeView(clientReady: true, scripts: { spareScripts.append($0) })
        let dispatcher = AgentPaneHoverDispatcher()

        // Nil before any hover: zero evaluateScript IPCs.
        #expect(dispatcher.forward(nil, shown: spare, spares: []) == nil)
        #expect(Self.prefetches(spareScripts).isEmpty, "clearing with no active hover must send no IPC")

        // Hover forwarded to spare, then spare leaves pool and hover clears.
        #expect(dispatcher.forward("s-1", shown: nil, spares: [spare]) === spare)
        #expect(Self.prefetches(spareScripts).count == 1)

        #expect(dispatcher.forward(nil, shown: nil, spares: []) == nil)
        let cleared = Self.prefetches(spareScripts)
        try #require(cleared.count == 2, "must cancel lastReader even when no reader currently exists")
        #expect(!cleared[1].contains("sessionId"))

        // Second nil is a no-op.
        #expect(dispatcher.forward(nil, shown: spare, spares: []) == nil)
        #expect(Self.prefetches(spareScripts).count == 2)
    }

    @Test func unconnectedLocalFallbackWorksWhenNothingIsConnectedYet() async throws {
        let localShown = try await Self.makeView(clientReady: false)
        let localSpare = try await Self.makeView(clientReady: false)
        let localIdle = try await Self.makeView(clientReady: false)
        let remote = try await Self.makeView(clientReady: false, remote: true)

        #expect(AgentPaneHoverDispatcher.reader(shown: localShown, spares: [localSpare]) === localShown)
        #expect(AgentPaneHoverDispatcher.reader(shown: remote, spares: [localSpare]) === localSpare)
        #expect(AgentPaneHoverDispatcher.reader(shown: remote, spares: [remote], idle: { match in [localIdle].first(where: match) }) === localIdle)
    }
}

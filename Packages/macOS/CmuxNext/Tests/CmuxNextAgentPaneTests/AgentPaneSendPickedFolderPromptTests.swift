import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Send on the New Tab page with a project picked (a fresh workspace, whose own folder is `~`):
/// the page asks the host to use the folder (`workspace.useFolder`) in the same turn as the Send,
/// then starts the chat there and sends its first prompt. The pick spent the Send's only gesture to
/// make the folder a root, so the start carried none and the first prompt came back
/// `transport.gesture_required`: "Not sent. Press Retry to send it." The gesture a pick spends now
/// goes on to the chat's start and first prompt, as a start's own gesture does. A prompt needs no
/// gesture at all now (Leo, 2026-11-17, on "Not sent: it needs your own key press or click.": "go
/// remove this").
@Suite(.serialized)
@MainActor
struct AgentPaneSendPickedFolderPromptTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    final class Clock { var now: TimeInterval = 1000 }

    struct Pane {
        let server: AcpmuxStandInServer
        let model: AgentPaneModel
        let inbox: AgentPaneRelayedAllowTests.PageInbox
        let clock: Clock
        let folder: String
        /// A folder that is already a root of the pane: a chat the page starts there needs no pick.
        let root: String
        let base: URL
        let id: Int
    }

    private func status(_ reply: [String: Any]) -> String? { (reply["value"] as? [String: Any])?["status"] as? String }

    private func start(_ pane: Pane, id: Int, in cwd: String? = nil) async -> AgentPaneTransportError? {
        let frame = #"{"jsonrpc":"2.0","id":\#(id),"method":"session/new","params":{"cwd":"\#(cwd ?? pane.folder)","mcpServers":[]}}"#
        let error = await pane.model.transport.send(connection: pane.id, frames: [frame])
        if error == nil { _ = await pane.inbox.frame(containing: #""id":\#(id)"#) }
        return error
    }

    private func prompt(_ pane: Pane, id: Int) async -> AgentPaneTransportError? {
        let frame = #"{"jsonrpc":"2.0","id":\#(id),"method":"session/prompt","params":{"sessionId":"s-new","prompt":[{"type":"text","text":"Why did my workspace names reset?"}],"_meta":{"acpmux":{"promptId":"p-\#(id)"}}}}"#
        return await pane.model.transport.send(connection: pane.id, frames: [frame])
    }

    @Test func theFirstPromptOfAChatStartedInAFolderTheSendPickedGoesOut() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        // The person's Enter on the New Tab page: the page asks to use the picked project first.
        pane.model.transport.gestures.record()
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "ok")
        #expect(pane.model.transport.addedRoots == [pane.folder])
        #expect(await pane.server.wait { peers in peers.first?.frames.contains { $0.contains("acp.trust.set") && $0.contains(pane.folder) } == true })
        #expect(await start(pane, id: 1) == nil)
        #expect(await prompt(pane, id: 2) == nil, "the pick spent the Send's gesture: the first prompt is Not sent")

        // A second prompt with no new gesture goes too: a send needs none.
        #expect(await prompt(pane, id: 3) == nil)
    }

    /// The Cloud too-big card's repository or browsed folder (#40957): the click picks the folder, which spends its
    /// gesture to make it a root, and the Cloud start sent from the pick's acceptance takes the pick's credit; without it
    /// the start's first send came back `transport.gesture_required`. Still one start per click.
    @Test func aCloudStartSentFromAFolderPickTakesThePicksGesture() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        pane.model.transport.gestures.record(click: true)
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "ok")
        #expect(!pane.model.transport.gestures.isAvailable, "the test needs the pick to have spent the click")
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "cloud.startChat", "params": ["key": "send-1"]] as [String: Any],
        ]))
        #expect(pane.model.transport.reserveGesture(intent) != nil, "the pick's click gave the Cloud start no ticket")
        #expect(pane.model.transport.reserveGesture(intent) == nil, "one click gave two Cloud starts")
    }

    /// The pick leaves one credit, which a Cloud start with no ticket takes in its hand-off (AgentPaneHandOff.held), once.
    @Test func aCloudStartWithNoTicketTakesThePicksCreditOnce() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        pane.model.transport.gestures.record(click: true)
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "ok")
        let transport = pane.model.transport
        #expect(transport.pickCredit.take(connection: transport.current, now: transport.gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == true)
        #expect(transport.pickCredit.take(connection: transport.current, now: transport.gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == nil)
    }

    /// Pick a folder… in the too-big card: the Open panel stayed open past the gesture's lifetime, so the click that
    /// opened it is stale; the panel's Open still authorizes the Cloud start sent from the pick, once.
    @Test func aCloudStartAfterALongOpenPanelTakesThePanelsOpen() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        pane.model.transport.gestures.record(click: true)
        pane.clock.now += AgentPaneUserGestures.lifetime * 4 // the person browses for a while
        _ = await pane.model.transport.pick(pane.folder)
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "ok")
        let intent = try #require(AgentPaneGestureIntent(gestureParams: [
            "intent": ["method": "cloud.startChat", "params": ["key": "send-long"]] as [String: Any],
        ]))
        #expect(pane.model.transport.reserveGesture(intent) != nil, "the panel's Open gave the Cloud start no ticket")
        #expect(pane.model.transport.reserveGesture(intent) == nil, "one Open gave two Cloud starts")
    }

    /// Use Home Folder: the click on the question's answer is the gesture, and the held Send then
    /// starts the chat there; its first prompt goes with that click.
    @Test func theFirstPromptAfterUseHomeFolderGoesOut() async throws {
        let pane = try await pane(home: true)
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        pane.model.transport.gestures.record()
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "confirm")
        pane.model.transport.gestures.record(click: true) // Use Home Folder
        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: true))) == "ok")
        #expect(await start(pane, id: 1) == nil)
        #expect(await prompt(pane, id: 2) == nil, "the answer spent the click: the first prompt is Not sent")
    }

    /// A pick with no person behind it (page script) still grants nothing and carries nothing.
    @Test func aPickWithoutThePersonCarriesNothing() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        #expect(status(await pane.model.respond(to: .useFolder(pane.folder, confirm: false))) == "ok")
        #expect(pane.model.transport.addedRoots.isEmpty)
        // The page then starts a chat by itself in a folder that is already a root: its first
        // prompt goes, as every send does now, and the pick still trusted nothing.
        #expect(await start(pane, id: 1, in: pane.root) == nil)
        #expect(await prompt(pane, id: 2) == nil)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true)
    }

    @Test func aNativeFolderOpenRecordsTrustWithoutGrantingHomeOrAncestorPaths() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }

        #expect(await pane.model.transport.pick(pane.folder) == pane.folder)
        #expect(await pane.server.wait { peers in peers.first?.frames.contains { $0.contains("acp.trust.set") && $0.contains(pane.folder) } == true })

        let home = pane.model.transport.homeFolder!
        #expect(await pane.model.transport.pick(home) == home)
        #expect(pane.server.peers.first?.frames.filter { $0.contains("acp.trust.set") }.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aPreOpenFolderPickIsAcknowledgedBeforeTheQueuedChatStarts() async throws {
        let pane = try await pane(connected: false)
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        #expect(await pane.model.transport.pick(pane.folder) == pane.folder)
        try await startAfterDeferredTrust(pane)
    }

    @Test(.timeLimit(.minutes(1))) func aFolderPickedAfterCloseSurvivesReconnect() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.model.transport.close(connection: pane.id)
        // The native picker completes even though the old connection still has request ids.
        #expect(await pane.model.transport.pick(pane.folder) == pane.folder)
        try await startAfterDeferredTrust(pane)
    }

    @Test func persistedTrustKeepsDaemonBoundariesAndReadsTheOldJournal() async throws {
        let pane = try await pane(connected: false)
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        let url = pane.base.appendingPathComponent("legacy.json"), folder = pane.folder
        let result = try await Task.detached {
            try Data(#"{"version":1,"entries":[]}"#.utf8).write(to: url)
            let journal = AgentPanePromptJournal(url: url)
            let first = journal.recordPendingTrust(daemon: "one", folder: folder)
            let second = journal.recordPendingTrust(daemon: "two", folder: folder)
            journal.clearPendingTrust(daemon: "one", folder: folder)
            let restored = AgentPanePromptJournal(url: url)
            return (first && second, restored.pendingTrustFolders(daemon: "one"), restored.pendingTrustFolders(daemon: "two"))
        }.value
        #expect(result.0)
        #expect(result.1.isEmpty)
        #expect(result.2 == [folder])
    }

    @Test func choosingAFolderNativelyRecordsTrustAfterThePanelConsumesItsGesture() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.model.onChooseFolder = { .chosen(pane.folder) }
        pane.model.transport.gestures.record(click: true)
        _ = await pane.model.respond(to: .chooseFolder)
        #expect(await pane.server.wait { $0.first?.frames.contains { $0.contains("acp.trust.set") && $0.contains(pane.folder) } == true })
        #expect(await start(pane, id: 1) == nil)
        #expect(await prompt(pane, id: 2) == nil)
    }

    @Test func theNativeChooserCanonicalizesHomeBeforeGrantingTrust() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        let alias = pane.base.appendingPathComponent("home-link").path
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: pane.folder)
        pane.model.transport.homeFolder = pane.folder
        pane.model.onChooseFolder = { .chosen(alias) }
        pane.model.transport.gestures.record(click: true)
        _ = await pane.model.respond(to: .chooseFolder)
        #expect(pane.model.transport.addedRoots.isEmpty)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("acp.trust.set") } != true)
    }

    @Test func pickingAnExistingRootCarriesTheSendGesture() async throws {
        let pane = try await pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(at: pane.base) }
        pane.model.transport.gestures.record()
        #expect(status(await pane.model.respond(to: .useFolder(pane.root, confirm: false))) == "ok")
        #expect(await start(pane, id: 1, in: pane.root) == nil)
        #expect(await prompt(pane, id: 2) == nil)
    }
}

#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Mac's host refuses the workspace list's `daemon` channel while the link stays up (Aziz's Mac,
/// 2026-11-18 to 12-07: hundreds of `code="unpaired"` and some `code="unavailable"` refusals). Before, the header
/// said "Connected", the toolbar "Online", the rows stayed dimmed for good, and nothing said why or tried again.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct WorkspacesRefusedChannelTests {
    let lost = WorkspacesChannelLostTests()

    /// The Mac's side ends the list's channel while the link stays up, so the next bind asks the host for a new one.
    func loseTheList(_ rig: WorkspacesChannelLostTests.Rig) async throws {
        rig.dialer.closeDaemonChannels()
        try await lost.eventually("the list's channel lost") { rig.session.workspaces.daemon == nil && rig.phase != .live }
    }

    /// `unpaired`: said at once as needing pairing (no six silent tries), in the header and the status line in place
    /// of "Connected" / "Online"; Retry pairs again instead of opening the same refused channel.
    @Test func anUnpairedRefusalSaysPairAgainNotOnline() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        rig.dialer.refusalCode = "unpaired"
        rig.dialer.refusesDaemon = true
        try await loseTheList(rig)
        rig.live.retry(macID: "m1")
        try await lost.eventually("the refusal said") { rig.store.workspacesRefusalNow("m1") == .needsPairing }
        #expect(rig.store.macConnection["m1"] == .connected, "the link itself is up")
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.needsPairing.statusLine)
        #expect(rig.store.macLinkStatus["m1"] != "Connected")
        let line = rig.store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online")
        #expect(line.text == "Online · \(MacWorkspacesRefusal.needsPairing.statusLine)")
        #expect(line.dot == .failed)
        #expect(rig.session.workspacesRebind == nil, "no tries: only pairing again helps")
        #expect(rig.session.workspacesRefusalRetry == nil)

        // Paired again: the list binds, and the refusal is over.
        rig.dialer.refusesDaemon = false
        rig.live.retry(macID: "m1")
        try await lost.eventually("the list after pairing again") { rig.phase == .live }
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.store.macWorkspacesRefusal["m1"] == nil)
        #expect(rig.store.macLinkStatus["m1"] == "Connected")
    }

    /// `unavailable`: said as cmux on the Mac not answering (not "Online"), and the list binds again by itself with
    /// backoff, past the bounded rebind's six tries, until the Mac's host takes the channel.
    @Test func anUnavailableRefusalKeepsTryingAndRecovers() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        rig.dialer.refusalCode = "unavailable"
        rig.dialer.refusesDaemon = true
        try await loseTheList(rig)
        rig.live.retry(macID: "m1")
        try await lost.eventually("the refusal said") { rig.store.workspacesRefusalNow("m1") == .notAnswering }
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.notAnswering.statusLine)
        #expect(rig.store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online").text
            == "Online · \(MacWorkspacesRefusal.notAnswering.statusLine)")

        // Well past the bounded rebind (about 30 s): it keeps opening the channel, with backoff.
        let opened = rig.dialer.daemonOpens
        try await lost.pass(rig, through: [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(30)])
        #expect(rig.dialer.daemonOpens >= opened + 5, "binds again with backoff: \(rig.dialer.daemonOpens - opened)")
        #expect(rig.session.workspacesRefusalRetry != nil, "never gives up while the link is up")

        // cmux on the Mac is back: the next try binds, and the words go.
        rig.dialer.refusesDaemon = false
        try await lost.pass(rig, through: [.seconds(30)])
        try await lost.eventually("the list once cmux answers") { rig.phase == .live }
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
        #expect(rig.store.macLinkStatus["m1"] == "Connected")
    }

    /// The words show only while the link is up and the list is not live.
    @Test func aRefusalIsNotSaidOverALiveList() {
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        store.tracksMacData = true
        store.macConnection["m1"] = .connected
        store.setWorkspacesRefusal(.needsPairing, macID: "m1")
        store.handleMacData(.received(count: 3), macID: "m1")
        #expect(store.workspacesRefusalNow("m1") == nil)
        store.handleMacData(.disconnected(at: Date()), macID: "m1")
        #expect(store.workspacesRefusalNow("m1") == .needsPairing)
        store.macConnection["m1"] = .connecting
        #expect(store.workspacesRefusalNow("m1") == nil)
    }

    @Test func refusalCodes() {
        #expect(MacWorkspacesRefusal(code: "unpaired") == .needsPairing)
        #expect(MacWorkspacesRefusal(code: "unavailable") == .notAnswering)
        #expect(MacWorkspacesRefusal(code: "refused") == nil)
        #expect(LiveCoordinator.refusalRetryDelay(attempt: 0) == .seconds(1))
        #expect(LiveCoordinator.refusalRetryDelay(attempt: 99) == .seconds(30))
    }
}
#endif

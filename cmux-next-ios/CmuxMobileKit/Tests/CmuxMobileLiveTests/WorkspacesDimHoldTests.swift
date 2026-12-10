#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Workspaces list "dims out a lot" (cellular, 2026-12-09): the rows dimmed at every rebind of
/// the list's channel on a link that was up, and the whole list dimmed with "Last seen just now"
/// each time the Mac's signaling socket reconnected, for a second or two each. Rows the phone held
/// live a moment ago, from a Mac its link still reaches, are not dimmed for a blip; a real outage
/// still dims them.
extension WorkspacesChannelLostTests {
    /// Whether the list draws `m1`'s rows dimmed (last-known): the phase the list hands its rows
    /// (`WorkspacesList.phases`) is not live.
    @MainActor static func dims(_ rig: Rig) -> Bool {
        rig.store.macRowsPhase("m1").isStale
    }

    @MainActor static func macOnline(_ rig: Rig) -> Bool {
        rig.store.teams.flatMap(\.macs).first { $0.id == "m1" }?.isOnline ?? false
    }

    /// A rebind of the list's channel on a link that is up dims nothing: the rows stay as they were
    /// while the list reads last-known underneath, and the list is live again after the first try.
    @Test func aRebindOnALinkThatIsUpDoesNotDimTheRows() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        #expect(!Self.dims(rig))
        rig.dialer.closeDaemonChannels()
        try await eventually("the list to read as last-known, updating") { rig.phase == .cached(.connecting) }
        // Last-known underneath (Retry and edits follow that), drawn as live.
        #expect(rig.phase.isStale)
        #expect(rig.store.macRowsHeld == ["m1"])
        #expect(!Self.dims(rig), "a rebind dimmed the rows")
        try await nextTry(rig, in: Self.tries[0], "its first try")
        try await eventually("the list to bind again") { rig.phase == .live }
        #expect(!Self.dims(rig))
        #expect(rig.store.macRowsHeld.isEmpty, "the hold ends with the list live")
    }

    /// A list that does not come back within the hold's bound is dimmed then, and a later loss of a
    /// channel that never bound again does not brighten it.
    @Test func aListThatStaysLostIsDimmedWhenTheHoldEnds() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        // Every new channel is closed by the Mac at once: the list never binds again.
        rig.dialer.refusesDaemon = true
        rig.dialer.closeDaemonChannels()
        try await eventually("the list to read as last-known") { rig.phase.isStale }
        #expect(!Self.dims(rig), "held at first")
        // Time passes, as the rebind's tries do, past the hold's bound.
        var waited: Duration = .zero
        while waited < LiveCoordinator.rowsHoldGrace + .seconds(1) {
            rig.clock.advance(by: .milliseconds(250))
            waited += .milliseconds(250)
            try await Task.sleep(for: .milliseconds(2)) // test: lets what the clock woke run
        }
        try await eventually("the rows to dim once the hold ended") { Self.dims(rig) }
        #expect(rig.store.macRowsHeld.isEmpty)
        #expect(rig.phase.isStale)
    }

    /// Presence calls the Mac offline for two seconds while the phone's link to it is up (the Mac's
    /// signaling socket reconnecting): the Mac stays online on screen, and nothing changes when it is
    /// back. Offline for longer than the grace is said.
    @Test func aPresenceBlipOnALinkedMacChangesNothingAndAnOutageIsSaid() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let teamID = try #require(rig.store.activeTeamID)
        #expect(Self.macOnline(rig))
        let offline = LiveAPI.Mac(deviceId: "m1", name: "Aziz's MacBook Pro", online: false)
        let online = LiveAPI.Mac(deviceId: "m1", name: "Aziz's MacBook Pro", online: true)

        // A blip: offline, then online two seconds later.
        rig.live.presenceForTests(offline, teamID: teamID)
        #expect(Self.macOnline(rig), "a presence blip called a linked Mac offline")
        rig.clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(20)) // test: lets what the clock woke run
        #expect(Self.macOnline(rig))
        rig.live.presenceForTests(online, teamID: teamID)
        rig.clock.advance(by: LiveCoordinator.presenceGrace + .seconds(1))
        try await Task.sleep(for: .milliseconds(20)) // test: lets what the clock woke run
        #expect(Self.macOnline(rig), "the blip's hold fired after the Mac came back")
        #expect(!Self.dims(rig))

        // An outage: offline and still offline 30 s later.
        rig.live.presenceForTests(offline, teamID: teamID)
        #expect(Self.macOnline(rig))
        // Time passes in steps: the hold's wait starts on its own task, after this call returns.
        var waited: Duration = .zero
        while waited < .seconds(30), Self.macOnline(rig) {
            try await Task.sleep(for: .milliseconds(5)) // test: lets the hold's task reach its wait
            rig.clock.advance(by: .seconds(1))
            waited += .seconds(1)
        }
        try await eventually("the Mac to read offline once the grace ended") { !Self.macOnline(rig) }
        #expect(waited >= LiveCoordinator.presenceGrace, "said offline before the grace ended")
    }

    /// A Mac that says it sleeps, or that this phone holds no link to, is offline at once, as before.
    @Test func anOfflineWordWithAReasonIsNotHeld() async throws {
        let rig = try await rig()
        defer { rig.stop() }
        let teamID = try #require(rig.store.activeTeamID)
        let quit = LiveAPI.Mac(deviceId: "m1", name: "Aziz's MacBook Pro", online: false, offlineReason: "quit")
        rig.live.presenceForTests(quit, teamID: teamID)
        #expect(!Self.macOnline(rig))
    }

    /// A Mac whose list the phone kept (`KeptList`) is asked what changed since in the link's
    /// setup. Its kept rows are not dimmed while that one answer is on its way, and are dimmed
    /// when the Mac does not answer within the hold's bound.
    @Test func keptRowsAreNotDimmedWhileTheMacAnswersWhatChangedSince() async throws {
        KeptList(macID: "m1", epoch: "0123456789abcdef", seq: 1, tree: Data("{\"workspaces\":[]}".utf8), digests: [:]).save()
        defer { KeptList.forget("m1") }
        try #require(KeptList.cursor("m1") != nil, "the kept list was saved")
        let row = Workspace(id: "w1", macID: "m1", title: "kept", directory: "~", tabs: [], lastActivityAt: Date())
        // The Mac's daemon answers nothing: the check stays on its way.
        let rig = try await rig(untilLive: false, cached: [row]) { $0.mutesDaemon = true }
        defer { rig.stop() }
        try await Task.sleep(for: .milliseconds(1500)) // test: diagnostic, the bind's first turn
        let rows = rig.store.workspaces.filter { $0.macID == "m1" }.count
        let state = "rows=\(rows) all=\(rig.store.workspaces.count) held=\(rig.store.macRowsHeld) phase=\(rig.phase) source=\(String(describing: rig.store.macData["m1"]?.source)) spent=\(rig.live.rowsHoldSpent) cursor=\(KeptList.cursor("m1") != nil) pages=\(WorkspaceSync.listsFirstPage("m1")) rebind=\(rig.session.workspacesRebind != nil) loads=\(rig.session.workspacesLoadsInFlight)"
        #expect(rig.store.macRowsHeld == ["m1"], "\(state)")
        try await eventually("the kept rows to be held as live") { rig.store.macRowsHeld == ["m1"] }
        #expect(rig.phase.isStale, "last-known underneath until the Mac answers")
        #expect(!Self.dims(rig), "kept rows of a linked Mac dimmed during the check")
        var waited: Duration = .zero
        while waited < LiveCoordinator.rowsHoldGrace + .seconds(1) {
            rig.clock.advance(by: .milliseconds(250))
            waited += .milliseconds(250)
            try await Task.sleep(for: .milliseconds(2)) // test: lets what the clock woke run
        }
        try await eventually("the rows to dim: the Mac never answered") { Self.dims(rig) }
        #expect(rig.store.macRowsHeld.isEmpty)
    }
}
#endif

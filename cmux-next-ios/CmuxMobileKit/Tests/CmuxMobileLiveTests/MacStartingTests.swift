#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The cold Mac app (T16): the Mac's host holds the list's `daemon` channel while cmux on the Mac starts or
/// restores its workspaces (a login launch with no window, the first launch after a reboot), and says so
/// (`mac-starting`). Before, the phone failed the list at its 10 s deadline ("the Mac didn't send its
/// workspaces", Offline with Retry) while the Mac was seconds from answering.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct MacStartingTests {
    @Test func theHostsEventParses() {
        #expect(DaemonEvent.parse(Data(#"{"event":"mac-starting","state":"restoring","waited_ms":5000}"#.utf8))
                == .macStarting(MacStarting(step: .restoring, waitedMs: 5_000)))
        #expect(DaemonEvent.parse(Data(#"{"event":"mac-starting","state":"starting"}"#.utf8))
                == .macStarting(MacStarting(step: .starting)))
        // A step a newer Mac adds is still a Mac that starts.
        #expect(DaemonEvent.parse(Data(#"{"event":"mac-starting","state":"migrating","waited_ms":1}"#.utf8))
                == .macStarting(MacStarting(step: .starting, waitedMs: 1)))
    }

    /// The note shows only while the list waits on a connecting link: never over a failure or offline.
    @Test func theNoteShowsOnlyWhileTheListWaits() {
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        store.tracksMacData = true
        store.handleMacData(.connecting, macID: "m1")
        store.setMacStarting(MacStarting(step: .starting), macID: "m1")
        #expect(store.macStartingNow("m1") == MacStarting(step: .starting))
        store.handleMacData(.failed("Offline"), macID: "m1")
        #expect(store.macStartingNow("m1") == nil)
    }

    /// The Mac's daemon restarts (its channel drops) and comes back cold: the next channel is held while it
    /// restores. Past the list's own 10 s deadline the phone still waits and says the Mac is starting; once
    /// the daemon answers, the list goes live and the note goes.
    @Test func aMacThatSaysItIsStartingIsWaitedForPastTheListsDeadline() async throws {
        let base = WorkspacesChannelLostTests()
        let rig = try await base.rig()
        defer { rig.stop() }
        let link = try #require(rig.session.servedLink)
        rig.dialer.startsDaemon = true
        rig.dialer.closeDaemonChannels()
        try await base.nextTry(rig, in: .milliseconds(250), "its first try")
        try await base.eventually("the Mac to say it is starting") { rig.store.macStartingNow(base.macID) != nil }
        #expect(rig.store.macStartingNow(base.macID) == MacStarting(step: .restoring, waitedMs: 5_000))
        let channel = try #require(rig.dialer.channels(on: link).last)
        // Moved before the Mac's word armed its deadline (`armWorkspacesDeadline`, a task of its own), the
        // clock would pass the list's 10 s with nothing sleeping, and the checks below would test nothing.
        let deadline = rig.clock.now.advanced(by: LiveCoordinator.macStartingDeadline)
        try await base.eventually("the list's deadline to wait \(LiveCoordinator.macStartingDeadline) from the Mac's word") {
            rig.clock.isSleeping(until: deadline)
        }

        rig.clock.advance(by: WorkspacesChannelLostTests.deadline + .seconds(5))
        try await base.letWokenTasksRun()
        #expect(!channel.closedByPhone, "the phone gave up on a Mac that said it was starting")
        #expect(rig.session.workspacesRebind?.attempt?.isCancelled == false)
        #expect(!rig.saidNotAnswering)
        #expect(rig.store.macStartingNow(base.macID) != nil)

        try await channel.finishStarting()
        try await base.eventually("the list to go live") { rig.phase == .live }
        #expect(rig.store.macStarting[base.macID] == nil)
    }

    /// A Mac that said it starts and then says nothing more is failed at the host's stall bound and a margin,
    /// not left waiting for ever.
    @Test func aMacThatGoesQuietWhileStartingStillFails() async throws {
        let base = WorkspacesChannelLostTests()
        let rig = try await base.rig()
        defer { rig.stop() }
        let link = try #require(rig.session.servedLink)
        rig.dialer.startsDaemon = true
        rig.dialer.closeDaemonChannels()
        try await base.nextTry(rig, in: .milliseconds(250), "its first try")
        try await base.eventually("the Mac to say it is starting") { rig.store.macStartingNow(base.macID) != nil }
        let channel = try #require(rig.dialer.channels(on: link).last)
        // The Mac's word arms the list's deadline in a task of its own (`armWorkspacesDeadline`): the clock
        // moves once that task sleeps on it. Moved before, the task slept from the moved time and never woke
        // ("timed out waiting for the try to end" in a whole-kit run, where that task started late).
        let deadline = rig.clock.now.advanced(by: LiveCoordinator.macStartingDeadline)
        try await base.eventually("the list's deadline to wait \(LiveCoordinator.macStartingDeadline) from the Mac's word") {
            rig.clock.isSleeping(until: deadline)
        }
        rig.clock.advance(by: LiveCoordinator.macStartingDeadline)
        try await base.eventually("the try to end") { channel.closedByPhone }
        #expect(rig.store.macStarting[base.macID] == nil)
    }
}
#endif

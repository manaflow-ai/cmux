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
        try await waitFor(rig, "the list's channel lost") { rig.session.workspaces.daemon == nil && rig.phase != .live }
    }

    /// The list lost, and Retry's bind refused as `unavailable`: the loop runs, its first turn 1 s away.
    func refusedAsUnavailable(_ rig: WorkspacesChannelLostTests.Rig) async throws {
        rig.dialer.refusalCode = "unavailable"
        rig.dialer.refusesDaemon = true
        try await loseTheList(rig)
        rig.live.retry(macID: "m1")
        try await waitFor(rig, "the refusal said, its loop running") {
            rig.store.workspacesRefusalNow("m1") == .notAnswering && rig.session.workspacesRefusalRetry != nil
                && rig.session.workspacesLoadsInFlight == 0
        }
    }

    /// Runs the loop's turns `delays` apart, one at a time: each waits until the loop sleeps until it, moves the clock
    /// there, and (`binds`) waits for that turn's one bind to open and end, so no turn finds the last one in flight
    /// however slow the host is.
    func turns(_ rig: WorkspacesChannelLostTests.Rig, _ delays: [Duration], binds: Bool = true) async throws {
        for (index, delay) in delays.enumerated() {
            let before = rig.dialer.daemonOpens
            // Only the test clock moves; the real-time budget is for a loaded simulator host.
            let deadline = rig.clock.now.advanced(by: delay)
            try await waitFor(rig, "the loop to sleep until its turn \(index + 1), \(delay) from now") {
                rig.clock.isSleeping(until: deadline)
            }
            rig.clock.advance(by: delay)
            guard binds else { continue }
            try await waitFor(rig, "turn \(index + 1)'s bind to open and end") {
                rig.dialer.daemonOpens == before + 1 && rig.session.workspacesLoadsInFlight == 0
            }
        }
    }

    /// The loop's next turn, `delay` away, binds the list.
    func untilLive(_ rig: WorkspacesChannelLostTests.Rig, in delay: Duration, _ what: String) async throws {
        try await turns(rig, [delay])
        try await lost.eventually(what, within: .seconds(30)) { rig.phase == .live && rig.session.workspaces.daemon != nil }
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
        try await waitFor(rig, "the refusal said") { rig.store.workspacesRefusalNow("m1") == .needsPairing }
        #expect(rig.store.macConnection["m1"] == .connected, "the link itself is up")
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.needsPairing.statusLine)
        #expect(rig.store.macLinkStatus["m1"] != "Connected")
        let line = rig.store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online")
        #expect(line.text == MacWorkspacesRefusal.needsPairing.onlineLine)
        #expect(line.dot == .failed)
        #expect(rig.session.workspacesRebind == nil, "no tries: only pairing again helps")
        #expect(rig.session.workspacesRefusalRetry == nil)

        // Paired again: the list binds, and the refusal is over.
        rig.dialer.refusesDaemon = false
        rig.live.retry(macID: "m1")
        try await waitFor(rig, "the list after pairing again") { rig.phase == .live }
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
        try await waitFor(rig, "the refusal said") { rig.store.workspacesRefusalNow("m1") == .notAnswering }
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.notAnswering.statusLine)
        #expect(rig.store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online").text
            == MacWorkspacesRefusal.notAnswering.onlineLine)

        // Well past the bounded rebind (about 30 s): it keeps opening the channel, with backoff.
        let opened = rig.dialer.daemonOpens
        try await waitFor(rig, "Retry's bind to end") { rig.session.workspacesLoadsInFlight == 0 }
        try await turns(rig, [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(30)])
        #expect(rig.dialer.daemonOpens == opened + 7, "one bind per turn: \(rig.dialer.daemonOpens - opened)")
        #expect(rig.session.workspacesRefusalRetry != nil, "never gives up while the link is up")

        // cmux on the Mac is back: the next try binds, and the words go.
        rig.dialer.refusesDaemon = false
        try await untilLive(rig, in: .seconds(30), "the list once cmux answers")
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
        #expect(rig.store.macLinkStatus["m1"] == "Connected")
    }

    /// Review B1: the link is replaced through the dial step (its prepared `daemon` open, no `serve`) and the new
    /// link's host refuses too. The old link's loop ended with it and cleared its slot, so the new refusal starts
    /// its own loop, which binds the list once cmux answers. Before, the old loop's slot was never cleared on a new
    /// link: the new refusal found it taken, and nothing bound the list again.
    @Test func aRefusalOnTheNextLinkKeepsTryingAndRecovers() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        let first = try #require(rig.session.currentLink)
        try await refusedAsUnavailable(rig)

        // The link misses a probe; its redial is held, then dials while the Mac still refuses.
        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        rig.session.link.send(.probeFailed(generation: rig.session.link.dialGeneration, reason: "probe timed out"))
        // Only the kept link is silent from here: the redial's link answers its own probes (with every link silent
        // the redial never landed, step 3b61cfc6f1c1: "phase connecting(wireGuard, attempt: 1)").
        rig.dialer.silence(only: first)
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        // The kept link stays silent until the redial's link has replaced it. A redial that lands waits for the kept
        // link to settle (`LinkController.standbySettle`, on the clock), and a kept link that answers meanwhile wins
        // and the redial closes: with the dialer answering again at once and the clock still, the kept link's standby
        // probe answered and nothing ever replaced it (red in 6 of 7 simulator runs, 2026-12-12 and 12-13: "phase
        // connected ... rttMillis: 12 ... opens 2"). The clock moves to each next deadline, as far as the settle.
        func replaced() -> Bool { rig.session.currentLink.map { $0 !== first } ?? false }
        // (As far as the kept link's whole standby: a redial that had not landed by the settle is the link once the
        // kept one is given up, step 3601abf3f6fa: still "connecting(wireGuard, attempt: 1)" at the settle.)
        let settled = rig.clock.now.advanced(by: LinkController.standbyLimit + LinkController.standbySettle)
        while !replaced(), rig.clock.now < settled {
            let now = rig.clock.now
            try await lost.eventually("something to wait past now while the kept link settles", within: .seconds(30)) {
                replaced() || (rig.clock.nextDeadline.map { now < $0 } ?? false)
            }
            guard !replaced(), let next = rig.clock.nextDeadline else { break }
            rig.clock.advance(by: now.duration(to: min(next, settled)))
            try await lost.letWokenTasksRun()
        }
        try await waitFor(rig, "the redial's link in place of the silent one") { replaced() }
        rig.dialer.silence(only: nil)
        try await waitFor(rig, "the redial's link served, its dial-step open refused, a new loop running") {
            guard let next = rig.session.servedLink, next !== first else { return false }
            return rig.dialer.daemonOpens(on: next) >= 1 && rig.store.workspacesRefusalNow("m1") == .notAnswering
                && rig.session.workspacesRefusalRetry != nil
        }
        let next = try #require(rig.session.servedLink)
        let opened = rig.dialer.daemonOpens(on: next)

        // The new link's loop binds again by itself.
        try await waitFor(rig, "the dial step's bind to end") { rig.session.workspacesLoadsInFlight == 0 }
        try await turns(rig, [.seconds(1), .seconds(2)])
        #expect(rig.dialer.daemonOpens(on: next) == opened + 2, "one bind per turn on the new link")

        rig.dialer.refusesDaemon = false
        try await untilLive(rig, in: .seconds(4), "the list on the new link once cmux answers")
        #expect(rig.session.currentLink === next)
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.store.macWorkspacesRefusal["m1"] == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
    }

    /// The channel is lost and the bounded rebind's first try is refused as `unavailable`: the refusal ends the
    /// rebind (its six tries and their give-up are for a Mac that says nothing), and the refusal's loop, the one
    /// owner of a refused list's binds, binds it by itself, with no Retry and no last try.
    @Test func aRefusalDuringTheBoundedRebindIsTheLoopsToBind() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        rig.dialer.refusalCode = "unavailable"
        rig.dialer.refusesDaemon = true
        let opened = rig.dialer.daemonOpens
        rig.dialer.closeDaemonChannels()
        try await lost.nextTry(rig, in: WorkspacesChannelLostTests.tries[0], "the rebind's first try")
        try await waitFor(rig, "the first try refused, the loop owning the binds") {
            rig.dialer.daemonOpens == opened + 1 && rig.session.workspacesRebind == nil
                && rig.session.workspacesRefusalRetry != nil && rig.session.workspacesLoadsInFlight == 0
        }
        #expect(rig.store.workspacesRefusalNow("m1") == .notAnswering)
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.notAnswering.statusLine)

        // Past the rebind's whole schedule: one bind per loop turn, and the loop never gives up.
        try await turns(rig, [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30)])
        #expect(rig.dialer.daemonOpens == opened + 7, "one bind per turn: \(rig.dialer.daemonOpens - opened)")
        #expect(rig.session.workspacesRebind == nil, "a rebind ran beside the loop")
        #expect(rig.session.workspacesRefusalRetry != nil)

        rig.dialer.refusesDaemon = false
        try await untilLive(rig, in: .seconds(30), "the list bound by the loop, with no Retry")
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
        #expect(rig.store.macLinkStatus["m1"] == "Connected")
    }

    /// The link goes down while the list is refused: no turn binds on it meanwhile, and once the same link is back
    /// the loop starts its backoff over and binds the list 1 s later.
    @Test func aRefusalWaitsOutTheLinkDownAndBindsWhenItIsBack() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        let link = try #require(rig.session.currentLink)
        try await refusedAsUnavailable(rig)

        rig.dialer.silent = true
        rig.dialer.holdsDials = true
        let kept = rig.session.link.dialGeneration
        rig.session.link.send(.probeFailed(generation: kept, reason: "probe timed out"))
        let opened = rig.dialer.daemonOpens(on: link)
        // The loop's turns go by while the link is down (whatever else sleeps on the clock meanwhile): the clock
        // moves to each next deadline the loop or the link waits for, past the loop's 1, 2 and 4 s.
        let downSince = rig.clock.now
        while rig.clock.now < downSince.advanced(by: .seconds(8)) {
            let now = rig.clock.now
            try await lost.eventually("something to wait past now while the link is down", within: .seconds(30)) {
                rig.clock.nextDeadline.map { now < $0 } ?? false
            }
            guard let next = rig.clock.nextDeadline else { break }
            rig.clock.advance(by: now.duration(to: next))
            try await lost.letWokenTasksRun()
        }
        try await lost.eventually("the loop to note a turn it waited out", within: .seconds(30)) {
            rig.session.workspacesRefusalRetryMissed
        }
        #expect(rig.session.currentLink === link, "the link was replaced")
        #expect(rig.dialer.daemonOpens(on: link) == opened, "a turn bound on a link that was down")
        #expect(rig.session.workspacesRefusalRetry != nil, "the loop gave up while the link was down")

        // The same link is back, the Mac still refusing: the loop is woken, its backoff over, next turn 1 s away.
        rig.dialer.silent = false
        let back = rig.clock.now
        rig.session.link.send(.standbyAlive(generation: kept, path: .direct, rttMillis: 9))
        try await waitFor(rig, "the loop woken on the link that came back") {
            rig.session.link.phase.isConnected && rig.session.workspacesRefusalRetry != nil
                && !rig.session.workspacesRefusalRetryMissed && rig.clock.isSleeping(until: back.advanced(by: .seconds(1)))
        }

        // cmux on the Mac answers: the loop's turn 1 s after the link came back binds the list.
        rig.dialer.refusesDaemon = false
        rig.clock.advance(by: .seconds(1))
        // That turn binds the list. On a loaded host another timer of the link's may wake first and take the
        // turn's moment (kit run 48144882582); the clock then moves on to whatever waits next, a few times at most.
        for _ in 0..<6 where !(rig.phase == .live && rig.session.workspaces.daemon != nil) {
            try await lost.letWokenTasksRun()
            guard rig.phase != .live, rig.session.workspacesLoadsInFlight == 0, let next = rig.clock.nextDeadline else { continue }
            rig.clock.advance(by: rig.clock.now.duration(to: next))
        }
        try await waitFor(rig, "the loop's bind after the link came back") {
            rig.phase == .live && rig.session.workspaces.daemon != nil
        }
        #expect(rig.session.currentLink === link)
        #expect(rig.dialer.daemonOpens(on: link) >= opened + 1)
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
    }

    /// Waits up to 30 s of real time (a loaded simulator host) for `done`; a timeout says the state it saw then.
    func waitFor(_ rig: WorkspacesChannelLostTests.Rig, _ what: String, _ done: () -> Bool) async throws {
        var watchdog = AwakeDeadline(.seconds(30))
        while !done(), watchdog.hasTimeLeft() { try await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
        try #require(done(), "timed out waiting for \(what): \(state(rig))")
    }

    /// What a wait that timed out saw (said in its message).
    func state(_ rig: WorkspacesChannelLostTests.Rig) -> String {
        let session = rig.session
        let sleepers = rig.clock.sleepCalls(from: 0).deadlines.suffix(8).map { "\(rig.clock.now.duration(to: $0))" }
        return "phase \(session.link.phase), backgrounded \(session.link.isBackgrounded), loop \(session.workspacesRefusalRetry != nil), "
            + "missed \(session.workspacesRefusalRetryMissed), rebind \(session.workspacesRebind != nil), "
            + "loads \(session.workspacesLoadsInFlight), refusal \(String(describing: rig.store.macWorkspacesRefusal["m1"])), "
            + "data \(rig.phase), served \(session.servedLink === session.currentLink), opens \(rig.dialer.daemonOpens), "
            + "next deadline \(rig.clock.nextDeadline.map { "\(rig.clock.now.duration(to: $0))" } ?? "none"), last sleeps \(sleepers)"
    }

    /// The Mac is removed while its list is refused: the loop ends, the words go, and nothing opens again.
    @Test func aRemovedMacsRefusalEnds() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        try await refusedAsUnavailable(rig)
        let opened = rig.dialer.daemonOpens
        rig.live.forgetMac("m1")
        #expect(rig.live.sessions["m1"] == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
        #expect(rig.store.macWorkspacesRefusal["m1"] == nil)
        for _ in 0..<3 {
            rig.clock.advance(by: .seconds(30))
            try await lost.letWokenTasksRun()
        }
        #expect(rig.dialer.daemonOpens == opened, "a removed Mac's list was opened again")
    }

    /// A warm launch's cached rows (the rig on 1506bc77: 1,446 of them).
    static let cached = (0..<40).map { index in
        Workspace(id: "w\(index)", macID: "m1", title: "ws \(index)", directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000),
                  colorHex: "blue", icon: "star")
    }

    /// A warm launch with cmux on the Mac stopped (the rig on 1506bc77): a real link opens the `daemon` channel and
    /// the Mac's host then refuses it, `unavailable`, so the refusal comes as the channel's loss. It is said as
    /// cmux not answering, over the cached rows, and its own loop binds the list once cmux answers; no lost
    /// channel's silent tries. Before, it went to the bounded rebind: six tries, "Updating…", never the words.
    @Test func aWarmLaunchRefusedAfterTheOpenSaysWaitingForCmuxAndRecovers() async throws {
        let rig = try await lost.rig(untilLive: false, cached: Self.cached) { $0.refusesAfterOpen = "unavailable" }
        defer { rig.stop() }
        try await waitFor(rig, "the refusal said over the cached rows") {
            rig.store.workspacesRefusalNow("m1") == .notAnswering && rig.session.workspacesRefusalRetry != nil
                && rig.session.workspacesLoadsInFlight == 0
        }
        #expect(rig.session.workspacesRebind == nil, "a lost channel's tries ran for a refusal")
        #expect(!rig.session.workspacesLost)
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.notAnswering.statusLine)
        // Over the cached rows the top toast says why they stay dimmed, not "Updating…" or nothing (the rig on
        // aeb333fe: the refusal was logged, but the screen showed dimmed rows and later "Updating…").
        let name = WorkspacesChannelLostTests.mac.name
        #expect(rig.live.banner?.text == MacWorkspacesRefusal.notAnswering.title(macName: name), "toast: \(String(describing: rig.live.banner?.text))")
        #expect(rig.live.banner?.elementID == "workspaces.refused.notAnswering")
        #expect(rig.live.banner?.showsSpinner == true)
        #expect(rig.store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online").text
            == MacWorkspacesRefusal.notAnswering.onlineLine)

        // Still refused: one bind per turn, each said the same way.
        let opened = rig.dialer.daemonOpens
        try await turns(rig, [.seconds(1), .seconds(2)])
        #expect(rig.dialer.daemonOpens == opened + 2)
        #expect(rig.session.workspacesRebind == nil)
        #expect(rig.store.workspacesRefusalNow("m1") == .notAnswering)

        #expect(rig.live.banner?.elementID == "workspaces.refused.notAnswering", "the toast went while still refused")

        rig.dialer.refusesAfterOpen = nil
        try await untilLive(rig, in: .seconds(4), "the list once cmux answers")
        #expect(rig.live.banner?.elementID != "workspaces.refused.notAnswering", "the toast stayed once the list was live")
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
        #expect(rig.session.workspacesRefusalRetry == nil)
        #expect(rig.store.macLinkStatus["m1"] == "Connected")
    }

    /// The same for `unpaired` on a warm launch: said at once as not approved, with no tries of any kind.
    @Test func aWarmLaunchRefusedAsUnpairedAfterTheOpenSaysNotApproved() async throws {
        let rig = try await lost.rig(untilLive: false, cached: Self.cached) { $0.refusesAfterOpen = "unpaired" }
        defer { rig.stop() }
        try await waitFor(rig, "the refusal said over the cached rows") {
            rig.store.workspacesRefusalNow("m1") == .needsPairing && rig.session.workspacesLoadsInFlight == 0
        }
        #expect(rig.session.workspacesRebind == nil, "a lost channel's tries ran for a refusal")
        #expect(rig.session.workspacesRefusalRetry == nil, "a pairing refusal is retried")
        #expect(rig.store.macLinkStatus["m1"] == MacWorkspacesRefusal.needsPairing.statusLine)
        let name = WorkspacesChannelLostTests.mac.name
        #expect(rig.live.banner?.text == MacWorkspacesRefusal.needsPairing.title(macName: name), "toast: \(String(describing: rig.live.banner?.text))")
        #expect(rig.live.banner?.actionTitle == MacWorkspacesRefusal.pairAgain)
        #expect(rig.live.banner?.offersRetry == true)
        #expect(rig.live.banner?.identity == "m1", "Pair Again reaches this Mac's retry")
        #expect(rig.offersRetry, "Pair Again is offered")
        let opened = rig.dialer.daemonOpens
        for _ in 0..<3 {
            rig.clock.advance(by: .seconds(30))
            try await lost.letWokenTasksRun()
        }
        #expect(rig.dialer.daemonOpens == opened, "something opened the refused channel again by itself")
    }

    /// A list that was live loses its channel, and the rebind's try is refused after it opens: the refusal ends
    /// the rebind and its loop owns the binds.
    @Test func aRebindsTryRefusedAfterTheOpenIsSaidAndTheLoopBinds() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        rig.dialer.refusesAfterOpen = "unavailable"
        rig.dialer.closeDaemonChannels()
        try await lost.nextTry(rig, in: WorkspacesChannelLostTests.tries[0], "the rebind's first try")
        try await waitFor(rig, "the try's refusal said, the loop owning the binds") {
            rig.store.workspacesRefusalNow("m1") == .notAnswering && rig.session.workspacesRebind == nil
                && rig.session.workspacesRefusalRetry != nil && rig.session.workspacesLoadsInFlight == 0
        }
        rig.dialer.refusesAfterOpen = nil
        try await untilLive(rig, in: .seconds(1), "the list once cmux answers")
        #expect(rig.store.workspacesRefusalNow("m1") == nil)
    }

    /// The words show only while the link is up and the list is not live.
    @Test func aRefusalIsNotSaidOverALiveList() {
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        store.tracksMacData = true
        store.macConnection["m1"] = .connected
        store.setWorkspacesRefusal(.needsPairing, macID: "m1")
        store.handleMacData(.received(count: 3), macID: "m1")
        #expect(store.workspacesRefusalNow("m1") == nil)
        #expect(store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online").text == "Online")
        store.handleMacData(.disconnected(at: Date()), macID: "m1")
        #expect(store.workspacesRefusalNow("m1") == .needsPairing)
        let line = store.macStatusLine(WorkspacesChannelLostTests.mac, presence: "Online")
        #expect(line.text == MacWorkspacesRefusal.needsPairing.onlineLine)
        #expect(line.dot == .failed)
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

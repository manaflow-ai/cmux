import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A Mac daemon as `attach-surface` and `resolve-terminal` see it (cmux-tui `server/cmd_attach.rs`,
/// `cmd_terminals.rs`): one run (`generation`, new at each start) in which each surface number
/// shows one terminal. A restart is a new run with the numbers dealt again.
final class RunDaemon: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [[String: Any]] = []
    private var run: String
    private var shown: [Int: String]
    private var attaches: [Int] = []
    /// `identify` lists `attach-identity-v1`; without it the daemon is one older than the check
    /// and refuses the fields it does not know.
    var checksPlace = true
    /// `resolve-terminal` fails with an error that is not `terminal_not_found`.
    var cannotResolve = false
    /// `resolve-terminal` leaves `generation` out of its answer.
    var resolveNamesNoRun = false
    /// Every checked attach is refused, whatever it names.
    var refusesEveryPlace = false

    init(run: String, shown: [Int: String]) {
        self.run = run
        self.shown = shown
    }

    /// The daemon restarted: a new run, the surfaces numbered again.
    func restart(run: String, shown: [Int: String]) {
        lock.withLock {
            self.run = run
            self.shown = shown
        }
    }

    var recorded: [[String: Any]] { lock.withLock { commands } }
    /// The surfaces an attach was answered for, in order.
    var attached: [Int] { lock.withLock { attaches } }
    func named(_ cmd: String) -> [[String: Any]] { recorded.filter { $0["cmd"] as? String == cmd } }
    /// The bytes `send` wrote, by the surface each named.
    var typed: [Int: Data] {
        named("send").reduce(into: [:]) { all, send in
            guard let surface = send["surface"] as? Int,
                  let bytes = (send["bytes"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
            all[surface, default: Data()].append(bytes)
        }
    }

    func respond(_ service: String, _ data: Data) -> [Data] {
        data.split(separator: 0x0A).flatMap { respondLine(service, Data($0)) }
    }

    private func respondLine(_ service: String, _ line: Data) -> [Data] {
        guard service == "daemon", let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return [] }
        let (run, shown) = lock.withLock { () -> (String, [Int: String]) in
            commands.append(object)
            return (self.run, self.shown)
        }
        func reply(_ data: [String: Any] = [:]) -> Data { FakeTerminalDaemon.line(["id": id, "ok": true, "data": data]) }
        func refuse(_ error: String) -> Data { FakeTerminalDaemon.line(["id": id, "ok": false, "error": error]) }
        switch cmd {
        case "identify":
            return [reply(["capabilities": checksPlace ? ["attach-identity-v1"] : [String]()])]
        case "resolve-terminal":
            if cannotResolve { return [refuse("resolve-terminal failed: registry busy")] }
            guard let terminal = object["terminal_id"] as? String,
                  let surface = shown.first(where: { $0.value == terminal })?.key else { return [refuse("terminal_not_found")] }
            var data: [String: Any] = ["surface": surface, "terminal_id": terminal]
            if !resolveNamesNoRun { data["generation"] = run }
            return [reply(data)]
        case "attach-surface":
            let expectedRun = object["expected_generation"] as? String
            let expectedTerminal = object["expected_terminal_id"] as? String
            if !checksPlace, expectedRun != nil || expectedTerminal != nil {
                return [refuse("bad request: unknown field `expected_generation`")]
            }
            if refusesEveryPlace, expectedRun != nil { return [refuse("attachment_terminal_mismatch")] }
            // The run first, before the number is looked at (cmd_attach.rs).
            if let expectedRun, expectedRun != run { return [refuse("attachment_generation_mismatch")] }
            guard let surface = object["surface"] as? Int, let terminal = shown[surface] else {
                return [refuse("unknown surface \(object["surface"] as? Int ?? -1)")]
            }
            switch (expectedRun, expectedTerminal) {
            case (nil, nil): break
            case (.some, .some(let expected)): if expected != terminal { return [refuse("attachment_terminal_mismatch")] }
            default: return [refuse("attachment identity requires generation and terminal together")]
            }
            lock.withLock { attaches.append(surface) }
            return [FakeTerminalDaemon.line(["event": "vt-state", "surface": surface, "cols": 80, "rows": 24,
                                             "data": Data("\(terminal)$ ".utf8).base64EncodedString()]),
                    reply(["lease": "l1"])]
        default:
            return [reply()]
        }
    }
}

/// The phone names a terminal by its surface number, and a Mac daemon that restarts numbers its
/// surfaces again: a number from before the restart may name another terminal. Two paths
/// attached such a number as it was. A tab opened for the first time from a list read before the
/// restart (`owner.tree` stays the old list until the new one lands, and the tap's session took
/// its number from it) sent `attach-surface {surface}` with no check. And a reattach whose
/// `resolve-terminal` failed with anything but `terminal_not_found` went on to the old number.
/// Every attach now says which run of the daemon its number is from and which terminal it named
/// (`expected_generation`, `expected_terminal_id`); the Mac refuses a stale one, and the phone
/// then asks where the terminal is by its id. The bare number is never tried.
@MainActor @Suite(.timeLimit(.minutes(3))) struct TerminalAttachPlaceTests {
    func session(_ daemon: RunDaemon, _ channels: ChannelLog = ChannelLog(), surface: Int = 7, terminalID: String? = "term_a",
                 generation: String?, fromKept: Bool = false) -> DaemonTerminalSession {
        let link = MockMacLink { service, line in
            // PROBE: a starved run, forced: the attach takes longer than the typed-key hold.
            if String(decoding: line, as: UTF8.self).contains("resolve-terminal") { Thread.sleep(forTimeInterval: 11) }
            return daemon.respond(service, line)
        }
        let session = DaemonTerminalSession.patient(surface: surface, terminalID: terminalID, open: {
            DaemonClient(channel: try await channels.open(on: link))
        }, fromKept: fromKept, generation: generation)
        session.reattachBackoff = [0.02, 0.02, 0.02]
        return session
    }

    /// Every `attach-surface` sent to a Mac that checks the place named a run and a terminal.
    func everyAttachNamedItsPlace(_ daemon: RunDaemon) -> Bool {
        daemon.named("attach-surface").allSatisfy { $0["expected_generation"] is String && $0["expected_terminal_id"] is String }
    }

    // MARK: A tab's first open

    /// The list on screen is from run g1, where s7 was term_a. The daemon restarted: in g2, s7 is
    /// term_b and term_a is s15. The tap attaches term_a on s15, and the keys typed meanwhile go there.
    @Test func aFirstOpenFromAListOfAnotherRunNeverAttachesTheNumberAndFollowsTheTerminal() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_b", 15: "term_a"])
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        for key in ["l", "s", "\r"] { session.send(Data(key.utf8)) }
        try await waitUntil("the terminal to attach where it is now") { session.isAttached }
        #expect(session.surface == 15)
        #expect(session.generation == "g2")
        #expect(daemon.attached == [15], "surface 7 is another terminal in this run: never attached")
        let first = try #require(daemon.named("attach-surface").first)
        #expect(first["surface"] as? Int == 7)
        #expect(first["expected_generation"] as? String == "g1", "the run of the list the tab was opened from")
        #expect(first["expected_terminal_id"] as? String == "term_a")
        #expect(everyAttachNamedItsPlace(daemon), "the bare number is never tried")
        #expect(daemon.named("resolve-terminal").first?["terminal_id"] as? String == "term_a")
        try await waitUntil("the keys typed before the attach") { daemon.typed[15] == Data("ls\r".utf8) }
        #expect(daemon.typed[7] == nil, "no key reached the terminal that holds the old number")
        #expect(!events.contains { if case .inputNotSent = $0 { true } else { false } })
        #expect(!events.contains { if case .exited = $0 { true } else { false } })
    }

    /// The same run, but the number shows another terminal now (the tab's terminal moved).
    @Test func aNumberThatNamesAnotherTerminalInTheSameRunIsRefusedAndTheTerminalFollowed() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_b", 9: "term_a"])
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the terminal to attach where it is now") { session.isAttached }
        #expect(session.surface == 9)
        #expect(daemon.attached == [9])
        #expect(everyAttachNamedItsPlace(daemon))
    }

    /// The terminal of the stale list is gone in the new run: the tab ends, and nothing is
    /// attached to what holds its number.
    @Test func aFirstOpenWhoseTerminalIsGoneInTheNewRunAttachesNothing() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_b"])
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        var events: [TerminalSessionEvent] = []
        session.start { events.append($0) }
        try await waitUntil("the tab to end", within: .seconds(15)) { events.contains { if case .exited = $0 { true } else { false } } }
        #expect(daemon.attached.isEmpty)
        #expect(everyAttachNamedItsPlace(daemon))
    }

    /// The usual open: the list is current. One attach, no question before it.
    @Test func aFirstOpenFromACurrentListAttachesInOneRoundTripAndNamesItsPlace() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_a"])
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the terminal to attach") { session.isAttached }
        #expect(daemon.named("resolve-terminal").isEmpty, "no extra round trip before the attach")
        let attaches = daemon.named("attach-surface")
        #expect(attaches.count == 1)
        #expect(attaches.first?["surface"] as? Int == 7)
        #expect(attaches.first?["expected_generation"] as? String == "g1")
        #expect(attaches.first?["expected_terminal_id"] as? String == "term_a")
        #expect(daemon.attached == [7])
    }

    /// A Mac older than the check refuses fields it does not know: it is sent none, and attaches
    /// by number as it always did.
    @Test func aMacOlderThanTheCheckIsAttachedByNumberWithoutTheFields() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_a"])
        daemon.checksPlace = false
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the terminal to attach") { session.isAttached }
        let attaches = daemon.named("attach-surface")
        #expect(attaches.count == 1)
        #expect(attaches.first?["expected_generation"] == nil)
        #expect(attaches.first?["expected_terminal_id"] == nil)
        #expect(daemon.named("resolve-terminal").isEmpty)
    }

    /// A tab whose list gives only a host id (no `term_…`): the Mac could not compare it, so it
    /// is not sent and the attach is as before.
    @Test func aTerminalWithoutADurableIdIsAttachedWithoutTheFields() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_a"])
        let session = session(daemon, terminalID: "5d2f1c8e-host", generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the terminal to attach") { session.isAttached }
        #expect(daemon.named("attach-surface").first?["expected_generation"] == nil)
        #expect(daemon.attached == [7])
    }

    /// A list that named no run (an older daemon's list shape on a Mac that checks): the Mac is
    /// asked where the terminal is before anything is attached.
    @Test func aFirstOpenWithNoRunAsksWhereTheTerminalIsFirst() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_b", 15: "term_a"])
        let session = session(daemon, generation: nil)
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the terminal to attach where it is") { session.isAttached }
        #expect(daemon.attached == [15])
        #expect(everyAttachNamedItsPlace(daemon))
    }

    // MARK: A reattach the Mac cannot place

    /// Attached on s7 in g1. The daemon restarts (g2: s7 is term_b) and its `resolve-terminal`
    /// fails with an error that is not `terminal_not_found`. The reattach went on to s7 by number.
    @Test func aReattachTheMacCannotPlaceNeverAttachesTheOldNumber() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_a"])
        let channels = ChannelLog()
        let session = session(daemon, channels, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the first attach") { session.isAttached }
        #expect(daemon.attached == [7])

        try await linkDrops(channels, under: session, reason: "the Mac's daemon restarted")
        daemon.restart(run: "g2", shown: [7: "term_b", 15: "term_a"])
        daemon.cannotResolve = true
        channels.restoreLink()
        session.reconnect()
        for key in ["r", "m", "\r"] { session.send(Data(key.utf8)) }
        try await waitUntil("the reattach to give up", within: .seconds(15)) {
            if case .failed = session.connectionState { true } else { false }
        }
        #expect(daemon.attached == [7], "only the first attach, in the old run: s7 of the new run is never attached")
        #expect(everyAttachNamedItsPlace(daemon))
        #expect(daemon.typed[7] == nil, "no key reached the terminal that holds the old number")

        // The Mac can say again: the terminal is followed to where it is.
        daemon.cannotResolve = false
        session.reconnect()
        try await waitUntil("the terminal to attach where it is now") { session.isAttached }
        #expect(session.surface == 15)
        #expect(daemon.attached == [7, 15])
    }

    /// The same on a first open: the list is stale and the Mac cannot say where the terminal is.
    @Test func aFirstOpenTheMacCannotPlaceAttachesNothing() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_b", 15: "term_a"])
        daemon.cannotResolve = true
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        session.send(Data("x".utf8))
        try await waitUntil("the attach to give up", within: .seconds(15)) {
            if case .failed = session.connectionState { true } else { false }
        }
        #expect(daemon.attached.isEmpty)
        #expect(everyAttachNamedItsPlace(daemon))
        #expect(daemon.typed.isEmpty)
    }

    /// A Mac that refuses the place it just named (it should not): the retries end, no spin.
    @Test func aPlaceRefusedAgainRightAfterTheMacNamedItEndsInTheRetries() async throws {
        let daemon = RunDaemon(run: "g1", shown: [7: "term_a"])
        daemon.refusesEveryPlace = true
        let session = session(daemon, generation: "g1")
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the attach to give up", within: .seconds(15)) {
            if case .failed = session.connectionState { true } else { false }
        }
        #expect(daemon.attached.isEmpty)
        #expect(daemon.named("attach-surface").count <= 8, "bounded by the retries")
        #expect(everyAttachNamedItsPlace(daemon))
    }

    // MARK: A kept terminal (a cold launch, before the list)

    /// A kept terminal the Mac confirms takes its run from that answer, and its attach names it.
    @Test func aKeptTerminalTheMacConfirmsNamesTheRunOfThatAnswer() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_a"])
        let session = session(daemon, generation: nil, fromKept: true)
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the kept terminal to attach") { session.isAttached }
        let attach = try #require(daemon.named("attach-surface").first)
        #expect(attach["expected_generation"] as? String == "g2")
        #expect(attach["expected_terminal_id"] as? String == "term_a")
    }

    /// A kept terminal that waited for the list takes the list's run.
    @Test func aKeptTerminalNamedByTheListNamesTheListsRun() async throws {
        let daemon = RunDaemon(run: "g2", shown: [7: "term_b", 15: "term_a"])
        let session = session(daemon, generation: nil, fromKept: true)
        defer { session.stop() }
        session.start { _ in }
        try await waitUntil("the stale kept terminal to wait for the list", within: .seconds(15)) { session.waitsForList }
        #expect(daemon.attached.isEmpty)
        session.listed(terminalID: "term_b", generation: "g2")
        try await waitUntil("the listed tab to attach") { session.isAttached }
        let attach = try #require(daemon.named("attach-surface").last)
        #expect(attach["surface"] as? Int == 7)
        #expect(attach["expected_generation"] as? String == "g2")
        #expect(attach["expected_terminal_id"] as? String == "term_b")
    }

    // MARK: Where the run comes from

    @Test func theListsRunReachesThePlaceATabIsOpenedFrom() throws {
        let tab: [String: Any] = ["surface": 7, "kind": "pty", "title": "zsh", "terminal_id": "host-1",
                                  "terminal_resource_id": "term_a", "cwd": "/tmp/w"]
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["registry_id": "reg", "generation": "g1", "workspaces": [
            ["id": 1, "key": "ws1", "name": "w", "screens": [["active": true, "active_pane": 1, "panes": [["id": 1, "active_tab": 0, "tabs": [tab]]]]]],
        ]]])
        let tree = try DaemonTree(reply: reply, macID: "mac")
        #expect(tree.generation == "g1")
        let kept = KeptTerminals(load: { [] }, save: { _ in })
        let tabID = DaemonTree.tabID(surface: 7)
        let place = try #require(kept.place(tabID: tabID, account: "a", macID: "mac", tree: tree))
        #expect(place == KeptTerminals.Place(surface: 7, terminalID: "term_a", kept: false, generation: "g1"))
    }

    @Test func aRefusedPlaceIsToldFromAnyOtherRefusal() {
        #expect(DaemonTerminalSession.placeRefused("attachment_generation_mismatch"))
        #expect(DaemonTerminalSession.placeRefused("attach-surface: attachment_terminal_mismatch"))
        #expect(!DaemonTerminalSession.placeRefused("unknown surface 7"))
        #expect(!DaemonTerminalSession.placeRefused("attachment identity requires generation and terminal together"))
    }
}

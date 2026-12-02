// LiveCoordinator and MacSession build for iOS only, and the macOS `swift test` lane builds this target too.
#if os(iOS)
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Review round 3 of #71359, L1 to L5: the Workspaces list reads live only while a line is bound and
/// its setup answered, so no order of a standby's line, a redial, a pairing prompt or a close leaves
/// the list reading live with no line (edits off, nothing binding it, no Retry), and none says cmux
/// isn't answering over a list that is only binding again.
///
/// The rig is `WorkspacesChannelLostTests`'s (its dialer, clock and helpers), with two things more on
/// each link (``PromptingDialer``): an `auth` the test can hold at the Mac's "Allow … to connect?"
/// prompt, and `daemon` channels whose close the test can hold.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct WorkspacesListLiveLineTests {
    let lost = WorkspacesChannelLostTests()
    static let deadline = WorkspacesChannelLostTests.deadline

    /// `WorkspacesChannelLostTests.rig()` with pairing keys: each link pairs through ``PromptingDialer``'s `auth`.
    func pairingRig() async throws -> (WorkspacesChannelLostTests.Rig, PromptingDialer) {
        let userID = "user-\(UUID().uuidString)"
        let teamID = "t-wsline-\(UUID().uuidString.prefix(8).lowercased())"
        let pick = "cmuxMobile.live.mac.\(teamID)"
        let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-wsline-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        snapshots.save(LiveSnapshot(
            teamID: teamID, teamName: "One", macs: [WorkspacesChannelLostTests.mac], linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: Date(timeIntervalSince1970: 1_000))]
        ), accountID: userID)
        snapshots.flush()
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let closing = ClosingDaemonDialer()
        let dialer = PromptingDialer(closing)
        let clock = LinkTestClock()
        let secrets = MemorySecretStore()
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []),
            keys: PhoneKeys(userID: userID, service: "test.wsline.\(UUID())", store: secrets, enclave: false),
            snapshots: snapshots, secrets: secrets, pins: MacPins(file: nil), clock: clock
        )
        let stop = {
            live.stop()
            clock.stop()
            dialer.releaseAll()
            UserDefaults.standard.removeObject(forKey: pick)
        }
        do {
            try await lost.eventually("the first link's list, paired") {
                store.macConnection["m1"] == .connected && store.macDataPhase("m1") == .live
                    && live.sessions["m1"]?.workspaces.isBound == true && live.sessions["m1"]?.pairingState == .paired
            }
            let session = try #require(live.sessions["m1"])
            return (WorkspacesChannelLostTests.Rig(live: live, store: store, dialer: closing, clock: clock, session: session,
                                                   pick: pick), dialer)
        } catch {
            stop()
            throw error
        }
    }

    /// L1: the redial's link is served while a standby's line holds the list, and its dial-step channel
    /// binds in place of the standby's line, but the Mac answers nothing on it while it asks its person
    /// "Allow … to connect?" on the new link. The store still reads live (the standby's rows), and the
    /// bind's deadline waits for the prompt. When the person allows, the deadline starts again unless
    /// the list is live on an answered line: before, it started only when the store did not read live,
    /// and the list read live on a line that never answered, for good (edits off, no Retry).
    @Test func aListOnALineThatNeverAnswersAfterAPromptOnTheRedialIsSaidAtTheDeadline() async throws {
        let (rig, dialer) = try await pairingRig()
        defer { rig.stop(); dialer.releaseAll() }
        let standby = try #require(rig.session.currentLink as? PromptingDialer.Link)
        try await lost.keepAsStandbyWithItsListLive(rig)

        dialer.holdsPairing = true
        rig.dialer.mutesDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await lost.eventually("the redial's link served, its line in a setup with no answer, the Mac asking its person") {
            rig.session.servedLink.map { $0 !== standby } ?? false
                && rig.session.workspaces.daemon != nil && !rig.session.workspaces.isBound
                && rig.session.pairingState.isWaiting
        }
        #expect(rig.phase == .live, "the standby's rows no longer read live")

        // The bind's deadline passes while the Mac asks, and ends: it waits for the answer. Its task is
        // done before the Allow, so a deadline after it is one the Allow started.
        let waited = try #require(rig.session.workspacesTimeout)
        try await lost.nextTry(rig, in: Self.deadline, "the new link's bind deadline")
        await waited.value
        #expect(rig.failure == nil)
        #expect(rig.session.pairingState.isWaiting)

        dialer.allow()
        try await lost.eventually("the pairing") { rig.session.pairingState == .paired }
        try await lost.nextTry(rig, in: Self.deadline, "the deadline started again after the Allow")
        try await lost.eventually("the deadline to say cmux isn't answering") { rig.failure == .serviceDown }
        #expect(rig.phase == .cached(.failed("Offline")), "the list read live on a line that never answered")
        #expect(rig.reachability.offersRetry)
    }

    /// L2: the same race with the standby's line going after the served link's deadline already passed
    /// (it said nothing then: the standby's line still held the list). That loss is the old link's, so
    /// it starts no rebind. Before, nothing was armed any more, and the list read live with no line for
    /// good. Now it goes last-known at once, and the deadline starts again and says so, with Retry.
    @Test func aStandbysLineThatGoesAfterTheNewLinksDeadlineIsSaidAtTheNextOne() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        let standby = try #require(rig.session.currentLink)
        try await lost.keepAsStandbyWithItsListLive(rig)

        rig.dialer.refusesDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await lost.eventually("the redial's link served, its first open refused") {
            rig.session.servedLink.map { $0 !== standby } ?? false && rig.dialer.daemonOpens(on: rig.session.servedLink) == 1
        }
        try await lost.nextTry(rig, in: Self.deadline, "the new link's bind deadline")
        try await lost.letWokenTasksRun()
        // The standby's line still holds the list.
        #expect(rig.phase == .live)
        #expect(rig.failure == nil)

        for channel in rig.dialer.channels(on: standby) { channel.closeFromMac() }
        try await lost.eventually("the standby's line to go") { rig.session.workspaces.daemon == nil }
        try await lost.eventually("the list to go last-known") { rig.phase != .live }
        #expect(!rig.session.workspacesLost, "the standby's loss was credited to the new link")
        #expect(rig.session.workspacesRebind == nil)

        try await lost.nextTry(rig, in: Self.deadline, "the deadline started again when the line went")
        try await lost.eventually("the deadline to say cmux isn't answering") { rig.failure == .serviceDown }
        #expect(rig.phase == .cached(.failed("Offline")))
        #expect(rig.reachability.offersRetry)

        rig.dialer.refusesDaemon = false
        rig.live.retry(macID: "m1")
        try await lost.eventually("Retry's bind on the new link") {
            rig.phase == .live && rig.session.workspaces.isBound && rig.session.creation.canManage(on: "m1")
        }
    }

    /// L3: the Mac's daemon drops the list's channel while the first bind's deadline is still pending,
    /// and the phone's close of that channel waits on the link past the deadline. The loss is said as
    /// the line goes, before the close is awaited: before, the deadline found the list live with no
    /// line and no loss said yet, and said cmux wasn't answering over a list that was binding again.
    @Test func aCloseThatWaitsOnTheLinkPastTheDeadlineSaysNothingFalse() async throws {
        let (rig, dialer) = try await pairingRig()
        defer { rig.stop(); dialer.releaseAll() }
        let link = try #require(rig.session.servedLink as? PromptingDialer.Link)

        dialer.holdsCloses = true
        for channel in rig.dialer.channels(on: link.inner) { channel.closeFromMac() }
        try await lost.eventually("the line to go") { rig.session.workspaces.daemon == nil }
        try await lost.eventually("the phone's close of it to wait on the link") { dialer.heldCloses > 0 }
        // The rebind's first try, if the loss was said, sleeps before the clock moves (it then runs in
        // the same move); the base says no loss, so this is bounded and not required.
        let firstTry = rig.clock.now.advanced(by: .milliseconds(250))
        var watchdog = AwakeDeadline(.milliseconds(500))
        while !rig.clock.isSleeping(until: firstTry), watchdog.hasTimeLeft() { try await Task.sleep(for: .milliseconds(1)) } // test: polls the condition

        rig.clock.advance(by: Self.deadline)
        try await lost.letWokenTasksRun()
        #expect(rig.failure == nil, "the bind's deadline said cmux wasn't answering while the list bound again")
        #expect(rig.phase != .cached(.failed("Offline")))

        dialer.releaseCloses()
        try await lost.eventually("the list bound again") { rig.phase == .live && rig.session.workspaces.isBound }
        #expect(rig.failure == nil)
    }

    /// The first steps of L4 and L5: the redial's link is served while a standby's line holds the list,
    /// and its dial-step channel binds (it replaces the standby's line) but the Mac never answers its
    /// setup. Returns the new link.
    func newLineInASetupTheMacNeverAnswers(_ rig: WorkspacesChannelLostTests.Rig) async throws -> any MacLink {
        let standby = try #require(rig.session.currentLink)
        try await lost.keepAsStandbyWithItsListLive(rig)
        rig.dialer.mutesDaemon = true
        rig.dialer.silent = false
        rig.dialer.releaseDials()
        try await lost.eventually("the redial's link served, its line in a setup with no answer") {
            rig.session.servedLink.map { $0 !== standby } ?? false && rig.dialer.daemonOpens(on: rig.session.servedLink) == 1
                && rig.session.workspaces.daemon != nil && !rig.session.workspaces.isBound
        }
        let next = try #require(rig.session.servedLink)
        try await lost.letWokenTasksRun()
        #expect(rig.phase == .live, "the standby's rows no longer read live")
        return next
    }

    /// L4: a line still in its setup is not a line the list is live on. Before, the bind's deadline
    /// counted it (`daemon` set), so a new link's setup that hangs under a list a standby drew said
    /// nothing until the setup's own 210 s bound, with edits off and no Retry.
    @Test func aSetupTheMacNeverAnswersUnderAListAStandbyDrewIsSaidAtTheDeadline() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        _ = try await newLineInASetupTheMacNeverAnswers(rig)

        try await lost.nextTry(rig, in: Self.deadline, "the new link's bind deadline")
        try await lost.eventually("the deadline to say cmux isn't answering") { rig.failure == .serviceDown }
        #expect(rig.phase == .cached(.failed("Offline")))
        #expect(rig.reachability.offersRetry)
    }

    /// L5: Retry binds a list that reads live on no answered line. Before, Retry counted the line in
    /// its setup as live and only probed the link: no new open.
    @Test func retryBindsAListLiveOnALineStillInItsSetup() async throws {
        let rig = try await lost.rig()
        defer { rig.stop() }
        let next = try await newLineInASetupTheMacNeverAnswers(rig)

        rig.dialer.mutesDaemon = false
        rig.live.retry(macID: "m1")
        try await lost.eventually("Retry's bind on the new link") {
            rig.dialer.daemonOpens(on: next) == 2 && rig.phase == .live && rig.session.workspaces.isBound
        }
        #expect(rig.session.creation.canManage(on: "m1"))
        #expect(rig.failure == nil)
    }
}

/// ``ClosingDaemonDialer``'s links, each with an `auth` the test can hold at the Mac's prompt and
/// `daemon` channels whose close the test can hold.
final class PromptingDialer: MacLinkDialer, @unchecked Sendable {
    private struct State {
        var holdsPairing = false
        var holdsCloses = false
        var prompts: [CheckedContinuation<Void, Never>] = []
        var closes: [CheckedContinuation<Void, Never>] = []
    }

    let closing: ClosingDaemonDialer
    private let lock = NSLock()
    private var state = State()

    init(_ closing: ClosingDaemonDialer) { self.closing = closing }

    private func locked<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

    /// Each new `auth` says the Mac is asking its person ("pending"), and passes at ``allow()``.
    var holdsPairing: Bool {
        get { locked { $0.holdsPairing } }
        set { locked { $0.holdsPairing = newValue } }
    }
    /// The phone's close of each `daemon` channel waits for ``releaseCloses()``.
    var holdsCloses: Bool {
        get { locked { $0.holdsCloses } }
        set { locked { $0.holdsCloses = newValue } }
    }
    var heldCloses: Int { locked { $0.closes.count } }

    /// The person allows this iPhone on the Mac: the held prompts pass.
    func allow() {
        let held = locked { state in
            defer { state.prompts = []; state.holdsPairing = false }
            return state.prompts
        }
        held.forEach { $0.resume() }
    }

    func releaseCloses() {
        let held = locked { state in
            defer { state.closes = []; state.holdsCloses = false }
            return state.closes
        }
        held.forEach { $0.resume() }
    }

    func releaseAll() {
        allow()
        releaseCloses()
        closing.releaseAll()
    }

    fileprivate func waitForPrompt() async {
        await withCheckedContinuation { continuation in
            let held = locked { state -> Bool in
                guard state.holdsPairing else { return false }
                state.prompts.append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
    }

    fileprivate func closeHeld() async -> Bool {
        guard holdsCloses else { return false }
        await withCheckedContinuation { continuation in
            let held = locked { state -> Bool in
                guard state.holdsCloses else { return false }
                state.closes.append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
        return true
    }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        Link(try await closing.dial(endpoint, transport: transport, accessToken: accessToken), dialer: self)
    }

    final class Link: MacLink, @unchecked Sendable {
        let inner: any MacLink
        weak var dialer: PromptingDialer?
        init(_ inner: any MacLink, dialer: PromptingDialer) {
            self.inner = inner
            self.dialer = dialer
        }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            guard let dialer else { return try await inner.openChannel(service: service, args: args) }
            switch service {
            case "auth": return PromptAuthChannel(prompts: dialer.holdsPairing, dialer: dialer)
            case "daemon": return HeldCloseChannel(try await inner.openChannel(service: service, args: args), dialer: dialer)
            default: return try await inner.openChannel(service: service, args: args)
            }
        }
        func ping() async throws -> UInt32 { try await inner.ping() }
        func close() async { await inner.close() }
    }
}

/// The Mac's `auth`: lets the phone in at once (`{"ok":true}`), or first asks its person (`pending`)
/// and lets it in when they allow (``PromptingDialer/allow()``).
private final class PromptAuthChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 7
    private let lock = NSLock()
    private var frames: [Data]
    private let prompts: Bool
    private weak var dialer: PromptingDialer?

    init(prompts: Bool, dialer: PromptingDialer) {
        self.prompts = prompts
        self.dialer = dialer
        frames = prompts ? [Data(#"{"pending":true}"#.utf8), Data(#"{"ok":true}"#.utf8)] : [Data(#"{"ok":true}"#.utf8)]
    }

    func send(_ data: Data) async throws {}

    func receive() async throws -> Data? {
        let (frame, left) = lock.withLock { () -> (Data?, Int) in
            frames.isEmpty ? (nil, 0) : (frames.removeFirst(), frames.count)
        }
        // The `ok` after a prompt comes when the person allows.
        if prompts, left == 0, frame != nil { await dialer?.waitForPrompt() }
        return frame
    }

    func close(code: String, reason: String) async {}
}

/// A `daemon` channel whose close by the phone can wait on the link (``PromptingDialer/holdsCloses``).
private final class HeldCloseChannel: LinkChannel, @unchecked Sendable {
    private let inner: any LinkChannel
    private weak var dialer: PromptingDialer?

    init(_ inner: any LinkChannel, dialer: PromptingDialer) {
        self.inner = inner
        self.dialer = dialer
    }

    var id: UInt32 { inner.id }
    var closedBy: LinkError? { inner.closedBy }
    var sentBytes: UInt64? { inner.sentBytes }
    func send(_ data: Data) async throws { try await inner.send(data) }
    func receive() async throws -> Data? { try await inner.receive() }

    func close(code: String, reason: String) async {
        _ = await dialer?.closeHeld()
        await inner.close(code: code, reason: reason)
    }
}
#endif

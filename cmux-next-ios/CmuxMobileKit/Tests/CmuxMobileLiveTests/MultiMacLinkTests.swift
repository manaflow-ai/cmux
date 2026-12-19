import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Dials a fresh mock link per dial and counts dials and closes per Mac.
final class PerMacDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var dials: [String: Int] = [:]
    /// What each Mac's daemon answers (`read-screen` text, workspace keys).
    let screens: [String: String]
    /// Each Mac's `acpmux` service (by Mac id and request); nil leaves it unanswered.
    let acpmux: (@Sendable (String, Data) -> [Data])?
    let silentNotifications: Bool
    /// Macs whose dials the cmux service refuses as unauthorized (a revoked session).
    let refused: Set<String>
    /// Macs whose dials fail the way an unreachable host's do (presence online, nothing answers),
    /// after a wait as a real dial's timeout. `setUnreachable` fails a Mac's dials at once instead.
    let timesOut: Set<String>
    /// Whether no `daemon` channel answers a `ping` request, as on a link whose data waits
    /// behind an upload. The link's own ping (a control frame) still answers.
    var daemonPingsUnanswered = false

    init(screens: [String: String] = [:], acpmux: (@Sendable (String, Data) -> [Data])? = nil, silentNotifications: Bool = false,
         refused: Set<String> = [], unreachable: Set<String> = []) {
        self.screens = screens
        self.acpmux = acpmux
        self.silentNotifications = silentNotifications
        self.refused = refused
        self.timesOut = unreachable
    }

    func dialCount(_ macID: String) -> Int { lock.withLock { dials[macID] ?? 0 } }

    private var signaling = 0
    /// Prewarms and roams asked of the dialer: each opens the signaling socket.
    var signalingCount: Int { lock.withLock { signaling } }

    func prewarm(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        lock.withLock { signaling += 1 }
        return []
    }

    func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        lock.withLock { signaling += 1 }
        return []
    }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        let mac = endpoint.macDeviceID
        lock.withLock { dials[mac, default: 0] += 1 }
        if refused.contains(mac) {
            throw LinkError(code: LinkError.unauthorized, message: "signaling connect failed: 401 Unauthorized")
        }
        if timesOut.contains(mac) {
            // A real unreachable dial waits out its timeout before it fails; an instant throw left
            // `.connecting` for microseconds, too short for a test to see a redial.
            try await Task.sleep(for: .milliseconds(200)) // test: stands in for the dial timeout
            throw LinkError(code: "timeout", message: "the Mac didn't answer")
        }
        let screen = screens[mac] ?? mac
        let acpmux = acpmux
        let silentNotifications = silentNotifications
        let pingsUnanswered = daemonPingsUnanswered
        return MockMacLink(transport: transport) { service, data in
            if service == "acpmux", let acpmux { return acpmux(mac, data) }
            guard service == "daemon" else { return [] }
            return data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                if silentNotifications, object["cmd"] as? String == "list-notifications" { return nil }
                if pingsUnanswered, object["cmd"] as? String == "ping" { return nil }
                let line: String
                switch object["cmd"] as? String ?? "" {
                case "list-workspaces":
                    // Both Macs number their surfaces from 1: the same tab id `s1` on each.
                    line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"ws-\#(mac)","name":"\#(mac)","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":1,"kind":"pty","title":"zsh"}]}]}]}]}}"#
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                case "read-screen":
                    line = #"{"id":"\#(id)","ok":true,"data":{"text":"\#(screen)"}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }
}


/// Which Macs keep a link (PROTOCOL.md "One link per Mac"): bounded, lazy,
/// idle teardown.
@Suite struct MacLinkPolicyTests {
    let now = ContinuousClock.now
    let macs = [
        MacDevice(id: "m1", name: "One", isOnline: true), MacDevice(id: "m2", name: "Two", isOnline: true),
        MacDevice(id: "m3", name: "Three", isOnline: true), MacDevice(id: "m4", name: "Four", isOnline: false),
    ]

    @Test func everyShownMacIsLinkedFocusedFirst() {
        let decision = MacLinkPolicy().decide(macs: macs, focused: "m2", showing: ["m1", "m2", "m3"], lastShown: [:], now: now)
        #expect(decision.linked == ["m2", "m1", "m3"])
        #expect(decision.nextExpiry == nil)
    }

    /// Opening the Cloud sheet keeps the whole authenticated Mac directory
    /// shown, so selecting one Cloud VM cannot evict another Mac's link.
    @Test func cloudSheetKeepsOtherMacLinksShown() {
        let all = Set(macs.map(\.id))
        let decision = MacLinkPolicy(maxLinks: 4).decide(macs: macs, focused: "m1", showing: all, lastShown: [:], now: now)
        #expect(decision.linked == ["m1", "m2", "m3", "m4"])
    }

    /// Lazy: a Mac nothing shows, and never shown, is not dialed.
    @Test func aMacNothingShowsIsNotLinked() {
        let decision = MacLinkPolicy().decide(macs: macs, focused: "m1", showing: ["m1"], lastShown: [:], now: now)
        #expect(decision.linked == ["m1"])
    }

    /// Idle teardown: a Mac left keeps its link for `idleAfter`, then not.
    @Test func aMacLeftKeepsItsLinkUntilIdle() {
        let policy = MacLinkPolicy(idleAfter: .seconds(300))
        let left = now - .seconds(120)
        let kept = policy.decide(macs: macs, focused: "m1", showing: [], lastShown: ["m2": left], now: now)
        #expect(kept.linked == ["m1", "m2"])
        #expect(kept.nextExpiry == left + .seconds(300))
        let later = policy.decide(macs: macs, focused: "m1", showing: [], lastShown: ["m2": left], now: now + .seconds(181))
        #expect(later.linked == ["m1"])
        #expect(later.nextExpiry == nil)
    }

    /// Bounded: the focused Mac, then on screen, then the most recent, up to `maxLinks`.
    @Test func linksAreBounded() {
        let policy = MacLinkPolicy(maxLinks: 2)
        let decision = policy.decide(macs: macs, focused: "m3", showing: ["m1", "m2"], lastShown: [:], now: now)
        #expect(decision.linked == ["m3", "m1"])
        let recent = policy.decide(macs: macs, focused: "m1", showing: [],
                                   lastShown: ["m2": now - .seconds(10), "m3": now - .seconds(5)], now: now)
        #expect(recent.linked == ["m1", "m3"])
    }

    /// An offline Mac is never dialed ahead of an online one; the focused one
    /// stays targeted offline (its status says so).
    @Test func offlineMacsComeLast() {
        let policy = MacLinkPolicy(maxLinks: 2)
        #expect(policy.decide(macs: macs, focused: "m4", showing: [], lastShown: [:], now: now).linked == ["m4"])
        #expect(policy.decide(macs: macs, focused: "m1", showing: ["m4", "m2"], lastShown: [:], now: now).linked == ["m1", "m2"])
    }
}

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// The phone holds one link per online Mac at once (PROTOCOL.md "One link per
/// Mac"). Before, one link served the account: choosing a second Mac (opening
/// one of its workspaces) closed the first Mac's link, so its workspaces said
/// "Can't connect" and its terminals ended until it was chosen again.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct MultiMacLinkTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"

    func coordinator(store: AppStore, dialer: PerMacDialer, savedOnline: Bool = true) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-multimac-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: "t-multimac", teamName: "One",
            macs: [MacDevice(id: "m1", name: "Aziz's MacBook Pro", isOnline: savedOnline), MacDevice(id: "m2", name: "MacBook Pro", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: saved), "m2": .init(workspaces: [], savedAt: saved)]
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
    }

    func emptyStore() -> AppStore {
        AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
    }

    func settle(_ done: () -> Bool) async {
        // No deadline of its own: 3000 sleeps ended before a busy kit run's main actor had
        // applied the state waited for (cmux#40635). The suite's time limit bounds a hang.
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    /// Lets every pending hop run, for checks that nothing changes.
    func drain() async {
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(2)) } // test: a window for a hop that must not come; load only shortens it
    }

    /// The user's report: two Macs online, and only the one whose workspace was
    /// opened last stays connected. Opening the second Mac's workspace must not
    /// close the first Mac's link.
    @Test func choosingTheSecondMacKeepsTheFirstLinked() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected }
        #expect(store.macConnection["m1"] == .connected)

        live.select(macID: "m2")
        await settle { store.macConnection["m2"] == .connected }
        await drain()
        #expect(store.macConnection["m2"] == .connected)
        #expect(store.macConnection["m1"] == .connected)
        // The first Mac's link was never closed and redialed.
        #expect(dialer.dialCount("m1") == 1)
        #expect(dialer.dialCount("m2") == 1)
        // Both Macs' workspaces are live at once.
        await settle { store.macDataPhase("m1") == .live && store.macDataPhase("m2") == .live }
        #expect(store.macDataPhase("m1") == .live)
        #expect(store.macDataPhase("m2") == .live)

        // Back to the first Mac: nothing redials either.
        live.select(macID: "m1")
        await drain()
        #expect(dialer.dialCount("m1") == 1)
        #expect(dialer.dialCount("m2") == 1)
        #expect(store.macConnection["m2"] == .connected)
    }
    /// A terminal tab opens its channels on its own Mac's link, even when tab ids
    /// repeat across Macs (both Macs number their surfaces from 1) and the other
    /// Mac is focused.
    @Test func aTerminalReadsItsOwnMac() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let live = coordinator(store: store, dialer: PerMacDialer(screens: ["m1": "first Mac", "m2": "second Mac"]))
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macDataPhase("m1") == .live && store.macDataPhase("m2") == .live }
        live.select(macID: "m2")
        await drain()
        #expect(await live.terminalScreenText(tabID: "s1", macID: "m1") == "first Mac")
        #expect(await live.terminalScreenText(tabID: "s1", macID: "m2") == "second Mac")
        #expect(live.terminalSession(tabID: "s1", programName: "zsh", macID: "m1")?.macName == "Aziz's MacBook Pro")
        #expect(live.terminalSession(tabID: "s1", programName: "zsh", macID: "m2")?.macName == "MacBook Pro")
    }

    /// A notification names the originating Mac. A stale push cannot use a
    /// tab on another Mac, including when the same surface id exists on both.
    @Test func notificationDestinationIsScopedToItsMac() async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let live = coordinator(store: store, dialer: PerMacDialer())
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macDataPhase("m1") == .live && store.macDataPhase("m2") == .live }
        let workspace = try #require(store.workspaces.first { $0.macID == "m1" })
        let tab = try #require(workspace.tabs.first)
        let destination = AgentChatDestination(workspaceID: workspace.id, tabID: tab.id)

        #expect(live.destination(sessionID: nil, workspaceID: workspace.id, tabID: tab.id, macID: "m1") == destination)
        #expect(live.destination(sessionID: nil, workspaceID: workspace.id, tabID: tab.id, macID: "m2") == nil)
        // An ordinary deep link has no source Mac; keep its existing lookup.
        #expect(live.destination(sessionID: nil, workspaceID: workspace.id, tabID: tab.id) == destination)
    }

    /// Lazy and idle: a Mac no screen shows closes its link after the idle
    /// window, quietly (its list is last-known, not "Can't connect"), and opens
    /// it again when it is shown.
    @Test func aMacLeftAloneClosesItsLinkAndReopensWhenShown() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.linkPolicy = MacLinkPolicy(idleAfter: .milliseconds(200))
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected && store.macConnection["m2"] == .connected }
        // Only the first Mac's workspace is on screen now.
        live.showing(macIDs: ["m1"])
        await settle { store.macConnection["m2"] == nil }
        #expect(store.macConnection["m2"] == nil)
        #expect(store.macDataPhase("m2") == .cached(.idle))
        #expect(store.macConnection["m1"] == .connected)
        #expect(dialer.dialCount("m1") == 1)
        // The Workspaces list again: the second Mac's link opens again.
        live.showing(macIDs: nil)
        await settle { store.macConnection["m2"] == .connected }
        #expect(store.macConnection["m2"] == .connected)
        #expect(dialer.dialCount("m2") == 2)
    }

    /// A Mac whose dials the service refuses even with a refreshed token is
    /// signed out. Closing its link as idle (`applyLinks`) and showing it
    /// again must not redial it: only a new sign-in does.
    @Test func aSignedOutMacStaysSignedOutWhenItsIdleLinkReopens() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(refused: ["m2"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.linkPolicy = MacLinkPolicy(idleAfter: .milliseconds(200))
        live.showing(macIDs: nil)
        // The store hears a phase one main-actor hop after the link (observe(_:)'s onChange Task), so wait
        // for the store too: on a busy runner the phase alone settled while m2 still read .connecting.
        await settle {
            store.macConnection["m1"] == .connected && live.sessions["m2"]?.link.phase == .signedOut
                && store.macConnection["m2"] == .failed("Signed out")
        }
        #expect(live.sessions["m2"]?.link.phase == .signedOut)
        #expect(store.macConnection["m2"] == .failed("Signed out"))
        // The first refusal, then one dial with a refreshed token.
        #expect(dialer.dialCount("m2") == 2)
        // Only the first Mac on screen: the second's link closes as idle.
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m2"]?.link.target == nil }
        #expect(live.sessions["m2"]?.link.target == nil)
        // Shown again: still signed out, and no dial.
        live.showing(macIDs: nil)
        await drain()
        #expect(dialer.dialCount("m2") == 2)
        #expect(live.sessions["m2"]?.link.phase == .signedOut)
        #expect(store.macConnection["m1"] == .connected)
    }

    /// A revoked session opens no signaling socket from the app's lifecycle:
    /// a foreground prewarms nothing and a network change roams nothing, so the
    /// refused token is never sent again (review F1 of #40493).
    @Test func aRevokedSessionOpensNoSignalingOnForegroundOrNetworkChange() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(refused: ["m2"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected && live.sessions["m2"]?.link.phase == .signedOut }
        #expect(live.sessions["m2"]?.link.phase == .signedOut)
        #expect(live.sessionRevoked)
        await drain()
        let before = dialer.signalingCount
        live.background()
        live.foreground()
        live.networkPathChanged(.changed("wifi"))
        // Past the roam's settle, and the detached prewarm and roam.
        try? await Task.sleep(for: LinkController.networkSettle + .milliseconds(200))
        await drain()
        #expect(dialer.signalingCount == before)
        #expect(dialer.dialCount("m2") == 2)
        #expect(live.sessions["m2"]?.link.phase == .signedOut)
    }

    /// Transport settings reach every Mac's link.
    @Test func aTransportChangeRedialsEveryLink() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected && store.macConnection["m2"] == .connected }
        live.setTransport(.webRTC)
        await settle { dialer.dialCount("m1") == 2 && dialer.dialCount("m2") == 2 }
        #expect(dialer.dialCount("m1") == 2)
        #expect(dialer.dialCount("m2") == 2)
        #expect(live.sessions.values.allSatisfy { $0.link.transport == .webRTC })
    }
    /// Setup's Continue on Connect your Mac (review of cmux#45856): one Mac allowing the phone is
    /// enough to go on, so Home must open on that Mac, not on a focused Mac the phone can't use.
    /// The focused Mac here never answers its dials; the other allows the phone.
    @Test func continueFocusesTheMacThatAllowedThePhone() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(unreachable: ["m1"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { live.macAccess["m2"] == .allowed && live.linkTrouble(macID: "m1") == .unreachable }
        #expect(live.focusedMacID == "m1")
        #expect(live.macAccess["m1"] == nil)
        // The page says the focused Mac can't be reached instead of "Connecting…" forever.
        #expect(live.linkTrouble(macID: "m1") == .unreachable)
        #expect(live.linkTrouble(macID: "m2") == nil)
        #expect(Set(live.ownOnlineMacs.map(\.id)) == ["m1", "m2"])

        live.focusAllowedMac()
        await settle { live.focusedMacID == "m2" }
        #expect(live.focusedMacID == "m2")
        // The choice is remembered for the team, as a tap on the Mac would be.
        #expect(UserDefaults.standard.string(forKey: key) == "m2")
    }

    /// The focused Mac allowed the phone: Continue keeps it.
    @Test func continueKeepsAFocusedMacThatAllowedThePhone() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { live.macAccess["m1"] == .allowed && live.macAccess["m2"] == .allowed }
        live.focusAllowedMac()
        await drain()
        #expect(live.focusedMacID == "m1")
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    /// Only Macs with a link get a row on Connect your Mac: a Mac past `maxLinks` never dials, so
    /// nothing could ever answer for it (review of cmux#45856: it spun on "Connecting…").
    @Test func setupListsOnlyTheMacsItDials() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.linkPolicy = MacLinkPolicy(maxLinks: 1)
        await settle { store.macConnection["m1"] == .connected }
        live.showing(macIDs: nil)
        await drain()
        #expect(live.ownOnlineMacs.map(\.id) == ["m1"])
        #expect(dialer.dialCount("m2") == 0)
    }

    /// A Mac that never answers stays "Can't reach" through its redials (second review of
    /// cmux#45856): the phase is `.connecting` again during each redial, and keying the row on
    /// `.waiting` alone flipped it back to "Connecting…" and took its Try Again away.
    @Test func anUnreachableMacStaysUnreachableWhileItRedials() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(unreachable: ["m1"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { live.linkTrouble(macID: "m1") == .unreachable }
        let dials = dialer.dialCount("m1")
        // The next redial (after a 1 s backoff): mid-dial, the Mac is still unreachable.
        await settle {
            if case .connecting? = live.sessions["m1"]?.link.phase, dialer.dialCount("m1") > dials { true } else { false }
        }
        #expect(live.linkTrouble(macID: "m1") == .unreachable)
        // Try Again mid-dial starts the dial over at once (`.foreground` did nothing while connecting).
        let before = dialer.dialCount("m1")
        live.retry(macID: "m1")
        await settle { dialer.dialCount("m1") > before }
        #expect(dialer.dialCount("m1") > before)
    }

    /// The Mac goes offline after failing: when it comes back, its first dial is "Connecting…",
    /// not "Can't reach" from before (third review of cmux#45856).
    @Test func aFailureBeforeTheMacWentOfflineIsForgotten() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(unreachable: ["m1"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { live.linkTrouble(macID: "m1") == .unreachable }
        live.sessions["m1"]?.link.send(.target(LinkMachine.Target(macID: "m1", name: "Aziz's MacBook Pro", isOnline: false)))
        await settle { live.sessions["m1"]?.link.phase == .macOffline }
        #expect(live.sessions["m1"]?.link.lastFailure == nil)
        #expect(live.linkTrouble(macID: "m1") == nil)
    }

    /// The account's session ended (the service refuses even a fresh token): the row says to sign in
    /// again, not "Can't reach" with a Try Again that can never work.
    @Test func aSignedOutLinkSaysSignInAgain() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer(refused: ["m1"])
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { live.sessions["m1"]?.link.phase == .signedOut }
        #expect(live.linkTrouble(macID: "m1") == .signedOut)
    }

    /// Lazy from launch: before the screens say what they show, only the
    /// focused Mac dials.
    @Test func onlyTheFocusedMacDialsAtLaunch() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected }
        await drain()
        #expect(dialer.dialCount("m1") == 1)
        #expect(dialer.dialCount("m2") == 0)
        // Retry on the second Mac opens its link without moving the focus.
        live.retry(macID: "m2")
        await settle { store.macConnection["m2"] == .connected }
        #expect(store.macConnection["m2"] == .connected)
        #expect(live.focusedMacID == "m1")
    }

    /// Leo, cold open into a browser tab, then the terminal: "It just says like, you know,
    /// cosmic gray is offline or something. But like clearly it wasn't". The saved snapshot
    /// (stale presence) says the Mac is offline: launch dials it anyway, the browser and
    /// the terminal share that one link, and the terminal never says offline before a
    /// dial has really failed.
    @Test func coldOpenIntoBrowserThenTerminalDialsAndNeverSaysOffline() async {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer, savedOnline: false)
        defer { live.stop() }
        // The browser tab opens first, before anything connected.
        _ = await live.browserLink(macID: "m1")
        // The flag every terminal of the Mac reads, from launch until the Mac is live.
        var saidOffline = live.sessions["m1"]?.terminalsOffline ?? false
        await settle {
            saidOffline = saidOffline || (live.sessions["m1"]?.terminalsOffline ?? false)
            return store.macDataPhase("m1") == .live
        }
        #expect(store.macConnection["m1"] == .connected)
        #expect(dialer.dialCount("m1") == 1)
        #expect(!saidOffline)
        // Then the terminal: it rides the same link, and is not offline.
        let terminal = live.terminalSession(tabID: "s1", programName: "zsh", macID: "m1")
        #expect(terminal != nil)
        if let terminal, case .offline = terminal.connectionState { Issue.record("terminal says offline on a live link") }
        // Opening the browser tab again does not dial a second link.
        _ = await live.browserLink(macID: "m1")
        await drain()
        #expect(dialer.dialCount("m1") == 1)
    }

    @Test func bannerRetryRedialsTheFocusedMacAndKeepsErrorsInDiagnostics() async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected }
        let session = try #require(live.sessions["m1"])
        session.outdated = false
        session.chatsError = "acpmux channel closed"
        session.daemonError = "list-workspaces reply is not an object"
        live.phaseChanged(session)
        #expect(store.macLinkStatus["m1"] == "Connected")
        #expect(store.macLinkDiagnostics["m1"]?.contains("acpmux channel closed") == true)
        #expect(store.macLinkDiagnostics["m1"]?.contains("list-workspaces reply is not an object") == true)

        // Fail a redial synchronously so Retry must bypass its backoff.
        let link = session.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        guard case .waiting = link.phase else {
            Issue.record("expected retry backoff")
            return
        }
        let generation = link.dialGeneration
        // Exercise Retry before the asynchronous phase observer publishes a banner.
        live.banner = nil
        live.retryConnection()
        #expect(link.dialGeneration > generation)
        guard case .connecting = link.phase else {
            Issue.record("Retry did not begin a dial")
            return
        }
        #expect(live.focusedMacID == "m1")
        #expect(dialer.dialCount("m2") == 0)
    }

    @Test func bannerRetryKeepsItsMacWhenFocusChanges() async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["m1"] == .connected && store.macConnection["m2"] == .connected }
        let first = try #require(live.sessions["m1"])
        let second = try #require(live.sessions["m2"])
        let link = first.link
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        guard case .waiting = link.phase else {
            Issue.record("expected retry backoff")
            return
        }
        // Publish the waiting phase synchronously: link observation otherwise
        // runs after this MainActor test yields, which would test the fallback.
        // The link has been down past the reconnect toast's grace (`LinkNoticeGrace`), so it shows.
        first.linkDownSince = ContinuousClock.now - .seconds(10)
        live.phaseChanged(first)
        try #require(live.banner?.identity == "m1")
        // The displayed banner still belongs to m1 when focus moves to m2.
        live.focusedMacID = "m2"
        let firstGeneration = link.dialGeneration
        let secondGeneration = second.link.dialGeneration
        live.retryConnection()
        #expect(link.dialGeneration > firstGeneration)
        #expect(second.link.dialGeneration == secondGeneration)
        #expect(live.focusedMacID == "m2")
    }

    /// ios-link-stability: a redial of a Mac this phone was linked to (back from the background,
    /// a dead path) said "Reconnecting…" at once and "Connected" a second later, on every return to
    /// the app. Within the banner's grace (``LinkNoticeGrace/delay``) the banner stays away and the
    /// header keeps "Connected"; past it both say "Reconnecting…", and a redial that keeps failing
    /// still ends with the banner's Retry (hidden words keep Retry).
    @Test func aRedialOfALinkedMacIsQuietUntilTheBoundAndThenOffersRetry() async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let dialer = PerMacDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected && store.macDataPhase("m1") == .live }
        let session = try #require(live.sessions["m1"])
        try #require(live.focused === session)
        try #require(store.macDataPhase("m1") == .live)
        session.outdated = false
        let link = session.link
        // The link drops; the redial and its silent retry fail: a retry waits out its backoff.
        link.send(.linkDropped(generation: link.dialGeneration, reason: "dropped"))
        live.phaseChanged(session)
        #expect(live.banner == nil, "no banner the moment a redial starts")
        #expect(store.macLinkStatus["m1"] == "Connected")
        #expect(store.macDataPhase("m1") == .live, "the list is not dimmed the moment a redial starts")
        #expect(store.macConnection["m1"] == .connected)
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        guard case .waiting = link.phase else {
            Issue.record("expected retry backoff")
            return
        }
        live.phaseChanged(session)
        #expect(live.banner == nil, "none while the retry is within the quiet")
        #expect(store.macLinkStatus["m1"] == "Connected")
        #expect(store.macDataPhase("m1") == .live)
        // Past the quiet: the banner and the header say it.
        session.linkDownSince = ContinuousClock.now - LinkNoticeGrace.delay - .milliseconds(1)
        live.phaseChanged(session)
        #expect(live.banner?.text == "Reconnecting…")
        #expect(live.banner?.identity == "m1")
        #expect(store.macLinkStatus["m1"] == "Reconnecting…")
        #expect(store.macDataPhase("m1").isStale, "past the grace the list is last-known, with the banner")
        #expect(store.macConnection["m1"] == .failed("Offline"))
        // Still failing after the first redials: the banner offers Retry.
        for _ in 0..<LiveCoordinator.reconnectingAttempts {
            link.send(.retryDue(generation: link.dialGeneration))
            link.send(.dialFailed(generation: link.dialGeneration, reason: "timeout"))
        }
        live.phaseChanged(session)
        #expect(live.banner?.offersRetry == true, "\(String(describing: live.banner))")
    }

    /// ios-link-stability soak: a long return whose old link answered first kept that link (make
    /// before break), but its list had gone last-known and read "Updating…", dimmed, until the
    /// Mac's next change. The kept link's list is live again; a list the link no longer serves
    /// stays last-known for its own rebind.
    @Test func aKeptLinksListIsLiveAgain() async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let live = coordinator(store: store, dialer: PerMacDialer())
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected && store.macDataPhase("m1") == .live }
        let session = try #require(live.sessions["m1"])
        try #require(session.workspaces.daemon != nil)
        // The redial outlasted the grace: the list went last-known.
        store.handleMacData(.disconnected(at: Date()), macID: "m1")
        store.handleMacData(.connecting, macID: "m1")
        // A refresh can still have its marker when the kept channel restores the cached rows.
        store.setMacListReading(true, macID: "m1")
        try #require(store.macDataPhase("m1").isStale)
        live.linkKept(session)
        #expect(store.macDataPhase("m1") == .live)
        #expect(!store.macListReading.contains("m1"), "a complete kept list is no longer updating")
        // The list's channel was lost under the link: its rebind says when it is live, not this.
        store.handleMacData(.disconnected(at: Date()), macID: "m1")
        session.workspacesLost = true
        live.linkKept(session)
        #expect(store.macDataPhase("m1").isStale)
    }

    @Test(arguments: [false, true])
    func bannerRetryRestartsDiscoveryWithoutATarget(hasSession: Bool) async throws {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let live = coordinator(store: store, dialer: PerMacDialer())
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected }
        try #require(live.registeredTeamID == store.activeTeamID)
        if hasSession {
            let session = try #require(live.sessions["m1"])
            session.link.send(.target(nil))
            try #require(session.link.target == nil)
            live.focusedMacID = "m1"
        } else {
            live.focusedMacID = "missing-session"
            try #require(live.focused === live.idleSession)
        }
        live.banner = nil
        store.teamDataState = .failed

        live.retryConnection()

        // Discovery must re-register and reload the team, not just touch a link.
        #expect(live.registeredTeamID == nil)
        #expect(store.teamDataState == .loading)
        #expect(live.focusedMacID == nil)
    }

    /// Review blocker: a chat tab id repeats across Macs; each Mac's chat is its own.
    @Test func chatsOfTwoMacsWithTheSameTabIDAreSeparate() {
        let sessions = AgentSessionDirectory()
        func summary(_ mac: String) -> AgentSessionSummary {
            AgentSessionSummary(id: "s3", name: "chat", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w",
                                macName: mac, macID: mac)
        }
        let first = sessions.store(for: summary("m1"))
        let second = sessions.store(for: summary("m2"))
        #expect(first !== second)
        #expect(sessions.existingStore(id: "s3", macID: "m1") === first)
        sessions.invalidate(id: "s3", macID: "m2")
        #expect(sessions.existingStore(id: "s3", macID: "m1") === first)
        #expect(sessions.existingStore(id: "s3", macID: "m2") == nil)
    }

    /// Review major: a streamed browser tab opens on its own Mac's link, never
    /// the focused one, and same-id tabs of two Macs are two pages.
    @Test func browserTabsStreamFromTheirOwnMac() {
        let directory = StreamedBrowserDirectory()
        directory.opener = { nil }
        directory.macOpener = { _ in nil }
        let first = directory.model(tab: "s9", url: nil, macID: "m1")
        let second = directory.model(tab: "s9", url: nil, macID: "m2")
        #expect(first != nil && second != nil && first !== second)
        #expect(directory.model(tab: "s9", url: nil, macID: "m1") === first)
        directory.drop(tab: "s9", macID: "m2")
        #expect(directory.model(tab: "s9", url: nil, macID: "m1") === first)
        directory.reset()
    }
}
#endif

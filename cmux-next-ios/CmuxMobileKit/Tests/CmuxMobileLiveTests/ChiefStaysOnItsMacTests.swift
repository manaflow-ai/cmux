import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Which Mac Chief belongs to (``LinkMachine/chiefMac(current:picked:focused:listed:)``). Each Mac
/// (each build) runs its own Chief with its own conversation. Chief used to follow the focus, and
/// the focus falls to any other online Mac when the picked one drops off, so a moment without the
/// link showed another Mac's Chief in place of the conversation the person was in (Aziz,
/// 2026-12-13: "when my phone isnt connected to my mac for even a moment i get shown a placeholder
/// chief conversation").
@Suite struct ChiefMacRuleTests {
    /// The focus fell to another Mac: Chief stays on the picked one, and on the one it is on when
    /// nothing was picked.
    @Test func chiefStaysWhenTheFocusFalls() {
        #expect(LinkMachine.chiefMac(current: "mine", picked: "mine", focused: "other", listed: ["mine", "other"]) == "mine")
        #expect(LinkMachine.chiefMac(current: "mine", picked: nil, focused: "other", listed: ["mine", "other"]) == "mine")
    }

    /// The person picked another Mac ("Chief on", the Workspaces filter, one of its workspaces):
    /// Chief moves to it, whichever Mac has the focus.
    @Test func chiefMovesToThePickedMac() {
        #expect(LinkMachine.chiefMac(current: "mine", picked: "other", focused: "other", listed: ["mine", "other"]) == "other")
        #expect(LinkMachine.chiefMac(current: "mine", picked: "other", focused: "mine", listed: ["mine", "other"]) == "other")
    }

    /// No Mac yet, or its Mac left the list (deleted, another team): the focused one.
    @Test func chiefTakesTheFocusWhenItHasNoMac() {
        #expect(LinkMachine.chiefMac(current: nil, picked: nil, focused: "other", listed: ["mine", "other"]) == "other")
        #expect(LinkMachine.chiefMac(current: "gone", picked: "gone", focused: "other", listed: ["other"]) == "other")
        #expect(LinkMachine.chiefMac(current: "mine", picked: "gone", focused: "other", listed: ["mine", "other"]) == "mine")
        #expect(LinkMachine.chiefMac(current: nil, picked: nil, focused: nil, listed: []) == nil)
    }
}

/// Dials a mock link per Mac, fails the dials of the Macs that are down, and counts each Mac's
/// requests on the `chief` service (the channel Chief opens on the Mac it runs on).
final class ChiefCountingDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var down: Set<String> = []
    private var chief: [String: Int] = [:]
    private var dialed: [String: Int] = [:]

    func setDown(_ macID: String, _ isDown: Bool) {
        lock.withLock { if isDown { down.insert(macID) } else { down.remove(macID) } }
    }

    /// Requests Mac `macID` got on its `chief` service.
    func chiefRequests(_ macID: String) -> Int { lock.withLock { chief[macID] ?? 0 } }

    /// Dials asked for Mac `macID`, the failed ones too.
    func dials(_ macID: String) -> Int { lock.withLock { dialed[macID] ?? 0 } }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        let mac = endpoint.macDeviceID
        lock.withLock { dialed[mac, default: 0] += 1 }
        if lock.withLock({ down.contains(mac) }) {
            throw LinkError(code: "timeout", message: "the Mac didn't answer")
        }
        return MockMacLink(transport: transport) { [weak self] service, data in
            if service == "chief" {
                self?.lock.withLock { self?.chief[mac, default: 0] += 1 }
                // Chief never answers here: the phone keeps waiting for it on this Mac.
                return []
            }
            guard service == "daemon" else { return [] }
            return data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                let line: String
                switch object["cmd"] as? String ?? "" {
                case "list-workspaces":
                    line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[]}}"#
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }
}

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// The coordinator keeps Chief on its Mac when that Mac's link drops and the focus falls to
/// another Mac that is online.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ChiefStaysOnItsMacTests {
    static let team = "t-chiefmac"
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"
    let key = "cmuxMobile.live.mac.\(ChiefStaysOnItsMacTests.team)"

    func macs(mineOnline: Bool) -> [MacDevice] {
        [MacDevice(id: "mine", name: "Studio", isOnline: mineOnline), MacDevice(id: "other", name: "MacBook Pro", isOnline: true)]
    }

    func coordinator(store: AppStore, dialer: ChiefCountingDialer) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-chiefmac-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: Self.team, teamName: "One", macs: macs(mineOnline: true), linkedMacID: "mine",
            workspaces: ["mine": .init(workspaces: [], savedAt: saved), "other": .init(workspaces: [], savedAt: saved)]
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

    func settle(_ done: () -> Bool) async {
        // No deadline of its own (cmux#40635): the suite's time limit bounds a hang.
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    /// Lets every pending hop run, for checks that nothing changes.
    func drain() async {
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(2)) } // test: a window for a hop that must not come; load only shortens it
    }

    /// Chief's Mac drops its link and reads offline, with another Mac online: the focus falls to
    /// the other Mac, as before. `picked`: whether the person picked Chief's Mac for the team.
    func chiefStaysThroughADrop(picked: Bool) async throws {
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        if picked { UserDefaults.standard.set("mine", forKey: key) }
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let dialer = ChiefCountingDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macConnection["mine"] == .connected && store.macConnection["other"] == .connected }
        // Chief opened on its Mac, and only there.
        await settle { dialer.chiefRequests("mine") >= 1 }
        #expect(live.focusedMacID == "mine")
        #expect(live.chiefHomeID == "mine")
        #expect(dialer.chiefRequests("other") == 0)

        // The link to Chief's Mac drops, its redials fail, and presence calls it offline.
        dialer.setDown("mine", true)
        let mine = try #require(live.sessions["mine"])
        mine.link.send(.linkDropped(generation: mine.link.dialGeneration, reason: "dropped"))
        store.setMacs(macs(mineOnline: false), teamID: Self.team)
        live.retarget()
        // The focus is on the Mac that is there. Chief is not: it stays with its own Mac.
        #expect(live.focusedMacID == "other")
        #expect(live.chiefHomeID == "mine")
        await drain()
        #expect(dialer.chiefRequests("other") == 0)

        // Try Again (Chief's "Not Connected" state and its toast): the link to Chief's Mac is
        // dialed again, and nothing is asked of the other Mac.
        let dialed = dialer.dials("mine")
        live.retryChief()
        await settle { dialer.dials("mine") > dialed }
        #expect(live.chiefHomeID == "mine")
        #expect(dialer.chiefRequests("other") == 0)

        // Its Mac is back: Chief opens on it again, whatever the focus did meanwhile.
        let before = dialer.chiefRequests("mine")
        dialer.setDown("mine", false)
        store.setMacs(macs(mineOnline: true), teamID: Self.team)
        live.retarget()
        await settle { dialer.chiefRequests("mine") > before }
        #expect(live.chiefHomeID == "mine")
        #expect(dialer.chiefRequests("other") == 0)

        // The person picks the other Mac: Chief moves to it.
        live.select(macID: "other")
        #expect(live.chiefHomeID == "other")
        await settle { dialer.chiefRequests("other") >= 1 }
        #expect(dialer.chiefRequests("other") >= 1)
    }

    @Test func chiefStaysOnThePickedMacWhenItsLinkDrops() async throws {
        try await chiefStaysThroughADrop(picked: true)
    }

    @Test func chiefStaysOnItsMacWhenNothingWasPicked() async throws {
        try await chiefStaysThroughADrop(picked: false)
    }
}
#endif

import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// Every Mac listing may carry why the Mac is offline (PROTOCOL.md "Why a Mac is offline"):
/// `offlineReason` (`quit`, `sleep`, `connections_off`, `signed_out`) and `offlineAt`. The phone
/// reads it from the signaling `hello` and `presence` frames, `GET /v1/me/macs` (and the team's and
/// the bootstrap's copies, all `LiveAPI.Mac`) and `GET /v1/me/devices`.
@Suite struct MacOfflineReasonWireTests {
    @Test func helloAndPresenceCarryTheReason() throws {
        let hello = Data(#"""
        {"type":"hello","you":"p1","macs":[
          {"deviceId":"m1","name":"Studio","online":false,"lastSeenAt":"2026-12-04T10:00:00.000Z","offlineReason":"quit","offlineAt":"2026-12-04T10:00:00.000Z"},
          {"deviceId":"m2","name":"Laptop","online":true,"offlineReason":"sleep","offlineAt":"2026-12-04T09:00:00Z"},
          {"deviceId":"m3","name":"mini","online":false,"offlineReason":"lunch"},
          {"deviceId":"m4","name":"iMac","online":false}
        ]}
        """#.utf8)
        guard case .hello(_, let macs) = SignalFrame.parse(hello) else { Issue.record("no hello"); return }
        #expect(macs.map(\.offlineReason) == ["quit", "sleep", "lunch", nil])
        #expect(macs.map(\.reading) == [
            MacPresenceReading(online: false, offlineReason: "quit"),
            MacPresenceReading(online: true, offlineReason: "sleep"),
            MacPresenceReading(online: false, offlineReason: nil),
            MacPresenceReading(online: false, offlineReason: nil),
        ])
        #expect(macs[0].reading.offlineReason == .quit)
        // Listed online with `sleep`: asleep, so offline to the phone.
        #expect(macs[1].reading.isOnline == false && macs[1].reading.offlineReason == .sleep)
        // An asleep Mac listed online has no lastSeenAt: when it said so stands in.
        #expect(macs[1].lastSeenOrOfflineDate == LiveAPI.parseDate("2026-12-04T09:00:00Z"))
        #expect(macs[0].lastSeenOrOfflineDate == LiveAPI.parseDate("2026-12-04T10:00:00.000Z"))
        #expect(macs[3].lastSeenOrOfflineDate == nil)

        for word in ["quit", "sleep", "connections_off", "signed_out"] {
            let presence = Data(#"{"type":"presence","mac":{"deviceId":"m1","name":"Studio","online":false,"offlineReason":"\#(word)","offlineAt":"2026-12-04T10:00:00Z"}}"#.utf8)
            guard case .presence(let mac) = SignalFrame.parse(presence) else { Issue.record("no presence"); return }
            #expect(mac.reading.offlineReason == MacOfflineReason(rawValue: word))
            #expect(mac.offlineAt == "2026-12-04T10:00:00Z")
        }
        // A presence frame without the reason (the Mac came back): none, as before.
        let back = Data(#"{"type":"presence","mac":{"deviceId":"m1","name":"Studio","online":true}}"#.utf8)
        #expect(SignalFrame.parse(back) == .presence(LiveAPI.Mac(deviceId: "m1", name: "Studio", online: true)))
    }

    @Test func theDeviceListCarriesTheReason() throws {
        let json = Data(#"""
        {"devices":[
          {"deviceId":"m1","kind":"mac","name":"Studio","teamId":"t1","online":false,"offlineReason":"connections_off","offlineAt":"2026-12-04T10:00:00Z"},
          {"deviceId":"m2","kind":"mac","name":"Laptop","teamId":"t1","online":true,"offlineReason":"sleep"},
          {"deviceId":"p1","kind":"phone","name":"iPhone","teamId":"t1"}
        ]}
        """#.utf8)
        struct Reply: Decodable { var devices: [LiveAPI.Device] }
        let devices = try JSONDecoder().decode(Reply.self, from: json).devices
        #expect(devices[0].reading == MacPresenceReading(online: false, offlineReason: "connections_off"))
        #expect(devices[0].lastSeenOrOfflineDate == LiveAPI.parseDate("2026-12-04T10:00:00Z"))
        #expect(devices[1].reading.isOnline == false && devices[1].reading.offlineReason == .sleep)
        #expect(devices[2].offlineReason == nil)
    }
}

#if os(iOS)
/// The coordinator's Mac lists take the reason through the one rule (``MacPresenceReading``): an
/// asleep Mac listed online is offline in the store, so nothing dials it, and a later look without
/// the reason clears it.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct MacOfflineReasonCoordinatorTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"

    func coordinator(store: AppStore) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-reason-\(UUID().uuidString)")
        return LiveCoordinator(
            store: store, api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: MockDialer(fail: false),
            feedStore: FeedStore(items: []), snapshots: LiveSnapshotStore(directory: directory)
        )
    }

    @Test func discoveryStoresEachMacsReason() async {
        let first = #"""
        {"macs":[
          {"deviceId":"m1","name":"Studio","online":true,"offlineReason":"sleep","offlineAt":"2026-12-04T09:00:00Z","teamId":"t1"},
          {"deviceId":"m2","name":"Laptop","online":false,"lastSeenAt":"2026-12-04T08:00:00Z","offlineReason":"quit","teamId":"t1"},
          {"deviceId":"m3","name":"mini","online":false,"offlineReason":"lunch","teamId":"t1"},
          {"deviceId":"m4","name":"iMac","online":true,"offlineReason":"signed_out","teamId":"t1"}
        ]}
        """#
        let second = #"""
        {"macs":[
          {"deviceId":"m1","name":"Studio","online":true,"teamId":"t1"},
          {"deviceId":"m2","name":"Laptop","online":false,"lastSeenAt":"2026-12-04T08:00:00Z","teamId":"t1"},
          {"deviceId":"m3","name":"mini","online":false,"offlineReason":"connections_off","teamId":"t1"},
          {"deviceId":"m4","name":"iMac","online":false,"offlineReason":"signed_out","teamId":"t1"}
        ]}
        """#
        let calls = Counter()
        ServiceStub.install(host: host) { request in
            guard request.url?.path() == "/v1/me/macs" else { return nil }
            return .init(body: calls.increment() == 1 ? first : second)
        }
        let store = AppStore(teams: [Team(id: "t1", name: "One")], activeTeamID: "t1", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = coordinator(store: store)
        defer { live.stop() }
        await live.discoverOnce()
        func mac(_ id: String) -> MacDevice? { store.teams.flatMap(\.macs).first { $0.id == id } }
        // Online + sleep: asleep (offline, nothing to dial), with when it said so as its last-seen time.
        #expect(mac("m1")?.isOnline == false)
        #expect(mac("m1")?.offlineReason == .sleep)
        #expect(mac("m1")?.lastSeenAt == LiveAPI.parseDate("2026-12-04T09:00:00Z"))
        #expect(mac("m2")?.isOnline == false && mac("m2")?.offlineReason == .quit)
        #expect(mac("m3")?.offlineReason == nil)
        // Any other reason on an online Mac is ignored: online.
        #expect(mac("m4")?.isOnline == true && mac("m4")?.offlineReason == nil)

        await live.discoverOnce()
        // Awake again, and the reasons a look no longer carries are gone.
        #expect(mac("m1")?.isOnline == true && mac("m1")?.offlineReason == nil)
        #expect(mac("m2")?.offlineReason == nil)
        #expect(mac("m3")?.offlineReason == .connectionsOff)
        #expect(mac("m4")?.isOnline == false && mac("m4")?.offlineReason == .signedOut)
    }
}
#endif

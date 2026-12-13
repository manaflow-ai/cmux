import CmuxMobileModel
import Foundation
import Testing

/// Why a Mac is offline (PROTOCOL.md "Why a Mac is offline"; Aziz, 2026-12-04: the phone says
/// exactly why a Mac is unreachable instead of "Your Macs are offline"). Every Mac listing may carry
/// `offlineReason`; the phone reads it through one rule (``MacPresenceReading``) and says it in one
/// set of words (``MacOfflineCopy``, ``MacOfflineReason/detail``).
@Suite struct MacOfflineReasonTests {
    // MARK: The service's words

    @Test func readsEachWordTheServiceSends() {
        #expect(MacOfflineReason(wire: "quit") == .quit)
        #expect(MacOfflineReason(wire: "sleep") == .sleep)
        #expect(MacOfflineReason(wire: "connections_off") == .connectionsOff)
        #expect(MacOfflineReason(wire: "signed_out") == .signedOut)
        #expect(MacOfflineReason.allCases.map(\.rawValue) == ["quit", "sleep", "connections_off", "signed_out"])
    }

    /// A word this build does not know (a newer service's), or none, is no reason: the phone then
    /// says only that the Mac is offline, never a guess.
    @Test func anUnknownOrMissingWordIsNoReason() {
        for word in [nil, "", "lunch", "<b>lunch</b>", "Quit", "SLEEP", "connections-off", "signedOut"] as [String?] {
            #expect(MacOfflineReason(wire: word) == nil, "\(String(describing: word))")
        }
    }

    // MARK: The one rule: online + sleep is asleep

    /// An asleep Mac's socket stays half open, so the service lists it online with `sleep`: the
    /// phone treats it as offline (nothing dials it) and says it is asleep.
    @Test func anOnlineMacThatSaidItSleepsIsAsleep() {
        let reading = MacPresenceReading(online: true, offlineReason: "sleep")
        #expect(!reading.isOnline)
        #expect(reading.offlineReason == .sleep)
    }

    /// The service lists any other reason only once the Mac is offline: on an online Mac it is
    /// ignored, and the Mac stays online.
    @Test func anOnlineMacWithAnyOtherReasonIsOnline() {
        for word in [nil, "quit", "connections_off", "signed_out", "lunch"] as [String?] {
            let reading = MacPresenceReading(online: true, offlineReason: word)
            #expect(reading.isOnline, "\(String(describing: word))")
            #expect(reading.offlineReason == nil, "\(String(describing: word))")
        }
    }

    @Test func anOfflineMacKeepsTheReasonItGave() {
        #expect(MacPresenceReading(online: false, offlineReason: "quit") == .init(online: false, offlineReason: "quit"))
        for reason in MacOfflineReason.allCases {
            let reading = MacPresenceReading(online: false, offlineReason: reason.rawValue)
            #expect(!reading.isOnline)
            #expect(reading.offlineReason == reason)
        }
        let unsaid = MacPresenceReading(online: false, offlineReason: nil)
        #expect(!unsaid.isOnline && unsaid.offlineReason == nil)
        #expect(MacPresenceReading(online: false, offlineReason: "lunch").offlineReason == nil)
    }

    // MARK: Snapshots

    /// A snapshot saved by an older build has no reason; one from a newer build may carry a word this
    /// build does not know. Both load, with no reason.
    @Test func oldAndNewerSnapshotsLoad() throws {
        let old = Data(#"{"id":"m1","name":"Studio","isOnline":false,"lastSeenAt":0}"#.utf8)
        let mac = try JSONDecoder().decode(MacDevice.self, from: old)
        #expect(mac.id == "m1" && !mac.isOnline && mac.offlineReason == nil)
        let newer = Data(#"{"id":"m1","name":"Studio","isOnline":false,"offlineReason":"lunch"}"#.utf8)
        #expect(try JSONDecoder().decode(MacDevice.self, from: newer).offlineReason == nil)
        let numeric = Data(#"{"id":"m1","name":"Studio","isOnline":false,"offlineReason":7}"#.utf8)
        #expect(try JSONDecoder().decode(MacDevice.self, from: numeric).offlineReason == nil)
    }

    @Test func aReasonSurvivesASnapshot() throws {
        for reason in MacOfflineReason.allCases {
            let mac = MacDevice(id: "m1", name: "Studio", isOnline: false, lastSeenAt: Date(timeIntervalSince1970: 1_000),
                                ownerUserID: "u", machineID: "machine", offlineReason: reason)
            let back = try JSONDecoder().decode(MacDevice.self, from: JSONEncoder().encode(mac))
            #expect(back == mac)
        }
    }

    // MARK: Discovery

    /// A look that no longer carries the reason (the Mac came back, or went away without saying)
    /// drops the one kept from before: never a stale reason.
    @MainActor @Test func discoveryTakesEachLooksOwnReason() {
        let store = AppStore(teams: [Team(id: "t1", name: "One", macs: [
            MacDevice(id: "m1", name: "Studio", isOnline: false, offlineReason: .quit),
        ])], activeTeamID: "t1", workspaces: [], feed: [], tabMemory: .inMemory())
        store.mergeDiscoveredMacs([DiscoveredMac(id: "m1", name: "Studio", isOnline: false, teamID: "t1", offlineReason: .sleep)])
        #expect(store.teams[0].macs[0].offlineReason == .sleep)
        store.mergeDiscoveredMacs([DiscoveredMac(id: "m1", name: "Studio", isOnline: false, teamID: "t1")])
        #expect(store.teams[0].macs[0].offlineReason == nil)
    }

    // MARK: Rows

    @Test func aRowSaysTheReasonBeforeTheLastSeenTime() {
        let now = Date(timeIntervalSince1970: 100_000)
        let stamp = RelativeStamp(now: now)
        let seen = now.addingTimeInterval(-2 * 3600)
        #expect(stamp.presence(isOnline: false, lastSeenAt: seen, reason: .quit) == "cmux isn't open · Last seen 2h ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: seen, reason: .sleep) == "Asleep · Last seen 2h ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: seen, reason: .connectionsOff) == "iPhone connections off · Last seen 2h ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: seen, reason: .signedOut) == "Signed out · Last seen 2h ago")
        // No time known: the reason alone.
        #expect(stamp.presence(isOnline: false, lastSeenAt: nil, reason: .sleep) == "Asleep")
        // No reason: unchanged.
        #expect(stamp.presence(isOnline: false, lastSeenAt: seen) == "Last seen 2h ago")
        #expect(stamp.presence(isOnline: false, lastSeenAt: nil) == "Offline")
        // Online wins (a reason never shows for a Mac the phone treats as online).
        #expect(stamp.presence(isOnline: true, lastSeenAt: seen, reason: .quit) == "Online")
    }

    @Test func eachReasonHasItsOwnGlyphAndOnlySleepIsTheMoon() {
        #expect(MacOfflineReason.sleep.symbol == "moon.zzz")
        let others = MacOfflineReason.allCases.filter { $0 != .sleep }.map(\.symbol)
        #expect(!others.contains("moon.zzz"))
        #expect(Set(others).count == others.count)
    }

    /// Settings → Devices lays live presence over the service's list: the live reason too, gone once
    /// the Mac is back.
    @Test func devicesTakeTheLiveReason() throws {
        let service = [SettingsDevice(ids: ["m1"], kind: .mac, name: "Studio", online: false, lastSeenAt: nil,
                                      isThisDevice: false, receivesNotifications: false, offlineReason: .quit)]
        let asleep = try #require(SettingsDeviceRows.macs(service: service, hasService: true, liveMacs: [
            MacDevice(id: "m1", name: "Studio", isOnline: false, offlineReason: .sleep),
        ])?.first)
        #expect(asleep.offlineReason == .sleep && asleep.online == false)
        let back = try #require(SettingsDeviceRows.macs(service: service, hasService: true, liveMacs: [
            MacDevice(id: "m1", name: "Studio", isOnline: true),
        ])?.first)
        #expect(back.offlineReason == nil && back.online == true)
        // Without a device service, the rows are the live Macs, reason and all.
        let fallback = try #require(SettingsDeviceRows.macs(service: nil, hasService: false, liveMacs: [
            MacDevice(id: "m1", name: "Studio", isOnline: false, offlineReason: .signedOut),
        ])?.first)
        #expect(fallback.offlineReason == .signedOut)
    }

    /// The Mac picker (Workspaces' filter menu) says why each offline Mac is offline.
    @MainActor @Test func theMacPickerSaysTheReason() throws {
        let now = Date(timeIntervalSince1970: 100_000)
        let macs = [
            MacDevice(id: "m1", name: "Studio", isOnline: false, lastSeenAt: now.addingTimeInterval(-300), offlineReason: .connectionsOff),
            MacDevice(id: "m2", name: "Laptop", isOnline: false, lastSeenAt: now.addingTimeInterval(-300)),
        ]
        let memo = MacFilterMemo()
        let entries = memo.entries(.init(macs: macs, accountMacs: macs, connection: [:], linkStatus: [:], live: false, now: now))
        #expect(entries.first { $0.id == "m1" }?.detail == "iPhone connections off · Last seen 5m ago")
        #expect(entries.first { $0.id == "m2" }?.detail == "Last seen 5m ago")
    }
}

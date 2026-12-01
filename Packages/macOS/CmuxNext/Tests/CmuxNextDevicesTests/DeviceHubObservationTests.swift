@testable import CmuxNextDevices
import Foundation
import Observation
import Testing

/// A device-list push must wake the sidebar's structural pass only when what the sidebar draws changed: which Macs
/// offer Mac Screen, their online state, and whether this Mac shares. Before, `macScreenAvailability` was computed
/// from `devices` on each read, so every list read (each with a new `lastSeenAt`) reran the whole sidebar pass, and
/// the read's permission prune ran on the main thread over every host's viewers.
@MainActor @Suite struct DeviceHubObservationTests {
    let me = DeviceIdentity.software()
    let host = DeviceIdentity.software("c0c0c0c0-0000-4000-8000-000000000003")
    let viewer = DeviceIdentity.software("d0d0d0d0-0000-4000-8000-000000000004")

    /// `{devices:[…]}`: this Mac, a Mac host with `online` and `seen` (its `lastSeenAt`, ms), and optionally the viewer.
    private func list(online: Bool, seen: Int, withViewer: Bool = true) -> String {
        var rows = [
            #"{"id":"\#(me.id)","name":"Studio","platform":"macos","agreementKey":"\#(me.agreementKey)","online":true,"macScreenShared":true}"#,
            #"{"id":"\#(host.id)","name":"Host","platform":"macos","agreementKey":"\#(host.agreementKey)","online":\#(online),"macScreenShared":true,"lastSeenAt":\#(seen)}"#,
        ]
        if withViewer {
            rows.append(#"{"id":"\#(viewer.id)","name":"Phone","platform":"ios","agreementKey":"\#(viewer.agreementKey)","online":true}"#)
        }
        return #"{"devices":[\#(rows.joined(separator: ","))]}"#
    }

    private func hub(_ devices: Locked<String>, scopes: Locked<[String: [String: String]]> = Locked([:])) -> DeviceHub {
        let stub = StubHub { request in
            switch (request.method, request.url.path) {
            case (_, "/v1/auth/stack"): return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#)
            case ("GET", "/v1/devices"): return (200, devices.value)
            case ("GET", "/v1/permissions"):
                let host = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "host" }?.value ?? ""
                let rows = (scopes.value[host] ?? [:]).sorted { $0.key < $1.key }.map { #"{"viewerId":"\#($0.key)","scope":"\#($0.value)"}"# }
                return (200, #"{"permissions":[\#(rows.joined(separator: ","))]}"#)
            default: return (200, "{}")
            }
        }
        return DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(), deviceName: "Studio", now: fixedNow)
    }

    /// Whether reading what the sidebar reads, then running `change`, wakes that read.
    private func wakesSidebar(_ hub: DeviceHub, _ change: () async -> Void) async -> Bool {
        let woke = Locked(false)
        withObservationTracking {
            _ = hub.macScreenAvailability
            _ = hub.sharesMacScreen
        } onChange: { woke.set(true) }
        await change()
        return woke.value
    }

    @Test func aListReadThatChangesOnlyLastSeenDoesNotWakeTheSidebar() async {
        let devices = Locked(list(online: true, seen: 1))
        let hub = hub(devices)
        await hub.refreshDevices()
        #expect(hub.macScreenAvailability == [host.id.lowercased(): true, me.id.lowercased(): true])
        #expect(hub.sharesMacScreen)
        let seenBefore = hub.devices.first { $0.id == host.id }?.lastSeenAt
        devices.set(list(online: true, seen: 2_000_000))
        let woke = await wakesSidebar(hub) { await hub.handle(.push(.devicesChanged)) }
        #expect(!woke, "a list read that changed only lastSeenAt reran the sidebar pass")
        #expect(hub.devices.first { $0.id == host.id }?.lastSeenAt != seenBefore, "the list itself is current")
    }

    @Test func aHostGoingOfflineWakesTheSidebar() async {
        let devices = Locked(list(online: true, seen: 1))
        let hub = hub(devices)
        await hub.refreshDevices()
        devices.set(list(online: false, seen: 2))
        let woke = await wakesSidebar(hub) { await hub.handle(.push(.devicesChanged)) }
        #expect(woke)
        #expect(hub.macScreenAvailability[host.id.lowercased()] == false)
    }

    /// The prune that runs off the main actor still drops a removed device's permissions, as host and as viewer.
    @Test func aListReadForgetsTheRemovedDevicesPermissions() async {
        let devices = Locked(list(online: true, seen: 1))
        let scopes = Locked<[String: [String: String]]>([me.id: [viewer.id: "full", host.id: "view"], viewer.id: [me.id: "view"]])
        let hub = hub(devices, scopes: scopes)
        await hub.refreshDevices()
        await hub.refreshPermissions(host: me.id)
        await hub.refreshPermissions(host: viewer.id)
        #expect(hub.scope(host: me.id, viewer: viewer.id) == .full)
        devices.set(list(online: true, seen: 2, withViewer: false))
        await hub.handle(.push(.devicesChanged))
        #expect(hub.permissions[viewer.id] == nil)
        #expect(hub.permissions.values.joined().allSatisfy { $0.viewerId != viewer.id })
        #expect(hub.scope(host: me.id, viewer: host.id) == .view)
    }

    @Test func thePruneReportsOnlyChangedHosts() async {
        let keep = HubPermission(viewerId: "a", scope: .full), drop = HubPermission(viewerId: "gone", scope: .view)
        let changes = await DeviceHub.prunedPermissions(["me": [keep, drop], "a": [HubPermission(viewerId: "me", scope: .full)], "gone": [keep]],
                                                        listed: ["me", "a"], keeping: "me")
        #expect(changes.count == 2)
        #expect(changes["me"] == .some([keep]))
        #expect(changes["gone"] == .some(nil))
        #expect(changes["a"] == nil)
    }

    /// A prune from a list read that a newer read superseded while it walked is dropped: the newer list may name the
    /// viewer again. Before, `generation` moved only on start and stop, so the older read's prune still wrote.
    @Test func aPruneFromASupersededListReadIsDropped() async {
        let devices = Locked(list(online: true, seen: 1))
        let scopes = Locked<[String: [String: String]]>([me.id: [viewer.id: "full"]])
        let hub = hub(devices, scopes: scopes)
        await hub.refreshDevices()
        let older = hub.listReadApplied
        await hub.refreshDevices()
        await hub.refreshPermissions(host: me.id)
        #expect(hub.listReadApplied > older, "each applied list read moves the token")
        await hub.forgetPermissions(notListedIn: [me.id, host.id], run: hub.generation, read: older)
        #expect(hub.scope(host: me.id, viewer: viewer.id) == .full, "a superseded read pruned a listed viewer")
        await hub.forgetPermissions(notListedIn: [me.id, host.id], run: hub.generation, read: hub.listReadApplied)
        #expect(hub.permissions[me.id]?.contains { $0.viewerId == viewer.id } == false)
    }

    /// A host whose list a permission read replaced during the walk is pruned from its newer list: a viewer that left
    /// is dropped from it too. Before, such a host was skipped and kept the viewer that left.
    @Test func aHostWhoseListMovedDuringTheWalkIsStillPruned() {
        let keep = HubPermission(viewerId: "a", scope: .full), gone = HubPermission(viewerId: "gone", scope: .view)
        let walked = ["me": [keep, gone], "b": [keep]]
        let changes: [String: [HubPermission]?] = ["me": .some([keep])]
        // During the walk, `me`'s list was read again (still naming the gone viewer) and `b` gained it.
        let current = ["me": [keep, gone, HubPermission(viewerId: "a2", scope: .view)], "b": [keep, gone]]
        let next = DeviceHub.applyingPrune(changes, walked: walked, to: current, listed: ["me", "a", "a2", "b"], keeping: "me")
        #expect(next?["me"] == [keep, HubPermission(viewerId: "a2", scope: .view)])
        #expect(next?["b"] == [keep])
        #expect(DeviceHub.applyingPrune([:], walked: walked, to: walked, listed: ["me", "a", "b"], keeping: "me") == nil)
    }
}

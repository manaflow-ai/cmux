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

    /// A list read that changed only `lastSeenAt` leaves the names map alone: rebuilding it woke every tab title.
    @Test func aListReadThatChangesOnlyLastSeenKeepsTheNames() async {
        let devices = Locked(list(online: true, seen: 1))
        let hub = hub(devices)
        await hub.refreshDevices()
        #expect(hub.deviceNames[host.id] == "Host")
        devices.set(list(online: true, seen: 2_000_000))
        let woke = Locked(false)
        withObservationTracking { _ = hub.deviceNames } onChange: { woke.set(true) }
        await hub.refreshDevices()
        #expect(!woke.value, "a lastSeenAt-only read rebuilt deviceNames")
    }

    /// The derived state matches the list a hub starts with, and a fixture's list (written right after init).
    @Test func theDerivedStateFollowsTheFirstList() {
        let fresh = hub(Locked(list(online: true, seen: 1)))
        #expect(fresh.deviceNames.isEmpty && fresh.macScreenAvailability.isEmpty && !fresh.sharesMacScreen)
        let mac = HubDevice(id: host.id, name: "Host", platform: .macos, macScreenShared: true, online: true)
        let fixture = DeviceHub.fixture(devices: [mac])
        #expect(fixture.deviceNames == [host.id: "Host"])
        #expect(fixture.macScreenAvailability == [host.id.lowercased(): true])
    }

    /// A prune for a list that a newer list replaced while its walk ran is dropped: the newer list may have put the
    /// device back.
    @Test func aPruneForAnOlderListIsDropped() async {
        let hub = hub(Locked(list(online: true, seen: 1)))
        let keep = [HubPermission(viewerId: viewer.id, scope: .full)]
        hub.permissions = [me.id: keep]
        let read = hub.listedRead
        hub.afterPermissionWalk = { hub.listedRead += 1 } // a newer list (listing the viewer again) landed
        await hub.forgetPermissions(notListedIn: [me.id, host.id], run: hub.generation, read: read)
        #expect(hub.permissions[me.id] == keep, "a stale list pruned a device a newer list re-added")
    }

    /// A list read that started first but lands after a newer one is dropped, with its prune: its older list would
    /// overwrite the newer one and remove a viewer the newer list names.
    @Test func anOlderListReadThatLandsLastIsDropped() async throws {
        let reads = Locked(0)
        let stub = StubHub { [me, host, viewer] request in
            switch (request.method, request.url.path) {
            case (_, "/v1/auth/stack"): return (200, #"{"session":"hub-session","userId":"u","expiresAt":1800003600000}"#)
            case ("GET", "/v1/devices"):
                let index = reads.value
                reads.set(index + 1)
                let rows = [
                    #"{"id":"\#(me.id)","name":"Studio","platform":"macos","agreementKey":"\#(me.agreementKey)","online":true,"macScreenShared":true}"#,
                    #"{"id":"\#(host.id)","name":"Host","platform":"macos","agreementKey":"\#(host.agreementKey)","online":true,"macScreenShared":true}"#,
                ]
                if index == 0 {
                    Thread.sleep(forTimeInterval: 0.5) // the first read answers last, without the viewer
                    return (200, #"{"devices":[\#(rows.joined(separator: ","))]}"#)
                }
                let viewerRow = #"{"id":"\#(viewer.id)","name":"Phone","platform":"ios","agreementKey":"\#(viewer.agreementKey)","online":true}"#
                return (200, #"{"devices":[\#((rows + [viewerRow]).joined(separator: ","))]}"#)
            default: return (200, #"{"permissions":[]}"#)
            }
        }
        let hub = DeviceHub(client: makeClient(stub, identity: me), secrets: MemoryRelaySecretStore(), deviceName: "Studio", now: fixedNow)
        let keep = [HubPermission(viewerId: viewer.id, scope: .full)]
        hub.permissions = [me.id: keep]
        let older = Task { await hub.refreshDevices() }
        let deadline = ContinuousClock.now + .seconds(10)
        while reads.value == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await hub.refreshDevices()
        await older.value
        #expect(hub.devices.contains { $0.id == viewer.id }, "the older list overwrote the newer one")
        #expect(hub.permissions[me.id] == keep, "the older list's prune removed a viewer the newer list names")
    }

    /// A host whose list a permission read replaced while the walk ran is pruned from that newer list, not skipped.
    @Test func aHostReadDuringTheWalkIsStillPruned() async {
        let hub = hub(Locked(list(online: true, seen: 1)))
        let kept = HubPermission(viewerId: host.id, scope: .view), gone = HubPermission(viewerId: viewer.id, scope: .full)
        hub.permissions = [me.id: [gone]]
        hub.afterPermissionWalk = { hub.permissions[me.id] = [kept, gone] } // the host's newer read, still naming the viewer
        await hub.forgetPermissions(notListedIn: [me.id, host.id], run: hub.generation, read: hub.listedRead)
        #expect(hub.permissions[me.id] == [kept], "the removed viewer stayed in a host list read during the walk")
    }
}

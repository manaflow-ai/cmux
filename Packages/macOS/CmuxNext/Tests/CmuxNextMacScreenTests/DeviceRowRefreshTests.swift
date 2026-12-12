import CmuxNextDevices
@testable import CmuxNextMacScreen
import CryptoKit
import Foundation
import Testing

@MainActor @Suite struct DeviceRowRefreshTests {
    @Test func aPushRebuildsOnlyChangedRowsAndReadsCurrentPermissions() {
        let cache = MacScreenDevicesSettings.DeviceRows()
        var devices = (0..<1_000).map { HubDevice(id: String($0), name: "Mac", platform: .macos, online: true) }
        var builds = 0
        func refresh(_ permissions: [HubPermission] = []) -> [MacScreenDevicesSettings.State.Device] {
            cache.render(this: nil, others: devices, permissions: permissions) { device, local, seen in
                builds += 1
                return MacScreenDevicesSettings.device(for: device, isMe: local, seen: seen)
            }.others
        }
        let first = refresh()
        #expect(builds == 1_000)
        devices[2].lastSeenAt = Date()
        devices.reverse()
        let second = refresh([.init(viewerId: "2", scope: .view), .init(viewerId: "2", scope: .ask)])
        #expect(builds == 1_000)
        #expect(second.map(\.id) == first.reversed().map(\.id))
        #expect(second.first { $0.id == "2" }?.access == "view")
        devices[0].name = "Renamed"
        let third = refresh()
        #expect(builds == 1_001)
        #expect(third.first?.name == "Renamed")
        #expect(third.first { $0.id == "2" }?.access == "full")
        devices.removeLast()
        _ = refresh()
        devices.append(.init(id: "0", name: "Mac", platform: .macos, online: true))
        _ = refresh()
        #expect(builds == 1_002)
    }

    @Test func rotationAndPresenceAreVisibleOnTheNextRead() {
        let cache = MacScreenDevicesSettings.DeviceRows()
        var device = HubDevice(id: "peer", name: "Peer", platform: .macos, online: true)
        func read() -> MacScreenDevicesSettings.State.Device? {
            cache.render(this: nil, others: [device], permissions: []).others.first
        }
        device.signingKey = P256.Signing.PrivateKey().publicKey.x963Representation.base64EncodedString()
        let first = read()
        #expect(first?.fingerprintFull != nil)
        device.signingKey = P256.Signing.PrivateKey().publicKey.x963Representation.base64EncodedString()
        #expect(read()?.fingerprintFull == device.fingerprint)
        #expect(read()?.fingerprintFull != first?.fingerprintFull)
        device.signingKey = "invalid"
        device.online = false
        device.lastSeenAt = .now
        let offline = read()
        #expect(offline?.fingerprintFull == nil)
        #expect(offline?.presence != first?.presence)
        device.lastSeenAt = .distantPast
        #expect(read()?.presence != offline?.presence)
        let local = cache.render(this: device, others: [], permissions: []).this
        #expect(local?.thisDevice == true)
        #expect(local?.access == nil)
    }
}

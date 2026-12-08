import CmuxNextDevices
@testable import CmuxNextMacScreen
import CmuxNextServer
import CmuxNextWakeups
import CryptoKit
import Foundation
import Testing

nonisolated private struct CloudFilterTestDeviceKeys: DeviceKeyMaterial {
    let signing = P256.Signing.PrivateKey()
    let agreement = P256.KeyAgreement.PrivateKey()
    var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }
    func signature(for message: Data) throws -> P256.Signing.ECDSASignature { try signing.signature(for: message) }
    func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: RelaySealing.ciphersuite, info: info,
                                           encapsulatedKey: encapsulatedKey)
        return try recipient.open(ciphertext)
    }
}

nonisolated private final class CloudFilterDevicesURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = url.path == "/v1/auth/stack"
            ? #"{"session":"hub-session","userId":"u","expiresAt":4102444800000}"#
            : request.value(forHTTPHeaderField: "X-Test-Devices") ?? #"{"devices":[]}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
@Suite struct MacScreenDevicesCloudFilterTests {
    /// cmux Cloud devices (stamped `kind: "cloud"` or legacy ephemeral `lease-lease_...` VMs) are excluded
    /// from Settings > Devices > Other Devices while personal Macs and personal Linux machines remain.
    @Test func settingsOtherDevicesExcludesCmuxCloudDevicesAndKeepsPersonalDevices() async throws {
        let identity = DeviceIdentity(deviceID: UUID(), keys: CloudFilterTestDeviceKeys())
        let personalMac = "11111111-1111-4111-8111-111111111111"
        let personalLinux = "22222222-2222-4222-8222-222222222222"
        let cloudVM = "33333333-3333-4333-8333-333333333333"
        let legacyLease = "44444444-4444-4444-8444-444444444444"
        let devicesBody = #"{"devices":[{"id":"\#(identity.id)","name":"This Mac","platform":"macos","online":true},{"id":"\#(personalMac)","name":"MacBook Pro (171)","platform":"macos","kind":"macbook","online":false},{"id":"\#(personalLinux)","name":"home-ubuntu","platform":"linux","kind":"linux-desktop","macScreenShared":1,"online":true},{"id":"\#(cloudVM)","name":"cloud-chats-7","platform":"linux","kind":"cloud","macScreenShared":1,"online":true},{"id":"\#(legacyLease)","name":"lease-lease_18a_b166cc4a","platform":"linux","macScreenShared":1,"online":false}]}"#
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudFilterDevicesURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Devices": devicesBody]
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" },
                                     session: URLSession(configuration: configuration))
        let hub = DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "This Mac")
        await hub.refreshDevices()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-\(UUID().uuidString)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.hubConfigured = true
        pages.hub = hub
        let settings = MacScreenDevicesSettings(pages: pages)

        let ids = settings.state.others.map(\.id)
        #expect(ids == [personalMac, personalLinux])
        #expect(!ids.contains(cloudVM))
        #expect(!ids.contains(legacyLease))
        #expect(settings.state.others.first { $0.id == personalMac }?.platformKey == "macos")
        #expect(settings.state.others.first { $0.id == personalLinux }?.platformKey == "linux")
    }

    @Test func deviceDirectoryRowsExcludeCloudDevicesAndKeepPersonalComputers() async throws {
        let json = """
        {
          "network": {"kind": "tailscale", "up": true, "this": "studio"},
          "devices": [
            {"id": "peer:mini-7", "name": "mini-7", "kind": "computer", "device": "mac-mini", "roles": ["runs-agents"], "state": "connected", "os": "macOS"},
            {"id": "peer:home-linux", "name": "home-linux", "kind": "computer", "device": "linux-desktop", "roles": ["runs-agents"], "state": "connected", "os": "Linux"},
            {"id": "peer:auto-demo", "name": "auto-demo", "kind": "computer", "device": "cloud", "roles": ["runs-agents"], "state": "connected", "os": "Linux"}
          ],
          "available": [],
          "invites": []
        }
        """
        let directory = DeviceDirectory(run: { args in
            args.first == "device" ? Data(json.utf8) : nil
        }, removePhone: { _ in })
        await directory.refresh()
        let ids = directory.rows(phones: []).map(\.id)
        #expect(ids == ["peer:mini-7", "peer:home-linux"])
    }
}

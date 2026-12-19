import CmuxNextDevices
@testable import CmuxNextMacScreen
import CmuxNextWakeups
import CmuxScreenKit
import CryptoKit
import Foundation
import Testing

nonisolated private struct CacheTestDeviceKeys: DeviceKeyMaterial {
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

nonisolated private final class CacheTestResponseStore: @unchecked Sendable {
    static let shared = CacheTestResponseStore()
    private let lock = NSLock()
    private var responses: [String: [String: String]] = [:]

    func set(runID: String, path: String, body: String) {
        lock.lock()
        defer { lock.unlock() }
        responses[runID, default: [:]][path] = body
    }

    func body(runID: String, path: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return responses[runID]?[path]
    }

    func clear(runID: String) {
        lock.lock()
        defer { lock.unlock() }
        responses.removeValue(forKey: runID)
    }
}

nonisolated private final class DevicesSettingsCacheURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let runID = request.value(forHTTPHeaderField: "X-Test-Run-ID") ?? ""
        let body: String = if url.path == "/v1/auth/stack" {
            #"{"session":"hub-session","userId":"u","expiresAt":4102444800000}"#
        } else if let custom = CacheTestResponseStore.shared.body(runID: runID, path: url.path) {
            custom
        } else if url.path == "/v1/relays" {
            #"{"relays":[]}"#
        } else if url.path == "/v1/audit" {
            #"{"entries":[]}"#
        } else {
            #"{"devices":[]}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
struct MacScreenDevicesSettingsCacheTests {
    private func makeHub(runID: String, identity: DeviceIdentity) -> DeviceHub {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DevicesSettingsCacheURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Run-ID": runID]
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" },
                                     session: URLSession(configuration: configuration))
        return DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "This Mac")
    }

    private func makeDevicesJSON(me: String, count: Int, overrideOnline: [Int: Bool] = [:]) -> String {
        var entries: [String] = [
            #"{"id":"\#(me)","name":"This Mac","platform":"macos","online":true}"#,
        ]
        for index in 0 ..< count {
            let id = String(format: "6f1c2a4e-0d3b-4c5a-9e7f-%012d", index + 1)
            let online = overrideOnline[index] ?? (index % 2 == 0)
            let platform = index % 5 == 0 ? "ios" : "macos"
            entries.append(#"{"id":"\#(id)","name":"Fleet Mac \#(index)","platform":"\#(platform)","online":\#(online)}"#)
        }
        return #"{"devices":[\#(entries.joined(separator: ","))]}"#
    }

    /// Repeated `MacScreenDevicesSettings.state` reads (e.g. during post-restart DeviceHub reconnect storms)
    /// must reuse cached Rust FFI decodes for unchanged devices, relays, and audit history.
    @Test func repeatedStateReadsReuseCachedFFIDecodesForUnchangedDevicesRelaysAndHistory() async {
        let runID = UUID().uuidString
        defer { CacheTestResponseStore.shared.clear(runID: runID) }

        let identity = DeviceIdentity(deviceID: UUID(), keys: CacheTestDeviceKeys())
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/devices", body: makeDevicesJSON(me: identity.id, count: 39))
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/relays", body: #"{"relays":[{"id":"r1","name":"Primary","urls":["turn:a.example"],"authMode":"shared_secret","enabled":true,"priority":1},{"id":"r2","name":"Fallback","urls":["turn:b.example"],"authMode":"static","enabled":true,"priority":2}]}"#)
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/audit", body: #"{"entries":[{"id":"a1","event":"started","hostId":"\#(identity.id)","scope":"view","durationS":42},{"id":"a2","event":"ended","hostId":"\#(identity.id)","scope":"view","durationS":42}]}"#)

        let hub = makeHub(runID: runID, identity: identity)
        await hub.refreshDevices()
        await hub.refreshRelays()
        await hub.refreshAudit()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-cache-\(runID)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.hub = hub
        let settings = MacScreenDevicesSettings(pages: pages)

        let first = settings.state
        #expect(first.thisDevice != nil)
        #expect(first.others.count == 39)
        #expect(first.relays.count == 2)
        #expect(first.history.count == 2)
        #expect(settings.ffiCache.deviceRowFFIDecodes == 40)
        #expect(settings.ffiCache.modeTextFFIDecodes == 2)
        #expect(settings.ffiCache.historyFFIDecodes == 1)
        #expect(settings.ffiCache.sharesTextLocalizations == 1)
        #expect(first.others.contains { $0.sharesText == "Shares Mac Screen" })

        // 10 repeated state snapshots with unchanged fleet data must perform zero extra FFI decodes.
        for _ in 0 ..< 10 {
            let next = settings.state
            #expect(next == first)
        }
        #expect(settings.ffiCache.deviceRowFFIDecodes == 40)
        #expect(settings.ffiCache.modeTextFFIDecodes == 2)
        #expect(settings.ffiCache.historyFFIDecodes == 1)
        #expect(settings.ffiCache.sharesTextLocalizations == 1)
    }

    /// Flipping one device's online status must re-decode only that changed row, and removing devices must prune the cache.
    @Test func singleDeviceMutationOnlyRedecodesChangedRowAndPrunesRemovedDevices() async {
        let runID = UUID().uuidString
        defer { CacheTestResponseStore.shared.clear(runID: runID) }

        let identity = DeviceIdentity(deviceID: UUID(), keys: CacheTestDeviceKeys())
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/devices", body: makeDevicesJSON(me: identity.id, count: 19))

        let hub = makeHub(runID: runID, identity: identity)
        await hub.refreshDevices()

        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-cache-\(runID)/mac-screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        pages.hub = hub
        let settings = MacScreenDevicesSettings(pages: pages)

        let initial = settings.state
        #expect(initial.others.count == 19)
        #expect(settings.ffiCache.deviceRowFFIDecodes == 20)
        #expect(settings.ffiCache.cachedDeviceRowCount == 20)

        // Flip only device #0 from online=true to online=false.
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/devices", body: makeDevicesJSON(me: identity.id, count: 19, overrideOnline: [0: false]))
        await hub.refreshDevices()

        let updated = settings.state
        #expect(settings.ffiCache.deviceRowFFIDecodes == 21)
        #expect(settings.ffiCache.cachedDeviceRowCount == 20)
        let targetID = String(format: "6f1c2a4e-0d3b-4c5a-9e7f-%012d", 1)
        #expect(updated.others.first(where: { $0.id == targetID })?.online == false)

        // Shrink fleet from 19 others down to 3 others: removed rows must be pruned from the cache.
        CacheTestResponseStore.shared.set(runID: runID, path: "/v1/devices", body: makeDevicesJSON(me: identity.id, count: 3, overrideOnline: [0: false]))
        await hub.refreshDevices()

        let shrunk = settings.state
        #expect(shrunk.others.count == 3)
        #expect(settings.ffiCache.deviceRowFFIDecodes == 21)
        #expect(settings.ffiCache.cachedDeviceRowCount == 4)
    }
}

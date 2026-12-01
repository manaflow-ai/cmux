import AppKit
import CryptoKit
@testable import CmuxNextDevices
@testable import CmuxNextMacScreen
import CmuxNextWakeups
import Foundation
import Testing

/// Leo, 2026-11-29: "i seemed to beachball extremely hard on the scren sharing screen like there were so many
/// hosts and it just lagged everything". The page's own permission read for 150 hosts, through a real
/// `DeviceHubClient` whose session answers each `GET /v1/permissions` after 15 ms: the time until every host's list
/// is in, and the slowest main-actor turn meanwhile. Prints `MACSCREEN_PERF permission_read150_ms=
/// permission_read_max_turn_ms=`.
/// In the serialized perf suite: Swift Testing runs suites side by side, and the presence storm would hold the main
/// actor through this read.
extension MacScreenHomeManyHostsPerfTests {
    @Test func pagePermissionRead() async {
        let w = Window()
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-screen-read-\(UUID().uuidString)/screen.json")
        let pages = MacScreenPages(store: MacScreenStore(file: file), work: BackgroundWork())
        let host = PermissionStub.register()
        let identity = DeviceIdentity(deviceID: UUID(), keys: PermissionStub.Keys())
        let client = DeviceHubClient(baseURL: URL(string: "https://\(host)")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "stack-token" }, session: PermissionStub.session)
        let hub = DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "This Mac")
        hub.showFixture(Self.hubDevices())
        pages.hub = hub
        let want = Self.count
        let start = ContinuousClock.now
        let home = MacScreenHomeView(host: pages.host, actions: .init(), devices: .init(pages: pages))
        w.host(home)
        home.layoutPage()
        var worst = 0.0
        while hub.permissions.count < want, ContinuousClock.now - start < .seconds(60) {
            worst = max(worst, await Self.drain())
        }
        let d = ContinuousClock.now - start
        let total = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        print("MACSCREEN_PERF permission_read150_ms=\(total) permission_read_max_turn_ms=\(worst)")
        #expect(hub.permissions.count == want)
        w.window.close()
    }
}

/// A hub behind URLProtocol for the read above: the account exchange, then an empty permission list per host.
nonisolated final class PermissionStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: Set<String> = []

    static func register() -> String {
        let host = "hub-\(UUID().uuidString.lowercased()).test"
        lock.withLock { _ = hosts.insert(host) }
        return host
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PermissionStub.self]
        return URLSession(configuration: configuration)
    }()

    nonisolated struct Keys: DeviceKeyMaterial {
        let signing = P256.Signing.PrivateKey()
        let agreement = P256.KeyAgreement.PrivateKey()
        var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
        var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }
        func signature(for message: Data) throws -> P256.Signing.ECDSASignature { try signing.signature(for: message) }
        func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data { throw DeviceHubError.identity("stub") }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, Self.lock.withLock({ Self.hosts.contains(url.host ?? "") }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let body = url.path == "/v1/auth/stack"
            ? #"{"session":"hub-session","userId":"user-1","expiresAt":4102444800000}"#
            : #"{"permissions":[]}"#
        // 15 ms a reply, as a nearby hub answers: a serial read of 150 hosts waits on each in turn.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(15)) { [self] in
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

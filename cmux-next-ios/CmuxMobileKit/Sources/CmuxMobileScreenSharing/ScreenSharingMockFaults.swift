// DEBUG only: Screen Sharing's hub faked in-process, with faults, for the in-action states report
// (cmuxterm-hq reports/ios-states).
#if os(iOS) && DEBUG
import CmuxDeviceHub
import CmuxScreenKit
import CryptoKit
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }
}

/// Screen Sharing in mock mode with the device hub faked (`CMUX_MOBILE_FAULTS`):
/// - `screenSharing.discovery=finding|found|empty|failed|unavailable|replaced|removed|signedOut|startFailed`:
///   what the hub's Macs list does (the discovery demo's answers, plus the hub connection's own failures);
/// - `screenSharing.request=hang|pending|approved|declined|ended:REASON|refused:CODE|refusedLate:CODE`: the
///   hub's answer to a tap on a sharing Mac (never / the Mac asks its person / approved / the person says
///   Deny / the Mac ends the session / the hub refuses with CODE / the hub refuses the approved session's ticket);
/// - `screenSharing.stream=connecting|reconnecting|failed|ended`: the approved session's stream never connects
///   / drops and its reattach waits / drops and fails again / drops and ends.
extension ScreenSharingService {
    public func useMockFaults() {
        guard let discovery = MockFaults.mode("screenSharing.discovery") else { return }
        switch discovery {
        case "replaced", "removed", "signedOut", "startFailed":
            demoMode = .failed
            demoFault = discovery
        default:
            guard let mode = DemoMode(rawValue: discovery) else { return }
            demoMode = mode
        }
        demoDiscovery = .finding
        demoMacs = []
        guard let request = MockFaults.mode("screenSharing.request") else { return }
        // A hub this phone never starts: the viewer's calls to it are the faults below.
        let identity = DeviceIdentity(deviceID: UUID(), keys: MockDeviceKeys())
        let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                     tokens: DeviceHubAccountToken { "mock" })
        attachMockHub(DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "iPhone", platform: .ios))
        let stream = MockFaults.mode("screenSharing.stream")
        prepareViewer = { [weak self] viewer in
            let reattaches = MockCounter()
            viewer.ticketWait = .milliseconds(stream == nil && !request.hasPrefix("refusedLate") ? 8_000 : 300)
            viewer.endSession = { _, _, _ in }
            viewer.makeSignaling = { _, _ in MockSignaling() }
            viewer.requestSession = { _, _, scope in
                try await Self.mockRequest(request, scope: scope) { push in self?.route(push) }
            }
            viewer.startStream = { [weak viewer] session in
                // A stream whose signaling is gone fails at once: the drop the faults start from.
                if stream != "connecting" { _ = viewer?.takeSignaling() }
                session.connect()
            }
            viewer.reattachSession = { [weak viewer] _, id in
                reattaches.value += 1
                if reattaches.value == 1, stream != nil, let viewer {
                    return SessionTicket(sessionId: id, ticket: "mock", signalURL: URL(string: "wss://hub.invalid")!, ice: [],
                                         peer: .init(id: viewer.hostID, name: viewer.hostName, signingKey: ""),
                                         role: .viewer, scope: .full)
                }
                if request.hasPrefix("refusedLate:") { throw Self.refusal(String(request.dropFirst("refusedLate:".count))) }
                if stream == "failed" { viewer?.screen?.connect() }
                if stream == "ended" { viewer?.screen?.disconnect() }
                try await Task.sleep(for: .seconds(86_400))
                throw CancellationError()
            }
        }
    }

    /// The failure a `startFailed`/`replaced`/... discovery fault names, as the service reads it.
    func faultedDiscovery() -> Discovery? {
        switch demoFault {
        case "replaced"?: Self.discovery(status: .ready, listed: false, listError: nil, connection: .replaced)
        case "removed"?: Self.discovery(status: .ready, listed: false, listError: nil, connection: .removed)
        case "signedOut"?: Self.discovery(status: .ready, listed: false, listError: nil, connection: .signedOut)
        case "startFailed"?: .failed(String(localized: "Screen sharing couldn't start. Try again."))
        default: nil
        }
    }

    private static func mockRequest(_ mode: String, scope: SessionScope,
                                    push: @escaping @MainActor (DeviceHubPush) -> Void) async throws -> HubSession {
        let id = "mock-session-1"
        if mode == "hang" {
            try await Task.sleep(for: .seconds(86_400))
            throw CancellationError()
        }
        if mode == "pending" { return HubSession(id: id, state: .pending, scope: scope) }
        if mode == "declined" {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                push(.sessionDenied(sessionID: id))
            }
            return HubSession(id: id, state: .pending, scope: scope)
        }
        if mode.hasPrefix("ended:") {
            let reason = String(mode.dropFirst("ended:".count))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                push(.sessionEnded(sessionID: id, reason: reason))
            }
            return HubSession(id: id, state: .pending, scope: scope)
        }
        if mode.hasPrefix("refused:") { throw refusal(String(mode.dropFirst("refused:".count))) }
        return HubSession(id: id, state: .approved, scope: scope)
    }

    private static func refusal(_ code: String) -> DeviceHubError {
        code == "transport" ? .transport("The network connection was lost.")
            : .server(status: 409, code: .init(code), message: "")
    }
}

@MainActor private final class MockCounter { var value = 0 }

/// Signaling that never answers: a stream on it stays connecting.
private final class MockSignaling: ScreenSignaling, @unchecked Sendable {
    func messages() -> AsyncThrowingStream<ScreenSignal, any Error> { AsyncThrowingStream { _ in } }
    func send(_: ScreenSignal) async throws {}
    func iceServers() async throws -> [ICEServerConfig] { [] }
    func close() {}
    var endsSessionOnClose: Bool { true }
}

private struct MockDeviceKeys: DeviceKeyMaterial {
    let signing = P256.Signing.PrivateKey()
    let agreement = P256.KeyAgreement.PrivateKey()
    var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }
    func signature(for message: Data) throws -> P256.Signing.ECDSASignature { try signing.signature(for: message) }
    func open(_: Data, encapsulatedKey _: Data, info _: Data) throws -> Data { Data() }
}
#endif

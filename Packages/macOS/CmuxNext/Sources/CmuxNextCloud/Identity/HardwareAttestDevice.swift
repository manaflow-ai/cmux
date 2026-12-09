#if canImport(DeviceCheck)
import DeviceCheck
#endif
public import Foundation

/// Errors returned by a ``HardwareAttestDevice`` without system-private details.
public enum HardwareAttestDeviceError: Error, Sendable, Equatable {
    /// Apple DeviceCheck / App Attest is unsupported in this process or host (e.g. VM, unsigned build).
    case unsupported
    /// The App Attest key is unknown or cannot be attested again.
    case invalidKey
    /// Any other transient or system failure.
    case failed
}

/// Hardware attestation primitives (Apple DeviceCheck + optional App Attest) injected from the app root.
public protocol HardwareAttestDevice: Sendable {
    var isAppAttestSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
    func deviceCheckToken() async throws -> Data
    /// Signs `clientDataHash` with the attested App Attest key `keyID` (the anonymous inference lease).
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

public extension HardwareAttestDevice {
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        throw HardwareAttestDeviceError.unsupported
    }
}

/// Closure-backed ``HardwareAttestDevice`` adapter for injecting custom or test attestation providers.
public struct HardwareAttestDeviceAdapter: HardwareAttestDevice {
    private let _isAppAttestSupported: @Sendable () -> Bool
    private let _generateKey: @Sendable () async throws -> String
    private let _attestKey: @Sendable (String, Data) async throws -> Data
    private let _deviceCheckToken: @Sendable () async throws -> Data
    private let _generateAssertion: (@Sendable (String, Data) async throws -> Data)?

    public init(
        isAppAttestSupported: @escaping @Sendable () -> Bool,
        generateKey: @escaping @Sendable () async throws -> String,
        attestKey: @escaping @Sendable (String, Data) async throws -> Data,
        deviceCheckToken: @escaping @Sendable () async throws -> Data,
        generateAssertion: (@Sendable (String, Data) async throws -> Data)? = nil
    ) {
        self._isAppAttestSupported = isAppAttestSupported
        self._generateKey = generateKey
        self._attestKey = attestKey
        self._deviceCheckToken = deviceCheckToken
        self._generateAssertion = generateAssertion
    }

    public var isAppAttestSupported: Bool { _isAppAttestSupported() }
    public func generateKey() async throws -> String { try await _generateKey() }
    public func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await _attestKey(keyID, clientDataHash)
    }
    public func deviceCheckToken() async throws -> Data { try await _deviceCheckToken() }
    public func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        guard let _generateAssertion else { throw HardwareAttestDeviceError.unsupported }
        return try await _generateAssertion(keyID, clientDataHash)
    }
}

/// Live Apple DeviceCheck + App Attest implementation over the system singletons.
public struct AppleHardwareAttestDevice: HardwareAttestDevice {
    public init() {}

    public var isAppAttestSupported: Bool {
        #if canImport(DeviceCheck)
        DCAppAttestService.shared.isSupported
        #else
        false
        #endif
    }

    public func generateKey() async throws -> String {
        #if canImport(DeviceCheck)
        guard DCAppAttestService.shared.isSupported else { throw HardwareAttestDeviceError.unsupported }
        do { return try await DCAppAttestService.shared.generateKey() } catch { throw Self.map(error) }
        #else
        throw HardwareAttestDeviceError.unsupported
        #endif
    }

    public func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        #if canImport(DeviceCheck)
        guard DCAppAttestService.shared.isSupported else { throw HardwareAttestDeviceError.unsupported }
        do { return try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash) } catch { throw Self.map(error) }
        #else
        throw HardwareAttestDeviceError.unsupported
        #endif
    }

    public func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        #if canImport(DeviceCheck)
        guard DCAppAttestService.shared.isSupported else { throw HardwareAttestDeviceError.unsupported }
        do { return try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash) } catch { throw Self.map(error) }
        #else
        throw HardwareAttestDeviceError.unsupported
        #endif
    }

    public func deviceCheckToken() async throws -> Data {
        #if canImport(DeviceCheck)
        guard DCDevice.current.isSupported else { throw HardwareAttestDeviceError.unsupported }
        do { return try await DCDevice.current.generateToken() } catch { throw Self.map(error) }
        #else
        throw HardwareAttestDeviceError.unsupported
        #endif
    }

    #if canImport(DeviceCheck)
    private static func map(_ error: any Error) -> HardwareAttestDeviceError {
        guard let dc = error as? DCError else { return .failed }
        switch dc.code {
        case .featureUnsupported: return .unsupported
        case .invalidKey: return .invalidKey
        default: return .failed
        }
    }
    #endif
}

/// Owns the foreground task lifecycle for macOS hardware attestation and offline install-registration recovery.
@MainActor
public final class MacHardwareAttestController {
    public let attest: MacHardwareAttest
    private let identity: MacInstallIdentity
    private let relayOrigin: String
    private var task: Task<Void, Never>?

    public init(
        device: any HardwareAttestDevice = AppleHardwareAttestDevice(),
        configuration: CloudConfiguration,
        machineIO: CloudMachineIO?,
        identity: MacInstallIdentity
    ) {
        let relay = configuration.relayAPIBaseURL()
        self.relayOrigin = relay.absoluteString
        self.identity = identity
        self.attest = MacHardwareAttest(
            device: device,
            transport: InstallHTTPTransport(baseURL: relay, buildSpace: configuration.buildSpace, machineIO: machineIO),
            requestHeaders: identity.requestHeaders,
            onUnauthorized: { await identity.invalidate() }
        )
    }

    public func trigger(
        stackUser: String,
        needsInstallReady: Bool = false,
        canAttest: @escaping @Sendable () async -> Bool,
        sessionToken: @escaping @Sendable () async throws -> String,
        onInstallReady: @escaping @Sendable () async -> Void
    ) {
        let scope = "\(relayOrigin)\u{0}\(stackUser)"
        let identity = identity
        let attest = attest
        task?.cancel()
        task = Task {
            _ = await attest.ensureVerifiedWithRetry(scope: scope, installToken: {
                guard await canAttest() else { throw CancellationError() }
                let token: String
                do {
                    token = try await identity.installToken()
                    if needsInstallReady { await onInstallReady() }
                } catch MacInstallIdentity.Failure.signedOut {
                    guard await canAttest() else { throw CancellationError() }
                    try await identity.signedIn(stackUser: stackUser, session: sessionToken)
                    await onInstallReady()
                    token = try await identity.installToken()
                }
                guard await canAttest() else { throw CancellationError() }
                return token
            })
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }

    public func reset() async {
        cancel()
        await attest.reset()
    }
}

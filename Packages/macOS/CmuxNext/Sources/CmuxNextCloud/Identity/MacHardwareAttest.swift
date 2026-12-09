public import CmuxNextWakeups
import CryptoKit
#if canImport(DeviceCheck)
import DeviceCheck
#endif
public import Foundation
import os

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
}

/// Closure-backed ``HardwareAttestDevice`` adapter so the app composition root can bridge `CmuxAppAttest`
/// without making `CmuxNextCloud` depend on `CmuxAppAttest`.
public struct HardwareAttestDeviceAdapter: HardwareAttestDevice {
    private let _isAppAttestSupported: @Sendable () -> Bool
    private let _generateKey: @Sendable () async throws -> String
    private let _attestKey: @Sendable (String, Data) async throws -> Data
    private let _deviceCheckToken: @Sendable () async throws -> Data

    public init(
        isAppAttestSupported: @escaping @Sendable () -> Bool,
        generateKey: @escaping @Sendable () async throws -> String,
        attestKey: @escaping @Sendable (String, Data) async throws -> Data,
        deviceCheckToken: @escaping @Sendable () async throws -> Data
    ) {
        self._isAppAttestSupported = isAppAttestSupported
        self._generateKey = generateKey
        self._attestKey = attestKey
        self._deviceCheckToken = deviceCheckToken
    }

    public var isAppAttestSupported: Bool { _isAppAttestSupported() }
    public func generateKey() async throws -> String { try await _generateKey() }
    public func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await _attestKey(keyID, clientDataHash)
    }
    public func deviceCheckToken() async throws -> Data { try await _deviceCheckToken() }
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

/// Cryptographically attests this MacBook against cmux-platform's `/v1/inference/device/challenge`
/// and `/v1/inference/device/attest` endpoints using Apple DeviceCheck (and Apple App Attest when
/// supported by the signed bundle's embedded provisioning profile).
public actor MacHardwareAttest {
    public enum Outcome: Sendable, Equatable {
        case verified(method: String)
        case cached
        case disabled
        case unsupported
        case blocked
        case failed(String, retryable: Bool = false)

        /// Whether retrying later with backoff can reasonably recover from this outcome.
        public var isRetryable: Bool {
            if case .failed(_, let retryable) = self { return retryable }
            return false
        }
    }

    private struct InFlight {
        let id: UUID
        let task: Task<Outcome, Never>
        var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
        var cancelledWaiters: Set<UUID> = []
    }

    private struct ChallengeBody: Decodable {
        var challenge: String
    }

    private struct AttestBody: Decodable {
        var verified: Bool
        var method: String?
    }

    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { var code: String? }
        var error: Detail?
    }

    private let device: any HardwareAttestDevice
    private let transport: any InstallAuthTransport
    private let requestHeaders: [String: String]
    private let onUnauthorized: (@Sendable () async -> Void)?
    private let clock: @Sendable () -> Date
    private let refreshInterval: TimeInterval
    private let disabledRetryInterval: TimeInterval
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud.attest")

    private var generation: UInt64 = 0
    private var deviceUnsupported = false
    private var verifiedAt: [String: Date] = [:]
    private var disabledAt: [String: Date] = [:]
    private var inFlight: [String: InFlight] = [:]

    public static let defaultRetryBackoff = Backoff(initial: .seconds(2), maximum: .seconds(30))

    public init(
        device: any HardwareAttestDevice,
        transport: any InstallAuthTransport,
        requestHeaders: [String: String] = [:],
        onUnauthorized: (@Sendable () async -> Void)? = nil,
        clock: @escaping @Sendable () -> Date = Date.init,
        refreshInterval: TimeInterval = 12 * 3600,
        disabledRetryInterval: TimeInterval = 3600
    ) {
        self.device = device
        self.transport = transport
        self.requestHeaders = requestHeaders
        self.onUnauthorized = onUnauthorized
        self.clock = clock
        self.refreshInterval = refreshInterval
        self.disabledRetryInterval = disabledRetryInterval
    }

    public func ensureVerified(
        scope: String,
        installToken: @escaping @Sendable () async throws -> String
    ) async -> Outcome {
        guard !Task.isCancelled else { return .failed("cancelled") }
        if deviceUnsupported {
            return .unsupported
        }
        let now = clock()
        if let last = verifiedAt[scope], now.timeIntervalSince(last) < refreshInterval {
            return .cached
        }
        if let lastDisabled = disabledAt[scope], now.timeIntervalSince(lastDisabled) < disabledRetryInterval {
            return .disabled
        }

        let id: UUID
        if let existing = inFlight[scope] {
            id = existing.id
        } else {
            let newID = UUID()
            let startGeneration = generation
            let task = Task { [weak self] () -> Outcome in
                guard let self else { return .failed("deallocated") }
                let outcome = await self.perform(scope: scope, startGeneration: startGeneration, installToken: installToken)
                await self.finishInFlight(scope: scope, id: newID, outcome: outcome)
                return outcome
            }
            inFlight[scope] = InFlight(id: newID, task: task)
            id = newID
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.registerWaiter(scope: scope, id: id, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            // task-owner: resumes the cancelled waiter and cancels the in-flight attestation when no waiters remain.
            Task { await self.cancelWaiter(scope: scope, id: id, waiterID: waiterID) }
        }
    }

    /// Runs `ensureVerified` with bounded exponential backoff on transient failures (offline launch,
    /// install registration not finished yet, 401 token refresh, or temporary 408/429/5xx replies).
    public func ensureVerifiedWithRetry(
        scope: String,
        maxAttempts: Int = 5,
        backoff: Backoff = MacHardwareAttest.defaultRetryBackoff,
        clock retryClock: any Clock<Duration> = ContinuousClock(),
        installToken: @escaping @Sendable () async throws -> String
    ) async -> Outcome {
        let attempts = max(1, maxAttempts)
        var backoff = backoff
        var lastOutcome: Outcome = .failed("cancelled")
        for attempt in 0..<attempts {
            guard !Task.isCancelled else { return .failed("cancelled") }
            let outcome = await ensureVerified(scope: scope, installToken: installToken)
            lastOutcome = outcome
            guard outcome.isRetryable, attempt + 1 < attempts, !Task.isCancelled else {
                return outcome
            }
            do {
                try await backoff.wait(owner: "MacHardwareAttest.retry", clock: retryClock)
            } catch {
                return .failed("cancelled")
            }
        }
        return lastOutcome
    }

    public func reset() {
        generation &+= 1
        let active = inFlight.values
        inFlight.removeAll()
        verifiedAt.removeAll()
        disabledAt.removeAll()
        for entry in active {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(returning: .failed("cancelled"))
            }
        }
    }

    private func registerWaiter(
        scope: String,
        id: UUID,
        waiterID: UUID,
        continuation: CheckedContinuation<Outcome, Never>
    ) {
        guard var entry = inFlight[scope], entry.id == id else {
            continuation.resume(returning: .failed("cancelled"))
            return
        }
        if Task.isCancelled || entry.cancelledWaiters.remove(waiterID) != nil {
            continuation.resume(returning: .failed("cancelled"))
            if entry.waiters.isEmpty {
                inFlight.removeValue(forKey: scope)
                entry.task.cancel()
            } else {
                inFlight[scope] = entry
            }
            return
        }
        entry.waiters[waiterID] = continuation
        inFlight[scope] = entry
    }

    private func cancelWaiter(scope: String, id: UUID, waiterID: UUID) {
        guard var entry = inFlight[scope], entry.id == id else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: .failed("cancelled"))
            if entry.waiters.isEmpty {
                inFlight.removeValue(forKey: scope)
                entry.task.cancel()
            } else {
                inFlight[scope] = entry
            }
        } else {
            entry.cancelledWaiters.insert(waiterID)
            inFlight[scope] = entry
        }
    }

    private func finishInFlight(scope: String, id: UUID, outcome: Outcome) {
        guard let entry = inFlight[scope], entry.id == id else { return }
        inFlight.removeValue(forKey: scope)
        for continuation in entry.waiters.values {
            continuation.resume(returning: outcome)
        }
    }

    private func perform(
        scope: String,
        startGeneration: UInt64,
        installToken: @escaping @Sendable () async throws -> String
    ) async -> Outcome {
        let token: String
        do {
            token = try await installToken()
        } catch is CancellationError {
            return .failed("cancelled")
        } catch {
            if Task.isCancelled { return .failed("cancelled") }
            logger.debug("hardware attest skipped: install token unavailable (\(type(of: error), privacy: .public))")
            return .failed("no_install_token", retryable: true)
        }

        // Allow one automatic re-fetch if /v1/inference/device/attest refuses an expired challenge.
        for challengeAttempt in 0..<2 {
            guard generation == startGeneration, !Task.isCancelled else {
                return .failed("cancelled")
            }

            let challengeReply: (status: Int, body: Data)
            do {
                challengeReply = try await transport.post(
                    "/v1/inference/device/challenge",
                    json: Data("{}".utf8),
                    bearer: token,
                    headers: requestHeaders
                )
            } catch is CancellationError {
                return .failed("cancelled")
            } catch {
                if Task.isCancelled { return .failed("cancelled") }
                logger.warning("hardware attest challenge transport failed: \(String(describing: error), privacy: .public)")
                return .failed("challenge_transport", retryable: true)
            }

            guard generation == startGeneration, !Task.isCancelled else {
                return .failed("cancelled")
            }

            if challengeReply.status == 404 {
                disabledAt[scope] = clock()
                return .disabled
            }
            if challengeReply.status == 401 {
                await onUnauthorized?()
                logger.warning("hardware attest challenge unauthorized: http 401")
                return .failed("challenge_http_401", retryable: true)
            }
            guard challengeReply.status == 200 else {
                let errorCode = Self.errorCode(from: challengeReply.body)
                logger.warning("hardware attest challenge refused: http \(challengeReply.status, privacy: .public) code=\(errorCode ?? "unknown", privacy: .public)")
                return .failed(
                    errorCode ?? "challenge_http_\(challengeReply.status)",
                    retryable: Self.isRetryableHTTPStatus(challengeReply.status)
                )
            }

            guard let challenge = try? JSONDecoder().decode(ChallengeBody.self, from: challengeReply.body).challenge,
                  !challenge.isEmpty else {
                logger.warning("hardware attest challenge reply malformed")
                return .failed("challenge_malformed")
            }

            let deviceToken: Data
            do {
                deviceToken = try await device.deviceCheckToken()
            } catch HardwareAttestDeviceError.unsupported {
                if generation == startGeneration, !Task.isCancelled {
                    deviceUnsupported = true
                }
                logger.info("Apple DeviceCheck is unsupported in this build/runtime; skipping hardware attestation")
                return .unsupported
            } catch is CancellationError {
                return .failed("cancelled")
            } catch {
                if Task.isCancelled { return .failed("cancelled") }
                logger.warning("Apple DeviceCheck token generation failed: \(String(describing: error), privacy: .public)")
                return .failed("devicecheck_error", retryable: true)
            }

            var payload: [String: String] = [
                "challenge": challenge,
                "device_token": deviceToken.base64EncodedString(),
            ]
            if device.isAppAttestSupported {
                do {
                    let hash = Data(SHA256.hash(data: Data(challenge.utf8)))
                    let keyID = try await device.generateKey()
                    let attestation = try await device.attestKey(keyID, clientDataHash: hash)
                    payload["key_id"] = keyID
                    payload["attestation"] = attestation.base64EncodedString()
                } catch is CancellationError {
                    return .failed("cancelled")
                } catch {
                    if Task.isCancelled { return .failed("cancelled") }
                    logger.info("Apple App Attest unavailable; proceeding with DeviceCheck: \(String(describing: error), privacy: .public)")
                }
            }

            let attestJSON: Data
            do {
                attestJSON = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            } catch {
                return .failed("encode_error")
            }

            guard generation == startGeneration, !Task.isCancelled else {
                return .failed("cancelled")
            }

            let attestReply: (status: Int, body: Data)
            do {
                attestReply = try await transport.post(
                    "/v1/inference/device/attest",
                    json: attestJSON,
                    bearer: token,
                    headers: requestHeaders
                )
            } catch is CancellationError {
                return .failed("cancelled")
            } catch {
                if Task.isCancelled { return .failed("cancelled") }
                logger.warning("hardware attest submit failed: \(String(describing: error), privacy: .public)")
                return .failed("attest_transport", retryable: true)
            }

            guard generation == startGeneration, !Task.isCancelled else {
                return .failed("cancelled")
            }

            if attestReply.status == 200 {
                if let decoded = try? JSONDecoder().decode(AttestBody.self, from: attestReply.body), decoded.verified {
                    verifiedAt[scope] = clock()
                    let method = decoded.method ?? "devicecheck"
                    logger.info("macOS hardware verified via \(method, privacy: .public)")
                    return .verified(method: method)
                }
                logger.warning("hardware attest reply malformed")
                return .failed("attest_malformed")
            }

            if attestReply.status == 404 {
                disabledAt[scope] = clock()
                return .disabled
            }
            if attestReply.status == 401 {
                await onUnauthorized?()
                logger.warning("hardware attest submit unauthorized: http 401")
                return .failed("attest_http_401", retryable: true)
            }

            let errorCode = Self.errorCode(from: attestReply.body)
            if attestReply.status == 403 && errorCode == "inference.device.challenge" {
                if challengeAttempt == 0 {
                    logger.info("hardware attest challenge expired or invalid; retrying once with a fresh challenge")
                    continue
                }
                logger.warning("hardware attest challenge rejected after retry")
                return .failed("inference.device.challenge")
            }
            if attestReply.status == 403 && errorCode == "inference.device.blocked" {
                logger.warning("macOS hardware is blocked from free inference")
                return .blocked
            }
            logger.warning("hardware attest failed: http \(attestReply.status, privacy: .public) code=\(errorCode ?? "unknown", privacy: .public)")
            return .failed(
                errorCode ?? "attest_http_\(attestReply.status)",
                retryable: Self.isRetryableHTTPStatus(attestReply.status)
            )
        }

        return .failed("inference.device.challenge")
    }

    private static func isRetryableHTTPStatus(_ status: Int) -> Bool {
        status == 401 || status == 408 || status == 429 || (500...599).contains(status)
    }

    private static func errorCode(from body: Data) -> String? {
        (try? JSONDecoder().decode(ErrorEnvelope.self, from: body))?.error?.code
    }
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

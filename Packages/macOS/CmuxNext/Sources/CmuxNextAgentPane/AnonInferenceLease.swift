public import CmuxNextCloud
import CmuxNextCompat
import CryptoKit
public import Foundation
import os

/// Free Particle inference with no cmux account: this Mac proves it is real hardware (App Attest) once, then signs
/// short-lived leases (`cmuxanon_…`, about 120 s) on demand against cmux-platform's `/v1/inference/anon/*`:
///
/// - `POST challenge {key_id}` -> `{challenge, expires_at}`
/// - `POST enroll {challenge, key_id, device_token}` + exactly one proof over SHA-256(challenge): `attestation` for a new
///   key, `assertion` to enroll a known key again (after `inference.anon.not_enrolled`, the 72 h expiry; App Attest
///   attests a key once) -> `{device_id, status}`; 403 `inference.device.blocked` is a Mac the service refuses.
/// - `POST lease {key_id, timestamp, assertion}` -> `{token, expires_at}`; the assertion signs
///   SHA-256("cmux-anon-lease-v1\n" + key_id + "\n" + timestamp).
///
/// Nothing runs at launch: the first ``lease()`` makes and enrolls the key. One lease is shared by every caller
/// while it has at least `minimumRemaining` left, and one request at a time fetches the next, so a burst of turns
/// asks the server once. Every `generateAssertion` (re-enroll and lease share the key's one counter) runs inside that
/// one fetch, so two never race. Every route answers 404 while the server's flag is off: that and an unsupported device
/// read as ``Outcome/unavailable``, and the signed-in path stays the only one. A failure waits before the next try
/// (15 s, doubling to 10 min), so a refusing or skewed server never sees a request (or a new key) per turn. The actor
/// also keeps the person's agreement to the free tier's terms (``agreed()``), so no file is touched on the main thread.
public actor AnonInferenceLease {
    public nonisolated struct Lease: Sendable, Equatable {
        public let token: String
        /// When this Mac stops handing it out (local clock; the server's `expires_at`, sanity-bounded).
        public let expiresAt: Date
    }

    public nonisolated enum Outcome: Sendable, Equatable {
        case lease(Lease)
        /// No anonymous inference here: unsupported hardware or build, or the server's flag is off.
        case unavailable
        /// The server refuses this Mac (`inference.device.blocked`).
        case blocked
        /// The server refused this Mac's key, and a new key too; a later call (after the wait) tries again.
        case refused
        /// A transient failure (offline, 429, 5xx); a later call tries again.
        case failed(String)
    }

    private nonisolated enum Step<Value: Sendable>: Sendable {
        case done(Value)
        case end(Outcome)
        /// The server refused the key (`false`), or App Attest no longer has it (`true`): make a new one (once).
        case newKey(Bool = false)
        /// `inference.anon.not_enrolled`: the key's enrollment expired (72 h); enroll the same key again (once).
        case reenroll
    }

    private nonisolated struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { var code: String? }
        var error: Detail?
        var code: String?
        var errorCode: String? { error?.code ?? code }
    }

    nonisolated static let leasePrefix = "cmux-anon-lease-v1"

    private let device: any HardwareAttestDevice
    private let transport: any InstallAuthTransport
    private let store: any AnonInferenceStore
    private let requestHeaders: [String: String]
    private let clock: @Sendable () -> Date
    private let minimumRemaining: TimeInterval
    private let unavailableRetryInterval: TimeInterval
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud.anon")

    private var cached: Lease?
    private var inFlight: (id: UUID, task: Task<Outcome, Never>)?
    private var deviceUnsupported = false
    private var unavailableAt: Date?
    private var blockedAt: Date?
    /// The last failure (`.failed`, `.refused`) and how many in a row: the next try waits ``failureWait``.
    private var failure: (at: Date, count: Int, outcome: Outcome)?
    /// The key id as last read or saved, so a key whose file did not save is not enrolled again on every turn.
    private var keyID: String??
    /// A key this launch enrolled: a server refusal of it is not answered with yet another key.
    private var enrolledThisLaunch: String?
    private var agreement: Bool?

    public init(
        device: any HardwareAttestDevice,
        transport: any InstallAuthTransport,
        store: any AnonInferenceStore,
        requestHeaders: [String: String] = [:],
        clock: @escaping @Sendable () -> Date = Date.init,
        minimumRemaining: TimeInterval = 70,
        unavailableRetryInterval: TimeInterval = 600
    ) {
        self.device = device
        self.transport = transport
        self.store = store
        self.requestHeaders = requestHeaders
        self.clock = clock
        self.minimumRemaining = minimumRemaining
        self.unavailableRetryInterval = unavailableRetryInterval
    }

    /// The current lease, or a fresh one. Every caller waits for the one shared fetch (a caller's cancellation does
    /// not end it; the control method's deadline bounds the wait).
    public func lease() async -> Outcome {
        let now = clock()
        if let cached, cached.expiresAt.timeIntervalSince(now) >= minimumRemaining { return .lease(cached) }
        guard !deviceUnsupported, device.isAppAttestSupported else { return .unavailable }
        if let unavailableAt, now.timeIntervalSince(unavailableAt) < unavailableRetryInterval { return .unavailable }
        if let blockedAt, now.timeIntervalSince(blockedAt) < unavailableRetryInterval { return .blocked }
        if let failure, now.timeIntervalSince(failure.at) < failureWait(failure.count) { return failure.outcome }
        let task: Task<Outcome, Never>
        if let inFlight {
            task = inFlight.task
        } else {
            let id = UUID()
            // task-owner: inFlight; cleared by finish(id:outcome:) when it ends
            task = Task { [weak self] in
                guard let self else { return .failed("deallocated") }
                let outcome = await self.perform()
                await self.finish(id: id, outcome: outcome)
                return outcome
            }
            inFlight = (id, task)
        }
        return await task.value
    }

    /// Whether the person agreed to the free tier's terms on this Mac (read once, then kept).
    public func agreed() -> Bool {
        if let agreement { return agreement }
        let read = store.loadAgreement()
        agreement = read
        return read
    }

    /// The person agreed (their own click): kept for every later turn and launch.
    public func recordAgreement() {
        agreement = true
        store.saveAgreement(at: clock())
    }

    /// 15 s after one failure, doubling to `unavailableRetryInterval`.
    private func failureWait(_ count: Int) -> TimeInterval {
        min(unavailableRetryInterval, 15 * pow(2, Double(min(max(count - 1, 0), 10))))
    }

    private func finish(id: UUID, outcome: Outcome) {
        if inFlight?.id == id { inFlight = nil }
        switch outcome {
        case .lease(let lease): cached = lease; failure = nil
        case .unavailable: unavailableAt = clock()
        case .blocked: blockedAt = clock()
        case .failed("cancelled"): break
        case .failed, .refused: failure = (clock(), (failure?.count ?? 0) + 1, outcome)
        }
    }

    private func storedKey() -> String? {
        if let keyID { return keyID }
        let read = store.loadKey()
        keyID = .some(read)
        return read
    }

    private func saveKey(_ id: String) {
        keyID = .some(id)
        enrolledThisLaunch = id
        store.saveKey(id)
    }

    private func clearKey() {
        keyID = .some(nil)
        store.clearKey()
    }

    /// The stored key's lease. A key App Attest no longer has is replaced; a key the server refuses is replaced only
    /// when an earlier launch enrolled it (a key enrolled now and refused at once is a server or clock problem, which a
    /// new key does not fix: ``Outcome/refused``, and the failure wait).
    private func perform() async -> Outcome {
        var madeNewKey = false, reenrolled = false
        for _ in 0..<3 {
            let keyID: String
            if let stored = storedKey() {
                keyID = stored
            } else {
                switch await enroll(regenerated: madeNewKey) {
                case .done(let enrolled): keyID = enrolled; madeNewKey = true
                case .end(let outcome): return outcome
                case .newKey, .reenroll: return .refused
                }
            }
            switch await requestLease(keyID: keyID) {
            case .done(let lease):
                // A key that worked once and is refused later was revoked: that refusal may make a new key.
                if enrolledThisLaunch == keyID { enrolledThisLaunch = nil }
                return .lease(lease)
            case .end(let outcome): return outcome
            case .reenroll:
                guard !reenrolled else { return .refused }
                reenrolled = true
                logger.info("anon enrollment expired; enrolling the same key again")
                switch await enroll(regenerated: madeNewKey, existing: keyID) {
                case .done(let enrolled): madeNewKey = madeNewKey || enrolled != keyID
                case .end(let outcome): return outcome
                case .newKey, .reenroll: return .refused
                }
            case .newKey(let deviceLostKey):
                if madeNewKey || (!deviceLostKey && enrolledThisLaunch == keyID) {
                    logger.warning("anon lease refused a key enrolled in this launch")
                    return .refused
                }
                clearKey()
                logger.info("anon lease refused the stored key; enrolling a new one")
            }
        }
        return .refused
    }

    /// Enrolls a new key with an attestation, or (`existing`, whose enrollment expired) the same key again with an
    /// assertion, each over SHA-256 of a fresh challenge and with a new DeviceCheck token; keeps the key id on success.
    /// A key App Attest lost, or a re-enrollment the server answers `not_enrolled`, `replay` or `invalid`, becomes one
    /// new attested key; an `invalidKey` attestation or a refused enrollment makes one more; a used or expired
    /// challenge is asked again once.
    private func enroll(regenerated: Bool, existing: String? = nil) async -> Step<String> {
        var regenerated = regenerated, reuse = existing, challengeRetried = false
        for _ in 0..<4 {
            let keyID: String
            if let reuse {
                keyID = reuse
            } else {
                do {
                    keyID = try await device.generateKey()
                } catch {
                    return .end(deviceFailure(error, step: "generate_key"))
                }
            }
            let challenge: String
            switch await post("/v1/inference/anon/challenge", ["key_id": keyID], step: "challenge") {
            case .done(let body):
                guard let value = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["challenge"] as? String,
                      !value.isEmpty else { return .end(.failed("challenge_malformed")) }
                challenge = value
            case .end(let outcome): return .end(outcome)
            case .newKey, .reenroll: return .end(.refused)
            }
            let hash = Data(SHA256.hash(data: Data(challenge.utf8)))
            let proof: (field: String, value: Data), deviceToken: Data
            do {
                if reuse != nil {
                    proof = ("assertion", try await device.generateAssertion(keyID, clientDataHash: hash))
                } else {
                    proof = ("attestation", try await device.attestKey(keyID, clientDataHash: hash))
                }
                deviceToken = try await device.deviceCheckToken()
            } catch HardwareAttestDeviceError.invalidKey where reuse != nil {
                reuse = nil
                logger.info("anon re-enroll: App Attest no longer has the key; making a new one")
                continue
            } catch HardwareAttestDeviceError.invalidKey where !regenerated {
                regenerated = true
                logger.info("anon enroll: the new key is invalid; making another")
                continue
            } catch {
                return .end(deviceFailure(error, step: reuse != nil ? "reenroll_assert" : "attest"))
            }
            let payload = ["challenge": challenge, "key_id": keyID,
                           proof.field: proof.value.base64EncodedString(), "device_token": deviceToken.base64EncodedString()]
            switch await post("/v1/inference/anon/enroll", payload, step: reuse != nil ? "reenroll" : "enroll") {
            case .done:
                saveKey(keyID)
                logger.info("anon enroll: this Mac is enrolled (\(proof.field, privacy: .public))")
                return .done(keyID)
            case .end(.failed("challenge_refused")) where !challengeRetried:
                challengeRetried = true
                logger.info("anon enroll: the challenge was used or expired; asking a new one")
            case .end(let outcome): return .end(outcome)
            case .newKey where reuse != nil, .reenroll where reuse != nil:
                reuse = nil
                logger.info("anon re-enroll refused; enrolling a new key")
            case .newKey where !regenerated:
                regenerated = true
                logger.info("anon enroll refused; making another key")
            case .newKey, .reenroll: return .end(.refused)
            }
        }
        return .end(.refused)
    }

    private func requestLease(keyID: String) async -> Step<Lease> {
        let started = clock()
        let timestamp = Int64((started.timeIntervalSince1970 * 1000).rounded(.down))
        let signed = Data("\(Self.leasePrefix)\n\(keyID)\n\(timestamp)".utf8)
        let assertion: Data
        do {
            assertion = try await device.generateAssertion(keyID, clientDataHash: Data(SHA256.hash(data: signed)))
        } catch HardwareAttestDeviceError.invalidKey {
            return .newKey(true)
        } catch {
            return .end(deviceFailure(error, step: "assert"))
        }
        let payload: [String: Any] = ["key_id": keyID, "timestamp": timestamp, "assertion": assertion.base64EncodedString()]
        switch await post("/v1/inference/anon/lease", payload, step: "lease") {
        case .done(let body):
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            guard let token = object?["token"] as? String, token.hasPrefix("cmuxanon_"),
                  !token.contains(where: \.isWhitespace) else { return .end(.failed("lease_malformed")) }
            return .done(Lease(token: token, expiresAt: Self.expiry(object?["expires_at"], started: started)))
        case .end(let outcome): return .end(outcome)
        case .newKey: return .newKey(false)
        case .reenroll: return .reenroll
        }
    }

    /// One POST and how it reads (cmux-platform AnonRouter.ts): 2xx done; 404 the flag is off; then by error code:
    /// `inference.device.blocked` blocked; `inference.anon.not_enrolled` enroll again; `inference.device.invalid`,
    /// `inference.anon.replay` and `validation.invalid` refuse the key; `inference.anon.sign_in_required` off here;
    /// `inference.device.challenge`, 408/429 (`inference.anon.lease_limit`, `enroll_limit`), 5xx and transport errors
    /// are transient (the failure wait, never a new key); any other 4xx (`inference.anon.clock_skew`) refused.
    private func post(_ path: String, _ payload: [String: Any], step: String) async -> Step<Data> {
        let reply: (status: Int, body: Data)
        do {
            let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            reply = try await transport.post(path, json: json, bearer: nil, headers: requestHeaders)
        } catch is CancellationError {
            return .end(.failed("cancelled"))
        } catch {
            if Task.isCancelled { return .end(.failed("cancelled")) }
            logger.warning("anon \(step, privacy: .public) transport failed: \(String(describing: error), privacy: .public)")
            return .end(.failed("\(step)_transport"))
        }
        let code = (try? JSONDecoder().decode(ErrorEnvelope.self, from: reply.body))?.errorCode
        if (200..<300).contains(reply.status) { return .done(reply.body) }
        if reply.status == 404 { return .end(.unavailable) }
        logger.warning("anon \(step, privacy: .public): http \(reply.status, privacy: .public) code=\(code ?? "unknown", privacy: .public)")
        switch code {
        case "inference.device.blocked": return .end(.blocked)
        case "inference.anon.not_enrolled": return .reenroll
        case "inference.device.invalid", "inference.anon.replay", "validation.invalid": return .newKey(false)
        case "inference.anon.sign_in_required": return .end(.unavailable)
        case "inference.device.challenge": return .end(.failed("challenge_refused"))
        default:
            let transient = reply.status == 408 || reply.status == 429 || reply.status >= 500 || reply.status < 400
            return .end(transient ? .failed(code ?? "\(step)_http_\(reply.status)") : .refused)
        }
    }

    private func deviceFailure(_ error: any Error, step: String) -> Outcome {
        if error is CancellationError || Task.isCancelled { return .failed("cancelled") }
        if case .unsupported? = error as? HardwareAttestDeviceError {
            deviceUnsupported = true
            logger.info("anon \(step, privacy: .public): App Attest is unsupported in this build or runtime")
        } else {
            // A build without the App Attest entitlement fails here every time: try again only after a while.
            logger.warning("anon \(step, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
        return .unavailable
    }

    /// The lease's local expiry: when the request started plus the lease's lifetime, at most 120 s. The lifetime is the
    /// server's `expires_at` (ISO 8601, or epoch seconds or milliseconds) less the start, when that reads 10 s to 120 s;
    /// else 120 s. A Mac clock behind or ahead of the server's never makes a lease look fresh past its end.
    nonisolated static func expiry(_ raw: Any?, started: Date) -> Date {
        var server: Date?
        if let text = raw as? String {
            server = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
                ?? (try? Date.ISO8601FormatStyle().parse(text))
        } else if let number = (raw as? NSNumber)?.doubleValue {
            server = Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number)
        }
        let lifetime = server.map { $0.timeIntervalSince(started) } ?? 0
        if (10...120).contains(lifetime) { return started.addingTimeInterval(lifetime) }
        return started.addingTimeInterval(120)
    }
}

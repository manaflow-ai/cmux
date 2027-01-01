#if DEBUG
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Makes a passkey answer after the person said yes.
@MainActor
public protocol PasskeyAuthenticator {
    /// The account `request` would sign in with (get), or nil when this phone has none for it.
    func account(for request: PasskeyRequest) -> String?
    /// Asks the person, then makes the answer. Throws ``PasskeyFailure``.
    func answer(_ request: PasskeyRequest) async throws -> PasskeyAnswer
    /// The request being answered was taken back: any Face ID prompt closes.
    func stop()
}

/// The WebAuthn response JSON of one request.
public struct PasskeyAnswer {
    public let response: [String: Any]
    /// A new passkey's end, nil for a sign-in. No passkey made before is ever deleted here: whether the site
    /// took the new one is not known for sure.
    let made: Made?

    struct Made {
        /// The Mac took the answer: the new passkey is the account's from now on.
        let accepted: @MainActor () -> Void
        /// The answer was never sent: no site knows the new passkey, so it goes.
        let dropped: @MainActor () -> Void
    }
}

public enum PasskeyFailure: Error, Equatable {
    /// No passkey for the site, one exists already (create), or this phone cannot do what it asks.
    case unavailable
    /// The person cancelled Face ID.
    case cancelled
}

/// Test passkeys, DEBUG builds only: P-256 keys this app makes and keeps itself, one Keychain item
/// per RP ID. They are not the person's iCloud Keychain passkeys, which Apple gives only to a
/// browser with its entitlement; a site knows only the ones made through here.
///
/// On an iPhone the key is in the Secure Enclave and every use needs Face ID or the passcode. The
/// simulator has neither: it uses a software key, and says "user verified" only when the system did.
@MainActor
public final class TestPasskeyAuthenticator: PasskeyAuthenticator {
    /// Checks the person with the context (Face ID, else the passcode); nil when this device cannot check anyone.
    typealias Check = @MainActor (LAContext, _ reason: String) async throws -> Bool?

    private struct Credential: Codable {
        var id: Data
        var userID: Data
        var name: String
        var key: Data
        var enclave: Bool
    }

    static let service = (Bundle.main.bundleIdentifier ?? "dev.cmux.mobile") + ".test-passkeys"

    private let store: any DeviceSecretStore
    private let enclave: Bool
    private let check: Check
    /// The check on screen.
    private var asking: LAContext?

    public convenience init() {
        #if targetEnvironment(simulator)
        self.init(store: KeychainSecretStore(), enclave: false, check: Self.deviceOwner)
        #else
        self.init(store: KeychainSecretStore(), enclave: SecureEnclave.isAvailable, check: Self.deviceOwner)
        #endif
    }

    init(store: any DeviceSecretStore, enclave: Bool, check: @escaping Check) {
        self.store = store
        self.enclave = enclave
        self.check = check
    }

    public func account(for request: PasskeyRequest) -> String? {
        request.kind == .create ? request.user?.name : match(request)?.name
    }

    public func stop() {
        asking?.invalidate()
        asking = nil
    }

    public func answer(_ request: PasskeyRequest) async throws -> PasskeyAnswer {
        do {
            return try await request.kind == .get ? signIn(request) : create(request)
        } catch let failure as PasskeyFailure {
            throw failure
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel, .userFallback, .invalidContext].contains(error.code) {
            throw PasskeyFailure.cancelled
        } catch {
            throw PasskeyFailure.unavailable
        }
    }

    private func signIn(_ request: PasskeyRequest) async throws -> PasskeyAnswer {
        guard let credential = match(request) else { throw PasskeyFailure.unavailable }
        let context = try await verified(request, reason: "Sign in to \(request.host)")
        let authenticatorData = Self.authenticatorData(rpID: request.rpID, verified: context != nil)
        let signed = authenticatorData + Data(SHA256.hash(data: request.clientData))
        let signature = if credential.enclave {
            try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: credential.key, authenticationContext: context)
                .signature(for: signed)
        } else {
            try P256.Signing.PrivateKey(rawRepresentation: credential.key).signature(for: signed)
        }
        return Self.response(id: credential.id, [
            "clientDataJSON": request.clientData.base64URL,
            "authenticatorData": authenticatorData.base64URL,
            "signature": signature.derRepresentation.base64URL,
            "userHandle": credential.userID.base64URL,
        ])
    }

    private func create(_ request: PasskeyRequest) async throws -> PasskeyAnswer {
        guard let user = request.user else { throw PasskeyFailure.unavailable }
        guard try !saved(request.rpID).contains(where: { request.credentials.contains($0.id) }) else { throw PasskeyFailure.unavailable }
        let context = try await verified(request, reason: "Make a test passkey for \(request.host)")
        let (key, publicKey) = try makeKey()
        var id = Data(count: 32)
        guard id.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
        else { throw PasskeyFailure.unavailable }
        // Read after Face ID, and written before the answer goes: a site never knows a key this phone lost. First is
        // the last choice (``match(_:)``), until the Mac says it took the answer.
        let made = Credential(id: id, userID: user.id, name: user.name, key: key, enclave: enclave)
        try save([made] + saved(request.rpID), request.rpID)

        let point = publicKey.rawRepresentation
        // COSE key: EC2, ES256, P-256, x, y.
        var cose = Data([0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20])
        cose.append(point.prefix(32))
        cose.append(contentsOf: [0x22, 0x58, 0x20])
        cose.append(point.suffix(32))
        // Attested credential data: no AAGUID, the id's size, the id, the key.
        var attested = Data(count: 16)
        attested.append(contentsOf: [0, 32])
        attested.append(id)
        attested.append(cose)
        let authenticatorData = Self.authenticatorData(rpID: request.rpID, verified: context != nil, attested: attested)
        // CBOR {"fmt": "none", "attStmt": {}, "authData": bytes}; the data is always 164 bytes.
        var attestation = Data([0xA3, 0x63])
        attestation.append(contentsOf: "fmt".utf8)
        attestation.append(0x64)
        attestation.append(contentsOf: "none".utf8)
        attestation.append(0x67)
        attestation.append(contentsOf: "attStmt".utf8)
        attestation.append(contentsOf: [0xA0, 0x68])
        attestation.append(contentsOf: "authData".utf8)
        attestation.append(contentsOf: [0x58, UInt8(authenticatorData.count)])
        attestation.append(authenticatorData)
        return Self.response(id: id, [
            "clientDataJSON": request.clientData.base64URL,
            "attestationObject": attestation.base64URL,
            "authenticatorData": authenticatorData.base64URL,
            "transports": ["hybrid", "internal"],
            "publicKey": publicKey.derRepresentation.base64URL,
            "publicKeyAlgorithm": -7,
        ], made: PasskeyAnswer.Made(
            accepted: { [self] in
                guard let kept = try? saved(request.rpID) else { return }
                try? save(kept.filter { $0.id != id } + kept.filter { $0.id == id }, request.rpID)
            },
            dropped: { [self] in
                guard let kept = try? saved(request.rpID) else { return }
                try? save(kept.filter { $0.id != id }, request.rpID)
            }
        ))
    }

    /// Checks the person. No way to check them is fine only for a page that does not require it.
    private func verified(_ request: PasskeyRequest, reason: String) async throws -> LAContext? {
        let context = LAContext()
        asking = context
        defer { if asking === context { asking = nil } }
        switch try await check(context, reason) {
        case true?: return context
        case false?: throw PasskeyFailure.cancelled
        case nil:
            guard !request.requiresVerification, !enclave else { throw PasskeyFailure.unavailable }
            return nil
        }
    }

    private func makeKey() throws -> (Data, P256.Signing.PublicKey) {
        guard enclave else {
            let key = P256.Signing.PrivateKey()
            return (key.rawRepresentation, key.publicKey)
        }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           [.privateKeyUsage, .userPresence], nil)
        else { throw PasskeyFailure.unavailable }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        return (key.dataRepresentation, key.publicKey)
    }

    /// The newest passkey of the site that the page allows.
    private func match(_ request: PasskeyRequest) -> Credential? {
        (try? saved(request.rpID))?.last { request.credentials.isEmpty || request.credentials.contains($0.id) }
    }

    private func saved(_ rpID: String) throws -> [Credential] {
        guard let data = try store.read(service: Self.service, account: rpID) else { return [] }
        return try JSONDecoder().decode([Credential].self, from: data)
    }

    private func save(_ credentials: [Credential], _ rpID: String) throws {
        try store.write(JSONEncoder().encode(credentials), service: Self.service, account: rpID)
    }

    /// The RP ID's hash, the flags (present, verified, attested data) and a sign count of zero.
    private static func authenticatorData(rpID: String, verified: Bool, attested: Data? = nil) -> Data {
        let flags: UInt8 = 0x01 | (verified ? 0x04 : 0) | (attested == nil ? 0 : 0x40)
        var data = Data(SHA256.hash(data: Data(rpID.utf8)))
        data.append(contentsOf: [flags, 0, 0, 0, 0])
        if let attested { data.append(attested) }
        return data
    }

    private static func response(id: Data, _ response: [String: Any], made: PasskeyAnswer.Made? = nil) -> PasskeyAnswer {
        PasskeyAnswer(response: ["id": id.base64URL, "rawId": id.base64URL, "type": "public-key", "response": response],
                      made: made)
    }

    private static func deviceOwner(_ context: LAContext, _ reason: String) async throws -> Bool? {
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return nil }
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }
}
#endif

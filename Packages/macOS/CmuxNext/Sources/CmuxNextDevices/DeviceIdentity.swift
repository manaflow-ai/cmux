public import CmuxNextCompat
public import CryptoKit
public import Foundation
import Security

/// The two P-256 private keys of this device (docs/device-hub/PROTOCOL.md,
/// Identity): one signs requests and session fingerprints, one opens relay
/// secrets sealed to it with HPKE. The app's keys live in the Secure Enclave
/// (``EnclaveDeviceKeys``); tests inject software keys.
public protocol DeviceKeyMaterial: Sendable {
    var signingPublicKey: P256.Signing.PublicKey { get }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { get }
    /// ECDSA-P256-SHA256 over `message`.
    func signature(for message: Data) throws -> P256.Signing.ECDSASignature
    /// Opens one HPKE (P-256, HKDF-SHA256, AES-GCM) message sealed to the agreement key.
    func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data
}

/// This device's keys in the Secure Enclave. Only the enclave's encrypted
/// key blobs are stored (``DeviceKeychain``); the private keys never leave it.
public struct EnclaveDeviceKeys: DeviceKeyMaterial {
    let signing: SecureEnclave.P256.Signing.PrivateKey
    let agreement: SecureEnclave.P256.KeyAgreement.PrivateKey

    public var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
    public var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }

    public func signature(for message: Data) throws -> P256.Signing.ECDSASignature {
        try signing.signature(for: message)
    }

    public func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: RelaySealing.ciphersuite, info: info,
                                           encapsulatedKey: encapsulatedKey)
        return try recipient.open(ciphertext)
    }
}

/// Who this device is to the device hub: a per-app-bundle id and its keys.
/// Tagged builds have their own bundle id, so each is its own device.
public struct DeviceIdentity: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case secureEnclaveUnavailable
        case keychain(OSStatus)
        case corruptKeyBlob
        /// The app's Rust rules (`cloud_identity_device_slots`) did not answer.
        case rulesUnanswered
    }

    public let deviceID: UUID
    public let keys: any DeviceKeyMaterial

    public init(deviceID: UUID, keys: any DeviceKeyMaterial) {
        self.deviceID = deviceID
        self.keys = keys
    }

    /// The id on the wire: the UUID, lowercase.
    public var id: String { Self.lowercaseUUIDString(deviceID) }

    private static func lowercaseUUIDString(_ uuid: UUID) -> String {
        let u = uuid.uuid
        return withUnsafeBytes(of: u) { raw in
            String(unsafeUninitializedCapacity: 36) { dst in
                let hex: StaticString = "0123456789abcdef"
                hex.withUTF8Buffer { lut in
                    var out = 0
                    for i in 0..<16 {
                        if i == 4 || i == 6 || i == 8 || i == 10 {
                            dst[out] = 0x2D
                            out += 1
                        }
                        let byte = raw[i]
                        dst[out] = lut[Int(byte >> 4)]
                        dst[out + 1] = lut[Int(byte & 0x0F)]
                        out += 2
                    }
                }
                return 36
            }
        }
    }
    /// The signing key as base64 of its X9.63 uncompressed point (65 bytes).
    public var signingKey: String { keys.signingPublicKey.x963Representation.base64EncodedString() }
    /// The key agreement key as base64 of its X9.63 uncompressed point.
    public var agreementKey: String { keys.agreementPublicKey.x963Representation.base64EncodedString() }
    /// The signing key's fingerprint, as the hub sends it (`viewerKeyFingerprint`).
    public var fingerprint: String { Self.fingerprint(signingKeyX963: keys.signingPublicKey.x963Representation) }

    /// The lowercase hex SHA-256 of a signing key's 65 X9.63 bytes (PROTOCOL.md, `viewerKeyFingerprint`).
    public static func fingerprint(signingKeyX963 key: Data) -> String {
        HexEncoding.lowercase(SHA256.hash(data: key))
    }

    /// The fingerprint of a base64 X9.63 signing key (another device's), or nil when it is not one.
    public static func fingerprint(signingKey base64: String) -> String? {
        guard let data = Data(base64Encoded: base64), (try? P256.Signing.PublicKey(x963Representation: data)) != nil else { return nil }
        return fingerprint(signingKeyX963: data)
    }

    /// A fingerprint for people to compare: its first 32 hex digits, uppercase,
    /// in eight groups of four (`1A2B 3C4D …`).
    public static func displayFingerprint(_ fingerprint: String) -> String {
        var copy = fingerprint
        let fast: String? = copy.withUTF8 { buf in
            let n = buf.count
            if n == 0 { return "" }
            let checkLimit = min(n, 33)
            for i in 0..<checkLimit {
                let b = buf[i]
                if b < 0x20 || b >= 0x7F { return nil }
            }
            let take = min(n, 32)
            let outLen = take + (take - 1) / 4
            return String(unsafeUninitializedCapacity: outLen) { dst in
                var out = 0
                for i in 0..<take {
                    if i > 0 && (i & 3) == 0 {
                        dst[out] = 0x20
                        out += 1
                    }
                    let b = buf[i]
                    dst[out] = (b >= 0x61 && b <= 0x7A) ? (b & ~0x20) : b
                    out += 1
                }
                return out
            }
        }
        if let fast { return fast }
        let hex = Array(fingerprint.uppercased().prefix(32))
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0 ..< min($0 + 4, hex.count)]) }.joined(separator: " ")
    }

    /// base64 of the raw r||s (64 bytes) ECDSA-P256-SHA256 signature of `canonical`'s UTF-8 bytes.
    public func sign(canonical: String) throws -> String {
        try sign(Data(canonical.utf8)).base64EncodedString()
    }

    /// The raw r||s signature (64 bytes) of `message`.
    public func sign(_ message: Data) throws -> Data {
        try keys.signature(for: message).rawRepresentation
    }

    /// Whether `signature` (base64 raw r||s) is `signingKey`'s (base64 X9.63) signature of `message`.
    public static func verify(signature: String, of message: Data, signingKey: String) -> Bool {
        guard let raw = Data(base64Encoded: signature), let keyData = Data(base64Encoded: signingKey),
              let key = try? P256.Signing.PublicKey(x963Representation: keyData),
              let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
        return key.isValidSignature(parsed, for: message)
    }
}

extension DeviceIdentity {
    /// This app's identity: the device id and the Secure Enclave key blobs in
    /// the Keychain under `<bundleIdentifier>.device-hub`, created on first
    /// use. A missing or unreadable part makes a new identity (a new device).
    public static func forApp(bundleIdentifier: String, loginKeychain: LoginKeychain) throws -> DeviceIdentity {
        try load(keychain: DeviceKeychain(service: bundleIdentifier + ".device-hub", loginKeychain: loginKeychain), keys: .enclave,
                 refusalRenews: signedAdHoc)
    }

    /// Whether this running build is ad hoc signed, with no team (a DEV build): its login items trust its code
    /// hash alone, and every rebuild has a new one, so a read the Keychain refuses it (errSecAuthFailed) is an item
    /// an earlier build made, refused for good. A team-signed build (NIGHTLY, release) keeps reading its items
    /// across updates, and a refusal there can pass (hq#8831), so it never renews for one.
    static let signedAdHoc: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any] else { return false }
        let team = signing[kSecCodeInfoTeamIdentifier as String] as? String
        return team?.isEmpty ?? true
    }()

    /// Forgets this app's identity and makes a new one: the hub refused the old
    /// id (`device_removed`, `device_key_mismatch`), so this is a new device.
    public static func renew(bundleIdentifier: String, loginKeychain: LoginKeychain) throws -> DeviceIdentity {
        try renew(keychain: DeviceKeychain(service: bundleIdentifier + ".device-hub", loginKeychain: loginKeychain), keys: .enclave)
    }

    /// Deletes every item of the identity it can and adds a new one where Rust says: above every item it could
    /// not delete (another build's, after an update: errSecInvalidOwnerEdit), so the refused id is never read again.
    static func renew(keychain: any DeviceIdentityKeychain, keys: DeviceKeyBlobs) throws -> DeviceIdentity {
        let present = try Slots.ask(accounts: try keychain.accountsThrowing()).accounts
        let deletes = present.map { Slots.Delete(account: $0, status: keychain.deleteStatus($0)) }
        return try make(at: try Slots.ask(deletes: deletes).replacement, keychain: keychain, keys: keys)
    }

    /// The newest generation's identity (Rust's `current`); a missing or unreadable part of it renews, never
    /// reading an older generation. `refusalRenews` (``signedAdHoc``): a read the Keychain refuses this build
    /// is unreadable too.
    static func load(keychain: any DeviceIdentityKeychain, keys: DeviceKeyBlobs, refusalRenews: Bool = false) throws -> DeviceIdentity {
        let read = { (account: String) in try readable(account, in: keychain, refusalRenews: refusalRenews) }
        if let current = try Slots.ask(accounts: try keychain.accountsThrowing()).current,
           let idText = try read(current.id).flatMap({ String(data: $0, encoding: .utf8) }),
           let id = UUID(uuidString: idText),
           let signingBlob = try read(current.signingKey),
           let agreementBlob = try read(current.agreementKey),
           let material = try keys.open(signingBlob, agreementBlob) {
            return DeviceIdentity(deviceID: id, keys: material)
        }
        return try renew(keychain: keychain, keys: keys)
    }

    /// The item's data; nil when it is missing, or when `refusalRenews` and the Keychain refuses this build its
    /// data (errSecAuthFailed), so the identity renews. The items an earlier build of a DEV tag made refuse every
    /// rebuild's read without a prompt, and `load` threw that status on every try, so a rebuilt tag's Mac never
    /// started its device hub (gcp-default-1121, 2026-11-28: "device hub identity unavailable:
    /// device_identity_keychain_-25293" every 30 s, on 5 running tags).
    private static func readable(_ account: String, in keychain: any DeviceIdentityKeychain, refusalRenews: Bool) throws -> Data? {
        do {
            return try keychain.read(account)
        } catch let Failure.keychain(status) where refusalRenews && status == errSecAuthFailed {
            return nil
        }
    }

    private static func make(at slot: Slots.Generation, keychain: any DeviceIdentityKeychain,
                             keys: DeviceKeyBlobs) throws -> DeviceIdentity {
        let made = try keys.make()
        let id = UUID()
        try keychain.add(made.signing, account: slot.signingKey)
        try keychain.add(made.agreement, account: slot.agreementKey)
        try keychain.add(Data(id.uuidString.lowercased().utf8), account: slot.id)
        return DeviceIdentity(deviceID: id, keys: made.keys)
    }

    /// The identity's items among a service's `accounts`, every generation: the only identity items a protected
    /// capture may remove.
    public static func identityAccounts(among accounts: [String]) throws -> [String] {
        try Slots.ask(accounts: accounts).accounts
    }

    /// Rust's answer (`cloud_identity_device_slots`, cmux-cloud-config `device_identity_slots`): every item of the
    /// identity present (oldest generation first), the generation to read, and where a new identity goes from the
    /// deletes a renewal made. Swift makes the Keychain calls; Rust decides which items.
    struct Slots: Decodable {
        struct Generation: Decodable { var id: String, signingKey: String, agreementKey: String }
        struct Delete: Encodable { var account: String, status: OSStatus }
        var accounts: [String]
        var current: Generation?
        var replacement: Generation

        static func ask(accounts: [String] = [], deletes: [Delete] = []) throws -> Slots {
            struct Request: Encodable { var accounts: [String], deletes: [Delete] }
            guard let request = try? JSONCoders.encode(Request(accounts: accounts, deletes: deletes)),
                  let reply = AppRules.call("cloud_identity_device_slots", request),
                  let slots = try? JSONCoders.decode(Slots.self, from: reply) else { throw Failure.rulesUnanswered }
            return slots
        }
    }
}

/// The device keys as the Keychain keeps them: the Secure Enclave's encrypted blobs in the app
/// (``enclave``), software keys in tests.
struct DeviceKeyBlobs: Sendable {
    /// A new pair of keys and the blobs to store.
    var make: @Sendable () throws -> (keys: any DeviceKeyMaterial, signing: Data, agreement: Data)
    /// The keys of stored blobs; nil when they are not (a new identity replaces them).
    var open: @Sendable (_ signing: Data, _ agreement: Data) throws -> (any DeviceKeyMaterial)?

    static let enclave = DeviceKeyBlobs(
        make: {
            guard SecureEnclave.isAvailable else { throw DeviceIdentity.Failure.secureEnclaveUnavailable }
            let access = try DeviceKeychain.keyAccessControl()
            let signing = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            let agreement = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
            return (EnclaveDeviceKeys(signing: signing, agreement: agreement), signing.dataRepresentation, agreement.dataRepresentation)
        },
        open: { signing, agreement in
            guard SecureEnclave.isAvailable else { throw DeviceIdentity.Failure.secureEnclaveUnavailable }
            guard let signing = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signing),
                  let agreement = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: agreement) else { return nil }
            return EnclaveDeviceKeys(signing: signing, agreement: agreement)
        })
}

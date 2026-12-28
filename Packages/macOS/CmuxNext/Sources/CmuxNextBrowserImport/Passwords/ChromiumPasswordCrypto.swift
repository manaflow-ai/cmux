import CommonCrypto
public import Foundation

// CMUX_NO_PASSWORD_IMPORT (set only by the cx-f58x notary test build,
// nightly.yml input notary_test_without_password_import) compiles out the
// browser password readers. Default builds include them.
#if !CMUX_NO_PASSWORD_IMPORT
/// Chromium's password encryption on macOS: the same OSCrypt scheme as its
/// cookies (`ChromiumCookieCrypto`): PBKDF2-HMAC-SHA1 of the
/// "<Name> Safe Storage" Keychain password, salt "saltysalt", 1003
/// iterations, 16 bytes; "v10" + AES-128-CBC with an IV of 16 spaces and
/// PKCS#7 padding. Login Data values have no host-hash prefix. The key and
/// every decrypted password are `SecretBytes`: they never become a `String`
/// or a `Data`.
public struct ChromiumPasswordCrypto: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// Not "v10" ("v11" is Linux, "v20" Windows app-bound; a browser with its own scheme lands here too).
        case unknownPrefix
        /// The key does not open this value.
        case undecryptable
    }

    private let key: SecretBytes
    private static let saltBytes: [UInt8] = Array("saltysalt".utf8)
    private static let ivBytes: [UInt8] = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)

    /// Derives the key; the caller drops `safeStoragePassword` right after.
    public init(safeStoragePassword: SecretBytes) {
        key = SecretBytes(capacity: kCCKeySizeAES128) { out in
            let status = safeStoragePassword.withUnsafeBytes { password in
                Self.saltBytes.withUnsafeBufferPointer { salt in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         password.baseAddress?.assumingMemoryBound(to: Int8.self), password.count,
                                         salt.baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         out.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
            // An empty key never decrypts: decrypt and encrypt then throw
            // `undecryptable` (CCCrypt refuses the key length) instead of the process trapping.
            return status == kCCSuccess ? kCCKeySizeAES128 : 0
        }
    }

    /// Decrypts one `password_value` straight into a `SecretBytes`.
    public func decrypt(_ encrypted: Data) throws(Failure) -> SecretBytes {
        let result: Result<SecretBytes, Failure> = encrypted.withUnsafeBytes { raw in
            guard raw.count >= 3, raw[0] == 0x76, raw[1] == 0x31, raw[2] == 0x30 else {
                return .failure(.unknownPrefix)
            }
            let bodyCount = raw.count - 3
            // Whole AES blocks only: CommonCrypto answers a cut-off block with bytes, not an error.
            guard bodyCount > 0, bodyCount % kCCBlockSizeAES128 == 0 else { return .failure(.undecryptable) }
            let body = UnsafeRawBufferPointer(rebasing: raw[3..<raw.count])
            do {
                return .success(try crypt(CCOperation(kCCDecrypt), body))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(.undecryptable)
            }
        }
        let plain = try result.get()
        // Chromium saves passwords as UTF-8; anything else is a key that happened to leave valid padding.
        guard plain.withUnsafeBytes({ $0.isValidUTF8 }) else { throw .undecryptable }
        return plain
    }

    /// The inverse, for test fixtures only (their passwords are synthetic,
    /// so the plain copy below holds nothing real).
    func encrypt(_ secret: SecretBytes) throws(Failure) -> Data {
        let result: Result<SecretBytes, Failure> = secret.withUnsafeBytes { plain in
            do {
                return .success(try crypt(CCOperation(kCCEncrypt), plain))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(.undecryptable)
            }
        }
        let sealed = try result.get()
        return Data([0x76, 0x31, 0x30]) + sealed.withUnsafeBytes { Data($0) }
    }

    private func crypt(_ operation: CCOperation, _ input: UnsafeRawBufferPointer) throws(Failure) -> SecretBytes {
        var status = CCCryptorStatus(kCCSuccess)
        let output = SecretBytes(capacity: input.count + kCCBlockSizeAES128) { out in
            var written = 0
            status = key.withUnsafeBytes { keyBytes in
                Self.ivBytes.withUnsafeBufferPointer { iv in
                    CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, keyBytes.count, iv.baseAddress, input.baseAddress, input.count,
                            out.baseAddress, out.count, &written)
                }
            }
            return status == kCCSuccess ? written : 0
        }
        guard status == kCCSuccess else { throw .undecryptable }
        return output
    }
}
#endif

extension UnsafeRawBufferPointer {
    /// Checks in place: the bytes never become a `String`.
    var isValidUTF8: Bool {
        let total = count
        guard total > 0 else { return true }
        var offset = 0
        // Fast 8-byte SWAR scan skips pure ASCII prefixes before dropping to UTF8.decode.
        while offset + 8 <= total {
            let word = loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            if (word & 0x8080_8080_8080_8080) != 0 { break }
            offset += 8
        }
        while offset < total && self[offset] < 0x80 {
            offset += 1
        }
        if offset == total { return true }
        var decoder = UTF8()
        let remaining = UnsafeRawBufferPointer(rebasing: self[offset..<total])
        var iterator = remaining.makeIterator()
        // Each step reads at least one byte, so this ends within `remaining.count` steps.
        for _ in 0...remaining.count {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
        return false
    }
}

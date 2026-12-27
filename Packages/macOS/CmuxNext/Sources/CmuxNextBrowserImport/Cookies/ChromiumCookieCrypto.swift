import CommonCrypto
public import Foundation

/// Chromium's cookie encryption on macOS (`components/os_crypt/sync`,
/// `os_crypt_mac.mm`): the key is PBKDF2-HMAC-SHA1 of the Keychain item
/// "<Name> Safe Storage" with salt "saltysalt", 1003 iterations, 16 bytes;
/// values are AES-128-CBC with an IV of 16 spaces and PKCS#7 padding,
/// prefixed "v10". Since cookie DB version 24 the plaintext starts with
/// SHA-256 of the cookie's host key, which must match and is removed.
/// "v11" is Linux's prefix and "v20" is Windows' app-bound format; neither
/// is used on macOS, so both report as undecryptable.
public struct ChromiumCookieCrypto: Sendable {
    public enum Failure: Error, Equatable {
        case unknownPrefix
        case badPadding
        case hostMismatch
        case notUTF8
    }

    private let keyBytes: [UInt8]

    public init(safeStoragePassword: Data) {
        keyBytes = Self.deriveKeyBytes(safeStoragePassword)
    }

    static func deriveKey(_ password: Data) -> Data {
        Data(deriveKeyBytes(password))
    }

    private static func deriveKeyBytes(_ password: Data) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let status = password.withUnsafeBytes { raw in
            saltBytes.withUnsafeBufferPointer { salt in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     raw.baseAddress?.assumingMemoryBound(to: Int8.self), password.count,
                                     salt.baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
            }
        }
        // An empty key never decrypts: decrypt and encrypt then throw `badPadding`
        // (CCCrypt refuses the key length) instead of the process trapping.
        guard status == kCCSuccess else { return [] }
        return key
    }

    private static let saltBytes: [UInt8] = Array("saltysalt".utf8)
    static let ivBytes: [UInt8] = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
    static let iv = Data(ivBytes)

    /// Creates a reusable single-threaded decryption session that keeps one AES-128-CBC
    /// key schedule, scratch buffer, and last-host SHA-256 cache across a batch of cookies.
    func makeDecryptSession() -> DecryptSession {
        DecryptSession(keyBytes: keyBytes)
    }

    /// Decrypts one `encrypted_value`. `hostKey` and `databaseVersion` come
    /// from the row and the `meta` table.
    public func decrypt(_ encrypted: Data, hostKey: String, databaseVersion: Int) throws -> String {
        try encrypted.withUnsafeBytes { raw in
            guard raw.count >= 3, raw[0] == 0x76, raw[1] == 0x31, raw[2] == 0x30 else {
                throw Failure.unknownPrefix
            }
            let cipherCount = raw.count - 3
            let outCapacity = cipherCount + kCCBlockSizeAES128
            return try withUnsafeTemporaryAllocation(byteCount: outCapacity, alignment: 16) { out in
                var written = 0
                let status = keyBytes.withUnsafeBufferPointer { keyBuf in
                    Self.ivBytes.withUnsafeBufferPointer { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, keyBuf.count, ivBuf.baseAddress,
                                raw.baseAddress?.advanced(by: 3), cipherCount, out.baseAddress, outCapacity, &written)
                    }
                }
                guard status == kCCSuccess else { throw Failure.badPadding }
                return try Self.decodePlaintext(out, written: written, hostKey: hostKey, databaseVersion: databaseVersion)
            }
        }
    }

    /// The inverse, for test fixtures.
    public func encrypt(_ value: String, hostKey: String, databaseVersion: Int) throws -> Data {
        var plain = Data(value.utf8)
        if databaseVersion >= 24 {
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            Self.computeHostSHA256(hostKey, into: &digest)
            plain = Data(digest) + plain
        }
        var output = Data(count: 3 + plain.count + kCCBlockSizeAES128)
        output[0] = 0x76; output[1] = 0x31; output[2] = 0x30
        var written = 0
        let capacity = plain.count + kCCBlockSizeAES128
        let status = output.withUnsafeMutableBytes { out in
            plain.withUnsafeBytes { input in
                keyBytes.withUnsafeBufferPointer { keyBuf in
                    Self.ivBytes.withUnsafeBufferPointer { ivBuf in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, keyBuf.count, ivBuf.baseAddress,
                                input.baseAddress, plain.count, out.baseAddress?.advanced(by: 3), capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.badPadding }
        return output.prefix(3 + written)
    }

    fileprivate static func decodePlaintext(_ out: UnsafeMutableRawBufferPointer, written: Int,
                                            hostKey: String, databaseVersion: Int) throws -> String {
        var offset = 0
        if databaseVersion >= 24 {
            guard written >= 32, let outBase = out.baseAddress else { throw Failure.hostMismatch }
            var expected = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            let matched = withUnsafeMutableBytes(of: &expected) { digestBuf -> Bool in
                guard let digestBase = digestBuf.baseAddress else { return false }
                computeHostSHA256(hostKey, into: digestBase.assumingMemoryBound(to: UInt8.self))
                return memcmp(outBase, digestBase, 32) == 0
            }
            guard matched else { throw Failure.hostMismatch }
            offset = 32
        }
        let slice = UnsafeRawBufferPointer(rebasing: out[offset..<written])
        guard slice.isValidUTF8 else { throw Failure.notUTF8 }
        return String(decoding: slice, as: UTF8.self)
    }

    fileprivate static func computeHostSHA256(_ hostKey: String, into destination: UnsafeMutablePointer<UInt8>) {
        let handled: Bool = hostKey.utf8.withContiguousStorageIfAvailable { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), destination)
            return true
        } ?? false
        if !handled {
            var copy = hostKey
            copy.withUTF8 { buf in
                _ = CC_SHA256(buf.baseAddress, CC_LONG(buf.count), destination)
            }
        }
    }

    private static func computeHostSHA256(_ hostKey: String, into destination: inout [UInt8]) {
        destination.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                computeHostSHA256(hostKey, into: base)
            }
        }
    }

    /// Reusable per-read AES-128-CBC decryption session (single-threaded, non-Sendable).
    final class DecryptSession {
        private var cryptor: CCCryptorRef?
        private var scratch: [UInt8]
        private var hasLastHost = false
        private var lastHostKey = ""
        private var lastHostDigest: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

        init(keyBytes: [UInt8]) {
            scratch = [UInt8](repeating: 0, count: 512)
            if keyBytes.count == kCCKeySizeAES128 {
                var ref: CCCryptorRef?
                let status = keyBytes.withUnsafeBufferPointer { keyBuf in
                    ChromiumCookieCrypto.ivBytes.withUnsafeBufferPointer { ivBuf in
                        CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                        CCOptions(kCCOptionPKCS7Padding), keyBuf.baseAddress, keyBuf.count,
                                        ivBuf.baseAddress, &ref)
                    }
                }
                if status == kCCSuccess {
                    cryptor = ref
                }
            }
        }

        deinit {
            if let cryptor { CCCryptorRelease(cryptor) }
        }

        func decrypt(_ encrypted: Data, hostKey: String, databaseVersion: Int) throws -> String {
            try encrypted.withUnsafeBytes { raw in
                guard raw.count >= 3, raw[0] == 0x76, raw[1] == 0x31, raw[2] == 0x30 else {
                    throw Failure.unknownPrefix
                }
                guard let cryptor else { throw Failure.badPadding }
                let cipherCount = raw.count - 3
                let needed = cipherCount + kCCBlockSizeAES128
                if scratch.count < needed {
                    scratch = [UInt8](repeating: 0, count: needed)
                }
                let resetStatus = ChromiumCookieCrypto.ivBytes.withUnsafeBufferPointer { ivBuf in
                    CCCryptorReset(cryptor, ivBuf.baseAddress)
                }
                guard resetStatus == kCCSuccess else { throw Failure.badPadding }

                var written = 0
                let status: CCCryptorStatus = scratch.withUnsafeMutableBytes { out in
                    guard let outBase = out.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
                    var movedUpdate = 0
                    let st1 = CCCryptorUpdate(cryptor, raw.baseAddress?.advanced(by: 3), cipherCount,
                                              outBase, out.count, &movedUpdate)
                    guard st1 == kCCSuccess else { return st1 }
                    var movedFinal = 0
                    let st2 = CCCryptorFinal(cryptor, outBase.advanced(by: movedUpdate),
                                             out.count - movedUpdate, &movedFinal)
                    guard st2 == kCCSuccess else { return st2 }
                    written = movedUpdate + movedFinal
                    return CCCryptorStatus(kCCSuccess)
                }
                guard status == kCCSuccess else { throw Failure.badPadding }

                var offset = 0
                if databaseVersion >= 24 {
                    guard written >= 32 else { throw Failure.hostMismatch }
                    if !hasLastHost || lastHostKey != hostKey {
                        lastHostKey = hostKey
                        withUnsafeMutableBytes(of: &lastHostDigest) { digestBuf in
                            guard let digestBase = digestBuf.baseAddress else { return }
                            ChromiumCookieCrypto.computeHostSHA256(
                                hostKey,
                                into: digestBase.assumingMemoryBound(to: UInt8.self)
                            )
                        }
                        hasLastHost = true
                    }
                    let matched = scratch.withUnsafeBytes { out in
                        withUnsafeBytes(of: &lastHostDigest) { digestBuf in
                            guard let outBase = out.baseAddress, let digestBase = digestBuf.baseAddress else { return false }
                            return memcmp(outBase, digestBase, 32) == 0
                        }
                    }
                    guard matched else { throw Failure.hostMismatch }
                    offset = 32
                }
                return try scratch.withUnsafeBytes { out in
                    let slice = UnsafeRawBufferPointer(rebasing: out[offset..<written])
                    guard slice.isValidUTF8 else { throw Failure.notUTF8 }
                    return String(decoding: slice, as: UTF8.self)
                }
            }
        }
    }
}

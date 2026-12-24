import CmuxNextCompat
import Foundation
import CryptoKit

/// The four fingerprint words of a pending server (plans/cmux-next/server.md
/// 6.2 step 2), the same as `cmux_server_core::pairing::fingerprint_words`:
/// SHA-256 of the 32-byte RFC 7638 thumbprint, the first 44 bits as four
/// 11-bit indexes into the BIP-39 English list (`pairing-words.txt`, a copy of
/// the Rust crate's `bip39-english.txt`).
public nonisolated struct PairingWords {
    public nonisolated init() {}
    /// The 2,048 words, or empty when the resource is missing.
    static var list: [String] { load(in: .module) }

    static func load(in bundle: Bundle) -> [String] {
        let text: String?
        if let url = bundle.url(forResource: "pairing-words", withExtension: "txt") {
            text = try? String(contentsOf: url, encoding: .utf8)
        } else if let packed = bundle.url(forResource: "pairing-words.txt", withExtension: "deflate"),
                  let stored = try? Data(blockingContentsOf: packed),
                  let inflated = try? (stored as NSData).decompressed(using: .zlib) as Data {
            text = String(data: inflated, encoding: .utf8)
        } else {
            text = nil
        }
        guard let text else { return [] }
        let words = text.split(whereSeparator: \.isNewline).map(String.init)
        return words.count == 2048 ? words : []
    }

    /// Words for the thumbprint the pairing preview returns (base64url,
    /// no padding). Nil when it does not decode to 32 bytes.
    public static func words(thumbprint: String) -> [String]? {
        let words = list
        guard let bytes = base64URLDecode(thumbprint), bytes.count == 32, words.count == 2048 else { return nil }
        let digest = Array(SHA256.hash(data: bytes))
        let bits: UInt64 = digest.prefix(8).reduce(0) { (bits: UInt64, byte: UInt8) -> UInt64 in (bits << 8) | UInt64(byte) }
        // Typed steps: the one-line form took 0.7 s to type-check on Xcode 26.6.
        return (0..<4).map { (index: Int) -> String in
            let shift: UInt64 = 64 - 11 * UInt64(index + 1)
            let word: UInt64 = (bits >> shift) & 0x7FF
            return words[Int(word)]
        }
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

import CmuxNextCompat
public import CmuxNextMobile
public import Foundation

/// Test-only, DEBUG builds only: phones a tagged test instance trusts without its
/// person-only "Allow … to connect?" prompt, so a hidden rig app can pair a simulator
/// (cmux-next-ios/SECURITY.md "Test-only pairing seed"). The app reads
/// `CMUX_NEXT_IPHONE_PAIRING_SEED` once at launch; a Release build compiles none of
/// this and ignores the variable. The file is read when a phone asks, so a rig can
/// write it after the app started:
///
/// ```json
/// {"devices": [{"id": "<phone link device id>", "name": "<phone name>",
///               "identityKey": "04…", "approvalKey": "04…"}]}
/// ```
///
/// An entry matches a request when every field it gives matches (`id` or `name`,
/// and the keys when given); an empty entry matches nothing.
public nonisolated struct IPhonePairingSeed: Sendable, Equatable {
    public static let environmentKey = "CMUX_NEXT_IPHONE_PAIRING_SEED"
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    /// The seed of this launch's environment; nil in a Release build or without the variable.
    public static func fromEnvironment(_ environment: [String: String]) -> IPhonePairingSeed? {
        #if DEBUG
        guard let path = environment[environmentKey], path.hasPrefix("/") else { return nil }
        return IPhonePairingSeed(file: URL(fileURLWithPath: path))
        #else
        return nil
        #endif
    }

    nonisolated struct Entry: Decodable {
        var id: String?
        var name: String?
        var identityKey: String?
        var approvalKey: String?

        func matches(_ request: MobileHostPairRequest) -> Bool {
            guard id != nil || name != nil else { return false }
            return (id.map { Self.asciiCaseInsensitiveEqual($0, request.phoneDeviceID) } ?? true)
                && (name.map { $0 == request.name } ?? true)
                && (identityKey.map { Self.asciiLowercasedEqual($0, expected: request.identityKey) } ?? true)
                && (approvalKey.map { Self.asciiLowercasedEqual($0, expected: request.approvalKey) } ?? true)
        }

        private static func asciiCaseInsensitiveEqual(_ lhs: String, _ rhs: String) -> Bool {
            var a = lhs, b = rhs
            let fast: Bool? = a.withUTF8 { ab in
                b.withUTF8 { bb in
                    for c in ab where c >= 0x80 { return nil }
                    for c in bb where c >= 0x80 { return nil }
                    guard ab.count == bb.count else { return false }
                    for i in 0..<ab.count {
                        let ca = ab[i], cb = bb[i]
                        let la = (ca >= 0x41 && ca <= 0x5A) ? (ca | 0x20) : ca
                        let lb = (cb >= 0x41 && cb <= 0x5A) ? (cb | 0x20) : cb
                        if la != lb { return false }
                    }
                    return true
                }
            }
            return fast ?? (lhs.lowercased() == rhs.lowercased())
        }

        private static func asciiLowercasedEqual(_ raw: String, expected: String) -> Bool {
            var a = raw, b = expected
            let fast: Bool? = a.withUTF8 { ab in
                b.withUTF8 { bb in
                    for c in ab where c >= 0x80 { return nil }
                    for c in bb where c >= 0x80 { return nil }
                    guard ab.count == bb.count else { return false }
                    for i in 0..<ab.count {
                        let ca = ab[i]
                        let la = (ca >= 0x41 && ca <= 0x5A) ? (ca | 0x20) : ca
                        if la != bb[i] { return false }
                    }
                    return true
                }
            }
            return fast ?? (raw.lowercased() == expected)
        }
    }

    nonisolated struct File: Decodable {
        var devices: [Entry]
    }

    /// Whether the seed trusts `request` now (an unreadable file trusts nothing).
    public func trusts(_ request: MobileHostPairRequest) -> Bool {
        guard let data = try? Data(contentsOf: file), let seed = try? JSONCoders.decode(File.self, from: data) else {
            return false
        }
        return seed.devices.contains { $0.matches(request) }
    }
}

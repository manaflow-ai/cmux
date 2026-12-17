import Foundation

/// The fixed vocabulary of a `timeline_event` (cmux-next-ios/contract/telemetry/timeline_event.json): which
/// keys exist and of which type, and the only ways a string becomes a field. Nothing here can carry a
/// workspace name, a path, chat or terminal text, a key or a token: a string is either one of the app's own
/// constant words squeezed into `[a-z0-9_]` (``code(_:)``), a classified reason (``reason(_:)``) or the
/// SHA-256 prefix of an id (``hash(_:)``).
public struct TimelineVocabulary {
    public init() {}
    /// Word fields of the catalog. A test compares the three sets with the catalog file.
    public static let codeKeys: Set<String> = [
        "side", "area", "name", "launch", "trace", "peer", "mac", "link_id", "outcome", "reason", "error_code",
        "reason_code", "state", "phase", "from", "to", "rule", "trigger", "path", "network", "transport", "route",
        "service", "lane", "op", "request_id", "verdict", "waited", "behind", "radio",
    ]
    /// Number fields of the catalog (never negative, finite).
    public static let numberKeys: Set<String> = [
        "seq", "t_ms", "ms", "queued_ms", "first_byte_ms", "ttfb_ms", "rtt_ms", "retry_in_ms",
        "bytes", "bytes_in", "bytes_out", "wire_bytes", "rows", "page", "pages", "total_rows", "rows_per_s",
        "attempt", "status", "channel", "count", "dropped", "max_ms",
        "tx_kbps", "tx_kbps_p50", "tx_kbps_peak", "tx_kbps_seen", "tx_samples", "tx_busy_ms", "rx_kbps_p50", "rx_kbps_peak",
        "rtt_var_ms", "rtt_min_ms", "rtt_max_ms", "pings", "lost", "peer_wait_ms", "gaps",
        "queued_bytes", "queue_age_ms", "blocked_ms",
    ]
    /// Flag fields of the catalog.
    public static let flagKeys: Set<String> = ["vpn", "expensive", "constrained", "resumed", "own_stream", "ok"]

    /// Words with a closed list in the catalog: anything else becomes the fallback, so a new case in the
    /// app never reaches the service as a new word (the service would refuse the whole record).
    static let closed: [String: (values: Set<String>, fallback: String)] = [
        "path": (["direct", "lan", "tailnet", "turn", "turn_tls", "relay", "none", "unknown"], "unknown"),
        "network": (["wifi", "cellular", "wired", "other", "none"], "other"),
        "transport": (["wireguard", "webrtc", "tailscale", "websocket", "unknown"], "unknown"),
        "lane": (["bulk", "input", "chat", "body", "list", "unknown"], "unknown"),
        "waited": (["bulk", "input", "chat", "body", "list", "unknown"], "unknown"),
        "behind": (["bulk", "input", "chat", "body", "list", "unknown"], "unknown"),
        "verdict": (["idle", "app_limited", "link_limited", "queue_limited", "peer_limited"], "app_limited"),
        "radio": (["5g", "5g_nsa", "lte", "3g", "2g", "unknown"], "unknown"),
        "outcome": (["info", "success", "failure"], "info"),
        "side": (["phone", "mac"], "phone"),
    ]
    /// What the app calls a path or transport, as the catalog names it.
    static let aliases: [String: String] = [
        "turntls": "turn_tls", "httpsrelay": "relay", "https_relay": "relay", "nopath": "none", "no_path": "none",
    ]

    /// One of the app's constant words as a catalog word: lowercased, anything outside `[a-z0-9]` an
    /// underscore (runs collapsed), at most 40 characters, `unknown` when nothing is left.
    public static func code(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.utf8.count, 40))
        var gap = false
        for scalar in raw.unicodeScalars {
            if out.count >= 40 { break }
            let v = scalar.value
            let lower: Unicode.Scalar? = switch v {
            case 48...57, 97...122: scalar
            case 65...90: Unicode.Scalar(v + 32)
            default: nil
            }
            if let lower {
                if gap, !out.isEmpty { out.append("_") }
                gap = false
                if out.count < 40 { out.unicodeScalars.append(lower) }
            } else {
                gap = true
            }
        }
        return out.isEmpty ? "unknown" : out
    }

    /// The value of a word field: ``code(_:)``, then the catalog's closed list when the key has one.
    public static func word(_ key: String, _ raw: String) -> String {
        var word = code(raw)
        if let alias = aliases[word], closed[key] != nil { word = alias }
        if key == "transport", word == "tailnet" { word = "tailscale" }
        if let list = closed[key], !list.values.contains(word) { return list.fallback }
        return word
    }

    /// Why something ended, as one of a fixed set of words. The text itself (an error message, which can
    /// name a host or a path) is read here and never kept: no match is `other`.
    public static func reason(_ text: String) -> String {
        let t = text.lowercased()
        let table: [(String, String)] = [
            ("keepalive", "keepalive_timeout"), ("timed out", "timeout"), ("timeout", "timeout"),
            ("closed by peer", "peer_closed"), ("by the peer", "peer_closed"), ("peer closed", "peer_closed"),
            ("network changed", "network_changed"), ("roam", "roamed"), ("turn stream lost", "turn_lost"),
            ("no path", "no_path"), ("nopath", "no_path"), ("unpaired", "unpaired"), ("unavailable", "unavailable"),
            ("unauthorized", "unauthorized"), ("refused", "refused"), ("reset", "reset"), ("cancel", "cancelled"),
            ("background", "backgrounded"), ("reattach", "reattach"), ("replaced", "replaced"), ("signal", "signaling"),
            ("eof", "eof"), ("closed", "closed"), ("offline", "offline"), ("asleep", "asleep"),
        ]
        for (needle, word) in table where t.contains(needle) { return word }
        return t.isEmpty ? "none" : "other"
    }

    /// An id as 16 hex characters of its SHA-256 with the timeline's prefix: the same on the phone and on
    /// the Mac (cmux-mobile-host `timeline::hash`), so the two ends join on it and the id itself never leaves.
    public static func hash(_ id: String) -> String {
        let digest = SHA256Lite.digest(Array("cmux-timeline-v1:\(id)".utf8))
        return digest.prefix(8).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// The join key of one phone and one Mac: ``hash(_:)`` of both device ids, the phone's first.
    public static func trace(phone: String, mac: String) -> String { hash("\(phone)|\(mac)") }
}

/// A word of a timeline event. There are four ways to make one, and none of them can carry text a person
/// wrote: a literal in the source (`"direct"`), a protocol identifier (``id(_:)``: a service, an RPC, an error
/// code; anything that is not already identifier-shaped is `other`), a classified reason (``reason(_:)``) and
/// a hashed id (``hash(_:)``). There is no initializer from a plain `String`.
public struct TimelineWord: Sendable, Equatable, ExpressibleByStringLiteral {
    public let value: String

    public init(stringLiteral value: StaticString) {
        self.value = TimelineVocabulary.code("\(value)")
    }

    private init(checked value: String) {
        self.value = value
    }

    /// A protocol identifier the app or the Mac defines (`daemon`, `workspace.list`, `reply_timeout`, `TurnTls`):
    /// letters, digits, `.`, `_` and `-` only, at most 40 characters, no spaces. Anything else (a sentence,
    /// a path, a name with a space) is `other`.
    public static func id(_ raw: String) -> TimelineWord {
        let ok = !raw.isEmpty && raw.utf8.count <= 40 && raw.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 46 || byte == 95 || byte == 45
        }
        return TimelineWord(checked: ok ? TimelineVocabulary.code(raw) : "other")
    }

    /// Why something ended, classified (``TimelineVocabulary/reason(_:)``); the text is not kept.
    public static func reason(_ text: String) -> TimelineWord {
        TimelineWord(checked: TimelineVocabulary.reason(text))
    }

    /// An id as its hash (``TimelineVocabulary/hash(_:)``).
    public static func hash(_ id: String) -> TimelineWord {
        TimelineWord(checked: TimelineVocabulary.hash(id))
    }

    /// A word that is already one of these (a hash computed earlier, an event's own word).
    static func made(_ value: String) -> TimelineWord { TimelineWord(checked: TimelineVocabulary.code(value)) }
}

/// SHA-256 in plain Swift (FIPS 180-4), so the package stays Foundation-only and builds where CryptoKit
/// does not. Used for short ids only.
enum SHA256Lite {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func digest(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var bytes = message
        let bitLength = UInt64(message.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xff)) }
        var w = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset + 64 <= bytes.count {
            for i in 0..<16 {
                let at = offset + i * 4
                var word: UInt32 = 0
                for part in bytes[at..<(at + 4)] { word = (word << 8) | UInt32(part) }
                w[i] = word
            }
            for i in 16..<64 {
                let a = w[i - 15], b = w[i - 2]
                let s0 = rotr(a, 7) ^ rotr(a, 18) ^ (a >> 3)
                let s1 = rotr(b, 17) ^ rotr(b, 19) ^ (b >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var v = h
            for i in 0..<64 {
                let s1 = rotr(v[4], 6) ^ rotr(v[4], 11) ^ rotr(v[4], 25)
                let ch = (v[4] & v[5]) ^ (~v[4] & v[6])
                let t1 = v[7] &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(v[0], 2) ^ rotr(v[0], 13) ^ rotr(v[0], 22)
                let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
                let t2 = s0 &+ maj
                v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
            offset += 64
        }
        return h.flatMap { word in [UInt8((word >> 24) & 0xff), UInt8((word >> 16) & 0xff), UInt8((word >> 8) & 0xff), UInt8(word & 0xff)] }
    }

    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
}

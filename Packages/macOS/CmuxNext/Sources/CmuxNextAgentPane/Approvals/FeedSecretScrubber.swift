import Foundation

/// Replaces known secret shapes in notification text with `[redacted]`
/// before it leaves the Mac for the feed (and from there APNs and the lock
/// screen). A best-effort net, not a guarantee: terminal notifications stay
/// off by default (`feed.mirrorNotifications.terminal`) because program
/// output can hold secrets of any shape.
nonisolated enum FeedSecretScrubber {
    static let marker = "[redacted]"

    /// Patterns whose whole match is a secret.
    private static let whole: [NSRegularExpression] = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"\b(sk|pk|rk)-[A-Za-z0-9_-]{16,}"#,
        #"\b(ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bglpat-[A-Za-z0-9_-]{16,}"#,
        #"\bxox[abposr]-[A-Za-z0-9-]{10,}"#,
        #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#,
        #"\bAIza[0-9A-Za-z_-]{30,}"#,
        #"\bnpm_[A-Za-z0-9]{30,}"#,
        #"(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// `Bearer value`: the value is the secret (before `name: value`, which would stop at "Bearer").
    private static let bearer = try? NSRegularExpression(pattern: #"(?i)(\b(?:bearer|basic)\s+)([^\s"',;]{4,})"#)
    /// `name: value` / `name=value`: the value is the secret.
    private static let valued = try? NSRegularExpression(
        pattern: #"(?i)(\b[a-z0-9_.-]*(?:api[_-]?key|token|secret|passw(?:or)?d|pwd|credential|auth(?:orization)?)[a-z0-9_.-]*["']?\s*[:=]\s*["']?)([^\s"',;]{4,})"#
    )
    private static let bearerBit: UInt16 = 1 << 11
    private static let valuedBit: UInt16 = 1 << 12

    /// Characters of a text the feed hand-off scrubs: above the 4096 the
    /// post keeps, with room for redactions that shorten it. 13 regex passes
    /// over unbounded program output ran on the main actor (cx-9c8m); a
    /// secret cut at the edge is still redacted (the PEM pattern runs to the
    /// end of input).
    static let window = 16 * 1024

    /// `scrub` of the first `window` characters of `text`.
    static func scrubPrefix(_ text: String) -> String {
        if text.utf8.count <= window { return scrub(text) }
        return scrub(String(text.prefix(window)))
    }

    static func scrub(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let mask = candidateMask(text)
        guard mask != 0 else { return text }
        var out = text
        if whole.count == 11 {
            var wholeBits = mask & 0x07FF
            while wholeBits != 0 {
                let idx = wholeBits.trailingZeroBitCount
                wholeBits &= wholeBits &- 1
                out = whole[idx].stringByReplacingMatches(in: out, range: NSRange(location: 0, length: out.utf16.count), withTemplate: marker)
            }
        } else {
            for pattern in whole {
                out = pattern.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: out.utf16.count), withTemplate: marker)
            }
        }
        if (mask & bearerBit) != 0, let bearer {
            out = bearer.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: out.utf16.count), withTemplate: "$1\(marker)")
        }
        if (mask & valuedBit) != 0, let valued {
            out = valued.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: out.utf16.count), withTemplate: "$1\(marker)")
        }
        return out
    }

    /// Single-pass zero-allocation UTF-8 pre-filter returning the bitmask of patterns that can match `text`.
    /// Bits 0...10 map to `whole[0...10]`, bit 11 to `bearer`, and bit 12 to `valued`.
    private static func candidateMask(_ text: String) -> UInt16 {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            let n = bytes.count
            var mask: UInt16 = 0
            var sawScheme = false
            var sawAt = false
            var sawDelim = false
            var sawValuedKey = false
            var sawUnicodeFold = false

            var i = 0
            while i < n {
                let b = base[i]
                switch b {
                case 0x2D: // '-'
                    if (mask & (1 << 0)) == 0, i + 11 <= n,
                       base[i + 1] == 0x2D, base[i + 2] == 0x2D, base[i + 3] == 0x2D, base[i + 4] == 0x2D,
                       base[i + 5] == 0x42, base[i + 6] == 0x45, base[i + 7] == 0x47, base[i + 8] == 0x49,
                       base[i + 9] == 0x4E, base[i + 10] == 0x20 {
                        mask |= 1 << 0
                    }
                    if (mask & (1 << 2)) == 0, i >= 2, base[i - 1] == 0x6B {
                        let p = base[i - 2]
                        if p == 0x73 || p == 0x70 || p == 0x72 { mask |= 1 << 2 }
                    }
                    if (mask & (1 << 5)) == 0, i >= 5,
                       base[i - 5] == 0x67, base[i - 4] == 0x6C, base[i - 3] == 0x70, base[i - 2] == 0x61, base[i - 1] == 0x74 {
                        mask |= 1 << 5
                    }
                    if (mask & (1 << 6)) == 0, i >= 4,
                       base[i - 4] == 0x78, base[i - 3] == 0x6F, base[i - 2] == 0x78 {
                        let c = base[i - 1]
                        if c == 0x61 || c == 0x62 || c == 0x70 || c == 0x6F || c == 0x73 || c == 0x72 { mask |= 1 << 6 }
                    }
                case 0x5F: // '_'
                    if (mask & (1 << 3)) == 0, i >= 3, base[i - 3] == 0x67, base[i - 2] == 0x68 {
                        let c = base[i - 1]
                        if c == 0x70 || c == 0x6F || c == 0x73 || c == 0x75 || c == 0x72 { mask |= 1 << 3 }
                    }
                    if (mask & (1 << 4)) == 0, i >= 6, i + 5 <= n,
                       base[i - 6] == 0x67, base[i - 5] == 0x69, base[i - 4] == 0x74, base[i - 3] == 0x68,
                       base[i - 2] == 0x75, base[i - 1] == 0x62, base[i + 1] == 0x70, base[i + 2] == 0x61,
                       base[i + 3] == 0x74, base[i + 4] == 0x5F {
                        mask |= 1 << 4
                    }
                    if (mask & (1 << 9)) == 0, i >= 3,
                       base[i - 3] == 0x6E, base[i - 2] == 0x70, base[i - 1] == 0x6D {
                        mask |= 1 << 9
                    }
                case 0x4A: // 'J' in "eyJ"
                    if (mask & (1 << 1)) == 0, i >= 2, base[i - 2] == 0x65, base[i - 1] == 0x79 {
                        mask |= 1 << 1
                    }
                case 0x41: // 'A' (AKIA / ASIA / AIza / api / auth)
                    if (mask & (1 << 7)) == 0, i + 4 <= n,
                       (base[i + 1] == 0x4B || base[i + 1] == 0x53), base[i + 2] == 0x49, base[i + 3] == 0x41 {
                        mask |= 1 << 7
                    }
                    if (mask & (1 << 8)) == 0, i + 4 <= n,
                       base[i + 1] == 0x49, base[i + 2] == 0x7A, base[i + 3] == 0x61 {
                        mask |= 1 << 8
                    }
                    if !sawValuedKey {
                        if i + 3 <= n, (base[i + 1] | 0x20) == 0x70, (base[i + 2] | 0x20) == 0x69 {
                            sawValuedKey = true
                        } else if i + 4 <= n, (base[i + 1] | 0x20) == 0x75, (base[i + 2] | 0x20) == 0x74, (base[i + 3] | 0x20) == 0x68 {
                            sawValuedKey = true
                        }
                    }
                case 0x61: // 'a' (api / auth)
                    if !sawValuedKey {
                        if i + 3 <= n, (base[i + 1] | 0x20) == 0x70, (base[i + 2] | 0x20) == 0x69 {
                            sawValuedKey = true
                        } else if i + 4 <= n, (base[i + 1] | 0x20) == 0x75, (base[i + 2] | 0x20) == 0x74, (base[i + 3] | 0x20) == 0x68 {
                            sawValuedKey = true
                        }
                    }
                case 0x3A: // ':'
                    sawDelim = true
                    if !sawScheme, i + 2 < n, base[i + 1] == 0x2F, base[i + 2] == 0x2F { sawScheme = true }
                case 0x3D: // '='
                    sawDelim = true
                case 0x40: // '@'
                    sawAt = true
                case 0x42, 0x62: // 'B', 'b' (bearer / basic)
                    if (mask & bearerBit) == 0 {
                        if i + 6 <= n,
                           (base[i + 1] | 0x20) == 0x65, (base[i + 2] | 0x20) == 0x61,
                           (base[i + 3] | 0x20) == 0x72, (base[i + 4] | 0x20) == 0x65, (base[i + 5] | 0x20) == 0x72 {
                            mask |= bearerBit
                        } else if i + 5 <= n,
                                  (base[i + 1] | 0x20) == 0x61, (base[i + 2] | 0x20) == 0x73,
                                  (base[i + 3] | 0x20) == 0x69, (base[i + 4] | 0x20) == 0x63 {
                            mask |= bearerBit
                        }
                    }
                case 0x54, 0x74: // 'T', 't' (token)
                    if !sawValuedKey, i + 5 <= n,
                       (base[i + 1] | 0x20) == 0x6F, (base[i + 2] | 0x20) == 0x6B,
                       (base[i + 3] | 0x20) == 0x65, (base[i + 4] | 0x20) == 0x6E {
                        sawValuedKey = true
                    }
                case 0x53, 0x73: // 'S', 's' (secret)
                    if !sawValuedKey, i + 6 <= n,
                       (base[i + 1] | 0x20) == 0x65, (base[i + 2] | 0x20) == 0x63,
                       (base[i + 3] | 0x20) == 0x72, (base[i + 4] | 0x20) == 0x65, (base[i + 5] | 0x20) == 0x74 {
                        sawValuedKey = true
                    }
                case 0x50, 0x70: // 'P', 'p' (passw / pwd)
                    if !sawValuedKey {
                        if i + 3 <= n, (base[i + 1] | 0x20) == 0x77, (base[i + 2] | 0x20) == 0x64 {
                            sawValuedKey = true
                        } else if i + 5 <= n,
                                  (base[i + 1] | 0x20) == 0x61, (base[i + 2] | 0x20) == 0x73,
                                  (base[i + 3] | 0x20) == 0x73, (base[i + 4] | 0x20) == 0x77 {
                            sawValuedKey = true
                        }
                    }
                case 0x43, 0x63: // 'C', 'c' (credential)
                    if !sawValuedKey, i + 10 <= n,
                       (base[i + 1] | 0x20) == 0x72, (base[i + 2] | 0x20) == 0x65,
                       (base[i + 3] | 0x20) == 0x64, (base[i + 4] | 0x20) == 0x65,
                       (base[i + 5] | 0x20) == 0x6E, (base[i + 6] | 0x20) == 0x74,
                       (base[i + 7] | 0x20) == 0x69, (base[i + 8] | 0x20) == 0x61, (base[i + 9] | 0x20) == 0x6C {
                        sawValuedKey = true
                    }
                case 0xC5: // U+017F Latin small letter long s (ICU (?i) folds to 's')
                    if i + 1 < n, base[i + 1] == 0xBF { sawUnicodeFold = true }
                case 0xE2: // U+212A Kelvin sign (ICU (?i) folds to 'k')
                    if i + 2 < n, base[i + 1] == 0x84, base[i + 2] == 0xAA { sawUnicodeFold = true }
                default:
                    break
                }
                i += 1
            }

            if sawScheme && sawAt { mask |= 1 << 10 }
            if sawUnicodeFold { mask |= bearerBit }
            if sawDelim && (sawValuedKey || sawUnicodeFold) { mask |= valuedBit }
            return mask
        }
    }
}

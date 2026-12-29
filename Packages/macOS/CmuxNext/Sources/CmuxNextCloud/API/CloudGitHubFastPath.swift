import Foundation

nonisolated enum CloudGitHubFastPath {
    @inline(__always)
    static func isAlnumOrHyphen(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x2D
    }

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    static func trimWhitespacesAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) { end = prev }
            else if b >= 0x80 { return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    static func equalsASCIIIgnoreCase(_ a: String, _ b: String) -> Bool {
        let au = a.utf8
        let bu = b.utf8
        guard au.count == bu.count else { return false }
        var ia = au.startIndex
        var ib = bu.startIndex
        while ia < au.endIndex {
            let ba = au[ia]
            let bb = bu[ib]
            if ba != bb {
                let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
                let lb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
                if la != lb { return false }
                if ba >= 0x80 || bb >= 0x80 { return a.lowercased() == b.lowercased() }
            }
            au.formIndex(after: &ia)
            bu.formIndex(after: &ib)
        }
        return true
    }

    static func equalsASCIIIgnoreCase(_ a: String, lowerLiteral: StaticString) -> Bool {
        let au = a.utf8
        guard au.count == lowerLiteral.utf8CodeUnitCount else { return false }
        return lowerLiteral.withUTF8Buffer { nb in
            var ia = au.startIndex
            var k = 0
            while k < nb.count {
                let ba = au[ia]
                let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
                if la != nb[k] { return false }
                au.formIndex(after: &ia)
                k += 1
            }
            return true
        }
    }

    static func containsASCIIIgnoreCase(_ haystack: String, lowerLiteral: StaticString) -> Bool {
        let h = Array(haystack.utf8)
        let m = lowerLiteral.utf8CodeUnitCount
        guard h.count >= m else { return false }
        return lowerLiteral.withUTF8Buffer { nb in
            let limit = h.count - m
            var i = 0
            while i <= limit {
                var ok = true
                var k = 0
                while k < m {
                    let b = h[i + k]
                    let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if lowered != nb[k] { ok = false; break }
                    k += 1
                }
                if ok { return true }
                i += 1
            }
            return false
        }
    }

    /// Matches `^[A-Za-z0-9-]{1,100}$`.
    static func isValidAppSlug(_ slug: String) -> Bool {
        let utf8 = slug.utf8
        let count = utf8.count
        guard count >= 1 && count <= 100 else { return false }
        for b in utf8 where !isAlnumOrHyphen(b) { return false }
        return true
    }

    /// Matches `^(/apps/[A-Za-z0-9-]+/installations/new(/permissions)?|/login/oauth/authorize)$`.
    static func isValidInstallationPath(_ path: String) -> Bool {
        if path == "/login/oauth/authorize" { return true }
        let bytes = Array(path.utf8)
        let n = bytes.count
        // Minimum: "/apps/a/installations/new" = 25 bytes.
        guard n >= 25,
              bytes[0] == 0x2F && bytes[1] == 0x61 && bytes[2] == 0x70
                && bytes[3] == 0x70 && bytes[4] == 0x73 && bytes[5] == 0x2F else { return false }
        var i = 6
        while i < n && isAlnumOrHyphen(bytes[i]) { i += 1 }
        guard i > 6 else { return false }
        // Remaining must be "/installations/new" (18 bytes) or "/installations/new/permissions" (30 bytes).
        let rem = n - i
        guard rem == 18 || rem == 30 else { return false }
        let suffix1: StaticString = "/installations/new"
        let matchedBase = suffix1.withUTF8Buffer { sb in
            var k = 0
            while k < 18 {
                if bytes[i + k] != sb[k] { return false }
                k += 1
            }
            return true
        }
        guard matchedBase else { return false }
        if rem == 18 { return true }
        let suffix2: StaticString = "/permissions"
        return suffix2.withUTF8Buffer { sb in
            var k = 0
            while k < 12 {
                if bytes[i + 18 + k] != sb[k] { return false }
                k += 1
            }
            return true
        }
    }

    /// Matches `^(/organizations/[A-Za-z0-9-]+)?/settings/installations/[0-9]+$`.
    static func isValidConfigurePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        let n = bytes.count
        var i = 0
        // Optional "/organizations/" (15 bytes) + [A-Za-z0-9-]+
        if n >= 16 && bytes[0] == 0x2F && bytes[1] == 0x6F {
            let orgPrefix: StaticString = "/organizations/"
            let hasOrg = orgPrefix.withUTF8Buffer { pb in
                var k = 0
                while k < 15 {
                    if bytes[k] != pb[k] { return false }
                    k += 1
                }
                return true
            }
            if hasOrg {
                i = 15
                let orgStart = i
                while i < n && isAlnumOrHyphen(bytes[i]) { i += 1 }
                guard i > orgStart else { return false }
            }
        }
        // Required "/settings/installations/" (24 bytes) + [0-9]+
        guard i + 25 <= n else { return false }
        let mid: StaticString = "/settings/installations/"
        let hasMid = mid.withUTF8Buffer { mb in
            var k = 0
            while k < 24 {
                if bytes[i + k] != mb[k] { return false }
                k += 1
            }
            return true
        }
        guard hasMid else { return false }
        i += 24
        guard i < n else { return false }
        while i < n {
            let b = bytes[i]
            guard b >= 0x30 && b <= 0x39 else { return false }
            i += 1
        }
        return true
    }

    /// Matches `^team_[0-9a-f]{20}$`.
    static func isValidTeamID(_ team: String) -> Bool {
        let bytes = Array(team.utf8)
        guard bytes.count == 25,
              bytes[0] == 0x74 && bytes[1] == 0x65 && bytes[2] == 0x61
                && bytes[3] == 0x6D && bytes[4] == 0x5F else { return false }
        var i = 5
        while i < 25 {
            let b = bytes[i]
            guard (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) else { return false }
            i += 1
        }
        return true
    }

    /// Matches `^[A-Za-z0-9_.-]{1,100}$`.
    static func isValidRepoOwner(_ owner: String) -> Bool {
        let utf8 = owner.utf8
        let count = utf8.count
        guard count >= 1 && count <= 100 else { return false }
        for b in utf8 {
            let ok = isAlnumOrHyphen(b) || b == 0x5F || b == 0x2E
            if !ok { return false }
        }
        return true
    }

    /// Matches `^agent_[0-9A-HJKMNP-TV-Z]{26}$` (Crockford base32 uppercase).
    static func isValidChiefID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 32,
              bytes[0] == 0x61 && bytes[1] == 0x67 && bytes[2] == 0x65
                && bytes[3] == 0x6E && bytes[4] == 0x74 && bytes[5] == 0x5F else { return false }
        var i = 6
        while i < 32 {
            let b = bytes[i]
            let ok = (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x48)
                || (b >= 0x4A && b <= 0x4B)
                || (b >= 0x4D && b <= 0x4E)
                || (b >= 0x50 && b <= 0x54)
                || (b >= 0x56 && b <= 0x5A)
            if !ok { return false }
            i += 1
        }
        return true
    }

    static func isASCIIDigits(_ s: String) -> Bool {
        for b in s.utf8 where b < 0x30 || b > 0x39 { return false }
        return true
    }

    /// Single-pass base64url (with `-`/`_` or `+`/`/`) decoder matching `Data(base64Encoded:)` with `=` padding.
    static func decodeBase64URL(_ slice: Substring) -> Data? {
        let bytes = Array(slice.utf8)
        let n = bytes.count
        let pad = (4 - n % 4) % 4
        let total = n + pad
        if total == 0 { return Data() }
        var out = [UInt8]()
        out.reserveCapacity((total / 4) * 3)
        @inline(__always) func val(_ b: UInt8) -> UInt8? {
            if b >= 0x41 && b <= 0x5A { return b &- 0x41 }
            if b >= 0x61 && b <= 0x7A { return b &- 0x61 &+ 26 }
            if b >= 0x30 && b <= 0x39 { return b &- 0x30 &+ 52 }
            if b == 0x2B || b == 0x2D { return 62 } // '+' or '-'
            if b == 0x2F || b == 0x5F { return 63 } // '/' or '_'
            return nil
        }
        var i = 0
        while i < total {
            let b0 = i < n ? bytes[i] : 0x3D
            let b1 = i + 1 < n ? bytes[i + 1] : 0x3D
            let b2 = i + 2 < n ? bytes[i + 2] : 0x3D
            let b3 = i + 3 < n ? bytes[i + 3] : 0x3D
            guard let v0 = val(b0), let v1 = val(b1) else { return nil }
            out.append((v0 << 2) | (v1 >> 4))
            if b2 == 0x3D {
                guard b3 == 0x3D && i + 4 == total else { return nil }
            } else {
                guard let v2 = val(b2) else { return nil }
                out.append((v1 << 4) | (v2 >> 2))
                if b3 == 0x3D {
                    guard i + 4 == total else { return nil }
                } else {
                    guard let v3 = val(b3) else { return nil }
                    out.append((v2 << 6) | v3)
                }
            }
            i += 4
        }
        return Data(out)
    }

    /// Decodes a 3-part JWT's middle payload claims JSON.
    /// `omitEmptyParts`: true matches `split(separator: ".")`, false matches `split(separator: ".", omittingEmptySubsequences: false)`.
    static func decodeJWTClaims(_ state: String, omitEmptyParts: Bool) -> [String: Any]? {
        let utf8 = state.utf8
        let payloadSlice: Substring
        if !omitEmptyParts {
            guard let d1 = utf8.firstIndex(of: 0x2E) else { return nil }
            let after1 = utf8.index(after: d1)
            guard let d2 = utf8[after1...].firstIndex(of: 0x2E) else { return nil }
            let after2 = utf8.index(after: d2)
            guard utf8[after2...].firstIndex(of: 0x2E) == nil else { return nil }
            payloadSlice = state[after1..<d2]
        } else {
            let parts = state.split(separator: ".")
            guard parts.count == 3 else { return nil }
            payloadSlice = parts[1]
        }
        guard let data = decodeBase64URL(payloadSlice) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Computes FNV-1a 64 over `code`, `"\n"`, `installationID`, `"\n"`, `setupAction` without
    /// allocating an intermediate interpolated string, and formats `complete:<suffix40>:<16-hex>`.
    static func idempotencyKey(state: String, code: String?, installationID: String?, setupAction: String?) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        @inline(__always) func feed(_ s: String?) {
            guard let s else { return }
            for byte in s.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
        }
        @inline(__always) func feedNewline() {
            hash = (hash ^ 0x0A) &* 0x0000_0100_0000_01b3
        }
        feed(code)
        feedNewline()
        feed(installationID)
        feedNewline()
        feed(setupAction)
        let suffix = state.suffix(40)
        var out = String()
        out.reserveCapacity(9 + suffix.utf8.count + 1 + 16)
        out.append("complete:")
        out.append(contentsOf: suffix)
        out.append(":")
        out.append(String(unsafeUninitializedCapacity: 16) { buf in
            var h = hash
            var idx = 15
            while idx >= 0 {
                let nibble = UInt8(h & 0xF)
                buf[idx] = nibble < 10 ? (0x30 &+ nibble) : (0x57 &+ nibble)
                h >>= 4
                idx -= 1
            }
            return 16
        })
        return out
    }

    /// Extracts the `state` query value from `url` without constructing `URLComponents` when no `%` escaping is present.
    static func queryValue(named name: StaticString, in url: URL) -> String? {
        guard let query = url.query else { return nil }
        if query.utf8.contains(0x25) {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { item in
                name.withUTF8Buffer { nb in
                    let u = item.name.utf8
                    guard u.count == nb.count else { return false }
                    var i = u.startIndex
                    var k = 0
                    while k < nb.count {
                        if u[i] != nb[k] { return false }
                        u.formIndex(after: &i)
                        k += 1
                    }
                    return true
                }
            })?.value
        }
        let utf8 = query.utf8
        let nameLen = name.utf8CodeUnitCount
        var pos = utf8.startIndex
        while pos < utf8.endIndex {
            var amp = pos
            while amp < utf8.endIndex && utf8[amp] != 0x26 { utf8.formIndex(after: &amp) }
            let pair = query[pos..<amp]
            let pu = pair.utf8
            if pu.count >= nameLen {
                let matchesName = name.withUTF8Buffer { nb in
                    var i = pu.startIndex
                    var k = 0
                    while k < nameLen {
                        if pu[i] != nb[k] { return false }
                        pu.formIndex(after: &i)
                        k += 1
                    }
                    return true
                }
                if matchesName {
                    let afterName = pu.index(pu.startIndex, offsetBy: nameLen)
                    if afterName == pu.endIndex { return nil }
                    if pu[afterName] == 0x3D {
                        return String(pair[pu.index(after: afterName)...])
                    }
                }
            }
            pos = amp < utf8.endIndex ? utf8.index(after: amp) : utf8.endIndex
        }
        return nil
    }
}

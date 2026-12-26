import Foundation

/// Single-pass zero-allocation ASCII/UTF-8 eligibility scanner for `TerminalCommandSuggestionStore`.
/// Replaces four `NSRegularExpression` invocations, `String.lowercased()`, regex whitespace normalization,
/// and 22+ repeated substring scans on pure-ASCII commands while falling back to the exact Unicode regex
/// path whenever any non-ASCII byte is present.
nonisolated struct TerminalCommandEligibility {
    init() {}

    static let secretMarkers = [
        "password=", "passwd=", "token=", "secret=", "api_key=", "apikey=",
        "authorization:", "bearer ", "api-key", "aws_secret_access_key", "aws_session_token",
        "client_secret", "private_key", "refresh_token", "-----begin", "_authtoken", "--with-token",
    ]
    static let riskyPatterns = ["rm -rf", "rm -r ", "git reset --hard", "git push --force", "sudo "]
    private static let whitespaceRunRegex = try? NSRegularExpression(pattern: #"\s+"#)
    private static let pipesToShellRegex = try? NSRegularExpression(pattern: #"\|\s*(?:(?:/bin/)?(?:ba|z)?sh)\b"#)
    private static let credentialArgumentRegexes = TerminalCommandSuggestionStore.credentialArgumentPatterns.compactMap {
        try? NSRegularExpression(pattern: $0)
    }

    static func isEligible(_ command: TerminalCommand) -> Bool {
        guard command.exitCode == 0,
              let text = command.command, !text.isEmpty,
              let cwd = command.cwd, !cwd.isEmpty else { return false }
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard HistoryQueryText.isPureASCII(buf) else { return nil }
            return isEligibleASCII(buf)
        } ?? nil
        if let fast { return fast }
        return isEligibleUnicodeFallback(text)
    }

    /// Exact Unicode fallback matching the original `NSRegularExpression` pipeline for non-ASCII commands.
    private static func isEligibleUnicodeFallback(_ text: String) -> Bool {
        guard text.first?.isWhitespace != true else { return false }
        let lower = text.lowercased()
        guard !secretMarkers.contains(where: lower.contains),
              !hasURLCredentialsFallback(in: lower) else { return false }
        let lowerRange = NSRange(lower.startIndex..., in: lower)
        guard !credentialArgumentRegexes.contains(where: { $0.firstMatch(in: lower, range: lowerRange) != nil }) else { return false }
        let normalized = whitespaceRunRegex?.stringByReplacingMatches(in: lower, range: lowerRange, withTemplate: " ") ?? lower
        let normalizedRange = NSRange(normalized.startIndex..., in: normalized)
        return pipesToShellRegex?.firstMatch(in: normalized, range: normalizedRange) == nil
            && !riskyPatterns.contains(where: normalized.contains)
    }

    private static func hasURLCredentialsFallback(in text: String) -> Bool {
        let end = text.endIndex
        var searchStart = text.startIndex
        while searchStart < end {
            let http = text.range(of: "http://", range: searchStart..<end)
            let https = text.range(of: "https://", range: searchStart..<end)
            guard let scheme = [http, https].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) else {
                return false
            }
            let authorityStart = scheme.upperBound
            let authorityEnd = text[authorityStart...].firstIndex(where: { "/?# \t\r\n\"'<>".contains($0) }) ?? end
            let authority = text[authorityStart..<authorityEnd]
            if let at = authority.lastIndex(of: "@"), authority[..<at].contains(":") {
                return true
            }
            guard authorityEnd < end else { return false }
            searchStart = text.index(after: authorityEnd)
        }
        return false
    }

    /// Single-pass scanner over pure-ASCII UTF-8 bytes.
    private static func isEligibleASCII(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = buf.count
        guard n > 0, !isWS(buf[0]) else { return false }
        var nextURLScan = 0
        var i = 0
        while i < n {
            let raw = buf[i]
            let c = asciiLower(raw)
            switch c {
            case 0x61: // a: secret markers
                if matchPrefix(buf, at: i, "api_key=")
                    || matchPrefix(buf, at: i, "apikey=")
                    || matchPrefix(buf, at: i, "api-key")
                    || matchPrefix(buf, at: i, "authorization:")
                    || matchPrefix(buf, at: i, "aws_secret_access_key")
                    || matchPrefix(buf, at: i, "aws_session_token") {
                    return false
                }
            case 0x62: // b: bearer
                if matchPrefix(buf, at: i, "bearer ") { return false }
            case 0x63: // c: client_secret
                if matchPrefix(buf, at: i, "client_secret") { return false }
            case 0x67: // g: git reset --hard / git push --force
                if matchGitRisky(buf, at: i) { return false }
            case 0x68: // h: http:// / https:// URL credentials
                if i >= nextURLScan {
                    var authorityStart = 0
                    if matchPrefix(buf, at: i, "http://") {
                        authorityStart = i &+ 7
                    } else if matchPrefix(buf, at: i, "https://") {
                        authorityStart = i &+ 8
                    }
                    if authorityStart > 0 {
                        var authorityEnd = authorityStart
                        var lastAt = -1
                        while authorityEnd < n && !isURLAuthorityEnd(buf[authorityEnd]) {
                            if buf[authorityEnd] == 0x40 { lastAt = authorityEnd }
                            authorityEnd &+= 1
                        }
                        if lastAt > authorityStart {
                            var k = authorityStart
                            while k < lastAt {
                                if buf[k] == 0x3A { return false }
                                k &+= 1
                            }
                        }
                        nextURLScan = authorityEnd &+ 1
                    }
                }
            case 0x6D: // m: mysql / mariadb -p<secret>
                if matchMySQLPassword(buf, at: i) { return false }
            case 0x70: // p: password=, passwd=, private_key
                if matchPrefix(buf, at: i, "password=")
                    || matchPrefix(buf, at: i, "passwd=")
                    || matchPrefix(buf, at: i, "private_key") {
                    return false
                }
            case 0x72: // r: refresh_token, rm -rf, rm -r<ws>
                if matchPrefix(buf, at: i, "refresh_token") || matchRmRisky(buf, at: i) {
                    return false
                }
            case 0x73: // s: secret=, sudo<ws>
                if matchPrefix(buf, at: i, "secret=") || matchSudoRisky(buf, at: i) {
                    return false
                }
            case 0x74: // t: token=
                if matchPrefix(buf, at: i, "token=") { return false }
            case 0x5F: // _: _authtoken
                if matchPrefix(buf, at: i, "_authtoken") { return false }
            case 0x2D: // -: -----begin, --with-token, credential flags, -u/--user
                if matchPrefix(buf, at: i, "-----begin") || matchPrefix(buf, at: i, "--with-token") {
                    return false
                }
                if i == 0 || isWS(buf[i &- 1]) {
                    if matchCredentialFlag(buf, at: i) || matchUserPasswordFlag(buf, at: i) {
                        return false
                    }
                }
            case 0x7C: // |: pipes to shell
                if matchPipeToShell(buf, at: i) { return false }
            default:
                break
            }
            i &+= 1
        }
        return true
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
    }

    @inline(__always)
    private static func isWS(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    private static func isWord(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    @inline(__always)
    private static func isURLAuthorityEnd(_ b: UInt8) -> Bool {
        switch b {
        case 0x2F, 0x3F, 0x23, 0x20, 0x09, 0x0D, 0x0A, 0x22, 0x27, 0x3C, 0x3E:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func matchPrefix(_ buf: UnsafeBufferPointer<UInt8>, at pos: Int, _ lit: StaticString) -> Bool {
        let len = lit.utf8CodeUnitCount
        guard pos &+ len <= buf.count else { return false }
        let litPtr = lit.utf8Start
        var k = 0
        while k < len {
            if asciiLower(buf[pos &+ k]) != litPtr[k] { return false }
            k &+= 1
        }
        return true
    }

    @inline(__always)
    private static func skipWS(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var p = start
        let n = buf.count
        while p < n && isWS(buf[p]) { p &+= 1 }
        return p
    }

    /// `(?:^|\s)--?(?:password|passwd|pass|token|auth-token|access-token|secret|client-secret|private-key)(?:[=\s]|$)`
    private static func matchCredentialFlag(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let n = buf.count
        var p = start &+ 1
        if p < n && buf[p] == 0x2D { p &+= 1 }
        guard p < n else { return false }
        let matchedEnd: Int?
        switch asciiLower(buf[p]) {
        case 0x70: // p
            if matchPrefix(buf, at: p, "password") { matchedEnd = p &+ 8 }
            else if matchPrefix(buf, at: p, "passwd") { matchedEnd = p &+ 6 }
            else if matchPrefix(buf, at: p, "pass") { matchedEnd = p &+ 4 }
            else if matchPrefix(buf, at: p, "private-key") { matchedEnd = p &+ 11 }
            else { matchedEnd = nil }
        case 0x74: // t
            matchedEnd = matchPrefix(buf, at: p, "token") ? p &+ 5 : nil
        case 0x61: // a
            if matchPrefix(buf, at: p, "auth-token") { matchedEnd = p &+ 10 }
            else if matchPrefix(buf, at: p, "access-token") { matchedEnd = p &+ 12 }
            else { matchedEnd = nil }
        case 0x73: // s
            matchedEnd = matchPrefix(buf, at: p, "secret") ? p &+ 6 : nil
        case 0x63: // c
            matchedEnd = matchPrefix(buf, at: p, "client-secret") ? p &+ 13 : nil
        default:
            matchedEnd = nil
        }
        guard let end = matchedEnd else { return false }
        return end == n || buf[end] == 0x3D || isWS(buf[end])
    }

    /// `(?:^|\s)(?:-u|--user)(?:\s+|=)?['"]?[^\s:'"]*:\S`
    private static func matchUserPasswordFlag(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let n = buf.count
        var p: Int
        if start &+ 1 < n && asciiLower(buf[start &+ 1]) == 0x75 {
            p = start &+ 2
        } else if matchPrefix(buf, at: start, "--user") {
            p = start &+ 6
        } else {
            return false
        }
        if p < n && isWS(buf[p]) {
            p = skipWS(buf, from: p)
        } else if p < n && buf[p] == 0x3D {
            p &+= 1
        }
        if p < n && (buf[p] == 0x27 || buf[p] == 0x22) {
            p &+= 1
        }
        while p < n {
            let b = buf[p]
            if b == 0x3A { // :
                return p &+ 1 < n && !isWS(buf[p &+ 1])
            }
            if isWS(b) || b == 0x27 || b == 0x22 { return false }
            p &+= 1
        }
        return false
    }

    /// `(?:^|[\s;&|('"])(?:[^\s'"]*/)?(?:mysql|mariadb)[\w-]*['"]?\s(?:.*[\s'"])?-p\S`
    private static func matchMySQLPassword(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let n = buf.count
        var p: Int
        if matchPrefix(buf, at: start, "mysql") {
            p = start &+ 5
        } else if matchPrefix(buf, at: start, "mariadb") {
            p = start &+ 7
        } else {
            return false
        }
        if start > 0 {
            let prev = buf[start &- 1]
            let validPrev = isWS(prev) || prev == 0x3B || prev == 0x26 || prev == 0x7C
                || prev == 0x28 || prev == 0x27 || prev == 0x22 || prev == 0x2F
            guard validPrev else { return false }
        }
        while p < n && (isWord(buf[p]) || buf[p] == 0x2D) { p &+= 1 }
        if p < n && (buf[p] == 0x27 || buf[p] == 0x22) { p &+= 1 }
        guard p < n && isWS(buf[p]) else { return false }
        let afterWS = p &+ 1
        if afterWS &+ 2 < n && buf[afterWS] == 0x2D && asciiLower(buf[afterWS &+ 1]) == 0x70 && !isWS(buf[afterWS &+ 2]) {
            return true
        }
        var k = afterWS
        while k &+ 3 < n {
            let b = buf[k]
            if isWS(b) || b == 0x27 || b == 0x22 {
                if buf[k &+ 1] == 0x2D && asciiLower(buf[k &+ 2]) == 0x70 && !isWS(buf[k &+ 3]) {
                    return true
                }
            }
            if b == 0x0A || b == 0x0D { break }
            k &+= 1
        }
        return false
    }

    /// `\|\s*(?:(?:/bin/)?(?:ba|z)?sh)\b`
    private static func matchPipeToShell(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        let n = buf.count
        var p = skipWS(buf, from: start &+ 1)
        if matchPrefix(buf, at: p, "/bin/") { p &+= 5 }
        if matchPrefix(buf, at: p, "ba") {
            p &+= 2
        } else if p < n && asciiLower(buf[p]) == 0x7A {
            p &+= 1
        }
        guard matchPrefix(buf, at: p, "sh") else { return false }
        let end = p &+ 2
        return end == n || !isWord(buf[end])
    }

    /// `rm -rf` or `rm -r ` after whitespace collapsing.
    private static func matchRmRisky(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard matchPrefix(buf, at: start, "rm") else { return false }
        let afterRm = start &+ 2
        guard afterRm < buf.count && isWS(buf[afterRm]) else { return false }
        let p = skipWS(buf, from: afterRm)
        guard matchPrefix(buf, at: p, "-r") else { return false }
        let afterR = p &+ 2
        guard afterR < buf.count else { return false }
        return asciiLower(buf[afterR]) == 0x66 || isWS(buf[afterR])
    }

    /// `git reset --hard` or `git push --force` after whitespace collapsing.
    private static func matchGitRisky(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard matchPrefix(buf, at: start, "git") else { return false }
        let afterGit = start &+ 3
        guard afterGit < buf.count && isWS(buf[afterGit]) else { return false }
        let p = skipWS(buf, from: afterGit)
        if matchPrefix(buf, at: p, "reset") {
            let afterReset = p &+ 5
            guard afterReset < buf.count && isWS(buf[afterReset]) else { return false }
            let q = skipWS(buf, from: afterReset)
            return matchPrefix(buf, at: q, "--hard")
        }
        if matchPrefix(buf, at: p, "push") {
            let afterPush = p &+ 4
            guard afterPush < buf.count && isWS(buf[afterPush]) else { return false }
            let q = skipWS(buf, from: afterPush)
            return matchPrefix(buf, at: q, "--force")
        }
        return false
    }

    /// `sudo ` after whitespace collapsing.
    private static func matchSudoRisky(_ buf: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        guard matchPrefix(buf, at: start, "sudo") else { return false }
        let afterSudo = start &+ 4
        return afterSudo < buf.count && isWS(buf[afterSudo])
    }
}

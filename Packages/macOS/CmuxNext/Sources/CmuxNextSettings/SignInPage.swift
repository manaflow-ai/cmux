public import Foundation

/// An http(s) page where a person signs in or approves a device: a device-code page (GitHub's
/// `/login/device`, `aws sso login`'s `device.sso.*`, a Codex or OpenCode device code), an OAuth
/// authorize page, or a login page. ``LinkRouting/signInPagesInCmux`` opens one in a cmux browser
/// tab (where the person's passkeys and saved passwords work) whatever the other link settings say.
///
/// The test is on the URL alone, so every entry point agrees. A page is a sign-in page when:
/// - a `user_code` query item is in its query or its fragment (`aws sso login`, `#/device?user_code=`);
/// - a path segment is `authorize` or `devicelogin` (OAuth authorize pages, Microsoft's device page);
/// - its last segment is `login`, `signin`, `sign-in`, `sign_in` or `activate`;
/// - its last segment is `device` with a `code` query item, or in a path of at most two segments
///   (`github.com/login/device`, `auth.openai.com/codex/device`, `google.com/device`);
/// - its last segment is `auth` after an `oauth` or `oauth2` segment (Google's `/o/oauth2/v2/auth`);
/// - its host serves only sign-ins (`signin.*`, `device.sso.*`);
/// - or it is a GitHub App's install or configure page on github.com
///   (`/apps/<app>/installations/new`, `…/select_target`, `/settings/installations/<id>`,
///   `/organizations/<org>/settings/installations/<id>`): connecting GitHub in cmux takes the same
///   route as GitHub's OAuth authorize page, so its return to the app comes back to cmux.
///
/// Whole segments in those places only, so a repository or docs path (`golang/oauth2`,
/// `src/auth`, `studio/run/device`, `auth.rs`) is not a sign-in page.
///
/// ```swift
/// URL(string: "https://example.com/device?code=ABCD-1234").flatMap(SignInPage.init(url:)) // a sign-in page
/// URL(string: "https://example.com/article").flatMap(SignInPage.init(url:))               // nil
/// ```
public nonisolated struct SignInPage: Sendable, Hashable {
    /// The page's URL.
    public let url: URL

    /// The page at `url`, or nil when `url` is not an http(s) sign-in or device-code page.
    public init?(url: URL) {
        guard let scheme = url.scheme,
              Self.equalsASCII(scheme, "http") || Self.equalsASCII(scheme, "https"),
              let host = url.host, !host.isEmpty else { return nil }
        if Self.hasPrefixASCII(host, "signin.") || Self.hasPrefixASCII(host, "device.sso.") {
            self.url = url
            return
        }
        if let fragment = url.fragment, Self.containsASCII(fragment, "user_code=") {
            self.url = url
            return
        }
        let isGitHub = Self.equalsASCII(host, "github.com") || Self.equalsASCII(host, "www.github.com")
        var segmentCount = 0
        var lastSegment: String = ""
        var prevHadOAuth = false
        var sawOAuthBeforeCurrent = false
        var gh0 = "", gh1 = "", gh2 = "", gh3 = "", gh4 = ""
        let rawPath = url.path(percentEncoded: true)
        if !rawPath.isEmpty && rawPath != "/" {
            let pathUTF8 = rawPath.utf8
            var hasPercentOrNonASCII = false
            for byte in pathUTF8 where byte == 0x25 || byte >= 0x80 {
                hasPercentOrNonASCII = true
                break
            }
            if !hasPercentOrNonASCII {
                var segStart = pathUTF8.startIndex
                var idx = segStart
                let end = pathUTF8.endIndex
                var lastStart = segStart
                var lastEnd = segStart
                var ghRanges: [(String.UTF8View.Index, String.UTF8View.Index)] = []
                while idx <= end {
                    let atBoundary = (idx == end) || (pathUTF8[idx] == 0x2F)
                    if atBoundary {
                        if idx > segStart {
                            let seg = pathUTF8[segStart..<idx]
                            if Self.equalsASCIISlice(seg, "authorize") || Self.equalsASCIISlice(seg, "devicelogin") {
                                self.url = url
                                return
                            }
                            if prevHadOAuth { sawOAuthBeforeCurrent = true }
                            prevHadOAuth = Self.equalsASCIISlice(seg, "oauth") || Self.equalsASCIISlice(seg, "oauth2")
                            if isGitHub && segmentCount < 5 {
                                ghRanges.append((segStart, idx))
                            }
                            lastStart = segStart
                            lastEnd = idx
                            segmentCount += 1
                        }
                        if idx == end { break }
                        pathUTF8.formIndex(after: &idx)
                        segStart = idx
                    } else {
                        pathUTF8.formIndex(after: &idx)
                    }
                }
                if segmentCount > 0 {
                    let lastSlice = pathUTF8[lastStart..<lastEnd]
                    if Self.isLastSignInSlice(lastSlice) {
                        self.url = url
                        return
                    }
                    let lastIsDevice = Self.equalsASCIISlice(lastSlice, "device")
                    if lastIsDevice && segmentCount <= 2 {
                        self.url = url
                        return
                    }
                    if sawOAuthBeforeCurrent && Self.equalsASCIISlice(lastSlice, "auth") {
                        self.url = url
                        return
                    }
                    if isGitHub && ghRanges.count == segmentCount {
                        let s0 = ghRanges.count > 0 ? String(decoding: pathUTF8[ghRanges[0].0..<ghRanges[0].1], as: UTF8.self) : ""
                        let s1 = ghRanges.count > 1 ? String(decoding: pathUTF8[ghRanges[1].0..<ghRanges[1].1], as: UTF8.self) : ""
                        let s2 = ghRanges.count > 2 ? String(decoding: pathUTF8[ghRanges[2].0..<ghRanges[2].1], as: UTF8.self) : ""
                        let s3 = ghRanges.count > 3 ? String(decoding: pathUTF8[ghRanges[3].0..<ghRanges[3].1], as: UTF8.self) : ""
                        let s4 = ghRanges.count > 4 ? String(decoding: pathUTF8[ghRanges[4].0..<ghRanges[4].1], as: UTF8.self) : ""
                        if Self.isGitHubAppInstall(count: segmentCount, s0: s0, s1: s1, s2: s2, s3: s3, s4: s4) {
                            self.url = url
                            return
                        }
                    }
                    if let rawQuery = url.query, !rawQuery.isEmpty,
                       Self.queryMightContain(rawQuery, checkCode: lastIsDevice),
                       let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                        for item in items {
                            if Self.equalsASCII(item.name, "user_code") || (lastIsDevice && Self.equalsASCII(item.name, "code")) {
                                self.url = url
                                return
                            }
                        }
                    }
                    return nil
                }
            } else {
                for component in url.pathComponents where component != "/" {
                    if Self.equalsASCII(component, "authorize") || Self.equalsASCII(component, "devicelogin") {
                        self.url = url
                        return
                    }
                    if prevHadOAuth { sawOAuthBeforeCurrent = true }
                    prevHadOAuth = Self.equalsASCII(component, "oauth") || Self.equalsASCII(component, "oauth2")
                    if isGitHub {
                        switch segmentCount {
                        case 0: gh0 = component
                        case 1: gh1 = component
                        case 2: gh2 = component
                        case 3: gh3 = component
                        case 4: gh4 = component
                        default: break
                        }
                    }
                    lastSegment = component
                    segmentCount += 1
                }
            }
        }
        if segmentCount > 0 {
            if Self.isLastSignInSegment(lastSegment) {
                self.url = url
                return
            }
            let lastIsDevice = Self.equalsASCII(lastSegment, "device")
            if lastIsDevice && segmentCount <= 2 {
                self.url = url
                return
            }
            if sawOAuthBeforeCurrent && Self.equalsASCII(lastSegment, "auth") {
                self.url = url
                return
            }
            if isGitHub && Self.isGitHubAppInstall(count: segmentCount, s0: gh0, s1: gh1, s2: gh2, s3: gh3, s4: gh4) {
                self.url = url
                return
            }
            if let rawQuery = url.query, !rawQuery.isEmpty {
                let checkCode = lastIsDevice
                if Self.queryMightContain(rawQuery, checkCode: checkCode),
                   let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                    for item in items {
                        if Self.equalsASCII(item.name, "user_code") || (checkCode && Self.equalsASCII(item.name, "code")) {
                            self.url = url
                            return
                        }
                    }
                }
            }
            return nil
        }
        if let rawQuery = url.query, !rawQuery.isEmpty,
           Self.queryMightContain(rawQuery, checkCode: false),
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items where Self.equalsASCII(item.name, "user_code") {
                self.url = url
                return
            }
        }
        return nil
    }

    /// Whether a tab whose first page was `first` was opened for a sign-in or install flow, so it
    /// closes once that flow hands back to the app (`BrowserExternalApps.closesHandoffTab`).
    public static func startedFlow(_ first: URL?) -> Bool { first.map { SignInPage(url: $0) != nil } ?? false }

    /// A GitHub App's install or configure page: where a person grants the app an account and repositories.
    private static func isGitHubAppInstall(count: Int, s0: String, s1: String, s2: String, s3: String, s4: String) -> Bool {
        switch count {
        case 4:
            return equalsASCII(s0, "apps") && equalsASCII(s2, "installations")
                && (equalsASCII(s3, "new") || equalsASCII(s3, "select_target"))
        case 3:
            return equalsASCII(s0, "settings") && equalsASCII(s1, "installations") && s2.allSatisfy(\.isNumber)
        case 5:
            return equalsASCII(s0, "organizations") && equalsASCII(s2, "settings")
                && equalsASCII(s3, "installations") && s4.allSatisfy(\.isNumber)
        default:
            return false
        }
    }

    private static func isLastSignInSlice(_ slice: String.UTF8View.SubSequence) -> Bool {
        switch slice.count {
        case 5: return equalsASCIISlice(slice, "login")
        case 6: return equalsASCIISlice(slice, "signin")
        case 7: return equalsASCIISlice(slice, "sign-in") || equalsASCIISlice(slice, "sign_in")
        case 8: return equalsASCIISlice(slice, "activate")
        default: return false
        }
    }

    private static func equalsASCIISlice(_ slice: String.UTF8View.SubSequence, _ expectedLower: String) -> Bool {
        let b = expectedLower.utf8
        guard slice.count == b.count else { return false }
        var i = slice.startIndex
        var j = b.startIndex
        while i < slice.endIndex {
            if asciiLower(slice[i]) != b[j] { return false }
            slice.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func isLastSignInSegment(_ segment: String) -> Bool {
        switch segment.utf8.count {
        case 5: return equalsASCII(segment, "login")
        case 6: return equalsASCII(segment, "signin")
        case 7: return equalsASCII(segment, "sign-in") || equalsASCII(segment, "sign_in")
        case 8: return equalsASCII(segment, "activate")
        default:
            let lowered = segment.lowercased()
            return lowered == "login" || lowered == "signin" || lowered == "sign-in" || lowered == "sign_in" || lowered == "activate"
        }
    }

    private static func queryMightContain(_ query: String, checkCode: Bool) -> Bool {
        for byte in query.utf8 where byte == 0x25 || byte >= 0x80 { return true } // '%' or non-ASCII
        if containsASCII(query, "user_code") { return true }
        return checkCode && containsASCII(query, "code")
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func equalsASCII(_ text: String, _ expectedLower: String) -> Bool {
        let a = text.utf8
        let b = expectedLower.utf8
        if a.count == b.count {
            var i = a.startIndex
            var j = b.startIndex
            while i < a.endIndex {
                let ba = a[i]
                if ba >= 0x80 { return text.lowercased() == expectedLower }
                if asciiLower(ba) != b[j] { return false }
                a.formIndex(after: &i)
                b.formIndex(after: &j)
            }
            return true
        }
        for byte in a where byte >= 0x80 { return text.lowercased() == expectedLower }
        return false
    }

    private static func hasPrefixASCII(_ text: String, _ prefixLower: String) -> Bool {
        let a = text.utf8
        let b = prefixLower.utf8
        guard a.count >= b.count else {
            for byte in a where byte >= 0x80 { return text.lowercased().hasPrefix(prefixLower) }
            return false
        }
        var i = a.startIndex
        var j = b.startIndex
        while j < b.endIndex {
            let ba = a[i]
            if ba >= 0x80 { return text.lowercased().hasPrefix(prefixLower) }
            if asciiLower(ba) != b[j] { return false }
            a.formIndex(after: &i)
            b.formIndex(after: &j)
        }
        return true
    }

    private static func containsASCII(_ haystack: String, _ needleLower: String) -> Bool {
        let h = haystack.utf8
        let n = needleLower.utf8
        let nCount = n.count
        guard nCount > 0 else { return true }
        for byte in h where byte >= 0x80 { return haystack.lowercased().contains(needleLower) }
        guard h.count >= nCount else { return false }
        let firstNeedle = n[n.startIndex]
        var start = h.startIndex
        let limit = h.index(h.endIndex, offsetBy: -nCount)
        while start <= limit {
            if asciiLower(h[start]) == firstNeedle {
                var hi = h.index(after: start)
                var ni = n.index(after: n.startIndex)
                var matched = true
                while ni < n.endIndex {
                    if asciiLower(h[hi]) != n[ni] {
                        matched = false
                        break
                    }
                    h.formIndex(after: &hi)
                    n.formIndex(after: &ni)
                }
                if matched { return true }
            }
            if start == limit { break }
            h.formIndex(after: &start)
        }
        return false
    }
}

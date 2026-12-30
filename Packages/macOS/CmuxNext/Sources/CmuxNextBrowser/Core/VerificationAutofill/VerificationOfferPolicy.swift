public import Foundation

/// The one rule for email verification AutoFill: may this email's code or
/// link be offered on this waiting page? Each rule of
/// plans/cmux-next/email-verification-autofill/DESIGN.md "Matching" is one
/// ``VerificationOfferRejection`` case, checked in order.
///
/// The core rule is **same site**: the registrable domain of the sender's
/// address equals the page's (full Public Suffix List). A phishing page on
/// another site never gets the real site's code. An origin-bound line
/// (`@login.example.com #123456`) instead binds the code to that exact host.
///
/// ```swift
/// let policy = VerificationOfferPolicy(publicSuffixes: list)
/// switch policy.offer(for: email, on: signal, enabled: true, now: .now) {
/// case .success(let offer): inbox.show(offer)
/// case .failure(let reason): break // e.g. .differentSite
/// }
/// ```
public nonisolated struct VerificationOfferPolicy: Sendable {
    /// How long before the page asked an email may have arrived (clock skew, fast senders).
    public static let lookback: TimeInterval = 60
    /// How long after the page asked an email may arrive, and how long an offer lives.
    public static let window: TimeInterval = 600

    private let publicSuffixes: PublicSuffixList
    private let parser: VerificationMessageParser
    private let senders: VerificationSenderMap

    /// - Parameters:
    ///   - publicSuffixes: The list that decides sites (``PublicSuffixList/bundled()`` in the app).
    ///   - parser: Reads codes and links from an email.
    ///   - senders: Sites that send codes for another site of the same owner (reviewed, exact domains).
    public init(publicSuffixes: PublicSuffixList, parser: VerificationMessageParser = VerificationMessageParser(),
                senders: VerificationSenderMap = .reviewed) {
        self.publicSuffixes = publicSuffixes
        self.parser = parser
        self.senders = senders
    }

    /// Decides one email against one waiting page.
    /// - Parameters:
    ///   - email: The email a source read.
    ///   - signal: The waiting page.
    ///   - enabled: The `browser.verificationAutofill.enabled` setting.
    ///   - now: The current time.
    /// - Returns: The offer, or the first rule the email breaks.
    public func offer(for email: VerificationEmail, on signal: VerificationPageSignal, enabled: Bool, now: Date)
        -> Result<VerificationOffer, VerificationOfferRejection>
    {
        guard enabled else { return .failure(.featureOff) }
        guard !signal.agentDriven else { return .failure(.agentDrivenTab) }
        guard let pageScheme = signal.pageURL.scheme, BrowserUTF8FastPaths.equalsLowerASCII(pageScheme, "https"),
              let rawPageHost = signal.pageURL.host, !rawPageHost.isEmpty
        else { return .failure(.insecurePage) }
        let pageHost = OmniboxText.fastLowercased(rawPageHost)
        guard let pageSite = publicSuffixes.registrableDomain(of: pageHost) else { return .failure(.pageHasNoSite) }
        guard let senderSite = Self.domain(ofAddress: email.senderAddress).flatMap(publicSuffixes.registrableDomain(of:))
        else { return .failure(.senderHasNoSite) }

        let message = parser.parse(email)
        let sameSite = senderSite == pageSite
        if let bound = message.originBoundCode {
            guard bound.host == pageHost else { return .failure(.originBoundToAnotherHost) }
        } else if !sameSite && !senders.sameOwner(senderSite, pageSite) {
            return .failure(.differentSite)
        }
        if email.senderAuthenticated == false { return .failure(.senderFailedAuthentication) }

        if email.receivedAt < signal.startedAt.addingTimeInterval(-Self.lookback) { return .failure(.receivedBeforePageAsked) }
        if email.receivedAt > signal.startedAt.addingTimeInterval(Self.window) { return .failure(.receivedAfterWindow) }
        let expiresAt = email.receivedAt.addingTimeInterval(Self.window)
        if now > expiresAt { return .failure(.expired) }

        // An origin-bound code is the code; otherwise exactly one code word code.
        let codes = message.originBoundCode.map { [$0.code] } ?? message.codes
        // A link needs the same site and an authenticated sender: a spoofed sender could plant one.
        let links = sameSite && email.senderAuthenticated == true
            ? message.links.filter { isVerificationLink($0, site: pageSite) }
            : []
        guard codes.count <= 1, links.count <= 1 else { return .failure(.ambiguous) }
        guard !codes.isEmpty || !links.isEmpty else { return .failure(.nothingToOffer) }

        return .success(VerificationOffer(
            emailID: email.id, tab: signal.tab, senderSite: senderSite, pageSite: pageSite, pageOrigin: Self.origin(scheme: "https", host: pageHost, port: signal.pageURL.port),
            code: codes.first, link: links.first, expiresAt: expiresAt
        ))
    }

    /// The registrable domain of an https URL's host, or nil (any other
    /// scheme, no host, no site). The inbox compares it to an offer's
    /// ``VerificationOffer/pageSite`` when the person clicks.
    /// - Parameter url: A page URL.
    /// - Returns: Its site, or nil.
    public func site(of url: URL) -> String? {
        guard let scheme = url.scheme, BrowserUTF8FastPaths.equalsLowerASCII(scheme, "https"),
              let host = url.host, !host.isEmpty else { return nil }
        return publicSuffixes.registrableDomain(of: host)
    }

    private static let excludedLinkKeywords: [StaticString] = [
        "unsubscribe", "optout", "opt-out", "preferences", "privacy", "terms", "/help", "support", "notifications",
    ]
    private static let stepLinkKeywords: [StaticString] = [
        "verif", "confirm", "magic", "login", "signin", "sign-in", "sign_in", "auth", "token", "activate", "validat", "otp", "passwordless", "reset",
    ]

    /// A same-site https link whose path or query names a verification step,
    /// and not an unsubscribe, settings or legal link.
    private func isVerificationLink(_ url: URL, site: String) -> Bool {
        guard self.site(of: url) == site else { return false }
        let path = url.path
        let query = url.query ?? ""
        if let fast = Self.fastASCIIVerificationTarget(path: path, query: query) { return fast }
        let target = (path + "?" + query).lowercased()
        let excluded = ["unsubscribe", "optout", "opt-out", "preferences", "privacy", "terms", "/help", "support", "notifications"]
        guard !excluded.contains(where: target.contains) else { return false }
        let steps = ["verif", "confirm", "magic", "login", "signin", "sign-in", "sign_in", "auth", "token", "activate", "validat", "otp", "passwordless", "reset"]
        return steps.contains(where: target.contains)
    }

    private static func fastASCIIVerificationTarget(path: String, query: String) -> Bool? {
        path.utf8.withContiguousStorageIfAvailable { pBuf -> Bool? in
            guard BrowserUTF8FastPaths.isPureASCII(pBuf) else { return nil }
            return query.utf8.withContiguousStorageIfAvailable { qBuf -> Bool? in
                guard BrowserUTF8FastPaths.isPureASCII(qBuf) else { return nil }
                for kw in excludedLinkKeywords {
                    if BrowserUTF8FastPaths.containsLowerASCII(pBuf, start: 0, end: pBuf.count, kw)
                        || BrowserUTF8FastPaths.containsLowerASCII(qBuf, start: 0, end: qBuf.count, kw) {
                        return false
                    }
                }
                for kw in stepLinkKeywords {
                    if BrowserUTF8FastPaths.containsLowerASCII(pBuf, start: 0, end: pBuf.count, kw)
                        || BrowserUTF8FastPaths.containsLowerASCII(qBuf, start: 0, end: qBuf.count, kw) {
                        return true
                    }
                }
                return false
            } ?? nil
        } ?? nil
    }

    /// The domain of `user@domain` (a bare address, not a display name), lowercased.
    private static func domain(ofAddress address: String) -> String? {
        let fast: String?? = address.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            let n = buf.count
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                lo += 1
            }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                hi -= 1
            }
            var at = -1
            for i in lo..<hi {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) { return .some(nil) }
                if b == 0x40 {
                    if at >= 0 { return .some(nil) }
                    at = i
                }
            }
            guard at > lo && at + 1 < hi else { return .some(nil) }
            return .some(BrowserUTF8FastPaths.lowercasedASCII(buf, start: at + 1, end: hi))
        } ?? nil
        if let fast { return fast }
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        return parts[1].lowercased()
    }

    private static func origin(scheme: String, host: String, port: Int?) -> String {
        guard let port, port != 443 else { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }
}

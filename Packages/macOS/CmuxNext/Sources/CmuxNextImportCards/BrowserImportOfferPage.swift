/// The facts about one browser tab's finished page that decide the offer.
public struct BrowserImportOfferPage: Equatable, Sendable {
    /// The person's own profile: not incognito, not agent-driven, not the agent profile.
    public var isPersonal: Bool
    /// A page notice (a Chromium fallback, a moved tab) already sits at the bottom; window toasts lift the card instead.
    public var showsOtherNotice: Bool
    /// The page asks the person to sign in (a password or user name field): only such a page offers the
    /// banner (Lawrence 2026-11-09, shown less often).
    public var asksSignIn: Bool
    /// The tab's cmux browser profile (its wire id): the card shows at most once on each
    /// (``BrowserImportOfferState/shownOn``). Nil: not named (a test), never held back by it.
    public var profile: String?
    /// The page is cmux's own hosted sign-in (the auth web origin, Rust's `is_own_auth_page`): the card never
    /// offers another browser's sign-ins there. A new person's first Sign in opens that page in a cmux tab, and the
    /// card over its form left them stuck (onboarding-new-person probe 46295331096, `gui.np_sign_in.no_effect`).
    public var isOwnSignIn: Bool

    /// - Parameters:
    ///   - isPersonal: The tab is the person's own (not incognito, not an agent's).
    ///   - showsOtherNotice: Another notice already sits at the bottom of the page.
    ///   - asksSignIn: The page shows a sign-in form. True by default for callers that already checked it
    ///     (Show Import Cookies Banner, the debug verb).
    ///   - profile: The tab's cmux browser profile.
    ///   - isOwnSignIn: The page is cmux's own sign-in.
    public init(isPersonal: Bool, showsOtherNotice: Bool, asksSignIn: Bool = true, profile: String? = nil, isOwnSignIn: Bool = false) {
        self.isPersonal = isPersonal
        self.showsOtherNotice = showsOtherNotice
        self.asksSignIn = asksSignIn
        self.profile = profile
        self.isOwnSignIn = isOwnSignIn
    }
}

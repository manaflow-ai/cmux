import Foundation

/// When a browser tab's card picture is taken from the Mac without the person opening the tab.
///
/// A browser tab's card showed a globe until the tab had been opened once: its picture was the
/// last frame of its stream. A tab with no picture gets one here instead: the phone opens one
/// hidden page on the Mac (a preview host: never the tab's own, started only when that stops no
/// other host and stopped when the capture ends), loads the tab's address at this phone's page
/// size, keeps one picture and closes it. Every capture is a real load of the page from the
/// Mac, also one that is cancelled after it began.
/// The rules, all checked here so they can be tested without a Mac:
/// - one capture at a time for the whole app, `between` apart, the first `settle` after the
///   screen came to rest, and at most `perVisit` started per visit of the grid;
/// - only while the grid rests or a page rests: not in a zoom, not while the grid scrolls, not in
///   the background, not in Low Power Mode, not when the phone is hot (a step also waits for the
///   main run loop's default mode, so never under a finger);
/// - tabs without a picture first, nearest the active tab first (the grid opens scrolled to it),
///   then tabs whose Mac address changed since their picture, then captured pictures older than
///   `refreshAfter` (a picture of the tab's own page as the person left it is kept); within each, cards built in the grid (on or near the screen) first; never a
///   tab whose own page was opened since the launch (its card is that page as the person left
///   it), and a tab whose capture failed waits `retryAfter`;
/// - never an address whose load could do more than show a page (`loadable`);
/// - only from a Mac that says it takes previews (`browser-preview-v1`), which refuses one
///   when it has no host free and stops a preview's host first when a page needs room; and
///   any page that opens ends the capture at once.
public struct BrowserCardQueue: Equatable, Sendable {
    public static let perVisit = 4
    public static let settle: Duration = .milliseconds(1200)
    public static let between: Duration = .milliseconds(1500)
    /// A picture this old is taken again when its card is near (seconds).
    public static let refreshAfter: Double = 900
    /// A tab whose capture failed is not tried again for this long (seconds).
    public static let retryAfter: Double = 300
    /// The screen shows this workspace.
    public var onScreen = false
    /// The app is in the foreground.
    public var sceneActive = true
    /// The grid shows or is zooming in or out.
    public var gridShown = false
    /// The grid is settled, still and has nothing left to build.
    public var gridIdle = false
    public var gridScrolling = false
    /// A zoom heads from the grid to a page.
    public var leavingGrid = false
    public var lowPower = false
    /// `ProcessInfo.ThermalState.serious` or worse.
    public var hot = false

    public init(onScreen: Bool = false, sceneActive: Bool = true, gridShown: Bool = false, gridIdle: Bool = false,
                gridScrolling: Bool = false, leavingGrid: Bool = false, lowPower: Bool = false, hot: Bool = false) {
        self.onScreen = onScreen
        self.sceneActive = sceneActive
        self.gridShown = gridShown
        self.gridIdle = gridIdle
        self.gridScrolling = gridScrolling
        self.leavingGrid = leavingGrid
        self.lowPower = lowPower
        self.hot = hot
    }

    /// Whether a capture may start now.
    public var mayRun: Bool {
        guard onScreen, sceneActive, !lowPower, !hot, !leavingGrid else { return false }
        // The grid at rest, or a page at rest (the grid covered).
        return gridShown ? gridIdle && !gridScrolling : true
    }

    /// Why a tab's picture is taken.
    public enum Need: Int, Comparable, Sendable {
        /// No picture, in memory or on disk.
        case missing
        /// Its Mac lists another address than the one the picture was taken for.
        case addressChanged
        /// Older than `refreshAfter`.
        case old

        public static func < (lhs: Need, rhs: Need) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// What is known of one browser tab's card.
    public struct Card: Equatable, Sendable {
        /// The address its Mac lists for the tab.
        public var address: URL?
        public var hasPicture: Bool
        /// The address the picture was taken for; nil when unknown.
        public var pictureSource: String?
        /// When the picture was taken (seconds since 1970); nil when unknown.
        public var takenAt: Double?
        /// The picture is of the tab's own page as the person left it, kept from an earlier
        /// launch: it is not taken again for its age.
        public var ownPicture: Bool
        /// The tab's own page was opened since the app launched: its card is that page.
        public var opened: Bool
        /// This iPhone shows the tab itself (Open on iPhone), or the tab is not on a Mac yet.
        public var ownPage: Bool
        /// When its last capture failed (seconds since 1970).
        public var failedAt: Double?

        public init(address: URL?, hasPicture: Bool, pictureSource: String? = nil, takenAt: Double? = nil,
                    ownPicture: Bool = false, opened: Bool = false, ownPage: Bool = false, failedAt: Double? = nil) {
            self.address = address
            self.hasPicture = hasPicture
            self.pictureSource = pictureSource
            self.takenAt = takenAt
            self.ownPicture = ownPicture
            self.opened = opened
            self.ownPage = ownPage
            self.failedAt = failedAt
        }
    }

    /// Words in an address that say its load may do something: sign someone in or out, confirm,
    /// unsubscribe, spend a one-time link.
    static let actionWords = ["token", "code", "key", "sig", "signature", "auth", "otp", "password", "passwd", "secret",
                              "session", "ticket", "invite", "confirm", "verify", "unsubscribe", "magic", "nonce", "state",
                              "logout", "signout", "sign-out", "log-out", "callback", "activate", "reset", "delete", "approve"]

    /// Whether the tab's page may be loaded for a picture: an ordinary web page whose address
    /// reads as a page view. The preview's browser host has a profile of its own with no cookies,
    /// so a load cannot act as the person; what could still do something is an address that
    /// carries its own authority, so one with a name and password, a query parameter named like
    /// a credential, or a path step named like an action is left to the person. A Mac file, a
    /// blank or internal page, a `data:` page and an app's address are too.
    public static func loadable(_ address: URL?) -> Bool {
        guard let address, let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme),
              !(address.host() ?? "").isEmpty, address.user() == nil, address.password() == nil else { return false }
        let names = URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems?.map { $0.name.lowercased() } ?? []
        if names.contains(where: { name in actionWords.contains { name.contains($0) } }) { return false }
        let steps = address.pathComponents.map { $0.lowercased() }
        return !steps.contains { step in actionWords.contains { step == $0 || step.hasPrefix($0 + ".") } }
    }

    /// Why the card's picture is taken now; nil: it is not.
    public static func need(_ card: Card, now: Double) -> Need? {
        guard loadable(card.address), !card.opened, !card.ownPage else { return nil }
        if let failedAt = card.failedAt, now - failedAt < retryAfter { return nil }
        guard card.hasPicture else { return .missing }
        // Nothing says what the picture was taken for: it stays.
        guard let source = card.pictureSource, let takenAt = card.takenAt else { return nil }
        if source != card.address?.absoluteString { return .addressChanged }
        return !card.ownPicture && now - takenAt >= refreshAfter ? .old : nil
    }

    /// The tabs to capture, first to last: by need, then cards built in the grid (`near`: on or
    /// near the screen), then nearest the active tab (the earlier of two equally near).
    /// `needs[i]` is tab `i`'s need.
    public static func order(needs: [Need?], near: Set<Int> = [], active: Int) -> [Int] {
        needs.indices.filter { needs[$0] != nil }.sorted {
            (needs[$0]!, near.contains($0) ? 0 : 1, abs($0 - active), $0) < (needs[$1]!, near.contains($1) ? 0 : 1, abs($1 - active), $1)
        }
    }

    /// Whether another capture may start in this visit.
    public static func hasBudget(started: Int, limit: Int = perVisit) -> Bool {
        started < limit
    }
}

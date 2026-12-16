import CoreGraphics
import Foundation

/// What a terminal tab's grid card shows.
public enum TerminalCardContent: Equatable, Sendable {
    /// The connecting placeholder over the last frame (the session started).
    case connecting
    /// The page's snapshot (the session started in this launch).
    case snapshot
    /// The Mac's screen as text, fetched for a tab not opened in this launch.
    case screenText
    /// A frame saved in an earlier launch, for a tab not opened in this
    /// launch, until the Mac's screen arrives: drawn dimmed, never as the
    /// current screen (VERIFY-round8 Claim 8: old Codex output shown while
    /// the Mac had moved on).
    case savedFrame
    /// The static labeled placeholder.
    case placeholder

    /// `screenTextIsNewer`: the Mac's screen text arrived after the page's
    /// last snapshot (a started tab whose page is off screen while the grid
    /// shows, D6): the text is the current screen then.
    public static func choose(sessionStarted: Bool, connecting: Bool, hasSnapshot: Bool, screenText: String?,
                              screenTextIsNewer: Bool = false) -> Self {
        if sessionStarted {
            if connecting { return .connecting }
            if screenTextIsNewer, let screenText, screenText.contains(where: { !$0.isWhitespace }) { return .screenText }
            return hasSnapshot ? .snapshot : .placeholder
        }
        // Not opened in this launch: a saved frame may be from long ago (or a
        // blank first frame); the Mac's screen now is the truth.
        if let screenText, screenText.contains(where: { !$0.isWhitespace }) { return .screenText }
        return hasSnapshot ? .savedFrame : .placeholder
    }

    /// A frozen preview's choice (the quick slide's dock): the page's own frame wherever there is
    /// one, over the Mac's screen as text; a started page that is connecting shows its frame too.
    /// Without a frame, the same choice as the grid's.
    public func preferringFrame(hasSnapshot: Bool, started: Bool) -> Self {
        guard hasSnapshot else { return self }
        switch self {
        case .screenText, .connecting: return started ? .snapshot : .savedFrame
        case .snapshot, .savedFrame, .placeholder: return self == .placeholder ? (started ? .snapshot : .savedFrame) : self
        }
    }

    /// Whether the card stands for the terminal's screen now.
    public var isCurrent: Bool {
        switch self {
        case .snapshot, .screenText: true
        case .connecting, .savedFrame, .placeholder: false
        }
    }
}

/// When a grid card of a tab not opened in this launch asks the Mac for its
/// screen (`read-screen`): at most every `interval` per tab while cards are
/// rebuilt, always when the grid opens (T-TABS-01: the first grid open after
/// a launch showed a card asked for before the link was up), and again at
/// the next build after a read that brought nothing.
public struct TerminalCardScreenRefresh: Sendable {
    public static let interval: Double = 3
    /// A read that has not answered after this long no longer blocks a new one.
    public static let staleAfter: Double = 10

    /// One read, numbered from 1: replies are kept only for the newest
    /// request (round 11 A6).
    public typealias Request = Int

    private var latest: [String: (request: Request, at: Date)] = [:]
    private var inFlight: Set<String> = []
    private var sequence = 0

    public init() {}

    /// A new read to send, or nil: one is still out (unless the grid is
    /// opening), or the last one was asked for under `interval` ago.
    /// `interval`: the grid's live refresh asks at its own, shorter one
    /// (`TerminalCardLiveRefresh.screenTextInterval`).
    public mutating func begin(_ id: String, now: Date, gridOpening: Bool = false, interval: Double = Self.interval) -> Request? {
        if !gridOpening, let last = latest[id] {
            let age = now.timeIntervalSince(last.at)
            if inFlight.contains(id), age < Self.staleAfter { return nil }
            if age < interval { return nil }
        }
        sequence += 1
        latest[id] = (sequence, now)
        inFlight.insert(id)
        return sequence
    }

    /// A reply arrived; true when it is the newest read's (apply it).
    public mutating func finished(_ id: String, request: Request) -> Bool {
        guard latest[id]?.request == request else { return false }
        inFlight.remove(id)
        return true
    }

    /// The read brought nothing; only the newest read's failure allows an
    /// early retry (an old failure keeps the newer read's time).
    public mutating func failed(_ id: String, request: Request) {
        guard latest[id]?.request == request else { return }
        inFlight.remove(id)
        latest[id] = nil
    }
}

/// Which grid cards to refresh while the grid is visible (full verify
/// 2026-10-19 D6, T-TABS-01: the active card was a snapshot taken once, when
/// the grid opened, and stayed at row 78 while the Mac went to 201). Every
/// `tick` while the grid shows, the app is in the foreground and the grid is
/// not scrolling (a card that changes in a scroll frame makes that frame late):
/// - a page that can be captured (in a window: the active tab's) and drew
///   output since its card was taken is captured again, at most every
///   `snapshotInterval`;
/// - any other terminal (a warm tab whose page is off screen, or one not
///   opened in this launch) that the Mac said drew output since its last read
///   (`macOutput`, the daemon's `surface-output`) reads the Mac's screen, at
///   most every `screenTextInterval`.
/// So a streaming card is at most about a second old (T-TABS-01: ≤ 1 s), and
/// a grid whose terminals are quiet asks the Mac nothing and does not tick
/// (`wantsTicks`): ticks run only until the Mac's output has been quiet for
/// `quietAfter` (Leo 2026-11-14: an idle grid of 8 terminals read 480 screens
/// a minute, in the background too).
public struct TerminalCardLiveRefresh: Sendable {
    public static let tick: Duration = .milliseconds(250)
    public static let tickSeconds: Double = 0.25
    public static let snapshotInterval: Double = 0.5
    public static let screenTextInterval: Double = 1
    /// Ticks keep running this long after the Mac's last output: enough for
    /// the page to draw it and for a throttled read to come due.
    public static let quietAfter: Double = 1.5

    public enum Action: Equatable, Sendable {
        case snapshot(String)
        case screenText(String)
    }

    public struct Tab: Equatable, Sendable {
        public var id: String
        /// The page started its session in this launch.
        public var pageStarted: Bool
        /// The page is in a window, so its presented frame can be copied.
        public var capturable: Bool
        /// The page drew output since its card snapshot was taken.
        public var behind: Bool

        public init(id: String, pageStarted: Bool, capturable: Bool, behind: Bool) {
            self.id = id
            self.pageStarted = pageStarted
            self.capturable = capturable
            self.behind = behind
        }
    }

    public private(set) var isVisible = false
    public private(set) var isScrolling = false
    /// The app is in the foreground (false: the scene went to the
    /// background, while the grid's view still counts as visible).
    public private(set) var isAppActive = true
    private var lastSnapshot: [String: Double] = [:]
    private var lastText: [String: Double] = [:]
    /// Terminals the Mac said drew output since their last screen read.
    private var changed: Set<String> = []
    private var awakeUntil: Double = 0

    public init() {}

    /// The grid became visible (cards were just taken: the first refresh
    /// waits an interval) or was covered.
    public mutating func setVisible(_ visible: Bool, now: Double) {
        isVisible = visible
        lastSnapshot = [:]
        lastText = [:]
        if visible { opened = now; wakeIfPending(now) }
    }
    private var opened: Double = 0

    public mutating func setScrolling(_ scrolling: Bool, now: Double = 0) {
        isScrolling = scrolling
        if !scrolling { wakeIfPending(now) }
    }

    public mutating func setAppActive(_ active: Bool, now: Double) {
        isAppActive = active
        if active { wakeIfPending(now) }
    }

    /// The Mac said terminal `id` drew output: its card is read again when
    /// due, and the grid ticks until the output has been quiet for `quietAfter`.
    public mutating func macOutput(_ id: String, now: Double) {
        changed.insert(id)
        awakeUntil = max(awakeUntil, now + Self.quietAfter)
    }

    /// A read of `id`'s screen was asked for (any path): output before it is in its reply.
    public mutating func reading(_ id: String) {
        changed.remove(id)
    }

    /// `id`'s read could not start (one is still out, the page is not
    /// attached yet) or brought nothing: it is read again, and the grid keeps
    /// ticking until it is.
    public mutating func readAgain(_ id: String, now: Double) {
        macOutput(id, now: now)
    }

    /// Whether the grid's tick should run (or keep running).
    public func wantsTicks(now: Double) -> Bool {
        isVisible && isAppActive && now < awakeUntil
    }

    private mutating func wakeIfPending(_ now: Double) {
        if !changed.isEmpty { awakeUntil = max(awakeUntil, now + Self.quietAfter) }
    }

    /// The refreshes due now, in `tabs` order.
    public mutating func due(_ tabs: [Tab], now: Double) -> [Action] {
        guard isVisible, isAppActive, !isScrolling else { return [] }
        var actions: [Action] = []
        for tab in tabs {
            if tab.pageStarted, tab.capturable {
                guard tab.behind, now - (lastSnapshot[tab.id] ?? opened) >= Self.snapshotInterval else { continue }
                lastSnapshot[tab.id] = now
                actions.append(.snapshot(tab.id))
            } else {
                guard changed.contains(tab.id), now - (lastText[tab.id] ?? opened) >= Self.screenTextInterval else { continue }
                changed.remove(tab.id)
                lastText[tab.id] = now
                actions.append(.screenText(tab.id))
            }
        }
        return actions
    }
}

/// Where a terminal card's snapshot sits in its page-sized card view.
/// TabsKit lays a card out at page size, top-aligned, and shows only the
/// top `width * aspect` points (its card aspect, `tabsKitCardAspect`);
/// the snapshot moves up so its bottom, the newest rows and the prompt, is
/// the card's bottom edge (VERIFY-round5 V5-6; the kit's hook for this is
/// UPSTREAM-REQUESTS U4).
public struct TerminalCardCrop: Equatable, Sendable {
    /// TabsKit's card on iPhone (Safari's, 249.3 / 177); a regular width and height gives the page's own.
    public static let cardAspect: CGFloat = 249.3 / 177.0
    public var width: CGFloat
    public var imageHeight: CGFloat
    /// The blank band at the image's bottom (the page's toolbar inset, under
    /// the composer), left below the card's edge.
    public var bottomTrim: CGFloat
    /// The card's height over its width (`tabsKitCardAspect`).
    public var aspect: CGFloat

    public init(width: CGFloat, imageHeight: CGFloat, bottomTrim: CGFloat = 0, aspect: CGFloat = Self.cardAspect) {
        self.width = width
        self.imageHeight = imageHeight
        self.bottomTrim = bottomTrim
        self.aspect = aspect
    }

    /// The part of the card view TabsKit shows.
    public var visibleHeight: CGFloat { width * aspect }
    /// The image's top in the card view (0 or negative).
    public var imageTop: CGFloat { min(0, visibleHeight - (imageHeight - max(0, bottomTrim))) }

    /// What TabsKit moves the page, and a card drawn from the page's top, up by so the card shows
    /// this crop (`TabsDataSource.zoomContentOffset`): the same place `imageTop` puts the frame,
    /// reached by the kit, which moves there with the zoom's scale instead of in one frame.
    public var anchorOffset: CGFloat { -imageTop }

    /// The band at a still's bottom the card leaves below its edge: the page's `chrome` (the
    /// toolbar inset and the dock, where a still draws nothing), or more when the rows drawn end
    /// sooner (`rowsEnd`: their end as a fraction of the still's height, `TerminalFrameKeep.rowsEnd`),
    /// less `margin` kept under the last row. So the card ends under the newest row, and a still
    /// whose rows fit the card is shown from its top, as the page shows it. Before, a shell with a
    /// few lines of output had a card cut to the page's bottom: its first rows were off the card's
    /// top, an idle prompt's card was empty, and the page slid up as it shrank onto its card.
    public static func bottomTrim(chrome: CGFloat, imageHeight: CGFloat, rowsEnd: CGFloat?, margin: CGFloat) -> CGFloat {
        guard let rowsEnd else { return max(0, chrome) }
        return max(0, chrome, imageHeight * (1 - min(1, max(0, rowsEnd))) - margin)
    }

    /// Where the page's frame goes: the grid card's crop (`imageTop`), or at the top as the page
    /// shows it (`asPage`: the quick slide's frozen preview, laid out at the page's size).
    public static func top(_ crop: TerminalCardCrop, asPage: Bool) -> CGFloat { asPage ? 0 : crop.imageTop }
}

/// When the page's frame is saved for the next cold launch after output is
/// drawn (D11): never in the same turn as the output (Ghostty has not
/// presented it yet: 0.5 s), and at most every 3 s.
public enum TerminalFrameSaveSchedule {
    public static let settle: Double = 0.5
    public static let interval: Double = 3

    /// Round 8 (rig frame log): the save renders the page on the main
    /// thread (about 370 ms under load), so while output streams it waits
    /// for the output to pause, up to `maxWait`: every 3 s it was a 370 ms
    /// hitch while following.
    public static let maxWait: Double = 15

    public static func delay(sinceLastSave elapsed: Double) -> Double {
        max(settle, interval - elapsed)
    }

    /// Nil: save now. Otherwise how much longer to wait, given the time
    /// since the last drawn output and since the save was first wanted.
    public static func remainingWait(sinceLastOutput quiet: Double, sinceRequested waited: Double) -> Double? {
        if quiet >= settle || waited >= maxWait { return nil }
        return min(settle - quiet, maxWait - waited)
    }
}

/// The Mac's screen text on a card (qa11 card-a-grid): TabsKit shows only the
/// top `width * aspect` points of the page-sized card view, so a full
/// screen drawn from its top lost its last rows and the prompt. The card
/// shows the last rows that fit (trailing blank rows are the empty screen
/// below the prompt); a short screen stays at the top like the page.
struct TerminalCardScreenLines {
    static func shown(_ text: String, capacity: Int) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let last = lines.lastIndex(where: { $0.contains(where: { !$0.isWhitespace }) }) else { return [] }
        return lines[...last].suffix(max(1, capacity)).map(String.init)
    }

    /// Rows that fit below `topInset` in the card's visible height (6 pt left at the bottom edge).
    static func capacity(visibleHeight: CGFloat, topInset: CGFloat, lineHeight: CGFloat) -> Int {
        guard lineHeight > 0 else { return 1 }
        return max(1, Int((visibleHeight - topInset - 6) / lineHeight))
    }
}

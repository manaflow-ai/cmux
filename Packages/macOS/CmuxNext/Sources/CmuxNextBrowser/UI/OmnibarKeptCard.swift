import CmuxNextWakeups

/// The suggestion card of a blank tab's omnibar, kept on screen over a close onto another blank tab of its pane.
///
/// A pane's browser tabs share one bar and one card. Closing a blank tab whose card was open ended the bar's edit,
/// which took the card away; the next blank tab's bar then took the keyboard, asked for the same kind of rows and
/// showed a new card a few frames later, fading in. Every such close blinked the list. While a card is kept its bar
/// leaves it where it is, with no row highlighted and taking no click, until the bar's next rows replace the old ones
/// in place (``end()``). It goes at once when that will not happen (``drop()``): the bar shows an address or typed
/// text, the bar takes the keyboard and asks for no rows, the bar had the keyboard again and lost it, another switch
/// ends the edit, the bar leaves its window, or ``limit`` passes.
@MainActor final class OmnibarKeptCard {
    /// How long a kept card waits for its bar's next rows. They come within a few frames; past this they will not.
    static let limit: Duration = .milliseconds(250)
    /// The clock ``limit`` is measured on (tests inject one).
    var clock: any Clock<Duration> = ContinuousClock()
    /// A card is kept: the rows on it are the closed tab's.
    private(set) var isKept = false
    /// The wait ended with no rows: the bar takes the card away.
    var onDrop: (() -> Void)?
    /// Keeps begun, and keeps that ended with no rows (tests count them).
    private(set) var begun = 0, dropped = 0
    /// The leaving tab's edit has ended since the keep began, and the next tab's bar has had the keyboard since.
    private var left = false, sawFocus = false
    private var keeps: UInt64 = 0
    private lazy var bound = DemandTimer(owner: "browser.omnibar-kept-card", clock: clock)

    /// Keeps the card from now. `focused`: the bar still has the keyboard (the leaving tab's edit ends next).
    func begin(focused: Bool) {
        isKept = true
        left = !focused
        sawFocus = false
        begun += 1
        keeps &+= 1
        let token = keeps
        bound.schedule(after: Self.limit) { @MainActor [weak self] in
            guard let self, keeps == token else { return }
            drop()
        }
    }

    /// The bar's own rows are on the card: it is an open card again.
    func end() {
        guard isKept else { return }
        isKept = false
        bound.cancel()
    }

    /// The bar's next rows will not come: the card goes.
    func drop() {
        guard isKept else { return }
        end()
        dropped += 1
        onDrop?()
    }

    /// The bar's state after each of its steps. `asked`: a query for rows is out. `blank`: the bar shows no address
    /// (a blank tab, or the New Tab page) and no typed text.
    func note(focused: Bool, asked: Bool, blank: Bool) {
        guard isKept else { return }
        guard blank else { return drop() }
        guard left else { left = !focused; return }
        if focused ? !asked : sawFocus { return drop() }
        sawFocus = focused
    }
}

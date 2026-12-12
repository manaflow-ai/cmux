public import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// The closed tabs a pane still shows.
///
/// Cmd-W onto a tab that has not painted (a Markdown file or a chat not shown since launch) left the pane's page area
/// empty until that tab drew: a close let the closed tab's content go in its own turn, for every kind of tab, so the
/// pane had nothing to keep (film of 2026-12-07; the owner's rule: old content stays until the new one can be drawn,
/// never an empty pane). A switch keeps the tab before it for exactly that wait (``PanePaintHold``); this is the
/// close's half. While the pane still shows the closed tab, or its hold keeps that tab's view, what would take the
/// content away waits here: the daemon half of the close, whose reply frees the content (its pane has the store list
/// the tab until then, for the watchers that let a tab's view go once the tree drops it), and a web page's own
/// close. It runs once the pane's swap to its next tab is on the glass (``afterSwapShown``): two display frames after
/// the swap when nothing was held, two after the hold's end when the hold kept the closed tab's view, and after
/// ``limit`` at each of those two steps at the latest. In the turn after the swap it ran before the swap's own frame
/// was committed, and a web page's close took the page's pixels off the glass ahead of the swap (film and journal of
/// a bench build, 2026-12-08: the closed tab's toolbar over an emptied page area for two refreshes, the page asked to
/// close 2 ms after the hold's end, the swap on the glass three refreshes after it). A close onto a tab that is
/// painted keeps nothing: its pane swapped in the key's turn.
@MainActor
public final class ClosedTabKeeps {
    /// The longest a closed tab waits for its pane's swap to the next tab (as long as a hold lasts at most).
    public static let limit: Duration = PanePaintHold.limit
    /// How long after a hold's own limit the work of a tab that hold kept runs at the latest (a hold torn down drops
    /// what waited for its end), and how long after a swap when no display frame comes.
    static let slack: Duration = .milliseconds(100)
    /// How many display frames after the pane's swap what waited runs: the swap's commit shows in the first.
    public static let swapFrames = 2

    private struct Kept {
        let id: UInt64
        let bound: DemandTimer
        let since: ContinuousClock.Instant
        var work: [@MainActor () -> Void] = []
    }

    private var kept: [String: Kept] = [:]
    private var ids: UInt64 = 0
    private let journal: ((_ key: String, _ event: String) -> Void)?
    /// Times the limits; a test sets its own before the first keep.
    public var clock: any Clock<Duration> = ContinuousClock()
    /// Runs its block once the pane's swap is on the glass: ``swapFrames`` display frames from now. Nil: in the next
    /// turn, as a test process does unless a test sets its own.
    public var afterSwapShown: (@MainActor (_ body: @escaping @MainActor () -> Void) -> Void)? = ClosedTabKeeps.shownByFrames()

    /// The app's ``afterSwapShown``: the app's own display frames. Nil in a test process.
    private static func shownByFrames() -> (@MainActor (_ body: @escaping @MainActor () -> Void) -> Void)? {
        guard !TestProcess.isCurrent else { return nil }
        return { body in _ = DisplayFrames.after(swapFrames, of: nil, owner: "pane.closed-tab.shown", body) }
    }

    /// `journal`: one row when a closed tab is kept (`closed-tab kept`) and one when what waited for it runs
    /// (`closed-tab let-go by=swap|hold|limit ms=N`; `swap-unshown`, `hold-unshown`: no display frame came after the
    /// swap), for the frame checks of a running app.
    public init(journal: ((_ key: String, _ event: String) -> Void)? = nil) {
        self.journal = journal
    }

    /// Whether closed tab `key` is still kept on screen.
    public func keeps(_ key: String) -> Bool { kept[key] != nil }

    /// Closed tab `key` still shows: `shown`, its pane has not swapped to its next tab yet (that tab has no frame, and
    /// shows at the pane's next frame); or `hold` keeps its `view` for a next tab that has not painted. `work` then
    /// waits for the next tab's frame, and true. False: nothing shows the closed tab, and the caller goes on now.
    public func keep(_ key: String, view: NSView?, shown: Bool, hold: PanePaintHold,
                     _ work: (@MainActor () -> Void)? = nil) -> Bool {
        if kept[key] == nil {
            let held = view.map { hold.kept === $0 } ?? false
            guard shown || held else { return false }
            ids &+= 1
            kept[key] = Kept(id: ids, bound: DemandTimer(owner: "pane.closed-tab", clock: clock), since: .now)
            journal?(key, "closed-tab kept")
            if held { follow(key, view: view, hold: hold) } else { letGo(key, ids, after: Self.limit, by: "limit") }
        }
        if let work { kept[key]?.work.append(work) }
        return true
    }

    /// `key`'s pane swapped to its next tab. What waits for `key` runs when `hold` stops showing `view` (the next tab
    /// painted, or the hold's limit passed); when no hold keeps it (the next tab had its frame), in the next turn.
    public func swapped(_ key: String, view: NSView?, hold: PanePaintHold) {
        guard kept[key] != nil else { return }
        follow(key, view: view, hold: hold)
    }

    private func follow(_ key: String, view: NSView?, hold: PanePaintHold) {
        guard let id = kept[key]?.id else { return }
        let ended: () -> Void = { [weak self] in self?.swapped(key, id, by: "hold") }
        guard let view, hold.afterHold(of: view, ended) else { return swapped(key, id, by: "swap") }
        letGo(key, id, after: PanePaintHold.limit + Self.slack, by: "limit")
    }

    /// `key`'s pane swapped to its next tab in this turn (`by`: its own swap, or the end of the hold that kept the
    /// closed tab's view): what waits for `key` runs once that swap is on the glass (``afterSwapShown``), and after
    /// ``slack`` when no frame comes (`by=…-unshown`: a window that gives none).
    private func swapped(_ key: String, _ id: UInt64, by: String) {
        guard let afterSwapShown else { return letGo(key, id, after: .zero, by: by) }
        letGo(key, id, after: Self.slack, by: by + "-unshown")
        afterSwapShown { [self] in self.run(key, id, by: by) }
    }

    /// Runs what waits for `key` after `delay`, in a turn of its own: never inside the swap or the hold's end that
    /// asked, where the pane and the content cache are mid-change. Takes the place of the deadline pending for it. The
    /// deadline holds this set until it runs (the pane that owns it may be gone by then): what waits here always runs.
    private func letGo(_ key: String, _ id: UInt64, after delay: Duration, by: String) {
        guard let entry = kept[key], entry.id == id else { return }
        entry.bound.schedule(after: delay) { @MainActor [self] in self.run(key, id, by: by) }
    }

    private func run(_ key: String, _ id: UInt64, by: String) {
        guard let entry = kept[key], entry.id == id else { return }
        kept[key] = nil
        entry.bound.cancel()
        journal?(key, "closed-tab let-go by=\(by) ms=\(Self.milliseconds(since: entry.since))")
        entry.work.forEach { $0() }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let passed = (ContinuousClock.now - start).components
        return Int(passed.seconds) * 1_000 + Int(passed.attoseconds / 1_000_000_000_000_000)
    }
}

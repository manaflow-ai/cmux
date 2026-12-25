#if os(iOS)
import Foundation

/// When agent cards are read and drawn ahead of the grid, while a page shows and rests.
///
/// A chat's card took its transcript and its picture only while the grid showed and rested, so
/// the first grid of a launch landed with its other chats' cards empty: black for about 0.7 s,
/// then filled one after another (2026-12-15). The cards the grid shows first are made ready
/// before it opens instead, without loading the page the person is on:
/// - every agent tab of the workspace, nearest the active one first (the grid opens scrolled to
///   it), but a chat not read yet in this launch is read only when it is one of the `nearest`:
///   past those no chat is read from its Mac for a preview, and its card shows the picture kept
///   on disk (`AgentCardKeptPictures`) until its chat is read for another reason;
/// - one card per step, the first `settle` after the page came to rest and `between` apart;
/// - a step runs only when the main run loop is in its default mode, so never while a finger
///   tracks a scroll view or one decelerates, and never in a zoom (the pass ends when the grid
///   starts to show);
/// - a chat that keeps changing has its card drawn again at most every `redraw` (the same turns
///   whose diff or thumbnail landed after the picture are drawn again at the next step);
/// - not in Low Power Mode, not when the phone is hot, not in the background.
struct AgentCardsAhead: Equatable, Sendable {
    static let nearest = 6
    static let settle: Duration = .milliseconds(900)
    static let between: Duration = .milliseconds(400)
    static let redraw: Double = 10
    /// A card whose rows still load (a sent image's thumbnail decoding) is looked at again after
    /// `retry`, at most `retries` times in one pass.
    static let retry: Duration = .milliseconds(250)
    static let retries = 12

    /// The screen shows this workspace.
    var onScreen = false
    /// The app is in the foreground.
    var sceneActive = true
    /// The grid shows or is zooming in or out (its own drawing takes over).
    var gridShown = false
    var lowPower = false
    /// `ProcessInfo.ThermalState.serious` or worse.
    var hot = false

    var mayRun: Bool { onScreen && sceneActive && !gridShown && !lowPower && !hot }

    /// The agent tabs to make ready, nearest the active one first (the earlier of two equally
    /// near), without the active tab itself: its page is what zooms into its card.
    static func order(agent: [Bool], active: Int, limit: Int = .max) -> [Int] {
        agent.indices.filter { agent[$0] && $0 != active }
            .sorted { (abs($0 - active), $0) < (abs($1 - active), $1) }
            .prefix(max(0, limit)).map { $0 }
    }

    /// Whether the chat `rank` places from the active tab (0: the nearest) is read for its card
    /// when nothing else has read it in this launch.
    static func reads(rank: Int) -> Bool { rank < nearest }

    /// A step's outcome.
    enum Step: Equatable, Sendable {
        /// A card was drawn: the next step follows `between` later.
        case drew
        /// Every card left waits for its `redraw` interval: look again after this many seconds.
        case wait(Double)
        /// A card's rows still load: look again after `retry`.
        case retry
        /// Every card is ready (or cannot be drawn yet): the pass ends.
        case done
    }

    /// How long a card drawn `age` seconds ago waits before it is drawn again; nil: now.
    static func redrawWait(age: Double?) -> Double? {
        guard let age, age < redraw else { return nil }
        return redraw - max(0, age)
    }
}
#endif

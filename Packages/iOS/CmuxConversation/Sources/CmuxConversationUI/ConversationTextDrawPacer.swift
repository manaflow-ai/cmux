#if canImport(UIKit)
import CmuxConversationGeometry
import QuartzCore
import UIKit

/// Spreads the drawing of rows' text over display frames while the transcript moves
/// (`ConversationTextDrawBudget`): a row's label asks before it draws, and a label put off is
/// drawn in the next display frame.
@MainActor
final class ConversationTextDrawPacer {
    static let shared = ConversationTextDrawPacer()

    private(set) var budget = ConversationTextDrawBudget()
    /// The labels put off, drawn in the next display frame. Weak: a cell let go takes its label
    /// with it.
    private let waiting = NSHashTable<ConversationEffectLabel>.weakObjects()
    private let frames = ConversationLiveFramePacer()
    /// Whether this pacer reads the main run loop's turns itself (the shared one does).
    private let watchesRunLoop: Bool
    private var watchesTurns = false
    /// The time, in seconds. A test sets it.
    var now: () -> Double = { CACurrentMediaTime() }
    /// How many draws were put off since launch (the bench and the tests read it).
    private(set) var putOffCount = 0

    init(watchesRunLoop: Bool = true) {
        self.watchesRunLoop = watchesRunLoop
    }

    /// The labels waiting for the next display frame.
    var waitingCount: Int { waiting.allObjects.count }

    /// The transcript scrolled.
    func transcriptMoved() {
        budget.transcriptMoved(at: now())
    }

    /// A turn of the main thread began. The run loop's watch calls it; a test calls it itself.
    func beginTurn() {
        budget.beginTurn(at: now())
    }

    /// Whether `label` draws its text now. False: it shows nothing in this frame and is drawn
    /// in the next display frame.
    func admits(_ label: ConversationEffectLabel) -> Bool {
        watchTurns()
        let rate = label.window?.windowScene?.screen.maximumFramesPerSecond ?? 60
        if budget.admits(at: now(), frameDuration: 1 / Double(max(rate, 60))) {
            waiting.remove(label)
            return true
        }
        putOffCount += 1
        waiting.add(label)
        frames.start { [weak self] in
            self?.drawWaiting()
            return false
        }
        return false
    }

    /// The next display frame: the labels put off draw now, under the same budget (one put off
    /// again asks for the frame after).
    func drawWaiting() {
        let labels = waiting.allObjects
        waiting.removeAllObjects()
        for label in labels { label.setNeedsDisplay() }
    }

    /// Marks where each turn of the main thread begins: at the top of each pass of the run
    /// loop and when it wakes, so the time a draw sees is the time its own turn has spent.
    private func watchTurns() {
        guard watchesRunLoop, !watchesTurns else { return }
        watchesTurns = true
        let activities = CFRunLoopActivity.beforeTimers.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.beginTurn() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}
#endif

#if os(iOS) && DEBUG
import QuartzCore

/// Where an open's response ends for the bench (`ChiefBenchRecorder`, `cpuLeadMs`, `openMs`): the
/// frame that shows the conversation, the commit that puts it on screen included.
///
/// A switch to a tab that kept its conversation is one stretch of main-thread work in two parts:
/// the turn that puts the conversation's views back in the window, then UIKit's update of that
/// refresh, which lays them out, renders and commits. The recorder's frame callback can run
/// between the two, and it found the conversation "on screen" there: in the window, laid out, with
/// rows (it never left that state; the tab kept it). Two runs of one commit, 2026-12-12:
///
/// - the callback ran after both parts: one response frame of 68.1 ms, no late frame counted;
/// - a callback that was already waiting when the switch was asked ran between them: a response
///   frame of 55.8 ms, an open time of -7 ms (its timestamp was before the request), and the
///   commit's 18.4 ms counted as a late frame after the response.
///
/// So a frame whose timestamp is before the request does not show the open, and the response
/// ends with the frame after the first that does: the commit, when the callback ran before it,
/// and a frame with nothing in it otherwise.
struct ChiefBenchOpenResponse: Equatable {
    /// A frame found the conversation on screen after the request.
    private(set) var seen = false
    /// The frame after that one has been counted: the response is over.
    private(set) var ended = false

    /// One display frame of a phase that opens the conversation. `timestamp`: the frame's own
    /// (the display link's, not when its callback ran). `requested`: when the open was asked.
    /// `onScreen`: the conversation is in the window, positioned, with rows.
    /// Returns true for the frame that first shows it (the open's time is taken there).
    mutating func frame(timestamp: CFTimeInterval, requested: CFTimeInterval, onScreen: Bool) -> Bool {
        if seen {
            ended = true
            return false
        }
        guard onScreen, timestamp >= requested else { return false }
        seen = true
        return true
    }
}
#endif

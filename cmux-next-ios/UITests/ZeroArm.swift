import Foundation

/// Lane V2 (verify, trial branch only): the launch arguments every UI test's app gets on top of its own.
/// Empty: today's behavior. `-devswitch.zero.fixes all`: the app stores the pick at launch
/// (`DevSwitches.prepareAtLaunch`) and `ZeroTrial` turns every chat-zero fix on from it, as a person's
/// flip of "Chat Zero: All Fixes" followed by a relaunch does. One commit an arm.
///
/// Lane U: a bisect suite (`ZeroBisect`) sets `bisect` for its own tests, and every one of its launches
/// then names every fix's switch, so no launch reads a value an earlier launch stored.
enum ZeroArm {
    /// The head's arm.
    static let head: [String] = []
    /// A bisect suite's arm while one of its tests runs, else nil.
    nonisolated(unsafe) static var bisect: [String]?
    static var arguments: [String] { bisect ?? head }
}

import Foundation

/// Lane V2 (verify, trial branch only): the launch arguments every UI test's app gets on top of its own.
/// Empty: today's behavior. `-devswitch.zero.fixes all`: the app stores the pick at launch
/// (`DevSwitches.prepareAtLaunch`) and `ZeroTrial` turns every chat-zero fix on from it, as a person's
/// flip of "Chat Zero: All Fixes" followed by a relaunch does. One commit an arm.
enum ZeroArm {
    static let arguments: [String] = ["-devswitch.zero.fixes", "all"]
}

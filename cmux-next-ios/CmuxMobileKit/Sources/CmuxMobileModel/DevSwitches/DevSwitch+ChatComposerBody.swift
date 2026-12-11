import Foundation

extension DevSwitch {
    /// Which body reads what the chat's store changes at a send, at a turn's end and at a new title.
    /// `whole` (today): the composer's own body reads the run state (Stop or Send), the context
    /// ring's use and the resting label's title, so each of the three runs the whole composer again
    /// (the field, the suggestions' layout, every sheet's modifier). `scoped`: the trailing controls
    /// and the resting label each read them in a small body of their own. Read once a launch.
    public static let chatComposerBody = DevSwitch("chat.composerBody", title: "Composer's Body at Send and Turn End", default: "whole", [
        "whole": "The whole composer runs again", "scoped": "Only the controls that changed",
    ])
}

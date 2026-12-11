import Foundation

extension DevSwitch {
    /// When a tab's page runs again (its tab's title, subtitle or image changed on the Mac: a send,
    /// a turn's end, a new title), whether the chat's transcript view under it runs again too.
    /// `page` (today): it does, since the page hands it a new closure each time, and its body
    /// builds the list's hosted views (the empty state, the jump button) again. `held`: the page's
    /// transcript is compared by its store, its surface and its insets, and is left alone while
    /// they are the same. Read once a launch.
    public static let chatWrapBody = DevSwitch("chat.wrapBody", title: "Transcript When Its Tab Changes", default: "page", [
        "page": "Runs again with the page", "held": "Left alone while its inputs are the same",
    ])
}

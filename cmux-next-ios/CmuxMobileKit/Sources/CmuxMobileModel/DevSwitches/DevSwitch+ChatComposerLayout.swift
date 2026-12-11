import Foundation

extension DevSwitch {
    /// How the composer's column (its slash-command list over its card) sizes itself in a layout
    /// pass (`ComposerSuggestionsLayout`). `twice`: the column is worked out when it is sized and
    /// again when it is placed, each asking the card for its size twice. `once`: placing uses the
    /// column the sizing made, and a composer with no list asks its card once. Read once a launch.
    public static let chatComposerLayout = DevSwitch("chat.composerLayout", title: "Chat Composer Layout", default: "twice", [
        "twice": "Sized and placed separately",
        "once": "Placed from the sizing; a lone card asked once",
    ])
}

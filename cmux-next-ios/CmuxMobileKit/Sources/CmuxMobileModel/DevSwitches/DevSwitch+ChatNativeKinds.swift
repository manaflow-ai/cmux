import Foundation

extension DevSwitch {
    /// Which chat rows skip the off-screen SwiftUI measure on the main thread
    /// (`ChatSteadyHeights.measure`). `today`: every SwiftUI row is built there once to learn its
    /// height, then built again in its cell. `sized`: the rows whose height their words decide (the
    /// person's own steered message, the running turn's working line, a running tool row, a
    /// running tool group) take it from a text measure: their SwiftUI view is unchanged and built
    /// once, in the cell. `more`: as `sized`, and the steered message draws natively, as the
    /// prompt's bubble does (laid out off the main thread; it breaks lines as the prompt's bubble
    /// does, which leaves a lone last word where SwiftUI moves a second word down to it). Read once
    /// a launch.
    public static let chatNativeKinds = DevSwitch("chat.nativeKinds", title: "Chat Rows Without the Off-Screen Measure", default: "today", [
        "today": "Steered messages and running rows are measured off screen",
        "sized": "Sized from their text, drawn as today",
        "more": "Sized from their text; steered messages native",
    ])
}

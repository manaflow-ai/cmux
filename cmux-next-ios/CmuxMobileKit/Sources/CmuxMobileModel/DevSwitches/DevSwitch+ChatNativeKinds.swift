import Foundation

extension DevSwitch {
    /// Which chat rows skip the off-screen SwiftUI measure on the main thread
    /// (`ChatSteadyHeights.measure`). `today`: every SwiftUI row is built there once to learn its
    /// height, then built again in its cell. `more`: the person's own steered message draws
    /// natively, as their prompt's bubble does (laid out off the main thread), and the running
    /// turn's rows whose height their words decide (the working line, a running tool row, a
    /// running tool group) take that height from a text measure: their SwiftUI view is built once,
    /// in the cell. Read once a launch.
    public static let chatNativeKinds = DevSwitch("chat.nativeKinds", title: "Chat Rows Without the Off-Screen Measure", default: "today", [
        "today": "Steered messages and running rows are measured off screen",
        "more": "Steered messages native; running rows sized from their text",
    ])
}

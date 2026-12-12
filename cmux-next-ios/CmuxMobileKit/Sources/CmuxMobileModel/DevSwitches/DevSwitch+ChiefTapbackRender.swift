import Foundation

extension DevSwitch {
    /// Where my own tapback's recolored art is made when a badge needs it before the warm-up made
    /// it: on the main thread at once (Core Image's first render in a process), or away from it,
    /// with the plain art shown until it is ready. Read at launch by CmuxConversationUI.
    public static let chiefTapbackRender = DevSwitch("chief.tapbackRender", title: "Chief Tapback Recolor", default: "now", [
        "now": "On the main thread, at once", "async": "Away from the main thread (plain art until ready; next launch)",
    ])
}

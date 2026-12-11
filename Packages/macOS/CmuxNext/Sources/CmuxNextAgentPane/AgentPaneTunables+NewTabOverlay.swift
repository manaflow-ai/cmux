public import CmuxNextDesign

nonisolated extension AgentPaneTunables {
    /// Opens `Cmd-T` as a pre-warmed native Swift floating overlay backed by Rust search/ranking
    /// (`cmux-home-rules::newtab`), creating a tab only once the user submits or picks a row.
    public static let newTabOverlay = Tunable<Bool>.toggle(
        "newTab.overlay", .tabs, "New Tab as Swift floating overlay",
        help: "Opens Cmd-T as a pre-warmed native Swift floating overlay backed by Rust search and filtering, creating a tab only on submit.",
        default: false, code: "AgentPaneTunables.newTabOverlay")
}

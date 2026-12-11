import Foundation

extension DevSwitch {
    /// How a page of older turns goes into the agent chat's transcript. `steps`: its turns go into the
    /// chat as they arrive, and the list builds, lays out and measures their rows over several reloads.
    /// `whole`: the page's rows are made ready first, a slice of work a frame, and the turns then go
    /// in with one reload.
    public static let chatLanding = DevSwitch("chat.landing", title: "Chat Page Landing", default: "steps", [
        "steps": "In steps (as before)", "whole": "Prepared first, in one step",
    ])
}

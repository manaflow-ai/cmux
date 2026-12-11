import Foundation

extension DevSwitch {
    /// A following chat as rows above its newest ones give back more than a quarter of the screen
    /// in one pass (a turn's work folding into "Worked for" at its end) while its newest rows are
    /// still under the composer. `once`: the newest row lands on the composer in that frame, so
    /// what was still to rise goes in one step (the scroll bench, 2026-12-11: 106 to 222 pt at the
    /// end of a turn that asked for an approval). `rise`: the rows under the change stay where they
    /// were drawn and the follow goes on rising to the rest (`ChatTranscriptController.keptUnderFold`).
    /// Read once a launch.
    public static let chatFoldLand = DevSwitch("chat.foldLand", title: "Chat Fold Land", default: "once", [
        "once": "Land on the newest row in one frame", "rise": "Keep the rows under the fold and rise to the rest",
    ])
}

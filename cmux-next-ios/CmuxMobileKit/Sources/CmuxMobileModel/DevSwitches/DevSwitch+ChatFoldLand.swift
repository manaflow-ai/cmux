import Foundation

extension DevSwitch {
    /// What the follow's chase rises to in a frame where the list reloaded before it (a turn's work
    /// folding into "Worked for" at its end, under a following chat). `once`: the newest row by the
    /// height of the transcript's last layout pass: after such a reload the offset looks most of a
    /// screen short of it, the excess goes at once and the next pass lands the rest, so the rows
    /// under the fold move 106 to 222 pt in one frame (the scroll bench, 2026-12-11: the end of a
    /// turn that asked for an approval). `rise`: the newest row by the list's height now, so the
    /// rows stay where the reload left them and the chase rises to what came in under the composer
    /// (`ChatTranscriptController.chaseFrame`). Read once a launch.
    public static let chatFoldLand = DevSwitch("chat.foldLand", title: "Chat Fold Land", default: "once", [
        "once": "Chase by the last layout pass's height", "rise": "Chase by the list's height now",
    ])
}

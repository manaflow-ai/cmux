import AppKit
import CmuxNextDesign

/// What a probe reads of the panes' move while `debug.motion` records: the notes that say why an act moved or
/// showed in one frame, and the rect each moving pane shows in each frame of its move.
extension PaneCommitMotion {
    /// For a probe's note of a pane that comes: whether its content area shows a view at the commit. A key's new pane
    /// has none yet (its surface comes on a later frame) and rides on its terminal's ground.
    static func arrivalNote(of host: PaneHostView) -> String {
        host.content.paneCommitMotionTop == nil ? " comes with no content" : " comes"
    }

    /// A rect for a probe's note: its origin and size, in whole points.
    static func rectNote(_ rect: CGRect) -> String {
        "\(Int(rect.minX.rounded())) \(Int(rect.minY.rounded())) \(Int(rect.width.rounded())) \(Int(rect.height.rounded()))"
    }

    /// The note of a pass whose change shows in one frame: an act's, or a motion in flight that a change of no act
    /// ends. Any other change of no act is not a move that did not come, and a record has few places.
    func noteOneFrame(_ act: Act?) {
        if let act {
            MotionTrace.note("layout.commit: \(act) in one frame (the panes move at a commit: false)")
        } else if inFlight {
            MotionTrace.note("layout.commit: the motion ends early, a structural change with no act")
        }
    }

    /// The note of an act that moves its panes: each pane that moves, with where it starts and where it ends, and
    /// whether a pane that comes has content yet.
    func noteMoves(_ act: Act, _ changes: [Change], time: Double, stayed: Int, on screen: ScreenContentView) {
        let panes = changes.map { change in
            "\(change.host.pane.rawValue)\(change.comes ? Self.arrivalNote(of: change.host) : "") \(Self.rectNote(change.old)) -> \(Self.rectNote(change.new))"
        }
        MotionTrace.note("layout.commit: \(act) moves \(changes.count) panes for \(time) s (camera moves: \(Self.cameraMoves(on: screen)), "
            + "at their place: \(stayed); " + panes.joined(separator: "; ") + ")")
    }

    /// A probe's count for one frame tick with a move in flight (the layout's springs give none in a move: no pane is
    /// on one), its value the animations on the layers, and the rect that each moving pane shows in that frame.
    func traceStep() {
        MotionTrace.sample("layout.commit", Double(moved.count))
        traceFrames()
    }

    /// For a probe while `debug.motion` records: one note for each frame tick of a move, with the rect that each
    /// moving pane shows in that frame (its presentation on the render server). The layout's own samples see only a
    /// pane's place after the act, which is final from the act's first frame.
    func traceFrames() {
        #if DEBUG || CMUX_BENCH_HOOKS
        var seen = Set<ObjectIdentifier>()
        let panes = moved.compactMap { entry -> String? in
            guard let host = entry.layer.delegate as? PaneHostView, host.layer === entry.layer,
                  seen.insert(ObjectIdentifier(entry.layer)).inserted else { return nil }
            return "\(host.pane.rawValue) \(Self.rectNote((entry.layer.presentation() ?? entry.layer).frame))"
        }
        if !panes.isEmpty { MotionTrace.note("pane.commit.frame: " + panes.joined(separator: "; ")) }
        #endif
    }
}

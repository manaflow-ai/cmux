import AppKit
import CmuxNextDesign

/// What a probe reads of the panes' move while `debug.motion` records: the notes that say why an act moved or
/// showed in one frame, and the rect each moving pane shows in each frame of its move.
extension PaneCommitMotion {
    /// For a probe's note: that each of `riders` rides, or the class of the top view of each one that does not.
    static func ride(of riders: [PaneHostView]) -> String {
        let stops = riders.map(\.content).filter { !$0.paneRidesCommitMotion }
        let kinds = Set(stops.map { content in content.paneCommitMotionTop.map { "\(type(of: $0))" } ?? "no top view in \(type(of: content))" })
        return kinds.isEmpty ? "each rides: true" : "each rides: false, the top view that does not ride: \(kinds.sorted().joined(separator: ", "))"
    }

    /// For a probe's note of a pane that comes: whether its content area shows a view at the commit. A key's new pane
    /// has none yet (its surface comes on a later frame) and rides on its terminal's ground.
    static func arrivalNote(of host: PaneHostView) -> String {
        host.content.paneCommitMotionTop == nil ? " comes with no content" : " comes"
    }

    /// A rect for a probe's note: its origin and size, in whole points.
    static func rectNote(_ rect: CGRect) -> String {
        "\(Int(rect.minX.rounded())) \(Int(rect.minY.rounded())) \(Int(rect.width.rounded())) \(Int(rect.height.rounded()))"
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

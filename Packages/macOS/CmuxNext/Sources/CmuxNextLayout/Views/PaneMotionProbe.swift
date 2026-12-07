import AppKit
import CmuxNextDesign

/// What a probe reads of the panes' move of `motion` while `debug.motion` records: the notes that say why an act moved
/// or showed in one frame, the rect each moving pane shows in each frame of its move, and the pictures that show.
struct PaneMotionProbe {
    typealias Change = PaneCommitMotion.Change
    typealias Act = PaneCommitMotion.Act

    let motion: PaneCommitMotion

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
        } else if motion.inFlight {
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
        MotionTrace.sample("layout.commit", Double(motion.moved.count))
        traceFrames()
    }

    /// For a probe while `debug.motion` records: one note for each frame tick of a move, with the rect that each
    /// moving pane shows in that frame (its presentation on the render server). The layout's own samples see only a
    /// pane's place after the act, which is final from the act's first frame.
    func traceFrames() {
        #if DEBUG || CMUX_BENCH_HOOKS
        var seen = Set<ObjectIdentifier>()
        let panes = motion.moved.compactMap { entry -> String? in
            guard let host = entry.layer.delegate as? PaneHostView, host.layer === entry.layer,
                  seen.insert(ObjectIdentifier(entry.layer)).inserted else { return nil }
            return "\(host.pane.rawValue) \(Self.rectNote((entry.layer.presentation() ?? entry.layer).frame))"
        }
        if !panes.isEmpty { MotionTrace.note("pane.commit.frame: " + panes.joined(separator: "; ")) }
        #endif
    }

    /// A probe's note while `debug.motion` records, for each frame tick of a move with panes over others (a zoom, an
    /// unzoom, a close): each picture of pane content that shows, as the render server shows it now, in the screen's
    /// points. `layout.pictures: PANE live|last X Y W H z Z [hole X Y W H]...; ...`. `live` is a pane's content (its
    /// last-frame giver, else its clip), `last` an unzoom's last frame; a content that is hidden under a last frame is
    /// not listed; each `hole` is where a pane under others does not show, one for each pane over it. A reader asserts
    /// that two pictures meet only inside the union of the lower one's holes: at most one picture at each point.
    func notePictures() {
        guard let screen = (motion.raised?.host ?? motion.cuts.values.first)?.superview else { return }
        var pictures: [String] = []
        for case let host as PaneHostView in screen.subviews where !host.isHidden {
            guard let layer = host.layer, let clip = host.clipView.layer, Self.shows(layer) else { continue }
            let at = Self.presented(layer).frame
            let shown = Self.presented(clip).frame.offsetBy(dx: at.minX, dy: at.minY)
            // The host clips to its bounds as the render server shows them: a growing pane draws no more than that.
            let drawn = shown.intersection(at)
            var place = " z \(Int(layer.zPosition))"
            for parts in PaneCommitMotion.maskChain(of: clip).compactMap(\.sublayers) where parts.count == 4 {
                // The parts are above, below, left and right of the hole, in the clip's coordinates less its bounds origin.
                let edge = parts.map { Self.presented($0).frame }
                let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
                place += " hole " + Self.text(hole.offsetBy(dx: shown.minX, dy: shown.minY))
            }
            let giver = host.content.paneCommitMotionLastFrameGiver
            if (giver?.layer).map({ Self.shows($0) }) ?? true {
                let live = giver.map { host.convert($0.bounds, from: $0).offsetBy(dx: at.minX, dy: at.minY) } ?? shown
                pictures.append("\(host.pane.rawValue) live \(Self.text(live.intersection(drawn)))\(place)")
            }
            if let last = motion.lastFrame, last.superview === host.clipView, let picture = last.layer, Self.shows(picture) {
                pictures.append("\(host.pane.rawValue) last \(Self.text(last.frame.offsetBy(dx: shown.minX, dy: shown.minY).intersection(drawn)))\(place)")
            }
        }
        MotionTrace.note("layout.pictures: " + pictures.joined(separator: "; "))
    }

    private static func presented(_ layer: CALayer) -> CALayer { layer.presentation() ?? layer }
    private static func shows(_ layer: CALayer) -> Bool { !layer.isHidden && presented(layer).opacity > 0.01 }
    private static func text(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "%.1f %.1f %.1f %.1f", rect.minX, rect.minY, rect.width, rect.height)
    }

    /// A camera of `screen` moves in this pass: the strip's (a new column revealed past the screen's edge) or a row
    /// column's (a new row revealed under rows that overflow). A user's scroll gesture owns the strip's camera.
    static func cameraMoves(on screen: ScreenContentView) -> Bool {
        (!screen.isUserScrolling && screen.scroll.value != screen.scroll.target) || screen.rowsMoving
    }
}

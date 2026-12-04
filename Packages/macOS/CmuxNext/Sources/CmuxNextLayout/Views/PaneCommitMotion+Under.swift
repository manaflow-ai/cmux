import AppKit
import CmuxNextDesign

/// What a probe reads of the panes under other panes while panes move (`PaneCommitMotion+Cut`): each picture that
/// shows, and each hole of a pane under others.
extension PaneCommitMotion {
    /// A probe's note while `debug.motion` records, for each frame tick of a move with panes over others (a zoom, an
    /// unzoom, a close): each picture of pane content that shows, as the render server shows it now, in the screen's
    /// points. `layout.pictures: PANE live|last X Y W H z Z [hole X Y W H]...; ...`. `live` is a pane's content (its
    /// last-frame giver, else its clip), `last` an unzoom's last frame; a content that a last frame covers is not listed;
    /// each `hole` is where a pane under others does not show, one for each pane over it. A reader asserts that two
    /// pictures meet only inside the union of the lower one's holes: at most one picture at each point.
    func notePictures() {
        guard let screen = (raised?.host ?? cuts.values.first)?.superview else { return }
        var pictures: [String] = []
        for case let host as PaneHostView in screen.subviews where !host.isHidden {
            guard let layer = host.layer, let clip = host.clipView.layer, Self.shows(layer) else { continue }
            let at = Self.presented(layer).frame
            let shown = Self.presented(clip).frame.offsetBy(dx: at.minX, dy: at.minY)
            // The host clips to its bounds as the render server shows them: a growing pane draws no more than that.
            let drawn = shown.intersection(at)
            var place = " z \(Int(layer.zPosition))"
            for parts in Self.holes(of: clip).compactMap(\.sublayers) where parts.count == 4 {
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
            if let last = lastFrame, last.superview === host.clipView, let picture = last.layer, Self.shows(picture) {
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
}

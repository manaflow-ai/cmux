import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, a new pane whose content rounds itself, beside a neighbour that still moves from an act
/// before: its clip takes the neighbour's in-flight move, so the clip's rounded mask must take it too. Before, the mask's
/// parts had only the act's own change of size: where the in-flight move made the pane wider, the content ended short
/// of the pane's drawn edge with a rounded edge; where it made the pane narrower, the mask's rounded corners were past
/// the clip's edge and the content showed square corners.
extension PaneCommitMotionTests {
    struct InFlightMask: CustomTestStringConvertible, Sendable {
        let name: String
        var testDescription: String { name }

        /// The in-flight move makes the new pane wider (`a` still grows from the close) or narrower (the column before
        /// the new one still moves to the trailing side from the close, on another spring than the new column's). Split
        /// down, the new pane grows from no height: the parts of the mask that are shorter than its clip go below no
        /// height while the clip shows.
        nonisolated static let names = ["a close, then a split: the in-flight move makes the new pane wider",
                                        "a close, then a new column: the in-flight move makes the new column narrower",
                                        "a close, then a split down: the new pane grows from no height"]
    }

    nonisolated static let inFlightMasks = InFlightMask.names.map(InFlightMask.init(name:))

    /// The layouts before, after the close, and after the act; the pane that has the focus first, and the new pane.
    static func layouts(of mask: InFlightMask) -> (before: [LayoutScreen], closed: [LayoutScreen], after: [LayoutScreen], focus: PaneID, new: PaneID) {
        guard mask.name != InFlightMask.names[1] else { return (Commit.strip([1, 2, 3]), Commit.strip([1, 3]), Commit.strip([1, 3, 4]), "p1", "p4") }
        let seam = Seam(name: Seam.names[4], across: mask.name == InFlightMask.names[0])
        let closed = seam.closed.map { Commit.screen($0) } ?? []
        return (Commit.screen(seam.trees.before), closed, Commit.screen(seam.trees.after), "a", "n")
    }

    /// At each sampled time, the outer edges of the rounded clip mask's parts are the edges of the new pane's clip: the
    /// trailing edges of the content area, of its tab strip and of a bottom strip, and the bottom edges of the area, a
    /// bottom strip and a leading list. Raw origins and sizes: a size below zero is read as it is. A part with a size below
    /// zero, in a clip that shows, is hidden by the motion's gate.
    @Test(arguments: inFlightMasks)
    func aNewPanesRoundedClipMaskKeepsToItsClipBesideANeighbourThatStillMoves(_ mask: InFlightMask) throws {
        let layouts = Self.layouts(of: mask)
        let harness = Commit.Harness(layouts.before, focused: layouts.focus, holds: false, header: Self.stripHeight) { model in
            Self.padded(.borders)(model)
            model.rowsEnabledOverride = true
        }
        defer { harness.window.closeAfterTest() }
        harness.model.newColumnWidthModeOverride = .matchCurrent
        Self.movePanes(harness)
        Commit.rest(harness)
        let screen = try #require(harness.screen)
        try #require(!layouts.closed.isEmpty, "SETUP: the case has no close")
        harness.model.apply(screens: layouts.closed)
        harness.root.syncWithModel()
        for _ in 0..<2 { _ = harness.root.advanceFrame(Self.dt) }
        try #require(Self.inFlight(screen), "SETUP: the close shows in one frame")
        // The act's commit is 2 frames after the close's: the clip, every part and the gates are read at that one instant.
        let now = Self.committed(screen, ago: 2 * Self.dt) + 2 * Self.dt

        harness.model.apply(screens: layouts.after)
        harness.model.focus(layouts.new, notify: false)
        harness.root.syncWithModel()
        _ = harness.root.advanceFrame(Self.dt)
        let host = try #require(Self.hosts(of: screen)[layouts.new], "the frame that shows the act does not show the new pane")
        let content = try #require(host.content as? Commit.Chrome, "SETUP: the new pane's content does not round itself")
        try #require(content.radius >= 0.5, "SETUP: the new pane's content rounds its area with \(content.radius)")
        let clip = try #require(host.clipView.layer, "SETUP: the new pane has no clip layer")
        let layer = try #require(host.layer)
        let acts = Set((clip.animationKeys() ?? []).compactMap(Self.act(of:)))
        try #require(acts.count >= 2, "SETUP: the new pane's clip took no in-flight move (its acts: \(acts)); the layer's: \((layer.animationKeys() ?? []).sorted())")
        let masked = try #require(clip.mask, "SETUP: the new pane's moving clip has no mask")
        try #require(masked.name == PaneCommitMotion.clipMaskName, "SETUP: the clip's mask is not the motion's: \(String(describing: masked.name))")
        let parts = try #require(masked.sublayers, "SETUP: the clip's mask has no parts")
        try #require(parts.count == 4, "SETUP: the clip's mask has \(parts.count) parts, not 4")

        // Part 0 the content area, 1 the tab strip on top, 2 a strip at the bottom, 3 a list on the leading edge.
        let trailing: Set<Int> = [0, 1, 2], bottom: Set<Int> = [0, 2, 3]
        var read = 0
        for frame in 0..<40 {
            let time = Double(frame) * Self.dt, edge = Self.drawn(clip, at: time, now: now).size
            let clipShows = edge.width > 0.5 && edge.height > 0.5 && !Self.gated(clip, at: time, now: now)
            for (index, part) in parts.enumerated() where !part.isHidden {
                let at = Self.drawn(part, at: time, now: now)
                read += 1
                if clipShows, at.size.width < -0.5 || at.size.height < -0.5 {
                    #expect(Self.gated(part, at: time, now: now), "\(time) s into the move the mask part \(index) shows at \(at), below no size, in a clip of \(edge) that shows")
                }
                if trailing.contains(index) {
                    let off = at.origin.x + at.size.width - edge.width
                    #expect(abs(off) < 0.5, "\(time) s into the move the mask part \(index)'s trailing edge is \(off) pt off the clip's (clip width \(edge.width))")
                }
                if bottom.contains(index) {
                    let off = at.origin.y + at.size.height - edge.height
                    #expect(abs(off) < 0.5, "\(time) s into the move the mask part \(index)'s bottom edge is \(off) pt off the clip's (clip height \(edge.height))")
                }
            }
        }
        #expect(read > 0, "SETUP: no part of the clip's mask shows")
    }

    /// Whether the motion's gate (a `.follow` additive step of opacity) hides `layer` `time` seconds after this turn's commit.
    static func gated(_ layer: CALayer, at time: Double, now commit: CFTimeInterval) -> Bool {
        let now = layer.convertTime(commit, from: nil)
        return (layer.animationKeys() ?? []).contains { key in
            guard key.hasSuffix(".follow"), let step = layer.animation(forKey: key) as? CAKeyframeAnimation, step.keyPath == "opacity",
                  let times = step.keyTimes, times.count == 3 else { return false }
            return time + (step.beginTime == 0 ? 0 : now - step.beginTime) < times[1].doubleValue * step.duration
        }
    }

    /// The act of a motion key `pane.commit.<serial>.<key path>`: `pane.commit.<serial>`. Nil for another key.
    static func act(of key: String) -> String? {
        let parts = key.split(separator: ".", maxSplits: 3)
        guard parts.count >= 3, parts[0] == "pane", parts[1] == "commit", Int(parts[2]) != nil else { return nil }
        return parts[0...2].joined(separator: ".")
    }
}

extension PaneCommitMotion {
    /// The name of the mask that rounded a moving clip in an earlier design of the motion. The motion now rounds a
    /// moving clip with its own corner radius and no mask (`PaneCommitMotion.roundMovingClip`), so no layer has a mask
    /// of this name: the expectation that reads it says what that design asked of the clip.
    static let clipMaskName = "pane.commit.clipMask"
}

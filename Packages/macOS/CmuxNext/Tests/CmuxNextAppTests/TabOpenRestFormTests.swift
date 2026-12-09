import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Leo 2026-11-23 (ask-3fda3b3a7e), softened: "opening a new tab in a pane with many tabs the end bit the text has a
/// weird rewritten thing and it's weird. and the animations are weird." A tab opened at the end of a crowded pane drew
/// its icon alone for a few frames, then its icon and the x where the title belongs for one frame, then its icon and
/// title. An opening tab shows its rest form from its first visible frame (icon and title, the x only when the rest
/// form has it), laid out at rest and revealed by its growing width: no part it lacks at rest, no part changing.
/// A selected new tab on a strip that scrolls to show it does not grow: it stands whole while the strip moves under
/// it (`TabOpenOnScrollingStripTests`), and the same is asked of it on every frame of that move.
///
/// Read from the layers' animations along the open (`MotionPath` and the parts' keyframes), as
/// `TabInsertFrameStabilityTests` does; no window.
@MainActor @Suite(.serialized) struct TabOpenRestFormTests {
    /// A layer's opacity at media time `time`: its model value, or what its opacity animations show then.
    static func opacity(_ layer: CALayer?, at time: CFTimeInterval) -> Float {
        guard let layer else { return 0 }
        var value = layer.opacity
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) as? CAPropertyAnimation, animation.keyPath == "opacity" else { continue }
            let begin = layer.convertTime(animation.beginTime, to: nil)
            let local = time - begin
            guard local >= 0, animation.duration > 0, local < animation.duration
                    || animation.fillMode == .forwards || animation.fillMode == .both else { continue }
            let fraction = min(1, local / animation.duration)
            if let frames = animation as? CAKeyframeAnimation, let values = frames.values as? [NSNumber] {
                let keys = frames.keyTimes?.map(\.doubleValue) ?? values.indices.map { Double($0) / Double(max(1, values.count - 1)) }
                let index = keys.lastIndex { $0 <= fraction + 1e-9 } ?? 0
                if frames.calculationMode == .discrete || index + 1 >= values.count || index + 1 >= keys.count {
                    value = values[min(index, values.count - 1)].floatValue
                } else {
                    let span = keys[index + 1] - keys[index]
                    let t = span > 0 ? (fraction - keys[index]) / span : 1
                    value = Float(Double(values[index].floatValue) * (1 - t) + Double(values[index + 1].floatValue) * t)
                }
            } else if let basic = animation as? CABasicAnimation {
                let from = (basic.fromValue as? NSNumber)?.floatValue ?? layer.opacity
                let to = (basic.toValue as? NSNumber)?.floatValue ?? layer.opacity
                value = basic.isAdditive ? value + from + (to - from) * Float(fraction) : from + (to - from) * Float(fraction)
            }
        }
        return value
    }

    /// A part's position at `time` relative to its cell (the parts ride the cell's bounds, so this is where it
    /// sits inside the tab).
    static func position(_ layer: CALayer, at time: CFTimeInterval) -> CGPoint {
        MotionPath(layer, "position", now: time).value(at: time)
    }

    enum Open: String, CaseIterable, CustomTestStringConvertible {
        /// Appended and selected in one sync (Cmd-T).
        case selectedInOneSync
        /// Appended, then selected in a second sync (select-after-insert).
        case selectedAfterInsert
        /// Appended without the selection (a background open).
        case unselected
        var testDescription: String { rawValue }
    }

    @Test(arguments: Open.allCases, ["~", "New Tab"])
    func anOpeningTabShowsItsRestFormAtEveryVisibleFrame(_ open: Open, _ title: String) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let oldOverflow = DesignSettings.shared.tabOverflow
            DesignSettings.shared.tabOverflow = .shrink
            defer { DesignSettings.shared.tabOverflow = oldOverflow }

            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(50), selected: TabID("tab0"))
            let strip = rig.strip
            rig.pane.setFrameSize(NSSize(width: 520, height: 300))
            rig.pane.layoutSubtreeIfNeeded()

            let id = TabID("new")
            rig.model.tabs.append(TabItem(id: id, title: title))
            if open == .selectedInOneSync { rig.model.selectedID = id }
            strip.sync(fromModel: true)
            if open == .selectedAfterInsert {
                rig.model.selectedID = id
                strip.sync(fromModel: true)
            }
            let cell = try #require(strip.cells[id], "the new tab has no cell")
            let begin = try #require(TabCloseMotionTests.moveBegin([cell]), "the open started no strip move")
            // The open's frames: to the end of the tab's growth, or, for a tab that stands whole on a strip that
            // scrolls to show it, to the end of the strip move it rides.
            let grows = MotionPath(cell.layer, "bounds.size", now: begin).end
            let moves = grows ?? MotionPath(cell.layer, "position", now: begin).end
            let end = try #require(moves, "the new tab neither grows nor rides a strip move")
            try #require(end - begin > 1.0 / 120, "the open did not animate")

            // The rest form: what the tab shows once the open ends, laid out at its model width.
            let rest = cell.visibility
            try #require(rest.showsTitle, "SETUP: the new tab shows no title at rest (\(cell.layer.bounds.width) pt)")
            let restIcon = cell.iconLayer.position
            let restTitle = cell.titleLayer.position

            var visible = 0
            var problems: [String] = []
            for time in MotionPath.times(from: begin, to: end, count: MotionPath.sampleCount(seconds: end - begin)) {
                let width = TabCloseMotionTests.shown(cell, at: time).width
                // A frame where any of the tab shows (its pill has begun to draw).
                guard width >= 1 else { continue }
                visible += 1
                let close = Self.opacity(cell.closeGlyphLayer, at: time)
                let titleOpacity = Self.opacity(cell.titleLayer, at: time)
                let icon = Self.opacity(cell.iconLayer, at: time)
                let at = String(format: "%.1f ms, %.1f pt", (time - begin) * 1000, width)
                if !rest.showsClose, close > 0.001 { problems.append("\(at): the x shows (opacity \(close)), which the rest form lacks") }
                if titleOpacity < 0.999 { problems.append("\(at): the title is hidden (opacity \(titleOpacity))") }
                if icon < 0.999 { problems.append("\(at): the icon is hidden (opacity \(icon))") }
                let iconAt = Self.position(cell.iconLayer, at: time)
                if abs(iconAt.x - restIcon.x) > 0.5 || abs(iconAt.y - restIcon.y) > 0.5 {
                    problems.append("\(at): the icon sits at \(iconAt), not its rest \(restIcon)")
                }
                let titleAt = Self.position(cell.titleLayer, at: time)
                if abs(titleAt.x - restTitle.x) > 0.5 || abs(titleAt.y - restTitle.y) > 0.5 {
                    problems.append("\(at): the title sits at \(titleAt), not its rest \(restTitle)")
                }
            }
            #expect(visible > 2, "SETUP: the open shows only \(visible) frames")
            let report = problems.prefix(12).joined(separator: "\n")
            let summary = "\(open.rawValue) \"\(title)\", rest \(rest), \(problems.count) of \(visible) frames off:\n\(report)"
            #expect(problems.isEmpty, Comment(rawValue: summary))
        }
    }
}

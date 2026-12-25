#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-19, on the compose panel: "See how the rows bounce and separate from their icons
/// unappealingly." Opening or closing Open Recent moved each row's words on one curve and its icon on
/// another, so for several frames a row's title sat far from its icon (145 pt apart on the fourth
/// frame, read from the drawn layers), and the rows overshot where they stop. A row that opens or
/// closes in place now moves the rows around it as rigid units, icon and words together, on one curve
/// with no overshoot, and the choices are uncovered by the rows sliding off them, not drawn under them.
///
/// It reads what SwiftUI draws: each frame, every icon layer (a symbol, the agent mark, a folder) and
/// the title layer drawn after it in the same row, in the window's coordinates.
@MainActor @Suite(.serialized) struct WorkspaceComposeDisclosureMotionTests {
    /// One row as drawn: its icon's vertical middle and its title's top. A top-level row (an option,
    /// on its tile) or a choice under an open row (no tile).
    struct Row {
        var icon: CGFloat
        var title: CGFloat
        var onTile: Bool
        /// The title's words as they show: the part no clip cuts away, and how opaque they are.
        var words: CGRect = .null
        var alpha: Float = 1
        var gap: CGFloat { title - icon }
    }

    private func frame(_ host: UIViewController) {
        RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        host.view.layoutIfNeeded()
        CATransaction.flush()
    }

    private static func kind(_ layer: CALayer) -> String { String(describing: type(of: layer)) }

    private static func isIcon(_ layer: CALayer) -> Bool {
        ["ImageLayer", "RBDrawingLayer", "ColorShapeLayer"].contains(kind(layer))
    }

    /// Every row the window draws, top first: each row's leading icon paired with the first text layer
    /// drawn after it, to its right, among the same layer's sublayers (the row's title). Layers are
    /// read by kind and order, not kept by identity: SwiftUI makes new ones as rows move.
    private func rows(_ window: UIWindow) -> [Row] {
        var found: [Row] = []
        let root = window.layer.presentation() ?? window.layer
        func drawn(_ layer: CALayer) -> CGRect {
            let shown = layer.presentation() ?? layer
            return shown.convert(shown.bounds, to: root)
        }
        // What a layer's clips leave of the window: each clipping layer's bounds, each mask's shape.
        func clip(_ layer: CALayer, _ outer: CGRect) -> CGRect {
            let shown = layer.presentation() ?? layer
            var visible = outer
            if shown.masksToBounds { visible = visible.intersection(drawn(layer)) }
            if let mask = shown.mask {
                let face = mask.presentation() ?? mask
                var area = face.bounds
                if let shape = face as? CAShapeLayer, let path = shape.path { area = path.boundingBoxOfPath }
                visible = visible.intersection(face.convert(area, to: root))
            }
            return visible
        }
        func walk(_ layer: CALayer, _ outer: CGRect, _ outerAlpha: Float) {
            let visible = clip(layer, outer)
            let alpha = outerAlpha * (layer.presentation() ?? layer).opacity
            let subs = layer.sublayers ?? []
            var icon: (frame: CGRect, onTile: Bool)?
            for (index, sub) in subs.enumerated() {
                if Self.isIcon(sub) {
                    let rect = drawn(sub)
                    // The tile is the plain layer drawn just before an option's icon.
                    let tile = index > 0 ? drawn(subs[index - 1]) : .null
                    let onTile = Self.kind(subs[index - 1 < 0 ? 0 : index - 1]) == "CALayer"
                        && abs(tile.width - tile.height) < 2 && tile.width > 20 && tile.contains(CGPoint(x: rect.midX, y: rect.midY))
                    // Only a row's leading icon: the chevron and the pill's icons sit further right.
                    icon = rect.minX < 80 && rect.width > 0 ? (rect, onTile) : nil
                } else if Self.kind(sub) == "CGDrawingLayer", let current = icon {
                    let rect = drawn(sub)
                    if rect.minX > current.frame.maxX {
                        let shown = sub.presentation() ?? sub
                        found.append(Row(icon: current.frame.midY, title: rect.minY, onTile: current.onTile,
                                         words: clip(sub, visible).intersection(rect), alpha: alpha * shown.opacity))
                        icon = nil
                    }
                }
                walk(sub, visible, alpha)
            }
        }
        walk(window.layer, .infinite, 1)
        return found.sorted { $0.icon < $1.icon }
    }

    /// One open or close of Open Recent: every frame after the tap, and the rows at rest.
    struct Motion {
        var frames: [[Row]] = []
        var rest: [Row] = []
    }

    private func play(_ host: UIViewController, _ window: UIWindow) -> Motion {
        var motion = Motion()
        WorkspaceComposeDemo.post(.toggleRecent)
        for _ in 0 ..< 45 {
            frame(host)
            motion.frames.append(rows(window))
        }
        for _ in 0 ..< 30 { frame(host) }
        motion.rest = rows(window)
        return motion
    }

    /// On iOS 27, where it reads the layers: iOS 26 draws an option's tile into its row's layer, not as
    /// a layer of its own, so the options cannot be told from the choices there (one found of six). The
    /// iOS 26.5 recordings of `WorkspaceComposeOpenRecentUITests` show its motion.
    @Test(.enabled(if: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27,
                   "reads iOS 27's drawn layers: iOS 26 flattens an option's tile into its row"))
    func rowsMoveAsOneWithTheirIconsAndNeverOvershoot() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let mac = MacDevice(id: "studio", name: "Studio", isOnline: true)
        // As many folders as the report's Mac: Open Recent runs past the panel's tallest and scrolls.
        let recents = ["~/artifacts", "~", "~/Development/cmuxterm-hq", "~/Documents", "~/Development", "~/code/web"]
        let button = WorkspaceComposeButton(
            creator: creator, target: mac, showsMacPicker: false, sameNames: MacNameDisambiguation([mac]),
            recents: recents, tap: nil, options: WorkspaceCreationOptions(directories: true, agents: ["claude"], browser: true),
            macs: [mac], canNewGroup: true, newGroup: {}
        ) { _, _ in }
        let host = UIHostingController(rootView: button)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0 ..< 5 { frame(host) }
        WorkspaceComposeDemo.post(.open)
        for _ in 0 ..< 60 { frame(host) }
        // Open and close it once first: rows that never moved can be drawn flattened into one layer,
        // and the rows at rest after a move are where the next move starts.
        _ = play(host, window)
        var last = play(host, window).rest

        for step in ["opening", "closing"] {
            let motion = play(host, window)
            let before = last.filter(\.onTile), rest = motion.rest.filter(\.onTile)
            // The options on their tiles, the same six before and after: the rows that slide.
            try #require(before.count >= 5 && before.count == rest.count,
                         "\(step): \(before.count) options drawn before, \(rest.count) after")
            // Where a row's title sits beside its icon at rest: one place for an option, one for a choice.
            let gaps = motion.rest.map(\.gap) + last.map(\.gap)
            var worstGap = (gap: CGFloat(0), frame: 0), worstOvershoot = (by: CGFloat(0), frame: 0)
            // The most options drawn between their two places in one frame. Any frame: on a slow host the third
            // one can come before the slide starts or after it ends, and rows that jump are never between.
            var moved = 0, sampled = 0
            var crossed: (area: CGFloat, frame: Int) = (0, 0)
            for (index, rows) in motion.frames.enumerated() {
                // No row drawn through another's words: no two titles that show overlap.
                let shown = rows.filter { $0.alpha > 0.2 && !$0.words.isNull && $0.words.height > 1 }
                for (n, row) in shown.enumerated() {
                    for other in shown[(n + 1)...] {
                        let both = row.words.intersection(other.words)
                        if !both.isNull, both.height > 1, both.width * both.height > crossed.area {
                            crossed = (both.width * both.height, index)
                        }
                    }
                }
                // Icon and words together: every row's title keeps its place beside its icon.
                for row in rows {
                    let apart = gaps.map { abs(row.gap - $0) }.min() ?? 0
                    if apart > worstGap.gap { worstGap = (apart, index) }
                }
                // No overshoot: each option stays between where it started and where it stops.
                let options = rows.filter(\.onTile)
                guard options.count == rest.count else { continue }
                sampled += 1
                var sliding = 0
                for (n, row) in options.enumerated() {
                    let from = before[n].icon, to = rest[n].icon
                    if abs(to - from) > 4, abs(row.icon - from) > 1, abs(row.icon - to) > 1 { sliding += 1 }
                    let past = max(min(from, to) - row.icon, row.icon - max(from, to), 0)
                    if past > worstOvershoot.by { worstOvershoot = (past, index) }
                }
                moved = max(moved, sliding)
            }
            #expect(sampled >= 30, "\(step): the options were drawn whole in only \(sampled) of 45 frames")
            #expect(moved >= 2, "\(step): at most \(moved) options were mid-move in one frame; the rows should slide")
            #expect(worstGap.gap <= 1.5,
                    "\(step): a row's title was drawn \(worstGap.gap) pt away from its place beside its icon (frame \(worstGap.frame))")
            // Opening, the choices are uncovered by the rows sliding off them: no words cross. Closing,
            // they fade out in 80 ms as the rows slide up over them, so for about three frames a fading
            // title sits under a row (324 pt² at most, read on iOS 27.2); clipping them on the rows'
            // curve instead kept them drawn for the whole move and the rows stopped sliding.
            let crossLimit: CGFloat = step == "opening" ? 0 : 400
            #expect(crossed.area <= crossLimit,
                    "\(step): two rows' titles were drawn over each other, \(crossed.area) pt² (frame \(crossed.frame))")
            #expect(worstOvershoot.by <= 1,
                    "\(step): an option went \(worstOvershoot.by) pt past where it stops (frame \(worstOvershoot.frame))")
            last = motion.rest
        }
    }
}
#endif

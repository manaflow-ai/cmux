@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
#if canImport(QuartzCore)
import QuartzCore
#endif
import Testing

/// Core Animation parity (`ListMotion.additive`): the closed-form spring is `CASpringAnimation`'s, additive terms sum as
/// a layer's additive animations do, a new row grows from its run's top, a removed one closes to its run's top, and a
/// fold's band clips the rows it hides and shows. Off by default: the phone's motion is unchanged.
@Suite struct ListTrackTests {
    static let move = ListSpring.critical(0.15)

    @Test func theClosedFormIsTheCriticallyDampedSpring() {
        for spring in [Self.move, ListSpring.critical(0.1)] {
            let omega = 2 * .pi / spring.response
            for step in 0...120 {
                let t = Double(step) / 480
                // Within rounding: with the constants as Core Animation holds them, zeta lands a bit either side of 1.
                #expect(abs(spring.progress(at: t) - (1 - (1 + omega * t) * exp(-omega * t))) < 1e-7)
            }
            // The settling time leaves 0.2% of the travel: CASpringAnimation's duration in the sidebar.
            let end = spring.settlingTime(within: 0.002)
            #expect(abs(1 - spring.progress(at: end) - 0.002) < 1e-6)
        }
        // Under- and over-damped springs reach their target.
        for spring in [ListSpring(response: 0.3, dampingFraction: 0.86), ListSpring(response: 0.2, dampingFraction: 1.2)] {
            #expect(abs(spring.progress(at: spring.settlingTime(within: 0.002) * 2) - 1) < 0.01)
            #expect(spring.progress(at: 0) == 0)
        }
    }

    /// A `CASpringAnimation` sampled on a frozen layer clock, against a track on the same spring from the same begin.
    @Test func theClosedFormMatchesASampledCASpringAnimation() {
        #if canImport(QuartzCore)
        for spring in [Self.move, ListSpring.critical(0.1), ListSpring(response: 0.3, dampingFraction: 0.86)] {
            let layer = CALayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.speed = 0
            layer.timeOffset = 10
            layer.opacity = 1
            let omega = 2 * .pi / spring.response
            let animation = CASpringAnimation(keyPath: "opacity")
            animation.mass = 1
            animation.stiffness = omega * omega
            animation.damping = 2 * spring.dampingFraction * omega
            animation.fromValue = 0
            animation.toValue = 1
            animation.duration = spring.settlingTime(within: 0.002)
            animation.beginTime = 10
            animation.fillMode = .backwards
            layer.add(animation, forKey: "spring")
            CATransaction.commit()
            CATransaction.flush()
            var track = ListTrack(1)
            track.restart(from: 0, to: 1, curve: .spring(spring), begin: 10, settle: 0.002)
            var worst = 0.0, sampled = 0
            for step in 0...48 {
                let t = Double(step) / 120
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.timeOffset = 10 + t
                CATransaction.commit()
                CATransaction.flush()
                guard let shown = layer.presentation()?.opacity else { continue }
                sampled += 1
                worst = max(worst, abs(Double(shown) - track.value(at: 10 + t)))
            }
            print("LISTTRACKCA response=\(spring.response) damping=\(spring.dampingFraction) sampled=\(sampled) worst=\(worst)")
            if sampled > 0 { #expect(worst < 1e-3, "CASpringAnimation and the closed form differ by \(worst)") }
        }
        #endif
    }

    @Test func additiveTermsSumAndARetargetIsContinuous() {
        let curve = ListCurve.spring(Self.move)
        var track = ListTrack(0)
        track.add(to: 100, curve: curve, begin: 1, settle: 0.002)
        // Before its begin a term holds its whole jump (fill backwards): the old value.
        #expect(track.value(at: 0.5) == 0)
        let mid = track.value(at: 1.05)
        #expect(mid > 0 && mid < 100)
        track.add(to: 40, curve: curve, begin: 1.05, settle: 0.002)
        #expect(abs(track.value(at: 1.05) - mid) < 1e-9)
        let end = Self.move.settlingTime(within: 0.002)
        for step in 0...60 {
            let t = 1.05 + Double(step) / 240
            func left(_ begin: Double) -> Double { t - begin >= end ? 0 : 1 - Self.move.progress(at: t - begin) }
            let expected = 40 - 100 * left(1) + 60 * left(1.05)
            #expect(abs(track.value(at: t) - expected) < 1e-9)
        }
        let live = track.prune(at: 2) // mutating: outside the macro, which takes its subject immutably
        #expect(!live)
        #expect(track.value(at: 2) == 40)

        // A restart replaces the terms: a non-additive animation from the value drawn.
        var fade = ListTrack(1)
        fade.add(to: 0.2, curve: curve, begin: 0, settle: 0.002)
        let drawn = fade.value(at: 0.03)
        fade.restart(from: drawn, to: 0, curve: .timing(duration: 0.08, .easeOut), begin: 0.03, settle: 0.002)
        #expect(fade.terms.count == 1)
        #expect(abs(fade.value(at: 0.03) - drawn) < 1e-12)
        #expect(fade.value(at: 0.11) == 0)
    }

    // MARK: Engine

    @MainActor static func engine(_ snapshot: ListSnapshot) -> ListLayoutEngine {
        var motion = ListMotion()
        let spring = ListCurve.spring(move)
        (motion.move, motion.insert, motion.remove) = (spring, spring, spring)
        (motion.insertOffset, motion.removeOffset) = (0, 0)
        (motion.additive, motion.insertGrows, motion.removeShrinks) = (true, true, true)
        let engine = ListLayoutEngine(presenter: ListDragTests.FixedPresenter(), motion: motion)
        engine.backgroundLayout = false
        engine.setViewport(width: 200, height: 1_000, scale: 2)
        engine.apply(snapshot, animated: false)
        _ = engine.frame(at: 1)
        return engine
    }

    static func loose(_ ids: [String]) -> ListSnapshot {
        ListSnapshot(sections: [ListSection(id: "s", rows: ids.map { ListRow(id: $0, content: $0) })])
    }

    static func left(_ t: Double) -> Double { t >= move.settlingTime(within: 0.002) ? 0 : 1 - move.progress(at: t) }

    @MainActor @Test func newRowsGrowFromTheirRunsTopAndRowsBelowMoveWithThem() throws {
        let engine = Self.engine(Self.loose(["a", "b", "c", "d"]))
        // 40 pt rows: n1 and n2 open at 80 and 120 as one run; c moves from 80 to 160.
        engine.apply(Self.loose(["a", "b", "n1", "n2", "c", "d"]), animated: true, options: ListApplyOptions(begin: 2))
        for step in 0...36 {
            let t = Double(step) / 120
            let frame = engine.frame(at: 2 + t)
            let left = Self.left(t)
            let n2 = try #require(frame.rows.first { $0.id == "n2" })
            let c = try #require(frame.rows.first { $0.id == "c" })
            #expect(abs(Double(n2.origin.y) - (120 - 40 * left)) < 1e-6)
            #expect(abs(Double(c.origin.y) - (160 - 80 * left)) < 1e-6)
            #expect(abs(Double(n2.opacity) - (1 - left)) < 1e-6)
            if left > 0 {
                let clip = try #require(n2.clip, "a growing row has no clip at \(t)")
                #expect(abs(Double(clip.minY) - Double(n2.origin.y)) < 1e-6)
                #expect(abs(Double(clip.height) - 40 * (1 - left)) < 1e-6)
            } else {
                #expect(n2.clip == nil)
            }
        }
        #expect(!engine.hasMotion)
    }

    @MainActor @Test func removedRowsCloseToTheirRunsTop() throws {
        let engine = Self.engine(Self.loose(["a", "b", "c", "d"]))
        engine.apply(Self.loose(["a", "d"]), animated: true, options: ListApplyOptions(begin: 2))
        for step in 0...30 {
            let t = Double(step) / 120
            let frame = engine.frame(at: 2 + t)
            let left = Self.left(t)
            let d = try #require(frame.rows.first { $0.id == "d" && $0.index != nil })
            #expect(abs(Double(d.origin.y) - (40 + 80 * left)) < 1e-6)
            guard left > 0 else { continue }
            let c = try #require(frame.rows.first { $0.id == "c" && $0.index == nil }, "c's ghost is gone at \(t)")
            #expect(abs(Double(c.origin.y) - (40 + 40 * left)) < 1e-6)
            #expect(abs(Double(c.clip?.height ?? -1) - 40 * left) < 1e-6)
            #expect(abs(Double(c.opacity) - left) < 1e-6)
        }
    }

    static func groups(collapsed: Bool) -> ListSnapshot {
        func row(_ id: String) -> ListRow { ListRow(id: id, content: id) }
        return ListSnapshot(sections: [
            ListSection(id: "A", header: ListRow(id: "hA", kind: 1, content: "A"), rows: ["a0", "a1", "a2"].map(row),
                        isCollapsed: collapsed),
            ListSection(id: "B", header: ListRow(id: "hB", kind: 1, content: "B"), rows: ["b0"].map(row)),
        ])
    }

    @MainActor @Test func aFoldsBandClipsItsRowsUnderTheHeader() throws {
        let engine = Self.engine(Self.groups(collapsed: false))
        let fadeOut = ListCurve.timing(duration: 0.08, .easeOut)
        // Collapse: a0...a2 (40...160) stay, fade on the short fade, and are clipped to a band from the header's bottom
        // that closes on the spring; hB rises with its edge.
        let collapse = ListFold(headerID: "hA", collapsing: true, slotHeight: 120, top: 40, memberFade: fadeOut)
        engine.apply(Self.groups(collapsed: true), animated: true, options: ListApplyOptions(begin: 2, fold: collapse))
        for step in 0...30 {
            let t = Double(step) / 120
            let frame = engine.frame(at: 2 + t)
            let left = Self.left(t)
            let hB = try #require(frame.rows.first { $0.id == "hB" })
            #expect(abs(Double(hB.origin.y) - (40 + 120 * left)) < 1e-6)
            let fade = 1 - ListBezier.easeOut.value(at: t / 0.08)
            guard t < 0.08 else { continue }
            let a1 = try #require(frame.rows.first { $0.id == "a1" && $0.index == nil }, "a1 is not drawn at \(t)")
            #expect(a1.origin.y == 80)
            #expect(abs(Double(a1.opacity) - fade) < 1e-6)
            let band = try #require(a1.clip)
            #expect(band.minY == 40)
            #expect(abs(Double(band.height) - 120 * left) < 1e-6)
        }
        _ = engine.frame(at: 3)
        #expect(!engine.hasMotion)

        // Open: a0...a2 stand at their places under a band opening from 0, fading in on the spring.
        let open = ListFold(headerID: "hA", collapsing: false, slotHeight: 120, top: 40, memberFade: .spring(Self.move))
        engine.apply(Self.groups(collapsed: false), animated: true, options: ListApplyOptions(begin: 4, fold: open))
        for step in 0...30 {
            let t = Double(step) / 120
            let frame = engine.frame(at: 4 + t)
            let left = Self.left(t)
            let a2 = try #require(frame.rows.first { $0.id == "a2" })
            #expect(a2.origin.y == 120)
            #expect(abs(Double(a2.opacity) - (1 - left)) < 1e-6)
            if left > 0 {
                let band = try #require(a2.clip)
                #expect(band.minY == 40 && abs(Double(band.height) - 120 * (1 - left)) < 1e-6)
            }
            let hB = try #require(frame.rows.first { $0.id == "hB" })
            #expect(abs(Double(hB.origin.y) - (160 - 120 * left)) < 1e-6)
        }
    }

    @MainActor @Test func motionIsUnchangedWithoutTheCoreAnimationOptions() {
        let motion = ListMotion.default
        #expect(!motion.additive && !motion.closedForm && !motion.insertGrows && !motion.removeShrinks && motion.travel == nil)
        var value = ListAnimatedValue(0)
        value.animate(to: 100, curve: .spring(.smooth), now: 0)
        value.step(to: 0.05)
        // Stepped, with velocity: the phone's springs.
        #expect(value.velocity > 0)
    }
}

@testable import CmuxMetalListCore
import CoreGraphics
import Foundation
import Testing

/// A host's per-part transitions (`ListMotion.primitiveCurves`, `appearScales`, `crossfades`): the phone's
/// Workspaces rows animate their parts as SwiftUI did in the UICollectionView list (a pin glyph scaling in from 0.6, a
/// status mark on a quicker curve, a status line cross-fading).
@Suite struct ListPrimitiveTransitionTests {
    private func rows(_ engine: ListLayoutEngine) -> [ListRow] {
        engine.frame(at: 1).rows.compactMap(\.row).filter { $0.kind == ListFixture.RowKind.workspace }
    }

    private func workspace(_ row: ListRow) -> ListFixture.Workspace? { row.content(as: ListFixture.Workspace.self) }

    @MainActor @Test func aPartThatAppearsScalesInAndOneThatGoesScalesOut() throws {
        var fixture = ListFixture.make(count: 50)
        var motion = ListMotion.default
        motion.appearScales = [ListTag("unread"): 0.6]
        let engine = makeEngine(fixture, motion: motion, height: 2_000)
        let quiet = try #require(rows(engine).first { workspace($0)?.unread == 0 })
        fixture.apply([.unread(id: quiet.id, 3)])
        engine.apply(fixture.snapshot(), animated: true)
        let coming = try #require(engine.frame(at: 1.03).rows.first { $0.id == quiet.id }?.overrides[ListTag("unread")])
        #expect(coming.scale > 0.6 && coming.scale < 1, "the badge scales in from 0.6")
        #expect(coming.opacity < 1)
        var time = 1.03
        while engine.hasMotion, time < 4 { time += 1.0 / 120; _ = engine.frame(at: time) }
        #expect(engine.lastFrame.rows.first { $0.id == quiet.id }?.overrides[ListTag("unread")] == nil)

        fixture.apply([.unread(id: quiet.id, 0)])
        engine.apply(fixture.snapshot(), animated: true)
        let going = try #require(engine.frame(at: time + 0.03).rows.first { $0.id == quiet.id }?.fadingOut.first)
        #expect(going.scale < 1 && going.scale > 0.6, "the badge scales out toward 0.6 as it fades")
    }

    /// A change applied without animation (a publication from elsewhere): the parts the host's `partMotion` names
    /// animate on their curves, the rest show at once, and under Reduce Motion nothing animates (a cell's
    /// `.animation(_:value:)`, which runs with no transaction, unless Reduce Motion).
    @MainActor @Test func anUnanimatedChangeMovesOnlyThePartsTheHostNames() throws {
        for reduced in [false, true] {
            var fixture = ListFixture.make(count: 50)
            var motion = ListMotion.default
            motion.reduced = reduced
            let engine = makeEngine(fixture, motion: motion, height: 2_000)
            var asked = 0
            engine.partMotion = { _, _ in
                asked += 1
                return [ListTag("unread"): .spring(.critical(0.5))]
            }
            let quiet = try #require(rows(engine).first { workspace($0)?.unread == 0 })
            fixture.apply([.unread(id: quiet.id, 3)])
            engine.apply(fixture.snapshot(), animated: false)
            let row = try #require(engine.frame(at: 1.03).rows.first { $0.id == quiet.id })
            if reduced {
                #expect(asked == 0)
                #expect(row.overrides[ListTag("unread")] == nil, "Reduce Motion: at once")
            } else {
                #expect(asked >= 1)
                let coming = try #require(row.overrides[ListTag("unread")])
                #expect(coming.opacity < 1, "the named part fades in, with no transaction")
            }
            // A part the host does not name shows at once.
            engine.partMotion = { _, _ in [:] }
            fixture.apply([.unread(id: quiet.id, 0)])
            engine.apply(fixture.snapshot(), animated: false)
            var time = 1.03
            while engine.hasMotion, time < 4 { time += 1.0 / 120; _ = engine.frame(at: time) }
            fixture.apply([.unread(id: quiet.id, 5)])
            engine.apply(fixture.snapshot(), animated: false)
            #expect(engine.frame(at: time + 0.03).rows.first { $0.id == quiet.id }?.overrides[ListTag("unread")] == nil)
        }
    }

    @MainActor @Test func aPartTakesItsOwnCurve() throws {
        var fixture = ListFixture.make(count: 50)
        var motion = ListMotion.default
        motion.primitiveCurves = [ListTag("unread"): .none]
        let engine = makeEngine(fixture, motion: motion, height: 2_000)
        let quiet = try #require(rows(engine).first { workspace($0)?.unread == 0 })
        fixture.apply([.unread(id: quiet.id, 3)])
        engine.apply(fixture.snapshot(), animated: true)
        let row = try #require(engine.frame(at: 1.03).rows.first { $0.id == quiet.id })
        #expect(row.overrides[ListTag("unread")] == nil, "a part whose curve is none shows at once")
    }

    /// A press fill shows at once under the finger and fades after the release (SwiftUI's button style on the phone's
    /// group headers): an `instantAppears` part takes no fade in, and still fades out on its curve.
    @MainActor @Test func anInstantPartShowsAtOnceAndFadesOut() throws {
        var fixture = ListFixture.make(count: 50)
        var motion = ListMotion.default
        motion.instantAppears = [ListTag("unread")]
        motion.primitiveCurves = [ListTag("unread"): .spring(.critical(0.5))]
        let engine = makeEngine(fixture, motion: motion, height: 2_000)
        let quiet = try #require(rows(engine).first { workspace($0)?.unread == 0 })
        fixture.apply([.unread(id: quiet.id, 3)])
        engine.apply(fixture.snapshot(), animated: true)
        let shown = try #require(engine.frame(at: 1.03).rows.first { $0.id == quiet.id })
        #expect(shown.overrides[ListTag("unread")] == nil, "it shows whole in the first frame")

        fixture.apply([.unread(id: quiet.id, 0)])
        engine.apply(fixture.snapshot(), animated: true)
        let going = try #require(engine.frame(at: 1.13).rows.first { $0.id == quiet.id }?.fadingOut.first)
        #expect(going.opacity > 0.3 && going.opacity < 0.9, "a tenth of a second into its 0.5 s fade: \(going.opacity)")
    }

    @MainActor @Test func aPartWhoseContentChangesCrossFades() throws {
        for crossfades in [false, true] {
            var fixture = ListFixture.make(count: 50)
            var motion = ListMotion.default
            if crossfades { motion.crossfades = [ListTag("status")] }
            let engine = makeEngine(fixture, motion: motion, height: 2_000)
            let waiting = try #require(rows(engine).first { workspace($0)?.status == .needsYou })
            // Needs You's dot becomes Done's check: another part in the same place.
            fixture.apply([.status(id: waiting.id, .done)])
            engine.apply(fixture.snapshot(), animated: true)
            let row = try #require(engine.frame(at: 1.03).rows.first { $0.id == waiting.id })
            if crossfades {
                #expect(row.fadingOut.count == 1, "the dot fades out where it was")
                #expect((row.overrides[ListTag("status")]?.opacity ?? 1) < 1, "the check fades in")
            } else {
                #expect(row.fadingOut.isEmpty, "without a cross-fade the part changes in place")
            }
        }
    }
}

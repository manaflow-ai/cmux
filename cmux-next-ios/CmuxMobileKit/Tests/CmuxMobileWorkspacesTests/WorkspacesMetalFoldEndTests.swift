#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import QuartzCore
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A fold's and an unfold's last animated frame is the settled list, to the point: no row jumps, comes or goes as the
/// motion ends. The parity run at fd79f5a4 (fin23) flagged rows between their places in the collapse clip's Metal
/// recording; this steps the engine at 60 Hz through each fold and unfold the clip makes, with the list at its top
/// and scrolled so the group's header sits mid-screen and just above the top (where the reading anchor keeps a row).
@MainActor
@Suite(.serialized) struct WorkspacesMetalFoldEndTests {
    typealias Fold = WorkspacesMetalFoldModelTests

    struct Placed: Equatable {
        var y: CGFloat
        var opacity: CGFloat
    }

    /// The rows a frame shows, by id: their top in the viewport and their opacity.
    static func placed(_ frame: ListFrame) -> [String: Placed] {
        var out: [String: Placed] = [:]
        for row in frame.rows where row.index != nil && row.opacity > 0.01 {
            out[row.id] = Placed(y: row.frame.minY, opacity: row.opacity)
        }
        return out
    }

    /// The frames of `engine`'s motion stepped at 60 Hz from now, then one long after it (settled).
    static func stepped(_ engine: ListLayoutEngine) -> (moving: [ListFrame], settled: ListFrame) {
        var time = max(engine.now, CACurrentMediaTime())
        var moving: [ListFrame] = []
        for _ in 0..<240 where engine.hasMotion {
            time += 1.0 / 60
            moving.append(engine.frame(at: time))
        }
        return (moving, engine.frame(at: time + 2))
    }

    /// The largest move of any row from the last moving frame to the settled one, and the rows that come or go then.
    static func snap(_ moving: [ListFrame], _ settled: ListFrame) -> (moved: CGFloat, came: [String], went: [String]) {
        guard let last = moving.last else { return (0, [], []) }
        let before = placed(last), after = placed(settled)
        var moved: CGFloat = 0
        for (id, place) in after {
            if let was = before[id] { moved = max(moved, abs(was.y - place.y)) }
        }
        let came = after.filter { before[$0.key] == nil && $0.value.opacity > 0.1 }.map(\.key).sorted()
        let went = before.filter { after[$0.key] == nil && $0.value.opacity > 0.1 }.map(\.key).sorted()
        return (moved, came, went)
    }

    @Test func aFoldAndAnUnfoldEndOnTheSettledList() throws {
        try Fold.withMetalList {
            let now = Date()
            let store = AppStore.mock(now: now)
            store.workspaces = Fold.rows(80, now: now)
            let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
            let host = Fold.Host(store: store, creator: creator)
            defer { host.close() }
            let controller = try #require(WorkspacesMetalEditTests.controller())
            for _ in 0..<3 { Fold.Host.settle() }
            let list = try #require(controller.list)
            let engine = list.engine

            @MainActor func header(_ group: String) -> String? {
                controller.items.first { _, item in
                    if case let .group(model) = item { return model.group.id == group }
                    return false
                }?.key
            }
            @MainActor func toggle(_ group: String, _ where: String) throws {
                let ws = try #require(store.workspaces.first { $0.group?.id == group })
                let folded = try #require(ws.group).isCollapsed
                creator.setGroupCollapsed(try #require(ws.group), on: Fold.macID, !folded)
                Fold.Host.settle()
                let step = "\(folded ? "unfold" : "fold") \(group), \(`where`)"
                // A fold whose header sits above the top changes no row on screen in motion: nothing to step.
                guard engine.hasMotion else {
                    #expect(`where` != "at the top", "\(step): animated")
                    return
                }
                let (moving, settled) = Self.stepped(engine)
                let (moved, came, went) = Self.snap(moving, settled)
                #expect(moved <= 1, "\(step): rows jump \(moved) pt as the motion ends (\(moving.count) frames)")
                #expect(came.isEmpty, "\(step): rows show only once settled: \(came.prefix(4))")
                #expect(went.isEmpty, "\(step): rows go only once settled: \(went.prefix(4))")
            }

            // At the top.
            engine.setOffset(0)
            try toggle("g0", "at the top")
            try toggle("g0", "at the top")
            // The second group's header mid-screen, then just above the top.
            for (offsetFromHeader, label) in [(-300.0, "header mid-screen"), (20.0, "header just above the top")] {
                for _ in 0..<2 { Fold.Host.settle() }
                let id = try #require(header("g1"))
                let index = try #require(engine.index(of: id))
                let top = try #require(engine.slotFrame(index)).minY
                engine.setOffset(max(0, Double(top) + offsetFromHeader))
                _ = engine.frame(at: max(engine.now, CACurrentMediaTime()))
                try toggle("g1", label)
                try toggle("g1", label)
            }
        }
    }
}
#endif

import AppKit
@testable import CmuxNextSidebar
import Testing

/// A row with no template takes the least recently drawn view of its class whose row is off screen, asking `free` (a
/// row's frame against the reach) only until one is.
///
/// Regression: every view of the class was asked `free` for each row drawn, through a filtered copy of all the views,
/// and each answer built the list's row geometry from the design's values (n5000 over-list fling on cmux19 under
/// `sample`: 1,120 samples in the lookup, main thread CPU p95 old 13.3 ms, Metal 44.1).
@MainActor
struct SidebarMetalTemplateLookupTests {
    static func key(_ index: Int) -> SidebarRowKey { .workspace(WorkspaceID("w\(index)")) }

    /// Templates holding `count` views of one class, drawn in key order (`w0` least recently).
    static func held(_ count: Int) -> (SidebarMetalTemplates, SidebarRowView.Type, [SidebarRowView]) {
        let templates = SidebarMetalTemplates()
        let rowClass = SidebarRowViewPool.rowClass(for: key(0))
        var made: [SidebarRowView] = []
        for index in 0..<count {
            _ = templates.view(for: key(index), of: rowClass, free: { _ in false }, make: {
                let view = rowClass.init(key: key(index))
                made.append(view)
                return view
            }, retake: { _ in })
        }
        return (templates, rowClass, made)
    }

    @Test func aRowTakesTheOldestFreeViewAskingOnce() {
        let (templates, rowClass, made) = Self.held(40)
        var asked = 0
        var retook: SidebarRowView?
        let view = templates.view(for: Self.key(100), of: rowClass, free: { _ in
            asked += 1
            return true
        }, make: { rowClass.init(key: Self.key(100)) }, retake: { retook = $0 })
        #expect(asked == 1, "the lookup asked \(asked) views whether their rows were off screen")
        #expect(view === made[0], "the row did not take the least recently drawn view")
        #expect(retook === view && templates.retaken == 1 && templates.made == 40)
    }

    @Test func aRowSkipsTheOldestViewWhileItsRowShows() {
        let (templates, rowClass, made) = Self.held(40)
        var asked = 0
        let view = templates.view(for: Self.key(100), of: rowClass, free: { key in
            asked += 1
            return key != Self.key(0)
        }, make: { rowClass.init(key: Self.key(100)) }, retake: { _ in })
        #expect(asked == 2, "the lookup asked \(asked) views whether their rows were off screen")
        #expect(view === made[1], "the row did not take the least recently drawn view whose row is off screen")
    }
}

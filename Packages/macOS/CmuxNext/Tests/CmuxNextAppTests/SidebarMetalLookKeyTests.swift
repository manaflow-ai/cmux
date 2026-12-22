import CmuxMetalListCore
import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// The Metal list's kept drawings (`SidebarMetalLooks`) are found by the look itself, never by a hash of it.
///
/// Regression: the looks were kept by `Hasher.finalize()` of everything a row's drawing reads, an `Int`: two looks
/// whose hashes met (two rows, or one row in two states) replayed one drawing in the other's slot.
@MainActor @Suite struct SidebarMetalLookKeyTests {
    /// A look whose hash is the same for every value: only equality tells two apart.
    private struct Colliding: Hashable {
        var name: String
        func hash(into hasher: inout Hasher) { hasher.combine(0) }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }
    }

    private func recording(width: CGFloat) -> ListDisplayRecording {
        var builder = ListDisplayBuilder(context: ListLayoutContext(width: 160, scale: 2, appearance: ListAppearance(),
                                                                    fonts: ListFontRegistry()))
        return builder.record { $0.rect(CGRect(x: 0, y: 0, width: width, height: 10), fill: ListColor(r: 1, g: 0, b: 0, a: 1)) }
    }

    @Test func twoLooksWithOneHashKeepTheirOwnDrawings() {
        let looks = SidebarMetalLooks<Colliding>()
        let a = Colliding(name: "w1 hovered"), b = Colliding(name: "w2 at rest")
        #expect(a.hashValue == b.hashValue)
        looks.keep(recording(width: 10), for: a)
        #expect(looks.recording(for: b) == nil, "a look found another look's drawing by its hash")
        looks.keep(recording(width: 20), for: b)
        #expect(looks.count == 2, "a second look with the same hash replaced the first")
        #expect(looks.recording(for: a)?.cost == recording(width: 10).cost)
    }

    /// The row's inputs are its values: two workspaces' inputs differ by equality, whatever their hashes.
    @Test func aRowsInputsAreItsValues() {
        let w1 = SidebarWorkspace(id: WorkspaceID("w1"), title: "One")
        let w2 = SidebarWorkspace(id: WorkspaceID("w2"), title: "Two")
        let one = SidebarMetalInputs.workspace(w1, nil, selected: false, onScreen: false)
        let two = SidebarMetalInputs.workspace(w2, nil, selected: false, onScreen: false)
        #expect(one != two)
        #expect(one == SidebarMetalInputs.workspace(w1, nil, selected: false, onScreen: false))
    }
}

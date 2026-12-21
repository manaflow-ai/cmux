import CmuxMetalListCore
import CoreGraphics

/// The Metal list's presenter: each row is drawn by its row view's own code (`SidebarMetalList.draw`), so it lays out
/// on the main thread (`layoutIsThreadSafe` false: the engine then lays rows out where it draws, on the main thread).
/// A row is exactly as tall as its slot in today's layout (`SidebarMetalRow.slot`), estimated and laid out alike, so the
/// list's heights are today's before any row is drawn.
final class SidebarMetalPresenter: ListRowPresenter {
    weak var owner: SidebarMetalList?

    var layoutIsThreadSafe: Bool { false }

    func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat {
        row.content(as: SidebarMetalRow.self)?.slot ?? 0
    }

    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        guard let content = row.content(as: SidebarMetalRow.self) else { return 0 }
        owner?.draw(content, into: &builder)
        return content.slot
    }

    func accessibility(for row: ListRow) -> ListRowAccessibility {
        // VoiceOver reads the list's own row views (`SidebarMetalCanvas` hides this view from it).
        ListRowAccessibility(label: row.id)
    }
}

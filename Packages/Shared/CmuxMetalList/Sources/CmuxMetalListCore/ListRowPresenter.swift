import CoreGraphics
import Foundation

/// The host's half of the list: how each row looks. The renderer owns everything else (which rows are on screen,
/// caching, motion, drawing, input, accessibility plumbing).
///
/// `layout` must be a pure function of the row, the context and immutable presenter state when
/// `layoutIsThreadSafe` is true: rows not on screen yet are laid out on a background queue. Read colours, fonts
/// and strings into the presenter (or the row's content) up front; never touch views or live model objects there.
public protocol ListRowPresenter: AnyObject {
    /// Lays the row out into `builder` and returns its height.
    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat

    /// A cheap height before layout (no text measurement), for rows far from the viewport. Default: 44.
    func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat

    /// Whether `layout` may run off the main thread. Default: true.
    var layoutIsThreadSafe: Bool { get }

    /// The row for VoiceOver.
    func accessibility(for row: ListRow) -> ListRowAccessibility

    /// The highlight drawn under a row (selection, hover, drop target), in row coordinates. The engine draws it
    /// under the rows and animates it: a selection highlight springs from the old selected row to the new one; a
    /// hover highlight fades. Default: none (a presenter can draw state itself from `context.state`).
    func highlight(_ kind: ListHighlightKind, for row: ListRow, size: CGSize, context: ListLayoutContext)
        -> ListHighlight?
}

public extension ListRowPresenter {
    func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat { 44 }
    var layoutIsThreadSafe: Bool { true }
    func accessibility(for row: ListRow) -> ListRowAccessibility { ListRowAccessibility(label: row.id) }
    func highlight(_ kind: ListHighlightKind, for row: ListRow, size: CGSize, context: ListLayoutContext)
        -> ListHighlight? { nil }
}

public enum ListHighlightKind: Hashable, Sendable {
    case selection
    case hover
    /// The row a dragged row would drop into (`ListDropRegion.into`).
    case dropTarget
}

/// A rounded rectangle under a row.
public struct ListHighlight: Hashable, Sendable {
    public var frame: CGRect
    public var fill: ListColor
    public var radius: CGFloat
    public var stroke: ListStroke?
    public var cornerCurve: ListCornerCurve

    public init(frame: CGRect, fill: ListColor, radius: CGFloat = 0, stroke: ListStroke? = nil,
                curve: ListCornerCurve = .circular) {
        (self.frame, self.fill, self.radius, self.stroke, cornerCurve) = (frame, fill, radius, stroke, curve)
    }
}

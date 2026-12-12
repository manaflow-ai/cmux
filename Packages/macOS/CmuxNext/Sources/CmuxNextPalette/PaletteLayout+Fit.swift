import CmuxNextDesign
import CoreGraphics

/// The card of an anchored open (``PalettePlacement``): within its pane, never under
/// ``minimumFit``. A nil limit is today's full card.
extension PaletteLayout {
    /// The smallest card an anchored open shrinks to: the field, the foot's pill and a path still fit (440 by 360).
    static var minimumFit: CGSize { CGSize(width: length(440), height: length(360)) }
    /// The room kept between a fitted card and its anchor's edges.
    static var fitInset: CGFloat { Metrics.space6 }

    /// The most room a card opened over `anchor` (a rectangle on screen) may take: the anchor less ``fitInset`` on
    /// each side, never under ``minimumFit``. Leo, 2026-12-10, of the wallpaper folder picker that opened at the
    /// command palette's full size over a Settings pane: "it just ates the whole thing."
    static func fit(anchor: CGSize) -> CGSize {
        CGSize(width: max(minimumFit.width, anchor.width - 2 * fitInset),
               height: max(minimumFit.height, anchor.height - 2 * fitInset))
    }

    /// `limit`, when this look can fit one: a card with the v2 rail or the preview pane keeps its full width.
    private static func applied(_ limit: CGSize?, _ experiments: PaletteExperiments) -> CGSize? {
        railWidth(experiments) == 0 && previewWidth(experiments) == 0 ? limit : nil
    }

    /// The card's width within `limit`.
    static func width(_ experiments: PaletteExperiments, limit: CGSize?) -> CGFloat {
        let full = width(experiments)
        return applied(limit, experiments).map { min(full, $0.width) } ?? full
    }

    /// The list's column within `limit`: the whole card when the card is fitted.
    static func listWidth(_ experiments: PaletteExperiments, limit: CGSize?) -> CGFloat {
        applied(limit, experiments) == nil ? listWidth : width(experiments, limit: limit)
    }

    /// Everything under the field within `limit`: the list and the foot, at least four rows of list.
    static func bodyHeight(_ experiments: PaletteExperiments, limit: CGSize?) -> CGFloat {
        guard let limit = applied(limit, experiments) else { return bodyHeight }
        let room = limit.height - searchHeight - scopeBarHeight(experiments)
        return min(bodyHeight, max(footerHeight + 4 * rowHeight + 2 * listInset, room))
    }

    /// The list's band within `limit`.
    static func listHeight(_ experiments: PaletteExperiments, limit: CGSize?) -> CGFloat {
        bodyHeight(experiments, limit: limit) - footerHeight
    }

    /// The card's height within `limit`.
    static func height(_ experiments: PaletteExperiments, limit: CGSize?) -> CGFloat {
        searchHeight + scopeBarHeight(experiments) + bodyHeight(experiments, limit: limit)
    }

    /// The panel's window within `limit`.
    static func windowSize(_ experiments: PaletteExperiments, limit: CGSize?) -> CGSize {
        CGSize(width: width(experiments, limit: limit) + 2 * shadowMargin,
               height: height(experiments, limit: limit) + 2 * shadowMargin)
    }
}

import AppKit
import QuartzCore

// A theme change (its palette, its accent, light or dark) repaints every view under the window (`ThemeRepaint`): today's
// row views run their theme hooks and blend each layer color that changed from the color on screen. The Metal list draws
// rows it recorded in the old colors, so it hears of the repaint at its shelf, where the row templates stand, and lays
// every row out again; the templates' colors blend as the row views' do, so the rows turn live and their own views take
// the same blends. Before, a palette or accent change kept every Metal row in the old colors until something else
// changed it (verifier-1, item 10).
extension SidebarMetalList {
    /// A theme repaint reached the shelf: every row lays out again in the new colors.
    func themeChanged() { lookChanged() }

    /// The layer key prefix of a theme repaint's color blend (`LayerColor.animationKey`).
    static let colorBlendPrefix = "cmux.colorTransition."

    /// `view`, realized for `key`, takes the blends its template runs (a theme change blends the template's colors from
    /// the row's old ones, as it blends the row's view in today's list).
    func takeTemplateBlends(_ view: SidebarRowView, _ key: SidebarRowKey) {
        guard let template = templates.existing(key), type(of: template) == type(of: view) else { return }
        Self.carryColorBlends(from: template, to: view)
    }

    /// Copies `template`'s running color blends onto the same layers of `view` (a view of the same class configured
    /// for the same row): each blend runs from the template's old color to its new one, which are the row's.
    static func carryColorBlends(from template: NSView, to view: NSView) {
        guard let from = template.layer, let to = view.layer else { return }
        carryColorBlends(from: from, to: to)
    }

    private static func carryColorBlends(from: CALayer, to: CALayer) {
        for key in from.animationKeys() ?? [] where key.hasPrefix(colorBlendPrefix) && to.animation(forKey: key) == nil {
            if let blend = from.animation(forKey: key) { to.add(blend, forKey: key) }
        }
        // The layer trees match where the two views laid out the same parts; a part one has and the other not ends the
        // walk there.
        let mine = from.sublayers ?? [], theirs = to.sublayers ?? []
        guard mine.count == theirs.count else { return }
        for (a, b) in zip(mine, theirs) where type(of: a) == type(of: b) { carryColorBlends(from: a, to: b) }
    }
}

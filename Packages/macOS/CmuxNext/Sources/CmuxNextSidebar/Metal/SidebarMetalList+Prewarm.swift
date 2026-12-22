import AppKit
import CmuxMetalListCore
import QuartzCore

// The first hover and selection looks a process draws, drawn once while the list idles after it mounts. A fling over the
// list is the first thing a person does with it, and its first frames drew those looks cold: the fonts, the hidden
// buttons' symbols and their pictures made for the first time, in one frame (n50 over-list fling on cmux19, the run's
// first phase: one row 11.6 ms, main thread CPU p95 old 13.1 ms, Metal 26.6; the same fling second, 1.5 ms).
extension SidebarMetalList {
    /// Whether this process drew the looks once (`prewarmLooks`).
    static var prewarmed = false

    /// Draws the first workspace row and group header on screen in their hovered and selected looks into a builder
    /// that is thrown away, then gives each template its row's own look back. Once per process, on a turn with nothing
    /// to draw (`stockSparesWhenIdle`).
    func prewarmLooks() {
        guard !Self.prewarmed, let list, let clip = list.enclosingScrollView?.contentView.bounds, clip.height > 0
        else { return }
        Self.prewarmed = true
        let started = CACurrentMediaTime()
        defer { counters.prewarmMs = (CACurrentMediaTime() - started) * 1_000 }
        let touched = Set(keptKeys(list))
        let picks = list.withRowGeometry { () -> [SidebarRow] in
            let shown = list.displayed.rows.filter { !touched.contains($0.key) && list.frame(for: $0).intersects(clip) }
            let workspace = shown.first { if case .workspace = $0.key { true } else { false } }
            let header = shown.first { if case .group = $0.key { true } else { false } }
            return [workspace, header].compactMap { $0 }
        }
        let context = ListLayoutContext(width: clip.width, scale: view.engine.scale, appearance: view.engine.appearance,
                                        fonts: view.engine.fonts)
        Self.joinTurnTransaction()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for row in picks {
            list.withRowGeometry {
                let template = template(for: row.key, in: list)
                let frame = list.frame(for: row)
                if template.frame.size != frame.size { template.frame = CGRect(origin: .zero, size: frame.size) }
                template.targetSize = frame.size
                for (hovered, selected) in [(true, false), (false, true)] {
                    list.configure(template, row: row, animated: false)
                    template.isHovered = hovered
                    template.isSelected = selected
                    Self.settle(template)
                    var builder = ListDisplayBuilder(context: context)
                    var compiler = SidebarMetalLayerCompiler(origin: .zero, scale: context.scale, images: images)
                    compiler.compile(template, into: &builder)
                }
                list.configure(template, row: row, animated: false)
                Self.settle(template)
            }
        }
        counters.prewarmRows = picks.count
    }
}

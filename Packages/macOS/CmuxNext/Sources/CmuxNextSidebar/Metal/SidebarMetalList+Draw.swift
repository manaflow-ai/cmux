import AppKit
import CmuxMetalListCore
import CmuxNextDesign
import QuartzCore

// Drawing one Metal row: a row view of the row's class, configured by the list's own `configure` for the row now (its
// content, hover, selection, drop target, focus ring, in the list's appearance and theme), laid out and displayed by
// AppKit, then read into the Metal list's primitives (`SidebarMetalLayerCompiler`). The group lines that cross the row's
// slot draw from a `GroupLineView` the same way: blocks and guides under the row, rails over it.
extension SidebarMetalList {
    func draw(_ metal: SidebarMetalRow, into builder: inout ListDisplayBuilder) {
        guard let list, !hides(metal.key, in: list), let row = list.displayed.row(for: metal.key) else { return }
        counters.rowsDrawn += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let slot = CGRect(x: 0, y: 0, width: builder.context.width, height: metal.slot)
        builder.clip(slot) { b in
            for slice in metal.lines where !slice.line.drawsOverRows { drawLine(slice, into: &b) }
            drawRow(row, in: list, into: &b)
            for slice in metal.lines where slice.line.drawsOverRows { drawLine(slice, into: &b) }
        }
    }

    private func drawRow(_ row: SidebarRow, in list: SidebarListView, into b: inout ListDisplayBuilder) {
        let view = template(for: row.key, in: list)
        let frame = list.frame(for: row)
        if view.frame.size != frame.size { view.frame = CGRect(origin: .zero, size: frame.size) }
        view.targetSize = frame.size
        list.configure(view, row: row, animated: false)
        if case .workspace = row.key { drawnInputs[row.key] = inputs(of: row.key, in: list) }
        if drawnListInputs == nil { drawnListInputs = listInputs(list) }
        // The rename field draws the title over the row (`SidebarInlineRename`): the row's own title hides meanwhile.
        view.setTitleHidden(list.inlineRename.session?.key == row.key)
        Self.settle(view)
        var compiler = SidebarMetalLayerCompiler(origin: CGPoint(x: frame.minX, y: frame.minY - row.y),
                                                 scale: b.context.scale, images: images)
        compiler.compile(view, into: &b)
        tally(compiler)
    }

    private func drawLine(_ slice: SidebarMetalLineSlice, into b: inout ListDisplayBuilder) {
        let view = lineTemplate
        if view.superview !== shelf { shelf.addSubview(view) }
        if view.frame.size != slice.frame.size { view.frame = CGRect(origin: .zero, size: slice.frame.size) }
        // `SidebarGroupLineViews.show(_:on:)`.
        view.isBlock = slice.isBlock
        view.color = slice.color
        view.background = slice.background
        view.strength = SidebarGroupLine.opacity(level: slice.level)
        view.needsLayout = true
        view.needsDisplay = true
        Self.settle(view)
        var compiler = SidebarMetalLayerCompiler(origin: slice.frame.origin, scale: b.context.scale, images: images)
        compiler.compile(view, into: &b)
        counters.linesDrawn += 1
        tally(compiler)
    }

    private func tally(_ compiler: SidebarMetalLayerCompiler) {
        counters.rects += compiler.rects
        counters.texts += compiler.texts
        counters.pictures += compiler.pictures
        counters.spinners += compiler.spinners
        counters.dropped += compiler.dropped
    }

    /// The template of `key`'s row class, standing for `key` now (its callbacks too, as a dequeued view's).
    func template(for key: SidebarRowKey, in list: SidebarListView) -> SidebarRowView {
        let rowClass = SidebarRowViewPool.rowClass(for: key)
        let id = ObjectIdentifier(rowClass)
        let view: SidebarRowView
        if let made = templates[id] {
            view = made
            if view.key != key {
                view.prepareForReuse(key: key)
                list.wire(view, key: key)
            }
        } else {
            view = rowClass.init(key: key)
            templates[id] = view
            shelf.addSubview(view)
            list.wire(view, key: key)
        }
        return view
    }

    /// Lays out and displays `view` and every layer under it, so its layers hold what it shows now. A shown subview that
    /// AppKit has not given a layer yet (it makes them lazily) gets one, so it displays and compiles as the others do;
    /// the walk follows the views too (`SidebarMetalLayerCompiler.children(of:)`), as AppKit adds their layers lazily.
    static func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        giveLayers(under: view)
        view.displayIfNeeded()
        guard let layer = view.layer else { return }
        var pending = [layer]
        while let next = pending.popLast() {
            next.layoutIfNeeded()
            next.displayIfNeeded()
            pending.append(contentsOf: SidebarMetalLayerCompiler.children(of: next))
        }
    }

    private static func giveLayers(under view: NSView) {
        for subview in view.subviews where !subview.isHidden {
            if subview.layer == nil { subview.wantsLayer = true }
            giveLayers(under: subview)
        }
    }
}

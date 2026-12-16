import CoreGraphics

extension ScreenContentView {
    /// Incremental Rust geometry is valid for the plain split surface only. The full Swift path remains the fallback
    /// for columns, row previews, canvas and floating panes, and for any wire failure.
    var layoutTreeWireSupported: Bool {
        guard case .splits = layout, canvasGeometry == nil, floatState.shown.isEmpty, rowDragPreview == nil else { return false }
        let style = context.style
        guard style.dividerThickness(for: .vertical) == style.dividerThickness else { return false }
        return true
    }

    func layoutGeometry(_ shown: ScreenLayout, style: LayoutStyle, scale: CGFloat,
                        previous: ScreenGeometry) -> ScreenGeometry {
        incrementalLayoutGeometry(shown, style: style, scale: scale, previous: previous)
            ?? canvasGeometry
            ?? ScreenGeometry.compute(shown, viewport: bounds.size, style: style, scale: scale)
                .placingFloating(floatState.shown, scale: scale)
    }

    func incrementalLayoutGeometry(_ shown: ScreenLayout, style: LayoutStyle, scale: CGFloat,
                                   previous: ScreenGeometry) -> ScreenGeometry? {
        guard layoutTreeWireSupported, case let .splits(root) = shown else {
            layoutTreeWireState?.invalidate()
            layoutTreeWireState = nil
            return nil
        }
        if layoutTreeWireState == nil { layoutTreeWireState = LayoutTreeWireState() }
        guard let update = layoutTreeWireState?.update(root: root, viewport: CGRect(origin: .zero, size: bounds.size),
                                                       style: style, scale: scale) else {
            layoutTreeWireState = nil
            return nil
        }
        let baseline = update.seeded ? ScreenGeometry.compute(shown, viewport: bounds.size, style: style, scale: scale) : previous
        guard let geometry = update.reply.applying(to: baseline, viewport: bounds.size, seeded: update.seeded) else {
            layoutTreeWireState?.invalidate()
            layoutTreeWireState = nil
            return nil
        }
        return geometry
    }
}

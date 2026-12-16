import CoreGraphics

enum LayoutTreeWireGeometry {
    /// Incremental Rust geometry is valid for the plain split surface only. The full Swift path remains the fallback
    /// for columns, row previews, canvas and floating panes, and for any wire failure.
    static func compute(for screen: ScreenContentView, _ shown: ScreenLayout, style: LayoutStyle, scale: CGFloat,
                        previous: ScreenGeometry) -> ScreenGeometry {
        incremental(for: screen, shown, style: style, scale: scale, previous: previous)
            ?? screen.canvasGeometry
            ?? ScreenGeometry.compute(shown, viewport: screen.bounds.size, style: style, scale: scale)
                .placingFloating(screen.floatState.shown, scale: scale)
    }

    private static func isSupported(_ screen: ScreenContentView) -> Bool {
        guard case .splits = screen.layout, screen.canvasGeometry == nil,
              screen.floatState.shown.isEmpty, screen.rowDragPreview == nil else { return false }
        let style = screen.context.style
        guard style.dividerThickness(for: .vertical) == style.dividerThickness else { return false }
        return true
    }

    private static func incremental(for screen: ScreenContentView, _ shown: ScreenLayout, style: LayoutStyle,
                                    scale: CGFloat, previous: ScreenGeometry) -> ScreenGeometry? {
        guard isSupported(screen), case let .splits(root) = shown else {
            screen.layoutTreeWireState?.invalidate()
            screen.layoutTreeWireState = nil
            return nil
        }
        if screen.layoutTreeWireState == nil { screen.layoutTreeWireState = LayoutTreeWireState() }
        guard let update = screen.layoutTreeWireState?.update(
            root: root, viewport: CGRect(origin: .zero, size: screen.bounds.size), style: style, scale: scale
        ) else {
            screen.layoutTreeWireState = nil
            return nil
        }
        let baseline = update.seeded
            ? ScreenGeometry.compute(shown, viewport: screen.bounds.size, style: style, scale: scale)
            : previous
        guard let geometry = update.reply.applying(to: baseline, viewport: screen.bounds.size, seeded: update.seeded) else {
            screen.layoutTreeWireState?.invalidate()
            screen.layoutTreeWireState = nil
            return nil
        }
        return geometry
    }
}

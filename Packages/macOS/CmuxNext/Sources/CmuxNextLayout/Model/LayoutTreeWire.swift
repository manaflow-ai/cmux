import CoreGraphics
import ObjectiveC

enum LayoutTreeWireGeometry {
    private static var stateKey: UnsafeRawPointer {
        unsafeBitCast(LayoutTreeWireState.self as AnyClass, to: UnsafeRawPointer.self)
    }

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
            invalidate(for: screen)
            return nil
        }
        let state = state(for: screen)
        guard let update = state.update(
            root: root, viewport: CGRect(origin: .zero, size: screen.bounds.size), style: style, scale: scale
        ) else {
            invalidate(for: screen)
            return nil
        }
        let baseline = update.seeded
            ? ScreenGeometry.compute(shown, viewport: screen.bounds.size, style: style, scale: scale)
            : previous
        guard let geometry = update.reply.applying(to: baseline, viewport: screen.bounds.size, seeded: update.seeded) else {
            invalidate(for: screen)
            return nil
        }
        return geometry
    }

    private static func state(for screen: ScreenContentView) -> LayoutTreeWireState {
        if let state = objc_getAssociatedObject(screen, stateKey) as? LayoutTreeWireState { return state }
        let state = LayoutTreeWireState()
        objc_setAssociatedObject(screen, stateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    private static func invalidate(for screen: ScreenContentView) {
        (objc_getAssociatedObject(screen, stateKey) as? LayoutTreeWireState)?.invalidate()
        objc_setAssociatedObject(screen, stateKey, nil, .OBJC_ASSOCIATION_ASSIGN)
    }
}

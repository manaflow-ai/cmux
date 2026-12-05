import CoreGraphics

/// A toast in a menu style's terms (``MenuStyleSpec``): one design system for menus and toasts. Its material
/// picks the glass or the opaque surface, its card corner the toast's corner, its highlight the primary
/// button, its type size compact or not.
nonisolated extension CmuxToastLook {
    /// The look of a toast drawn in `menu`'s design: ``MenuStyle/current`` is today's toast (on the menus'
    /// 12 pt card corner).
    public init(menu: MenuStyle) {
        self.init()
        let spec = menu.spec
        switch spec.material {
        case .current: break
        case .systemGlass, .tintedGlass: glass = .liquidVeil
        case .menuMaterial: glass = .frost
        case .solid: solid = true
        }
        corner = .points(spec.cornerRadius ?? 12)
        compact = (spec.fontSize ?? 13) < 13
        switch spec.highlight {
        case .accent, .systemAccent: fillsAction = true
        case .inverse: inkAction = true
        case .current, .neutral: break
        }
        if (spec.borderOpacity ?? 0) >= 0.4 { accentBar = true }
    }
}

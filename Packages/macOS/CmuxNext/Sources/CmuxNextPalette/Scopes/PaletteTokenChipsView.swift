import AppKit
import CmuxNextDesign

/// The chosen values of a multi-value step (New Group Chat's members) as capsules before the
/// query, in the scope chips' token look. A click takes one out. When they do not all fit, the
/// newest stay and the oldest scroll off the front.
final class PaletteTokenChipsView: NSView {
    struct TokenKey: Equatable {
        let title: String
        let symbol: String
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let tokens: [TokenKey]
        let space2: CGFloat
    }

    /// Takes out token `index` (a click on its chip).
    var onRemove: ((Int) -> Void)?

    private var tokens: [TokenKey] = []
    private var chipViews: [PaletteScopeChipView] = []
    private(set) var appliedLayoutKey: LayoutKey?

    nonisolated override var isFlipped: Bool { true }

    func update(tokens: [PaletteToken]) {
        update(chips: tokens.map { (title: $0.title, symbol: $0.symbol) })
    }

    /// The chips' titles and symbols: a page's chosen values, then the v2 scope bar's typed tokens.
    func update(chips tokens: [(title: String, symbol: String)]) {
        let nextTokens = tokens.map { TokenKey(title: $0.title, symbol: $0.symbol) }
        guard nextTokens != self.tokens else { return }
        self.tokens = nextTokens
        appliedLayoutKey = nil
        chipViews.forEach { $0.removeFromSuperview() }
        chipViews = tokens.enumerated().map { index, token in
            let chip = PaletteScopeChip(levelIndex: index, scope: PaletteScopeID(rawValue: "token.\(index)"),
                                        title: token.title, symbol: token.symbol)
            let view = PaletteScopeChipView(chip: chip, style: .token, isTop: true)
            view.onClick = { [weak self] in self?.onRemove?(index) }
            view.setAccessibilityLabel(PaletteStrings.removeToken(token.title))
            view.setAccessibilityIdentifier("palette.token.\(index)")
            addSubview(view)
            return view
        }
        let shouldHide = chipViews.isEmpty
        if isHidden != shouldHide { isHidden = shouldHide }
        needsLayout = true
    }

    /// Width every chip needs.
    var fittingWidth: CGFloat {
        guard !chipViews.isEmpty else { return 0 }
        return chipViews.map(\.fittingWidth).reduce(0, +) + CGFloat(chipViews.count - 1) * Metrics.space2
    }

    override func layout() {
        super.layout()
        let space2 = Metrics.space2
        let key = LayoutKey(bounds: bounds, tokens: tokens, space2: space2)
        if appliedLayoutKey == key { return }
        // Newest last: place from the right edge leftward, hiding what does not fit.
        var right = bounds.width
        for view in chipViews.reversed() {
            let width = view.fittingWidth
            let height = view.preferredHeight
            let x = right - width
            let shouldHide = x < 0 && view !== chipViews.last
            if view.isHidden != shouldHide { view.isHidden = shouldHide }
            let nextFrame = NSRect(x: max(0, x), y: (bounds.height - height) / 2, width: min(width, bounds.width), height: height)
            if view.frame != nextFrame { view.frame = nextFrame }
            right = x - space2
        }
        appliedLayoutKey = key
    }
}

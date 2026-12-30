import AppKit
import CmuxNextDesign

/// The chosen values of a multi-value step (New Group Chat's members) as capsules before the
/// query, in the scope chips' token look. A click takes one out. When they do not all fit, the
/// newest stay and the oldest scroll off the front.
final class PaletteTokenChipsView: NSView {
    /// Takes out token `index` (a click on its chip).
    var onRemove: ((Int) -> Void)?

    private struct AppliedLayoutKey: Equatable {
        let bounds: CGRect
        let spacing: CGFloat
        let userScale: CGFloat
        let chipsGeneration: UInt64
    }

    private var titles: [String] = []
    private var chipViews: [PaletteScopeChipView] = []
    private var chipsGeneration: UInt64 = 0
    private var appliedLayoutKey: AppliedLayoutKey?
    var onApplyLayout: (@MainActor () -> Void)?

    nonisolated override var isFlipped: Bool { true }

    func update(tokens: [PaletteToken]) {
        update(chips: tokens.map { (title: $0.title, symbol: $0.symbol) })
    }

    /// The chips' titles and symbols: a page's chosen values, then the v2 scope bar's typed tokens.
    func update(chips tokens: [(title: String, symbol: String)]) {
        let titles = tokens.map { $0.title }
        guard titles != self.titles else { return }
        self.titles = titles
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
        chipsGeneration &+= 1
        appliedLayoutKey = nil
        isHidden = chipViews.isEmpty
        needsLayout = true
    }

    /// Width every chip needs.
    var fittingWidth: CGFloat {
        guard !chipViews.isEmpty else { return 0 }
        return chipViews.map(\.fittingWidth).reduce(0, +) + CGFloat(chipViews.count - 1) * Metrics.space2
    }

    override func layout() {
        super.layout()
        let spacing = Metrics.space2
        let key = AppliedLayoutKey(bounds: bounds, spacing: spacing, userScale: Typography.userScale,
                                   chipsGeneration: chipsGeneration)
        if appliedLayoutKey == key { return }
        appliedLayoutKey = key
        // Newest last: place from the right edge leftward, hiding what does not fit.
        var right = bounds.width
        for view in chipViews.reversed() {
            let width = view.fittingWidth
            let height = view.preferredHeight
            let x = right - width
            let hidden = x < 0 && view !== chipViews.last
            if view.isHidden != hidden { view.isHidden = hidden }
            let targetFrame = NSRect(x: max(0, x), y: (bounds.height - height) / 2, width: min(width, bounds.width), height: height)
            if view.frame != targetFrame { view.frame = targetFrame }
            right = x - spacing
        }
        onApplyLayout?()
    }
}

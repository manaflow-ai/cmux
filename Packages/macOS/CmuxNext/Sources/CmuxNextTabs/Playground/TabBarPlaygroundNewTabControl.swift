import AppKit
import CmuxNextDesign

/// DEV and NIGHTLY (the Debug menu): one candidate for the tab bar's new-tab control (Lawrence msg 19605: "plus with down
/// chevron is not good at all"), built from the chrome's real buttons (``TitlebarBandButton``): the
/// same hover, press and menu as the shipped control. A press on a + opens a tab in its row's strip;
/// a menu lists the kinds of tab.
final class TabBarPlaygroundNewTabControl: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let fill: ColorKey
        let cornerRadius: CGFloat
    }

    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let side: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space5: CGFloat
        let smallIconSize: CGFloat
        let plusPreferredWidth: CGFloat
    }

    enum Style: CaseIterable {
        /// A plain +; the kinds of tab on right-click or hold.
        case plusOnly
        /// A + that opens the kinds of tab on a click.
        case plusOpensMenu
        /// A + and a ⌄ that shows only while the pointer is on the control.
        case chevronOnHover
        /// A + and a small ⌄ badge in its corner (the hold menu, shown).
        case cornerBadge
        /// A + in a filled rounded square, Safari's new tab.
        case filledPlus
        /// "+ New Tab", the + with its label.
        case labeled
        /// The ⌄ before the +.
        case chevronFirst
        /// + and ⌄ in one segmented capsule, a hairline between them.
        case segmented
        /// A larger +, Helium's 28 pt toolbar button.
        case largePlus
    }

    private let style: Style
    private let model: TabStripModel
    private let plus: TitlebarBandButton
    private var chevron: TitlebarBandButton?
    private var tracking: NSTrackingArea?
    private var appliedColorKey: AppliedColorKey?
    private var lastLayoutKey: LayoutKey?
    var onApplyColors: (@MainActor () -> Void)?
    var onLayoutFrames: (@MainActor () -> Void)?

    init(style: Style, model: TabStripModel) {
        self.style = style
        self.model = model
        plus = TitlebarBandButton(symbol: "plus", text: style == .labeled ? Strings.axNewTab : nil) // plus-button-allow: a Debug prototype of an older candidate
        super.init(frame: .zero)
        wantsLayer = true
        plus.target = self
        plus.action = #selector(newTab)
        plus.menuProvider = { [weak self] in self?.kindsMenu() }
        if style == .plusOpensMenu { plus.pressMenu = { [weak self] in self?.kindsMenu() } }
        addSubview(plus)
        if [.chevronOnHover, .chevronFirst, .segmented, .cornerBadge].contains(style) {
            let chevron = TitlebarBandButton(symbol: "chevron.down")
            chevron.symbolPointSize = { style == .cornerBadge ? Metrics.space4 : Metrics.smallIconSize - Metrics.space1 }
            chevron.pressMenu = { [weak self] in self?.kindsMenu() }
            if style == .chevronOnHover { chevron.alphaValue = 0 }
            addSubview(chevron)
            self.chevron = chevron
        }
        applyColors()
        if style == .largePlus { plus.symbolPointSize = { Metrics.iconSize + Metrics.space1 } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The control's width in the bar.
    var preferredWidth: CGFloat {
        let side = TitlebarBandButton.side
        return switch style {
        case .plusOnly, .plusOpensMenu, .filledPlus: side + Metrics.space2
        case .largePlus: side + Metrics.space4
        case .cornerBadge: side + Metrics.space2
        case .labeled: plus.preferredWidth + Metrics.space2
        case .chevronOnHover, .chevronFirst, .segmented: side + Metrics.smallIconSize + Metrics.space4
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        guard style == .filledPlus || style == .segmented else { return }
        let cornerRadius = Metrics.tabCornerRadius
        performWithTheme {
            let fill = Palette.secondarySelectionFill
            let key = AppliedColorKey(fill: ColorKey(fill), cornerRadius: cornerRadius)
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            layer?.cornerRadius = cornerRadius
            layer?.backgroundColor = fill.cgColor
            onApplyColors?()
        }
    }

    private func place(_ view: NSView?, _ rect: NSRect) { if let view, view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let side = TitlebarBandButton.side
        let space1 = Metrics.space1
        let space2 = Metrics.space2
        let space5 = Metrics.space5
        let smallIconSize = Metrics.smallIconSize
        let plusWidth = style == .labeled ? plus.preferredWidth : 0
        let key = LayoutKey(
            bounds: bounds,
            side: side,
            space1: space1,
            space2: space2,
            space5: space5,
            smallIconSize: smallIconSize,
            plusPreferredWidth: plusWidth
        )
        guard lastLayoutKey != key else { return }
        lastLayoutKey = key
        let y = ((bounds.height - side) / 2).rounded()
        let chevronWidth = smallIconSize + space2
        switch style {
        case .chevronFirst:
            place(chevron, NSRect(x: space1, y: y, width: chevronWidth, height: side))
            place(plus, NSRect(x: space1 + chevronWidth, y: y, width: side, height: side))
        case .chevronOnHover, .segmented:
            place(plus, NSRect(x: space1, y: y, width: side, height: side))
            place(chevron, NSRect(x: space1 + side, y: y, width: chevronWidth, height: side))
        case .cornerBadge:
            place(plus, NSRect(x: space1, y: y, width: side, height: side))
            place(chevron, NSRect(x: plus.frame.maxX - space5 + space1, y: y, width: space5, height: space5))
        case .labeled:
            place(plus, NSRect(x: space1, y: y, width: plusWidth, height: side))
        case .largePlus:
            let large = side + space2
            place(plus, NSRect(x: space1, y: ((bounds.height - large) / 2).rounded(), width: large, height: large))
        case .plusOnly, .plusOpensMenu, .filledPlus:
            place(plus, NSRect(x: space1, y: y, width: side, height: side))
        }
        onLayoutFrames?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow], enabled: style == .chevronOnHover)
    }

    override func mouseEntered(with event: NSEvent) { if let chevron, chevron.alphaValue != 1 { chevron.alphaValue = 1 } }
    override func mouseExited(with event: NSEvent) { if let chevron, chevron.alphaValue != 0 { chevron.alphaValue = 0 } }

    @objc private func newTab() { model.send(.newTab(after: model.selectedID)) }

    /// The kinds of tab, as the shipped chooser lists them.
    private func kindsMenu() -> NSMenu {
        let menu = NSMenu()
        for title in [Strings.playgroundTerminal, Strings.playgroundBrowser, Strings.playgroundAgentChat] {
            let item = NSMenuItem(title: title, action: #selector(newTab), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }
}

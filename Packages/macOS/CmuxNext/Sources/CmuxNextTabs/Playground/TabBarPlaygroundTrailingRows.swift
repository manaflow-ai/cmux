import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// DEV and NIGHTLY (the Debug menu): a browser pane's top: the real tab strip with a trailing group (+, ⌄, ⋮) above a browser
/// toolbar row (Back, Reload, an address field, Extensions, DevTools, ⋮), laid out by a
/// ``TabBarPlaygroundTrailingSpec``. A faint line marks each row's last control center, so a gallery
/// shows whether the two ⋮ share one column.
final class TabBarPlaygroundTrailingRows: NSView, TabBarPlaygroundRow {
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
        let addressFill: ColorKey
        let guideFill: ColorKey
        let buttonTint: ColorKey
    }

    struct LayoutKey: Equatable {
        let width: CGFloat
        let height: CGFloat
        let barHeight: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let space4: CGFloat
        let paneChromeInset: CGFloat
        let smallIconSize: CGFloat
    }

    private let spec: TabBarPlaygroundTrailingSpec
    private let strip: TabStripView
    private let tabBarButtons: [TitlebarBandButton]
    private let toolbarButtons: [TitlebarBandButton]
    private let navigation: [TitlebarBandButton]
    private let address = NSView()
    private let guide = CALayer()
    private(set) var cachedLayoutKey: LayoutKey?
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?
    var onLayoutFrames: (@MainActor () -> Void)?

    init(spec: TabBarPlaygroundTrailingSpec, strip: TabStripView) {
        self.spec = spec
        self.strip = strip
        strip.dragsWindowFromEmptySpace = false
        let plus = TitlebarBandButton(symbol: "plus") // plus-button-allow: a Debug prototype of an older candidate
        let chevron = TitlebarBandButton(symbol: "chevron.down")
        chevron.symbolPointSize = { Metrics.smallIconSize - Metrics.space1 }
        tabBarButtons = [plus, chevron] + (spec.tabBarMore.map { [Self.iconButton($0, size: spec.tabBarMoreSize)] } ?? [])
        toolbarButtons = [Self.iconButton(.browserToolbarExtensions, size: spec.toolbarIconSize),
                          Self.iconButton(.browserToolbarDevtools, size: spec.toolbarIconSize)]
            + (spec.toolbarMore.map { [Self.iconButton($0, size: spec.toolbarMoreSize)] } ?? [])
        navigation = [Self.iconButton(.browserToolbarBack, size: spec.toolbarIconSize), Self.iconButton(.browserToolbarReload, size: spec.toolbarIconSize)]
        super.init(frame: .zero)
        wantsLayer = true
        plus.target = self
        plus.action = #selector(newTab)
        address.wantsLayer = true
        address.layer?.cornerRadius = Metrics.tabCornerRadius
        for view in [strip, address] + tabBarButtons + toolbarButtons + navigation as [NSView] { addSubview(view) }
        layer?.addSublayer(guide)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    private static func iconButton(_ icon: IconName, size: CGFloat) -> TitlebarBandButton {
        let button = TitlebarBandButton(symbol: icon.rawValue)
        button.customImage = { _, side in NSImage.icon(icon, size: side) }
        button.symbolPointSize = { size }
        return button
    }

    /// The row heights: the tab bar's, then the toolbar's (Helium's button plus its 4 pt padding).
    static var preferredHeight: CGFloat { TabStripView.preferredHeight + Metrics.tokens.toolbarButtonSize + Metrics.space4 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            let addressFill = Palette.secondarySelectionFill
            let guideFill = NSColor.systemPink.withAlphaComponent(0.35)
            let buttonTint = Palette.textSecondary
            let key = AppliedColorKey(
                addressFill: ColorKey(addressFill),
                guideFill: ColorKey(guideFill),
                buttonTint: ColorKey(buttonTint)
            )
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            address.layer?.backgroundColor = addressFill.cgColor
            guide.backgroundColor = guideFill.cgColor
            for button in tabBarButtons where button.contentTintColor != buttonTint { button.contentTintColor = buttonTint }
            for button in toolbarButtons where button.contentTintColor != buttonTint { button.contentTintColor = buttonTint }
            for button in navigation where button.contentTintColor != buttonTint { button.contentTintColor = buttonTint }
            onApplyColors?()
        }
    }

    override func layout() {
        super.layout()
        let barHeight = TabStripView.preferredHeight
        let width = bounds.width
        let space1 = Metrics.space1
        let space2 = Metrics.space2
        let space4 = Metrics.space4
        let paneChromeInset = Metrics.paneChromeInset
        let smallIconSize = Metrics.smallIconSize
        let key = LayoutKey(
            width: width,
            height: bounds.height,
            barHeight: barHeight,
            space1: space1,
            space2: space2,
            space4: space4,
            paneChromeInset: paneChromeInset,
            smallIconSize: smallIconSize
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        // Tab bar: the trailing group from the column leftward, the strip in the rest.
        let side = spec.tabBarButtonSide
        let gap = space1 / 2
        var x = width - spec.tabBarColumn + side / 2
        var tabBarColumns: [CGFloat] = []
        if spec.sharesColumns { tabBarColumns.reserveCapacity(tabBarButtons.count) }
        for button in tabBarButtons.reversed() {
            let w = button.symbol == "chevron.down" ? smallIconSize + space2 : side
            let frame = NSRect(x: x - w, y: ((barHeight - side) / 2).rounded(), width: w, height: side)
            if button.frame != frame { button.frame = frame }
            if spec.sharesColumns { tabBarColumns.append(frame.midX) }
            x -= w + gap
        }
        let stripFrame = NSRect(x: 0, y: 0, width: max(0, x - space1), height: barHeight)
        if strip.frame != stripFrame { strip.frame = stripFrame }
        // Toolbar: navigation, the address field, then the trailing buttons from the column leftward.
        let top = barHeight + space2
        let button = spec.toolbarButtonSide
        var cursor = paneChromeInset
        for item in navigation {
            let frame = NSRect(x: cursor, y: top, width: button, height: button)
            if item.frame != frame { item.frame = frame }
            cursor += button + space1
        }
        var trailing = width - spec.toolbarColumn + button / 2
        for (index, item) in toolbarButtons.reversed().enumerated() {
            let center = spec.sharesColumns && index < tabBarColumns.count ? tabBarColumns[index] : trailing - button / 2
            let frame = NSRect(x: center - button / 2, y: top, width: button, height: button)
            if item.frame != frame { item.frame = frame }
            trailing = frame.minX - space1
        }
        let addressFrame = NSRect(x: cursor + space2, y: top + space1, width: max(0, trailing - cursor - space4),
                                  height: button - space2)
        if address.frame != addressFrame { address.frame = addressFrame }
        let column = (tabBarButtons.last?.frame.midX ?? toolbarButtons.last?.frame.midX ?? width).rounded()
        let guideFrame = CGRect(x: column, y: 0, width: 1, height: bounds.height)
        if guide.frame != guideFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            guide.frame = guideFrame
            CATransaction.commit()
        }
        onLayoutFrames?()
    }

    @objc private func newTab() { strip.model.send(.newTab(after: strip.model.selectedID)) }
}

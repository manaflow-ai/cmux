public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// What the omnibar's egress switch shows for a Cloud browser tab (https://github.com/manaflow-ai/cmux/issues/76303):
/// where the page on screen loads from, and the choice that decides it. The App computes it per page; a tab that
/// is not a Cloud browser's has none, and the switch hides.
public struct BrowserEgressSwitch: Equatable, Sendable {
    /// The machine's choice. `automatic`: localhost from the Cloud machine, every other site from this Mac.
    public enum Choice: String, Equatable, Sendable, CaseIterable {
        case automatic, cloud, local
    }

    public var choice: Choice
    /// Whether the page on screen loads from the Cloud machine (else from this Mac).
    public var leavesFromCloud: Bool
    /// The Cloud machine's name, as its tab badge names it.
    public var machineName: String

    public init(choice: Choice, leavesFromCloud: Bool, machineName: String) {
        self.choice = choice
        self.leavesFromCloud = leavesFromCloud
        self.machineName = machineName
    }

    /// The choice a click makes: every site from the side the page does not load from now.
    public var toggled: Choice { leavesFromCloud ? .local : .cloud }

    /// The hover text: where this page loads from and what a click does.
    var help: String {
        switch (choice, leavesFromCloud) {
        case (.automatic, true): Strings.egressHelpAutomaticCloud(machineName)
        case (.automatic, false): Strings.egressHelpAutomaticLocal(machineName)
        case (.cloud, _): Strings.egressHelpCloud(machineName)
        case (.local, _): Strings.egressHelpLocal(machineName)
        }
    }

    /// The accessibility label: where the page loads from.
    var label: String { leavesFromCloud ? Strings.egressFromMachine(machineName) : Strings.egressFromThisMac }
}

/// The egress switch, right before Annotate Page in the omnibar of a Cloud browser tab: the cloud while the page
/// loads from the Cloud machine, the Mac while it loads from this Mac. A click sends every site the other way
/// (`BrowserEgressSwitch.toggled`); its menu (right click, or Control-click) offers all three choices, Automatic
/// included. The plate, size and hover are the star's, as Annotate Page's.
final class CloudEgressButton: NSView, PointerHoverReporting {
    private let image = InkCenteredGlyphView()
    /// Transient outgoing glyph view while animating an icon flip between Cloud and This Mac.
    private var outgoingImage: InkCenteredGlyphView?
    private var transitionGeneration = 0
    /// Number of animated egress icon transitions started (tests).
    private(set) var animatedTransitions = 0
    /// True while a glyph transition is in flight (tests).
    var isAnimatingTransition: Bool { outgoingImage != nil }
    private var hover: PointerHover?
    private var isHovered: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovered }
    /// A choice was made (a click's toggle or a menu row).
    var onChoose: ((BrowserEgressSwitch.Choice) -> Void)?
    /// Shows `menu` under the button; tests replace it (a real menu runs its own tracking loop).
    var popUpMenu: (NSMenu, NSView) -> Void = { menu, view in
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: view, gap: 4), in: view)
    }

    /// What the switch shows; nil while hidden.
    private(set) var shown: BrowserEgressSwitch?
    private let density = DensityBinding()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        image.wantsLayer = true
        image.autoresizingMask = [.width, .height]
        addSubview(image)
        NSLayoutConstraint.activate([
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.browser.cloudEgress")
        hover = PointerHover(self) { [weak self] _ in self?.paintFill(animated: true) }
        density.update { [weak self] in
            self?.applyImage()
            self?.applySpacing()
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `state` (nil hides nothing here: the bar hides the view). When `animated` is true and the icon
    /// flips between Cloud and This Mac while visible, glides and crossfades the glyph smoothly inside the plate.
    func show(_ state: BrowserEgressSwitch?, animated: Bool = false) {
        guard state != shown else { return }
        let previousIcon = shownIcon
        let previousGlyph = image.glyph
        shown = state
        guard let state else {
            cancelTransition()
            return
        }
        toolTip = state.help
        setAccessibilityLabel(state.label)
        setAccessibilityValue(state.choice.rawValue)
        setAccessibilityHelp(state.help)
        let nextIcon = shownIcon
        let shouldAnimate = animated
            && previousIcon != nil
            && previousIcon != nextIcon
            && window != nil
            && !isHidden
            && !bounds.isEmpty
            && (Motion.feedback.animatesMovement(in: window) || Motion.feedback.animatesFades)
        guard shouldAnimate, let previousGlyph, let nextIcon else {
            cancelTransition()
            applyImage()
            return
        }
        animateIconSwap(from: previousGlyph, to: nextIcon)
    }

    private func animateIconSwap(from previousGlyph: NSImage, to nextIcon: IconName) {
        transitionGeneration &+= 1
        let gen = transitionGeneration
        animatedTransitions += 1
        outgoingImage?.removeFromSuperview()
        let startFrame = image.layer?.presentation()?.frame ?? image.frame
        let startAlpha = image.layer?.presentation().map { CGFloat($0.opacity) } ?? image.alphaValue
        let outgoing = InkCenteredGlyphView(frame: startFrame)
        outgoing.wantsLayer = true
        outgoing.glyph = previousGlyph
        outgoing.contentTintColor = image.contentTintColor
        outgoing.alphaValue = startAlpha
        addSubview(outgoing)
        outgoingImage = outgoing

        applyImage()
        let animatesMove = Motion.feedback.animatesMovement(in: window)
        let travel: CGFloat = animatesMove ? (bounds.height * 0.30).rounded() : 0
        // Cloud rises upward (+y in unflipped AppKit coords); This Mac settles downward (-y).
        let deltaY = nextIcon == .cloud ? travel : -travel
        let targetBounds = bounds
        let outgoingTarget = targetBounds.offsetBy(dx: 0, dy: deltaY)
        Motion.withoutAnimation {
            image.frame = targetBounds.offsetBy(dx: 0, dy: -deltaY)
            image.alphaValue = 0
        }

        let finish: @MainActor @Sendable () -> Void = { [weak self, weak outgoing] in
            outgoing?.removeFromSuperview()
            guard let self, self.transitionGeneration == gen else { return }
            if self.outgoingImage === outgoing { self.outgoingImage = nil }
            self.image.frame = self.bounds
            self.image.alphaValue = 1
        }
        if animatesMove {
            Motion.feedback.animate(.move, in: self, {
                outgoing.animator().frame = outgoingTarget
                outgoing.animator().alphaValue = 0
                image.animator().frame = targetBounds
                image.animator().alphaValue = 1
            }, completion: finish)
        } else {
            Motion.feedback.animate(.crossfade, in: self, {
                outgoing.animator().alphaValue = 0
                image.animator().alphaValue = 1
            }, completion: finish)
        }
    }

    private func cancelTransition() {
        transitionGeneration &+= 1
        outgoingImage?.removeFromSuperview()
        outgoingImage = nil
        image.frame = bounds
        image.alphaValue = 1
    }

    /// The glyph shown now (tests).
    var shownIcon: IconName? { shown.map { $0.leavesFromCloud ? .cloud : .machineLocal } }

    private func applyImage() {
        guard let icon = shownIcon else { return }
        image.glyph = NSImage.icon(icon, size: AnnotatePageButton.side(star: OmnibarStyle.starIconSize))
    }

    private func applySpacing() {
        guard let stack = superview as? NSStackView, stack.arrangedSubviews.contains(self) else { return }
        stack.setCustomSpacing(AnnotatePageButton.starSpacing, after: self)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = OmnibarStyle.starPlateCornerRadius(side: min(bounds.width, bounds.height))
        if outgoingImage == nil { image.frame = bounds }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click (or VoiceOver's press) toggles.
    func press() {
        guard let shown else { return }
        onChoose?(shown.toggled)
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        showChoices()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return showChoices() }
        press()
    }

    override func rightMouseDown(with event: NSEvent) { showChoices() }

    /// The three choices, the current one checked.
    func choicesMenu() -> NSMenu? {
        guard let shown else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for choice in BrowserEgressSwitch.Choice.allCases {
            let title = switch choice {
            case .automatic: Strings.egressMenuAutomatic(shown.machineName)
            case .cloud: Strings.egressMenuCloud(shown.machineName)
            case .local: Strings.egressMenuLocal
            }
            let trampoline = MenuTrampoline()
            trampoline.action = { [weak self] in self?.onChoose?(choice) }
            let item = NSMenuItem(title: title, action: #selector(MenuTrampoline.fire), keyEquivalent: "")
            item.target = trampoline
            item.representedObject = trampoline // the item keeps its target alive
            item.state = choice == shown.choice ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func showChoices() {
        guard let menu = choicesMenu() else { return }
        popUpMenu(menu, self)
    }

    /// No cursor rect of its own: the bar's arrow shows over it (`OmnibarPointer`).
    override func resetCursorRects() {}

    override func viewDidHide() {
        super.viewDidHide()
        cancelTransition()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelTransition() }
        applySpacing()
        hover?.refresh()
        if window != nil { needsDisplay = true }
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        if layer?.animation(forKey: "backgroundColor") == nil { paintFill(animated: false) }
        performWithTheme {
            let ink = OmnibarStyle.iconInk
            image.contentTintColor = ink
            outgoingImage?.contentTintColor = ink
        }
    }

    private func paintFill(animated: Bool) {
        guard let layer else { return }
        performWithTheme {
            let fill = isHovered ? OmnibarStyle.starHoverFill(isDark: themeScope.tokens.isDark) : nil
            ChromeHover.paint(layer, fill, animated: animated && window != nil)
        }
    }
}

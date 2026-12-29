public import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextCompat

/// The empty Dock page (Austin 2026-12-10): what a dock with no tab shows, a fresh ⌥⌘B dock with nothing to restore
/// or one whose last tab closed. It says what the Dock is and offers a first tab: New Chat (the composer, also Return)
/// or New Terminal, plus the existing Chief when available. One quiet color throughout: no accent, no default-button blue (Austin: "more monotone"). The dock
/// never closes by itself; the line under the buttons says which keys hide it.
private struct DockColorKey: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    @MainActor
    init?(_ color: NSColor, in appearance: NSAppearance) {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.extendedSRGB)
        }
        guard let resolved else { return nil }
        red = resolved.redComponent
        green = resolved.greenComponent
        blue = resolved.blueComponent
        alpha = resolved.alphaComponent
    }
}

@MainActor
public final class DockEmptyView: NSView {
    private struct ColorRenderKey: Equatable {
        let tone: DockColorKey
        let groupFill: DockColorKey
        let hoverFill: DockColorKey
        let font: NSFont
        let chiefTitle: String?
    }
    /// A first tab: New Chat (false; also Return) opens the composer, New Terminal (true) a terminal.
    public var onNew: ((_ terminal: Bool) -> Void)?
    /// The window supplies its localized Chief name only for the right Dock.
    private var onChief: (@MainActor (String) -> Void)?
    private var chiefConversation: (@MainActor @Sendable () -> String?)?
    private var chiefWatch: Task<Void, Never>?

    /// Keep the choice visible while the preferred Chief loads. Each click opens the current conversation.
    public func configureChief(title: String?, conversation: @escaping @MainActor @Sendable () -> String?,
                               open: @escaping @MainActor (String) -> Void) {
        chiefTitle = title
        chiefConversation = title == nil ? nil : conversation
        onChief = title == nil ? nil : open
        watchChief()
    }

    private func watchChief() {
        chiefWatch?.cancel()
        guard let conversation = chiefConversation else { return }
        let (first, later) = ObservationStream.current { conversation() != nil }
        chiefButton.isEnabled = first
        guard window != nil else { return }
        // task-owner: the empty page, cancelled when detached or configured for another edge.
        chiefWatch = Task { [weak self] in
            for await enabled in later {
                guard let self, !Task.isCancelled else { return }
                self.chiefButton.isEnabled = enabled
            }
        }
    }
    private var chiefTitle: String? {
        didSet {
            guard chiefTitle != oldValue else { return }
            chiefButton.title = chiefTitle ?? ""
            chiefButton.isHidden = chiefTitle == nil
            applyColors() // the title's font first: the choices' width is measured from it
            fitChoices()
        }
    }
    /// The Toggle Right Dock shortcut as the menu shows it (⌥⌘B by default); nil hides the line.
    public var hideShortcut: String? {
        didSet {
            guard hideShortcut != oldValue else { return }
            hintLabel.stringValue = hideShortcut.map(LayoutStrings.dockEmptyHideHint) ?? ""
            hintLabel.isHidden = hideShortcut == nil
        }
    }

    private var dropHighlight: DropHighlightView?

    /// There is no layout overlay until the first pane arrives.
    public func showDropTarget(_ visible: Bool) {
        guard visible else {
            dropHighlight?.removeFromSuperview()
            dropHighlight = nil
            return
        }
        if dropHighlight?.frame == bounds { return }
        let highlight = dropHighlight ?? DropHighlightView()
        if dropHighlight == nil { addSubview(highlight) }
        dropHighlight = highlight
        highlight.frame = bounds
        let rect = highlight.bounds
        _ = highlight.show(rect, region: rect, zone: .center, text: "", inset: Metrics.space2,
                           cornerRadius: Metrics.space4, pointer: CGPoint(x: rect.midX, y: rect.midY), animated: false)
    }

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: LayoutStrings.dockEmptyTitle)
    private let subtitleLabel = NSTextField(wrappingLabelWithString: LayoutStrings.dockEmptyExplainer)
    private let hintLabel = NSTextField(labelWithString: "")
    private lazy var chiefButton = Self.button("", icon: .home, action: #selector(openChief), target: self)
    /// One width for every choice (Austin 2026-12-16: "make sure that the button widths are the same"), wide enough
    /// for the longest title; `layout()` narrows it to the dock.
    private lazy var buttonWidth = chatButton.widthAnchor.constraint(equalToConstant: Self.minButtonWidth)
    private static let minButtonWidth: CGFloat = 128
    private lazy var starts = NSStackView(views: [chatButton, terminalButton])
    private lazy var chatButton = Self.button(LayoutStrings.dockEmptyNewChat, icon: .agentChat, action: #selector(newChat), target: self)
    private lazy var terminalButton = Self.button(LayoutStrings.dockEmptyNewTerminal, icon: .tabTerminal, action: #selector(newTerminal), target: self)
    private var appliedColorKey: ColorRenderKey?
    var makeButtonTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { title, font, color in
        NSAttributedString(string: title, attributes: [.foregroundColor: color, .font: font])
    }
    var onApplyColors: (@MainActor () -> Void)?

    public init(onNew: ((_ terminal: Bool) -> Void)? = nil) {
        self.onNew = onNew
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("cmux.dock.empty")
        setAccessibilityIdentifier("cmux.dock.empty")
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public var acceptsFirstResponder: Bool { true }

    private func build() {
        iconView.image = .icon(.panelRight, size: 32) // cmux's own icons; the buttons show the icon of the tab each opens
        titleLabel.font = Typography.bodyEmphasized
        titleLabel.alignment = .center
        subtitleLabel.font = Typography.body
        subtitleLabel.alignment = .center
        subtitleLabel.preferredMaxLayoutWidth = 280
        hintLabel.font = Typography.caption
        hintLabel.alignment = .center
        hintLabel.isHidden = true

        starts.orientation = .horizontal
        starts.spacing = Metrics.space4
        starts.alignment = .centerY
        // New Chat and New Terminal side by side, Chief centered under them; all three one width.
        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel, starts, chiefButton, hintLabel])
        chiefButton.isHidden = true
        stack.orientation = .vertical
        stack.spacing = Metrics.space4
        stack.alignment = .centerX
        stack.setCustomSpacing(Metrics.space5, after: iconView)
        stack.setCustomSpacing(Metrics.space6, after: subtitleLabel)
        stack.setCustomSpacing(Metrics.space4, after: starts)
        stack.setCustomSpacing(Metrics.space6, after: chiefButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Metrics.space6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space6),
            buttonWidth,
            terminalButton.widthAnchor.constraint(equalTo: chatButton.widthAnchor),
            chiefButton.widthAnchor.constraint(equalTo: chatButton.widthAnchor),
        ])
        applyColors()
    }

    private static func button(_ title: String, icon: IconName, action: Selector, target: AnyObject) -> NSButton {
        let button = DockEmptyButton(title: title, target: target, action: action)
        button.image = .icon(icon, size: 15)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.isBordered = false // a flat pill on a quiet fill, no bezel (DockEmptyButton)
        button.keyEquivalent = "" // never the default button: no accent fill
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return button
    }

    /// Decided on resize, before layout: a stack view applies a new orientation in the constraints pass, so one changed
    /// inside `layout()` left the buttons where the old row put them until the next pass.
    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitChoices()
    }

    override public func layout() {
        if dropHighlight != nil { showDropTarget(true) }
        super.layout()
    }

    /// The subtitle wraps to the dock's width (at most 280 pt), so a narrow dock keeps it whole. The choices share one
    /// width: the longest title's, at least 128 pt; a dock too narrow for two of them side by side stacks all three.
    private func fitChoices() {
        let width = min(280, max(0, bounds.width - 2 * Metrics.space6))
        if subtitleLabel.preferredMaxLayoutWidth != width { subtitleLabel.preferredMaxLayoutWidth = width }
        let buttons = [chatButton, terminalButton] + (chiefTitle == nil ? [] : [chiefButton])
        let longest = buttons.map { ceil($0.intrinsicContentSize.width) }.max() ?? 0
        let wanted = max(Self.minButtonWidth, longest)
        let stacked = width < 2 * wanted + Metrics.space4
        let side: NSUserInterfaceLayoutOrientation = stacked ? .vertical : .horizontal
        if starts.orientation != side {
            starts.orientation = side
            starts.alignment = stacked ? .centerX : .centerY
        }
        let fitted = stacked ? max(Self.minButtonWidth, min(wanted, width)) : wanted
        if buttonWidth.constant != fitted { buttonWidth.constant = fitted }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watchChief()
        applyColors()
    }

    /// A theme change does not reach a hidden view (a hidden dock), so the colors are read again when it shows.
    override public func viewDidUnhide() {
        super.viewDidUnhide()
        applyColors()
    }

    /// Colors resolve in this view's theme scope (its workspace's theme), and again when the theme or window changes.
    private func applyColors() {
        performWithTheme {
            let tone = Palette.textSecondary
            let groupFill = Palette.groupFill
            let hoverFill = Palette.hoverFill
            let font = Typography.body
            let buttons = [chatButton, terminalButton, chiefButton].compactMap { $0 as? DockEmptyButton }
            let key: ColorRenderKey?
            if let toneKey = DockColorKey(tone, in: effectiveAppearance),
               let groupKey = DockColorKey(groupFill, in: effectiveAppearance),
               let hoverKey = DockColorKey(hoverFill, in: effectiveAppearance) {
                key = ColorRenderKey(tone: toneKey, groupFill: groupKey, hoverFill: hoverKey, font: font, chiefTitle: chiefTitle)
            } else {
                key = nil
            }
            if let key, appliedColorKey == key, buttons.allSatisfy({ $0.attributedTitle.string == $0.title }) {
                return
            }
            for label in [titleLabel, subtitleLabel, hintLabel] { label.textColor = tone }
            iconView.contentTintColor = tone
            for button in buttons {
                button.setPalette(
                    fill: groupFill,
                    hover: hoverFill,
                    tint: tone,
                    attributedTitle: makeButtonTitle(button.title, font, tone)
                )
            }
            appliedColorKey = key
            onApplyColors?()
        }
    }

    @objc private func openChief() { if let id = chiefConversation?() { onChief?(id) } }
    @objc private func newChat() { onNew?(false) }
    @objc private func newTerminal() { onNew?(true) }

    /// Return opens New Chat also when no button has the keys (the page itself is first responder).
    override public func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76 { return newChat() }
        super.keyDown(with: event)
    }
}

/// One of the empty Dock page's choices: a flat rounded pill on the page's quiet fill, a shade lighter under the
/// pointer; no bezel and no accent.
@MainActor
final class DockEmptyButton: NSButton {
    var fill: NSColor = .clear { didSet { if !isBatchingPalette, fill != oldValue || layer == nil { redraw() } } }
    var hover: NSColor = .clear { didSet { if !isBatchingPalette, hover != oldValue { redraw() } } }
    private var isBatchingPalette = false
    private var hovered = false { didSet { if hovered != oldValue { redraw() } } }
    private var tracking: NSTrackingArea?
    private var appliedBackgroundKey: DockColorKey?
    private var cachedBaseSize: NSSize?
    private(set) var cachedTitleKey: (title: String, font: NSFont, color: NSColor)?
    var measureBaseSize: (@MainActor () -> NSSize)?
    var onRedraw: (@MainActor () -> Void)?

    override var title: String {
        didSet {
            cachedBaseSize = nil
            cachedTitleKey = nil
        }
    }
    override var attributedTitle: NSAttributedString { didSet { cachedBaseSize = nil } }
    override var font: NSFont? { didSet { cachedBaseSize = nil } }
    override var image: NSImage? { didSet { cachedBaseSize = nil } }

    override func invalidateIntrinsicContentSize() {
        cachedBaseSize = nil
        super.invalidateIntrinsicContentSize()
    }

    func applyStyledTitle(color: NSColor, font: NSFont) {
        let currentTitle = title
        if cachedTitleKey?.title == currentTitle, cachedTitleKey?.font == font, cachedTitleKey?.color == color {
            return
        }
        cachedTitleKey = (currentTitle, font, color)
        attributedTitle = NSAttributedString(string: currentTitle, attributes: [.foregroundColor: color, .font: font])
    }

    func setPalette(fill: NSColor, hover: NSColor, tint: NSColor, attributedTitle: NSAttributedString) {
        isBatchingPalette = true
        self.fill = fill
        self.hover = hover
        isBatchingPalette = false
        if contentTintColor != tint { contentTintColor = tint }
        cachedTitleKey = nil
        self.attributedTitle = attributedTitle
        redraw()
    }

    override var intrinsicContentSize: NSSize {
        let base: NSSize
        if let cachedBaseSize {
            base = cachedBaseSize
        } else {
            let measured = measureBaseSize?() ?? super.intrinsicContentSize
            cachedBaseSize = measured
            base = measured
        }
        return NSSize(width: base.width + 2 * Metrics.space6, height: base.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        redraw()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private func redraw() {
        let active = hovered ? hover : fill
        let key = DockColorKey(active, in: effectiveAppearance)
        if wantsLayer, let key, appliedBackgroundKey == key { return }
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = active.cgColor
        }
        appliedBackgroundKey = key
        onRedraw?()
    }
}

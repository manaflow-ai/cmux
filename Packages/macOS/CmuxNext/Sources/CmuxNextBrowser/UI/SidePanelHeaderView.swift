import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// cmux's header over Chromium's side panel (`CEFSidePanelState`): icon,
/// title and the controls Chromium's header shows (pin to the toolbar, open
/// in a new tab, more info, close), in theme colors. Each control runs
/// Chromium's own button through `onPress`.
final class SidePanelHeaderView: NSView {
    var onPress: ((CEFSidePanelState.Control) -> Void)?

    private let icon = NSImageView()
    private let title = ChromeLabel(labelWithString: "")
    private lazy var pin = ChromeIconButton(icon: .browserToolbarPin, label: Strings.sidePanelPin, action: #selector(pressPin), target: self)
    private lazy var openInNewTab = ChromeIconButton(icon: .browserToolbarOpennewtab, label: Strings.sidePanelOpenInNewTab,
                                                     action: #selector(pressOpenInNewTab), target: self)
    private lazy var moreInfo = ChromeIconButton(icon: .browserToolbarMore, label: Strings.sidePanelMoreInfo,
                                                 action: #selector(pressMoreInfo), target: self)
    private lazy var close = ChromeIconButton(icon: .browserToolbarClose, label: Strings.sidePanelClose, action: #selector(pressClose), target: self)
    struct PaintState: Equatable {
        let backgroundColor: CGColor
        let textColor: CGColor
    }

    private let stack = NSStackView()
    private(set) var appliedState: CEFSidePanelState?
    private var appliedIconData: Data?
    private var hasAppliedIcon = false
    private(set) var appliedPaintState: PaintState?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityIdentifier("browser.sidePanel.header")
        icon.imageScaling = .scaleProportionallyDown
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [icon, title, stack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        stack.orientation = .horizontal
        stack.spacing = 2
        for button in [pin, openInNewTab, moreInfo, close] { stack.addArrangedSubview(button) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: stack.leadingAnchor, constant: -8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ state: CEFSidePanelState) {
        guard appliedState != state else { return }
        appliedState = state
        if title.stringValue != state.title {
            title.stringValue = state.title
            setAccessibilityLabel(state.title)
        }
        if !hasAppliedIcon || appliedIconData != state.icon {
            hasAppliedIcon = true
            appliedIconData = state.icon
            icon.image = state.icon.flatMap(NSImage.init(data:))
        }
        let hideIcon = icon.image == nil
        if icon.isHidden != hideIcon { icon.isHidden = hideIcon }
        let hidePin = !state.showsPin
        if pin.isHidden != hidePin { pin.isHidden = hidePin }
        pin.setIcon(state.isPinned ? .browserToolbarUnpin : .browserToolbarPin, label: state.isPinned ? Strings.sidePanelUnpin : Strings.sidePanelPin)
        let hideOpen = !state.showsOpenInNewTab
        if openInNewTab.isHidden != hideOpen { openInNewTab.isHidden = hideOpen }
        let hideMore = !state.showsMoreInfo
        if moreInfo.isHidden != hideMore { moreInfo.isHidden = hideMore }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    /// In this view's theme scope (a room or workspace may have its own theme).
    private func updateColors() {
        performWithTheme {
            let bgCG = Palette.pageBackground.cgColor
            let text = Palette.textPrimary
            let nextState = PaintState(backgroundColor: bgCG, textColor: text.cgColor)
            if appliedPaintState == nextState, layer?.backgroundColor == bgCG, title.textColor != nil { return }
            if layer?.backgroundColor != bgCG { layer?.backgroundColor = bgCG }
            title.textColor = text
            appliedPaintState = nextState
        }
    }

    @objc private func pressPin() { onPress?(.pin) }
    @objc private func pressOpenInNewTab() { onPress?(.openInNewTab) }
    @objc private func pressMoreInfo() { onPress?(.moreInfo) }
    @objc private func pressClose() { onPress?(.close) }
}

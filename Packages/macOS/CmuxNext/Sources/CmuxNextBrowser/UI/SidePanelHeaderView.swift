import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// cmux's header over Chromium's side panel (`CEFSidePanelState`): icon,
/// title and the controls Chromium's header shows (pin to the toolbar, open
/// in a new tab, more info, close), in theme colors. Each control runs
/// Chromium's own button through `onPress`.
final class SidePanelHeaderView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedState: Equatable {
        let title: String
        let icon: Data?
        let showsPin: Bool
        let isPinned: Bool
        let showsOpenInNewTab: Bool
        let showsMoreInfo: Bool
    }

    private struct ThemeKey: Equatable {
        let background: ColorKey
        let text: ColorKey
        let scale: CGFloat
    }

    var onPress: ((CEFSidePanelState.Control) -> Void)?

    private let icon = NSImageView()
    private let title = ChromeLabel(labelWithString: "")
    private lazy var pin = ChromeIconButton(icon: .browserToolbarPin, label: Strings.sidePanelPin, action: #selector(pressPin), target: self)
    private lazy var openInNewTab = ChromeIconButton(icon: .browserToolbarOpennewtab, label: Strings.sidePanelOpenInNewTab,
                                                     action: #selector(pressOpenInNewTab), target: self)
    private lazy var moreInfo = ChromeIconButton(icon: .browserToolbarMore, label: Strings.sidePanelMoreInfo,
                                                 action: #selector(pressMoreInfo), target: self)
    private lazy var close = ChromeIconButton(icon: .browserToolbarClose, label: Strings.sidePanelClose, action: #selector(pressClose), target: self)
    private let stack = NSStackView()
    private var appliedState: AppliedState?
    private var cachedIcon: (data: Data, image: NSImage?)?
    private var appliedThemeKey: ThemeKey?
    var decodeIcon: @MainActor (Data) -> NSImage? = { NSImage(data: $0) }
    var onApplyState: (@MainActor () -> Void)?
    var onUpdateColors: (@MainActor () -> Void)?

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
        let next = AppliedState(title: state.title, icon: state.icon, showsPin: state.showsPin,
                                isPinned: state.isPinned, showsOpenInNewTab: state.showsOpenInNewTab,
                                showsMoreInfo: state.showsMoreInfo)
        guard appliedState != next else { return }
        let previous = appliedState
        appliedState = next
        if title.stringValue != state.title {
            title.stringValue = state.title
            setAccessibilityLabel(state.title)
        } else if previous == nil {
            setAccessibilityLabel(state.title)
        }
        if previous == nil || previous?.icon != state.icon {
            let decoded: NSImage?
            if let data = state.icon {
                if let cached = cachedIcon, cached.data == data {
                    decoded = cached.image
                } else {
                    let image = decodeIcon(data)
                    cachedIcon = (data, image)
                    decoded = image
                }
            } else {
                decoded = nil
            }
            if icon.image !== decoded { icon.image = decoded }
            let iconHidden = decoded == nil
            if icon.isHidden != iconHidden { icon.isHidden = iconHidden }
        }
        let pinHidden = !state.showsPin
        if pin.isHidden != pinHidden { pin.isHidden = pinHidden }
        if previous == nil || previous?.isPinned != state.isPinned {
            pin.setIcon(state.isPinned ? .browserToolbarUnpin : .browserToolbarPin,
                        label: state.isPinned ? Strings.sidePanelUnpin : Strings.sidePanelPin)
        }
        let openHidden = !state.showsOpenInNewTab
        if openInNewTab.isHidden != openHidden { openInNewTab.isHidden = openHidden }
        let moreHidden = !state.showsMoreInfo
        if moreInfo.isHidden != moreHidden { moreInfo.isHidden = moreHidden }
        onApplyState?()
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
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.pageBackground
            let text = Palette.textPrimary
            let key: ThemeKey?
            if let bgKey = ColorKey(background), let textKey = ColorKey(text) {
                key = ThemeKey(background: bgKey, text: textKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            layer?.backgroundColor = background.cgColor
            title.textColor = text
            appliedThemeKey = key
            onUpdateColors?()
        }
    }

    @objc private func pressPin() { onPress?(.pin) }
    @objc private func pressOpenInNewTab() { onPress?(.openInNewTab) }
    @objc private func pressMoreInfo() { onPress?(.moreInfo) }
    @objc private func pressClose() { onPress?(.close) }
}

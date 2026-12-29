import AppKit
import CmuxNextDesign

/// The quiet row a failed or disconnected mount draws in place of its scene (``AppSceneNativeView``).
///
/// A failure says what happened in plain words (``AppFailureCopy``): the title, then where and why for
/// a script error (`Line 2, column 12: expecting ';'`), then Copy Error and Details. The app host's raw
/// reason shows only under Details, selectable, and Copy Error puts it on the pasteboard whole. Reload
/// runs the app's saved script again (``AppSceneModel/reload()``). A
/// disconnected mount's reason is already plain words (the supervisor is unreachable): it draws as the
/// one line, with no buttons.
final class AppFailureNSView: NSView {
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

    private struct ThemeKey: Equatable {
        let secondary: ColorKey
        let tertiary: ColorKey
        let accent: ColorKey
        let font: NSFont
        let scale: CGFloat
    }

    private struct MeasuredHeight {
        let text: String
        let font: NSFont?
        let width: CGFloat
        let height: CGFloat
    }

    private let title = ChromeLabel(wrappingLabelWithString: "")
    private let location = ChromeLabel(wrappingLabelWithString: "")
    private let raw = ChromeLabel(wrappingLabelWithString: "")
    // retry-prompt-ok: Reload runs the app's script again, which may act through its grants (files, network,
    // commands); a script error does not fix itself, and a saved edit reloads by itself.
    private let reloadButton = AppFailureNSView.linkButton()
    private let copyButton = AppFailureNSView.linkButton()
    private let detailsButton = AppFailureNSView.linkButton()
    /// What Copy Error does with the raw reason: the general pasteboard; tests pass a recorder.
    private let copyText: @MainActor (String) -> Void
    private var shown: AppFailureCopy?
    private var appliedDisconnectedReason: String?
    private var detailsOpen = false
    private(set) var cachedButtonTitles: [ObjectIdentifier: (text: String, font: NSFont, color: NSColor)] = [:]
    private var cachedTitleHeight: MeasuredHeight?
    private var cachedLocationHeight: MeasuredHeight?
    private var cachedRawHeight: MeasuredHeight?
    private var appliedThemeKey: ThemeKey?
    var measureWrappedHeight: @MainActor (ChromeLabel, CGFloat) -> CGFloat = { ceil($0.size(forWidth: $1).height) }
    var onShowWrite: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init(copyText: @escaping @MainActor (String) -> Void = AppFailureNSView.copyToPasteboard) {
        self.copyText = copyText
        super.init(frame: .zero)
        title.font = Typography.caption
        title.maximumNumberOfLines = 2
        location.font = Typography.caption
        location.maximumNumberOfLines = 3
        location.isSelectable = true
        location.focusRingType = .none
        raw.font = Typography.system(.monospaced, size: Typography.caption.pointSize)
        raw.maximumNumberOfLines = 0
        raw.isSelectable = true
        raw.focusRingType = .none
        reloadButton.target = self
        reloadButton.action = #selector(reload)
        reloadButton.setAccessibilityHelp(AppsStrings.reloadHelp) // titled: no tooltip (a1315's cut 2: a control that shows its own text has no tooltip)
        copyButton.target = self
        copyButton.action = #selector(copyError)
        detailsButton.target = self
        detailsButton.action = #selector(toggleDetails)
        for view in [title, location, raw, reloadButton, copyButton, detailsButton] as [NSView] { addSubview(view) }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `failure`'s words, or `disconnected`'s one plain line when the supervisor is unreachable.
    func show(failure: AppFailureCopy) {
        guard failure != shown
                || detailsOpen
                || copyButton.title != AppsStrings.failureCopy
                || reloadButton.isHidden != (onReload == nil) else { return }
        shown = failure
        appliedDisconnectedReason = nil
        detailsOpen = false
        if title.stringValue != failure.title {
            title.stringValue = failure.title
            cachedTitleHeight = nil
        }
        let nextLocation = failure.location ?? ""
        if location.stringValue != nextLocation {
            location.stringValue = nextLocation
            cachedLocationHeight = nil
        }
        if raw.stringValue != failure.detail {
            raw.stringValue = failure.detail
            cachedRawHeight = nil
        }
        performWithTheme {
            let accent = Palette.accent
            setTitle(reloadButton, AppsStrings.reload, color: accent)
            setTitle(copyButton, AppsStrings.failureCopy, color: accent)
        }
        refreshVisibility(buttons: true)
        onShowWrite?()
    }

    /// The disconnected line: the reason alone, no buttons.
    func show(disconnected reason: String) {
        guard shown != nil || appliedDisconnectedReason != reason || detailsOpen else { return }
        shown = nil
        appliedDisconnectedReason = reason
        detailsOpen = false
        if title.stringValue != reason {
            title.stringValue = reason
            cachedTitleHeight = nil
        }
        if !location.stringValue.isEmpty {
            location.stringValue = ""
            cachedLocationHeight = nil
        }
        if !raw.stringValue.isEmpty {
            raw.stringValue = ""
            cachedRawHeight = nil
        }
        refreshVisibility(buttons: false)
        onShowWrite?()
    }

    private func refreshVisibility(buttons: Bool) {
        let locationHidden = location.stringValue.isEmpty
        if location.isHidden != locationHidden { location.isHidden = locationHidden }
        let reloadHidden = !(buttons && onReload != nil)
        if reloadButton.isHidden != reloadHidden { reloadButton.isHidden = reloadHidden }
        if copyButton.isHidden != !buttons { copyButton.isHidden = !buttons }
        if detailsButton.isHidden != !buttons { detailsButton.isHidden = !buttons }
        let rawHidden = !(buttons && detailsOpen)
        if raw.isHidden != rawHidden { raw.isHidden = rawHidden }
        let detailsTitle = detailsOpen ? AppsStrings.failureHideDetails : AppsStrings.failureDetails
        if detailsButton.title != detailsTitle {
            performWithTheme { setTitle(detailsButton, detailsTitle, color: Palette.accent) }
        }
        needsLayout = true
    }

    @objc private func reload() { onReload?() }

    @objc private func copyError() {
        guard let detail = shown?.detail else { return }
        copyText(detail)
        performWithTheme { setTitle(copyButton, AppsStrings.failureCopied, color: Palette.accent) }
    }

    @objc private func toggleDetails() {
        detailsOpen.toggle()
        refreshVisibility(buttons: true)
        onSizeChange?()
    }

    /// Reload's action: runs the app's script again. Nil hides Reload.
    var onReload: (@MainActor () -> Void)?

    /// Runs when Details opens or closes, so the host measures the row again.
    var onSizeChange: (() -> Void)?

    // MARK: Layout

    private var inset: CGFloat { Metrics.space4 }
    private var gap: CGFloat { Metrics.space1 }

    private func resolvedHeight(for label: ChromeLabel, width: CGFloat, cache: inout MeasuredHeight?) -> CGFloat {
        let text = label.stringValue
        let font = label.font
        if let cached = cache, cached.text == text, cached.font == font, cached.width == width {
            return cached.height
        }
        let height = measureWrappedHeight(label, width)
        cache = MeasuredHeight(text: text, font: font, width: width, height: height)
        return height
    }

    /// The row's height `width` points wide.
    func height(width: CGFloat) -> CGFloat {
        let inner = max(0, width - 2 * inset)
        var height = Metrics.space2 + resolvedHeight(for: title, width: inner, cache: &cachedTitleHeight)
        if !location.isHidden { height += gap + resolvedHeight(for: location, width: inner, cache: &cachedLocationHeight) }
        if !copyButton.isHidden { height += gap + ceil(copyButton.fittingSize.height) }
        if !raw.isHidden { height += gap + resolvedHeight(for: raw, width: inner, cache: &cachedRawHeight) }
        return height + Metrics.space2
    }

    override func layout() {
        super.layout()
        let inner = max(0, bounds.width - 2 * inset)
        var y = Metrics.space2
        func place(_ label: ChromeLabel, cache: inout MeasuredHeight?) {
            let height = resolvedHeight(for: label, width: inner, cache: &cache)
            let nextFrame = CGRect(x: inset, y: y, width: inner, height: height)
            if label.frame != nextFrame { label.frame = nextFrame }
            y += height + gap
        }
        place(title, cache: &cachedTitleHeight)
        if !location.isHidden { place(location, cache: &cachedLocationHeight) }
        if !copyButton.isHidden {
            var x = inset
            var rowHeight: CGFloat = 0
            for button in [reloadButton, copyButton, detailsButton] where !button.isHidden {
                let size = button.fittingSize
                let nextFrame = CGRect(x: x, y: y, width: ceil(size.width), height: ceil(size.height))
                if button.frame != nextFrame { button.frame = nextFrame }
                x = nextFrame.maxX + Metrics.space3
                rowHeight = max(rowHeight, ceil(size.height))
            }
            y += rowHeight + gap
        }
        if !raw.isHidden { place(raw, cache: &cachedRawHeight) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    private func applyTheme() {
        let scale = window?.backingScaleFactor ?? 2
        let font = Typography.caption
        performWithTheme {
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let accent = Palette.accent
            let key: ThemeKey?
            if let secondaryKey = ColorKey(secondary),
               let tertiaryKey = ColorKey(tertiary),
               let accentKey = ColorKey(accent) {
                key = ThemeKey(secondary: secondaryKey, tertiary: tertiaryKey, accent: accentKey, font: font, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            title.textColor = secondary
            location.textColor = tertiary
            raw.textColor = tertiary
            for button in [reloadButton, copyButton, detailsButton] {
                setTitle(button, button.title, color: accent)
            }
            appliedThemeKey = key
            onApplyTheme?()
        }
    }

    /// Copy Error's default: the raw reason on the general pasteboard, as plain text.
    static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A borderless text button in the caption font and the accent ink, sized to its title.
    private static func linkButton() -> ClickableButton {
        let button = ClickableButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .inline
        button.font = Typography.caption
        button.setButtonType(.momentaryChange)
        return button
    }

    private func setTitle(_ button: NSButton, _ text: String, color: NSColor? = nil) {
        let accent = color ?? performWithTheme { Palette.accent }
        let font = Typography.caption
        let id = ObjectIdentifier(button)
        if let cached = cachedButtonTitles[id],
           cached.text == text,
           cached.font == font,
           cached.color == accent,
           button.attributedTitle.string == text {
            return
        }
        cachedButtonTitles[id] = (text, font, accent)
        if button.title != text {
            button.title = text
            button.setAccessibilityLabel(text)
        }
        button.attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: accent])
    }
}

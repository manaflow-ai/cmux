import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// The first-run panel's "Switching" card: the core switching keys as the
/// live binding table has them (``HomeSwitchKeys``), a Hide button that
/// skips it for good, and, when Mission Control's Switch to Desktop takes
/// the tabs-by-number keys, a one-line note with a button to Keyboard
/// Shortcuts settings. Nothing here blocks: the card is information only.
final class HomeFirstRunSwitchCard: NSView {
    struct LayoutKey: Equatable {
        let width: CGFloat
        let height: CGFloat
        let scale: CGFloat
        let keys: HomeSwitchKeys?
        let noteHidden: Bool
        let backingScale: CGFloat
    }

    let header = ChromeLabel(labelWithString: HomeStrings.switchKeysHeader)
    let hide = NSButton(title: HomeStrings.switchKeysHide, target: nil, action: nil)
    let note = ChromeLabel(wrappingLabelWithString: HomeStrings.switchKeysDesktopConflict)
    let openSettings = NSButton(title: HomeStrings.switchKeysOpenSettings, target: nil, action: nil)
    private let surface = NSView()
    private(set) var lineViews: [(label: ChromeLabel, keys: ChromeLabel)] = []
    private(set) var keys: HomeSwitchKeys?
    private var hasApplied = false
    private var scale: CGFloat = 1
    private var primary = NSColor.labelColor
    private var tertiary = NSColor.tertiaryLabelColor
    private(set) var cachedHideTitleKey: (title: String, font: NSFont, color: NSColor)?
    private(set) var cachedSettingsTitleKey: (title: String, font: NSFont, color: NSColor)?
    private(set) var cachedLayoutKey: LayoutKey?
    /// Hide: the host records it so the card never shows again.
    var onHide: () -> Void = {}
    /// The note's button: the host opens Keyboard Shortcuts settings.
    var onOpenSettings: () -> Void = {}

    static let lineHeight: CGFloat = 20
    static let inset: CGFloat = 12

    override init(frame: NSRect) {
        super.init(frame: frame)
        surface.wantsLayer = true
        surface.layer?.cornerRadius = HomeFirstRunRow.cornerRadius
        surface.layer?.cornerCurve = .continuous
        surface.layer?.borderWidth = 1
        addSubview(surface)
        header.isSelectable = false
        header.setAccessibilityRole(.staticText)
        note.isSelectable = false
        for button in [hide, openSettings] {
            button.isBordered = false
            button.target = self
            addSubview(button)
        }
        hide.action = #selector(hideClicked)
        openSettings.action = #selector(openSettingsClicked)
        for view in [header, note] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeStrings.switchKeysHeader)
        applyFonts()
        apply(nil)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    @objc private func hideClicked() { onHide() }
    @objc private func openSettingsClicked() { onOpenSettings() }

    /// Shows `keys` (nil or no lines hides the card).
    func apply(_ keys: HomeSwitchKeys?) {
        if hasApplied, self.keys == keys { return }
        hasApplied = true
        self.keys = keys
        cachedLayoutKey = nil
        for line in lineViews { line.label.removeFromSuperview(); line.keys.removeFromSuperview() }
        lineViews = (keys?.lines ?? []).map { line in
            let label = ChromeLabel(labelWithString: line.label), caps = ChromeLabel(labelWithString: line.keys)
            for view in [label, caps] {
                view.isSelectable = false
                view.lineBreakMode = .byTruncatingTail
                addSubview(view)
            }
            caps.alignment = .right
            caps.setAccessibilityLabel(line.keys)
            return (label, caps)
        }
        let conflict = keys?.desktopConflict ?? false
        if note.isHidden != !conflict { note.isHidden = !conflict }
        if openSettings.isHidden != !conflict { openSettings.isHidden = !conflict }
        let nextHidden = lineViews.isEmpty
        if isHidden != nextHidden { isHidden = nextHidden }
        applyFonts()
        applyColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        cachedLayoutKey = nil
        surface.layer?.cornerRadius = HomeFirstRunRow.cornerRadius * scale
        applyFonts()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedLayoutKey = nil
        needsLayout = true
    }

    /// Colours from the theme (caller runs inside `performWithTheme`).
    func applyColors(primary: NSColor, tertiary: NSColor, fill: NSColor, border: NSColor) { // theme-scoped
        self.primary = primary
        self.tertiary = tertiary
        let fillCG = fill.cgColor
        if surface.layer?.backgroundColor != fillCG { surface.layer?.backgroundColor = fillCG }
        let borderCG = border.cgColor
        if surface.layer?.borderColor != borderCG { surface.layer?.borderColor = borderCG }
        applyColors()
    }

    private func applyFonts() {
        let headerFont = NSFont.systemFont(ofSize: TypeScale.Base.detail * scale, weight: TypeScale.emphasis)
        let noteFont = NSFont.systemFont(ofSize: TypeScale.Base.caption * scale)
        let detailFont = NSFont.systemFont(ofSize: TypeScale.Base.detail * scale)
        if header.font != headerFont { header.font = headerFont }
        if note.font != noteFont { note.font = noteFont }
        for line in lineViews {
            if line.label.font != detailFont { line.label.font = detailFont }
            if line.keys.font != detailFont { line.keys.font = detailFont }
        }
    }

    private func applyColors() {
        if header.textColor != tertiary { header.textColor = tertiary }
        if note.textColor != tertiary { note.textColor = tertiary }
        for line in lineViews {
            if line.label.textColor != primary { line.label.textColor = primary }
            if line.keys.textColor != tertiary { line.keys.textColor = tertiary }
        }
        let buttonFont = NSFont.systemFont(ofSize: TypeScale.Base.caption * scale)
        applyStyledTitle(hide, color: tertiary, font: buttonFont, cache: &cachedHideTitleKey)
        applyStyledTitle(openSettings, color: primary, font: buttonFont, cache: &cachedSettingsTitleKey)
    }

    private func applyStyledTitle(_ button: NSButton, color: NSColor, font: NSFont,
                                  cache: inout (title: String, font: NSFont, color: NSColor)?) {
        let text = button.title
        if cache?.title == text, cache?.font == font, cache?.color == color, button.attributedTitle.string == text {
            return
        }
        cache = (text, font, color)
        button.attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: font])
    }

    /// The card's height at `width`.
    func height(for width: CGFloat) -> CGFloat {
        guard !lineViews.isEmpty else { return 0 }
        let inset = Self.inset * scale
        var height = inset + Self.lineHeight * scale * CGFloat(1 + lineViews.count)
        if !note.isHidden {
            let maxWidth = max(0, width - 2 * inset)
            if note.preferredMaxLayoutWidth != maxWidth { note.preferredMaxLayoutWidth = maxWidth }
            height += 4 * scale + ceil(note.fittingSize.height) + Self.lineHeight * scale
        }
        return height + inset - 4 * scale
    }

    override func layout() {
        super.layout()
        let key = LayoutKey(
            width: bounds.width,
            height: bounds.height,
            scale: scale,
            keys: keys,
            noteHidden: note.isHidden,
            backingScale: window?.backingScaleFactor ?? 2
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if surface.frame != bounds { surface.frame = bounds }
        let inset = Self.inset * scale, line = Self.lineHeight * scale
        let inner = max(0, bounds.width - 2 * inset)
        func place(_ view: NSView, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat? = nil) {
            let h = height ?? ceil(view.fittingSize.height)
            let frame = CGRect(x: x, y: y + (line - h) / 2, width: width, height: h)
            if view.frame != frame { view.frame = frame }
        }
        var y = inset - 4 * scale
        let hideSize = hide.fittingSize
        let hideWidth = ceil(hideSize.width)
        place(hide, x: bounds.width - inset - hideWidth, y: y, width: hideWidth, height: ceil(hideSize.height))
        place(header, x: inset, y: y, width: max(0, inner - hideWidth - 8 * scale))
        y += line
        for row in lineViews {
            let capsSize = row.keys.fittingSize
            let capsWidth = min(inner / 2, ceil(capsSize.width) + 4)
            place(row.keys, x: bounds.width - inset - capsWidth, y: y, width: capsWidth, height: ceil(capsSize.height))
            place(row.label, x: inset, y: y, width: max(0, inner - capsWidth - 8 * scale))
            y += line
        }
        if !note.isHidden {
            if note.preferredMaxLayoutWidth != inner { note.preferredMaxLayoutWidth = inner }
            let h = ceil(note.fittingSize.height)
            let noteFrame = CGRect(x: inset, y: y + 4 * scale, width: inner, height: h)
            if note.frame != noteFrame { note.frame = noteFrame }
            y += 4 * scale + h
            let buttonSize = openSettings.fittingSize
            let buttonWidth = min(inner, ceil(buttonSize.width))
            place(openSettings, x: inset, y: y, width: buttonWidth, height: ceil(buttonSize.height))
        }
    }
}

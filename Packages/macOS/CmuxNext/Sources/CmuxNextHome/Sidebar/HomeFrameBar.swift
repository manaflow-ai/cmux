import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// What a Chief frame's own header shows for the chat on screen (``HomeFrameBar``): its name, where
/// it runs ("Main · This Mac", the list's tag) and its monogram. Nil subtitle and initials for the
/// New Message page.
struct HomeFrameTitle: Equatable {
    var title: String
    var subtitle: String?
    var initials: String?
}

/// Debug Settings > Home > Chief frame (Aziz 2026-12-17, a design prototype): the chat column's own
/// header in every frame but Messages, in place of the chat's centred avatar and "Chief >" pill
/// (hidden live, `MessagesLabHomeView.setHeaderHidden`). One band across the column's top whose
/// midline is the traffic lights' line, so the Chats and compose buttons, the lights and the title
/// share one line. Toolbar draws it as an opaque bar over a hairline with the title left-aligned;
/// Rail and Focus centre a quiet name; Canvas sets a larger title on the page above the chat card.
/// Its empty space is titlebar (a drag moves the window, a double-click runs the titlebar action);
/// the title is a button that opens what the pill opened (the Chief's settings).
final class HomeFrameBar: NSView {
    /// The title's click: the chat's own name pill action (`HomeNativeTranscriptView.onNamePill`).
    var onTitle: () -> Void = {}
    let titleView = HomeFrameTitleView()
    private let hairline = NSView()
    private(set) var frameChoice: HomeFrameChoice = .messages
    /// The title's leading edge in Toolbar and Canvas (after the buttons and the lights), from the column.
    var leadingX: CGFloat = 16 { didSet { if leadingX != oldValue { needsLayout = true } } }
    /// The shared line's distance from the band's top.
    var lineFromTop: CGFloat = 20 { didSet { if lineFromTop != oldValue { needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        hairline.wantsLayer = true
        addSubview(hairline)
        addSubview(titleView)
        titleView.onClick = { [weak self] in self?.onTitle() }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { WindowTitlebar.handleMouseDown(event, in: window) }

    /// Shows `title` (nil: nothing on the band).
    func set(_ title: HomeFrameTitle?) {
        titleView.isHidden = title == nil
        if let title { titleView.set(title) }
        needsLayout = true
    }

    /// Takes `choice`'s look; the band is hidden in Messages.
    func apply(_ choice: HomeFrameChoice) {
        frameChoice = choice
        isHidden = choice == .messages
        titleView.style = switch choice {
        case .toolbar: .leading
        case .canvas: .page
        case .rail: .centered
        case .focus, .messages: .quiet
        }
        applyColors()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func applyColors() {
        let dark = themeTokens.isDark
        let base = performWithTheme { Palette.windowBackground }.withAlphaComponent(1)
        let step = { (amount: CGFloat) -> NSColor in base.blended(withFraction: amount, of: dark ? .white : .black) ?? base }
        layer?.backgroundColor = frameChoice == .toolbar ? step(dark ? 0.03 : 0.015).cgColor : nil
        hairline.isHidden = frameChoice != .toolbar
        hairline.layer?.backgroundColor = step(dark ? 0.16 : 0.11).cgColor
        titleView.applyColors()
    }

    override func layout() {
        super.layout()
        let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
        hairline.frame = NSRect(x: 0, y: 0, width: bounds.width, height: pixel)
        let size = titleView.fittingSize
        let midY = bounds.height - lineFromTop
        let x: CGFloat = switch titleView.style {
        case .leading, .page: leadingX
        case .centered, .quiet: ((bounds.width - size.width) / 2).rounded()
        }
        let width = min(size.width, max(0, bounds.width - x - 12))
        titleView.frame = NSRect(x: x, y: (midY - size.height / 2).rounded(), width: width, height: size.height)
    }
}

/// The frame header's title: a monogram, the name and where the Chief runs, as one button.
final class HomeFrameTitleView: NSView {
    enum Style { case leading, page, centered, quiet }

    var onClick: () -> Void = {}
    var style: Style = .leading { didSet { if style != oldValue { applyStyle() } } }
    private let avatar = NSView()
    private let initials = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private var title = HomeFrameTitle(title: "")
    private var hovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        avatar.wantsLayer = true
        avatar.layer?.cornerCurve = .circular
        initials.alignment = .center
        initials.textColor = .white
        avatar.addSubview(initials)
        for label in [name, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        chevron.imageScaling = .scaleNone
        for view in [avatar, name, detail, chevron] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.home.frame.title")
        // One area for the view's life: .inVisibleRect follows its bounds, so it is never rebuilt.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; applyColors() }
    override func mouseExited(with event: NSEvent) { hovered = false; applyColors() }

    func set(_ title: HomeFrameTitle) {
        guard title != self.title else { return }
        self.title = title
        name.stringValue = title.title
        detail.stringValue = title.subtitle ?? ""
        initials.stringValue = title.initials ?? ""
        setAccessibilityLabel([title.title, title.subtitle].compactMap(\.self).joined(separator: ", "))
        applyStyle()
    }

    /// The avatar's side, the name's and the detail's fonts per style.
    private var metrics: (avatar: CGFloat, name: NSFont, detail: NSFont, showsDetail: Bool, showsChevron: Bool) {
        switch style {
        case .leading: (24, .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis), .systemFont(ofSize: TypeScale.detail, weight: TypeScale.regular), true, true)
        case .page: (28, .systemFont(ofSize: TypeScale.title, weight: TypeScale.emphasis), .systemFont(ofSize: TypeScale.body, weight: TypeScale.regular), true, true)
        case .centered: (0, .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis), .systemFont(ofSize: TypeScale.detail, weight: TypeScale.regular), false, true)
        case .quiet: (0, .systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis), .systemFont(ofSize: TypeScale.detail, weight: TypeScale.regular), false, false)
        }
    }

    private func applyStyle() {
        let m = metrics
        avatar.isHidden = m.avatar == 0 || title.initials == nil
        avatar.layer?.cornerRadius = m.avatar / 2 // radius-allow: a circle, half its side
        initials.font = .systemFont(ofSize: m.avatar > 24 ? TypeScale.detail : TypeScale.caption, weight: TypeScale.strong)
        name.font = m.name
        detail.font = m.detail
        detail.isHidden = !m.showsDetail || title.subtitle == nil
        chevron.isHidden = !m.showsChevron
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: style == .page ? 11 : 9, weight: .semibold)
        layer?.cornerRadius = 7 // radius-allow: the title's hover pill, a small control
        applyColors()
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }

    func applyColors() {
        let dark = themeTokens.isDark
        name.textColor = style == .quiet ? performWithTheme { Palette.textSecondary } : performWithTheme { Palette.textPrimary }
        detail.textColor = performWithTheme { Palette.textSecondary }
        chevron.contentTintColor = performWithTheme { Palette.textSecondary }
        avatar.layer?.backgroundColor = performWithTheme { Palette.textSecondary }.withAlphaComponent(dark ? 0.7 : 0.85).cgColor
        layer?.backgroundColor = hovered ? performWithTheme { Palette.textPrimary }.withAlphaComponent(dark ? 0.1 : 0.06).cgColor : nil
    }

    private let pad: CGFloat = 6
    private let gap: CGFloat = 8

    override var fittingSize: NSSize { intrinsicContentSize }

    override var intrinsicContentSize: NSSize {
        let m = metrics
        var width = pad * 2 + ceil(name.intrinsicContentSize.width)
        if !avatar.isHidden { width += m.avatar + gap }
        if !detail.isHidden { width += 6 + ceil(detail.intrinsicContentSize.width) }
        if !chevron.isHidden { width += 5 + 10 }
        let height = max(m.avatar, ceil(name.intrinsicContentSize.height)) + 8
        return NSSize(width: width, height: height)
    }

    override func layout() {
        super.layout()
        let m = metrics
        let mid = bounds.height / 2
        var x = pad
        if !avatar.isHidden {
            avatar.frame = NSRect(x: x, y: (mid - m.avatar / 2).rounded(), width: m.avatar, height: m.avatar)
            let h = ceil(initials.intrinsicContentSize.height)
            initials.frame = NSRect(x: 0, y: ((m.avatar - h) / 2).rounded(), width: m.avatar, height: h)
            x += m.avatar + gap
        }
        let room = bounds.width - pad - (chevron.isHidden ? 0 : 15)
        let nameSize = name.intrinsicContentSize
        let nameWidth = min(ceil(nameSize.width), max(0, room - x))
        name.frame = NSRect(x: x, y: (mid - nameSize.height / 2).rounded(), width: nameWidth, height: ceil(nameSize.height))
        x += nameWidth
        if !detail.isHidden {
            let size = detail.intrinsicContentSize
            // On the name's baseline, so the two read as one line.
            let baseline = name.frame.minY + (name.font?.descender.magnitude ?? 0) - (detail.font?.descender.magnitude ?? 0)
            let w = min(ceil(size.width), max(0, room - x - 6))
            detail.frame = NSRect(x: x + 6, y: baseline.rounded(), width: w, height: ceil(size.height))
            x += 6 + w
        }
        if !chevron.isHidden {
            chevron.frame = NSRect(x: x + 5, y: (mid - 6).rounded(), width: 10, height: 12)
        }
    }
}

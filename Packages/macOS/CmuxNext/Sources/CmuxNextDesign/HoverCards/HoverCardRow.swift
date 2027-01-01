public import AppKit

/// The inks a hover card row draws in, resolved in the card's theme scope (Leo 2026-10-19: the
/// Codex sidebar card and Claude desktop's PR list: "better symbolic depictions of things, maybe
/// with different colors"). Every one is a theme token, never a fixed gray.
public enum HoverCardTone: Hashable, Sendable {
    case primary, secondary, tertiary
    /// Open, online, done: the theme's ANSI green.
    case success
    /// Waiting on you, a conflict, checks running: the theme's ANSI yellow.
    case attention
    /// Failed, offline, checks failed: the theme's ANSI red.
    case danger
    /// A merged pull request: the fixed purple the sidebar's pull request card uses, in every
    /// theme. A theme's ANSI magenta can be pink or red (Leo 2026-11-02: "the merged colour should
    /// not be red").
    case merged
    /// Running now: the theme's ANSI blue.
    case working

    /// The color, in the theme scope that is active (call it inside `performWithTheme`).
    @MainActor public var color: NSColor {
        switch self {
        case .primary: Palette.textPrimary
        case .secondary: Palette.textSecondary
        case .tertiary: Palette.textTertiary
        case .success: Palette.success
        case .attention: Palette.attention
        case .danger: Palette.danger
        case .working: Palette.highlight
        case .merged: GroupColor.purple.markColor
        }
    }
}

/// A row's mark on its trailing edge: a state as a symbol and color, not words.
public enum HoverCardAccessory: Hashable, Sendable {
    /// A filled dot: online, offline, a run state.
    case dot(HoverCardTone)
    /// A ring filled to `fraction` (0...1), its percentage beside it: context-window use.
    case ring(Double, tone: HoverCardTone)
    /// Recent samples (each 0...1), newest last, as tiny bars: CPU or memory over the last
    /// seconds; `tone` warms when the newest is hot.
    case bars([Double], tone: HoverCardTone)
}

/// What one hover card row shows: a leading icon (the caller's image), an optional colored status
/// word ("Merged", "Conflict", "Checks failed"), the text, optional +added and −removed counts in
/// green and red, and an optional trailing mark. Pure.
public struct HoverCardRowContent: Hashable, Sendable {
    public var text: String
    public var ink: HoverCardTone
    /// How many lines the text may wrap to; the last one truncates.
    public var lines: Int
    public var status: String?
    public var statusTone: HoverCardTone
    public var additions: Int?
    public var deletions: Int?
    public var accessory: HoverCardAccessory?
    /// The leading icon's own ink (a pull request's state color, a wait's attention); nil draws
    /// it in the machine's color pick (`iconMachine`), else the secondary ink like every other
    /// row's icon.
    public var iconTone: HoverCardTone?
    /// The machine whose color pick (`appearance.machineColors`) the icon draws in; with no pick
    /// (or nil) the icon keeps textSecondary.
    public var iconMachine: String?

    public init(text: String, ink: HoverCardTone = .secondary, lines: Int = 1, status: String? = nil,
                statusTone: HoverCardTone = .secondary, additions: Int? = nil, deletions: Int? = nil,
                accessory: HoverCardAccessory? = nil, iconTone: HoverCardTone? = nil, iconMachine: String? = nil) {
        self.iconTone = iconTone
        self.text = text
        self.ink = ink
        self.lines = lines
        self.status = status
        self.statusTone = statusTone
        self.additions = additions
        self.deletions = deletions
        self.accessory = accessory
        self.iconMachine = iconMachine
    }

    /// "+12", "−3": the counts as they read.
    public var additionsText: String? { additions.map { "+\($0)" } }
    public var deletionsText: String? { deletions.map { "\u{2212}\($0)" } }

    /// The row as one line of text, in reading order (tests, `debug.hover_cards`, accessibility).
    public var spoken: String {
        [status, text, additionsText, deletionsText, accessory?.spoken].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

extension HoverCardAccessory {
    /// The ring's percentage ("62%"); nil for a mark without words.
    public var label: String? {
        guard case .ring(let fraction, _) = self else { return nil }
        return "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }

    var spoken: String? { label }

    var tone: HoverCardTone {
        switch self {
        case .dot(let tone), .ring(_, let tone), .bars(_, let tone): tone
        }
    }
}

/// One row of a hover card, shared by the sidebar's workspace card and the tab strip's card: the
/// icon on the card's icon column, the text beside it on one leading edge, a colored status word
/// and counts inline, and the trailing mark (a dot, a ring or bars) on the card's trailing edge.
/// The row paints no fill: the card's overlay glass is the only surface.
///
/// The parts stand on the text's first baseline; the icon and the mark center on the middle of
/// its first line's capitals (`NSFont.iconBaselineOffsetFromTop(iconHeight:)`), so a row whose
/// text wraps keeps them on its first line (Lawrence 2026-10-21).
@MainActor
public final class HoverCardRowView: NSView {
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

    private struct ConfigureKey: Equatable {
        let content: HoverCardRowContent
        let imageID: ObjectIdentifier?
        let font: NSFont
        let wrapWidth: CGFloat
        let truncation: NSLineBreakMode
    }

    private struct AppliedColorKey: Equatable {
        let iconTint: ColorKey
        let statusColor: ColorKey
        let textColor: ColorKey
        let additionsColor: ColorKey
        let deletionsColor: ColorKey
    }

    /// The default icon column: 13 pt, a step above the 10.5 pt caption.
    public static var iconSize: CGFloat { 13 }
    /// The gap from the icon column to the text: `Metrics.space2` in whole points. A density scale (#44449) can make
    /// `space2` fractional, and a stack view snaps a half-point gap to a pixel that frame-laid rows beside it do not,
    /// so the text columns part.
    public static var iconGap: CGFloat { Metrics.space2.rounded() }

    /// This row's icon column; a card sized by its own tokens (the sidebar's workspace card) sets it.
    public var iconSide: CGFloat = HoverCardRowView.iconSize {
        didSet {
            guard iconSide != oldValue else { return }
            iconWidth?.constant = iconSide
            iconHeight?.constant = iconSide
            iconView.side = iconSide
        }
    }
    private var iconWidth: NSLayoutConstraint?
    private var iconHeight: NSLayoutConstraint?

    public let icon: NSImageView
    private let iconView = HoverCardIconView()
    public let statusLabel = ChromeLabel(labelWithString: "")
    public let textLabel = ChromeLabel(labelWithString: "")
    public let additionsLabel = ChromeLabel(labelWithString: "")
    public let deletionsLabel = ChromeLabel(labelWithString: "")
    public let accessoryView = HoverCardAccessoryView()
    private let stack = NSStackView()
    public private(set) var content = HoverCardRowContent(text: "")
    private var appliedConfigureKey: ConfigureKey?
    private var appliedColorKey: AppliedColorKey?
    var onConfigure: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    public init() {
        icon = iconView
        super.init(frame: .zero)
        iconView.line = textLabel
        accessoryView.line = textLabel
        for label in [statusLabel, additionsLabel, deletionsLabel] {
            label.font = Typography.body
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        textLabel.font = Typography.body
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        textLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        accessoryView.setContentHuggingPriority(.required, for: .horizontal)
        accessoryView.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The text and its counts read from the leading edge; the live mark sits at the trailing one.
        stack.setViews([icon, statusLabel, textLabel, additionsLabel, deletionsLabel], in: .leading)
        stack.setViews([accessoryView], in: .trailing)
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = Self.iconGap
        stack.setCustomSpacing(Metrics.space1, after: additionsLabel)
        stack.setCustomSpacing(Metrics.space3, after: deletionsLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let iconWidth = icon.widthAnchor.constraint(equalToConstant: iconSide)
        let iconHeight = icon.heightAnchor.constraint(equalToConstant: iconSide)
        (self.iconWidth, self.iconHeight) = (iconWidth, iconHeight)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconWidth,
            iconHeight,
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `content` beside `image`. `wrapWidth` is the text's width when it may wrap (the card
    /// sizes in one pass); `font` the text's (a running time takes digits of one width).
    public func configure(_ content: HoverCardRowContent, image: NSImage?, font: NSFont = Typography.body,
                          wrapWidth: CGFloat = 0, truncation: NSLineBreakMode = .byTruncatingTail) {
        let key = ConfigureKey(content: content, imageID: image.map(ObjectIdentifier.init), font: font,
                               wrapWidth: wrapWidth, truncation: truncation)
        if appliedConfigureKey != key {
            appliedConfigureKey = key
            self.content = content
            icon.image = image
            icon.isHidden = image == nil
            statusLabel.stringValue = content.status ?? ""
            statusLabel.isHidden = (content.status ?? "").isEmpty
            textLabel.stringValue = content.text
            textLabel.font = font
            textLabel.maximumNumberOfLines = content.lines
            textLabel.truncatesLastVisibleLine = true
            textLabel.lineBreakMode = content.lines > 1 ? .byWordWrapping : truncation
            textLabel.preferredMaxLayoutWidth = content.lines > 1 ? wrapWidth : 0
            additionsLabel.stringValue = content.additionsText ?? ""
            additionsLabel.isHidden = content.additions == nil
            deletionsLabel.stringValue = content.deletionsText ?? ""
            deletionsLabel.isHidden = content.deletions == nil
            accessoryView.accessory = content.accessory
            accessoryView.isHidden = content.accessory == nil
            onConfigure?()
        }
        applyColors()
    }

    /// The row's text as shown, in reading order (the status word, the text, the counts, a ring's
    /// percentage): `debug.hover_cards` and tests.
    public var shownText: String {
        [statusLabel, textLabel, additionsLabel, deletionsLabel].filter { !$0.isHidden }.map(\.stringValue)
            .appending(accessoryView.isHidden ? nil : accessoryView.accessory?.label)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Recolors the row in its theme scope; the card runs it on adopt and on every theme change.
    public func applyColors() {
        performWithTheme {
            let iconTint = content.iconTone?.color
                ?? content.iconMachine.flatMap { MachineColor(name: $0).pickedColor } ?? Palette.textSecondary
            let statusColor = content.statusTone.color
            let textColor = content.ink.color
            let additionsColor = HoverCardTone.success.color
            let deletionsColor = HoverCardTone.danger.color
            let key = AppliedColorKey(
                iconTint: ColorKey(iconTint),
                statusColor: ColorKey(statusColor),
                textColor: ColorKey(textColor),
                additionsColor: ColorKey(additionsColor),
                deletionsColor: ColorKey(deletionsColor)
            )
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            icon.contentTintColor = iconTint
            statusLabel.textColor = statusColor
            textLabel.textColor = textColor
            additionsLabel.textColor = additionsColor
            deletionsLabel.textColor = deletionsColor
            onApplyColors?()
        }
        accessoryView.applyColors()
    }

    /// A store repaint with no new theme (a machine color picked while the card shows) reaches
    /// the row only through this hook.
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

private extension Array where Element == String {
    func appending(_ element: String?) -> [String] { element.map { self + [$0] } ?? self }
}

#if DEBUG
/// DEBUG ONLY: a gallery's hover card body on the shared overlay glass, outside the hover card
/// panel: it recolors the body when it joins a window and on every theme change, as the panel
/// does for a shown card (`debug.hover_cards {gallery}`, HoverCardGallery).
@MainActor
public final class HoverCardGalleryHost: NSView, ThemeResponsive {
    private let recolor: () -> Void
    private weak var observedScope: ThemeScope?
    private let body: NSView
    /// The card in the popup host a hover shows it in (``HoverCardPanel``), shadow and all, so the
    /// gallery draws what a hover draws. Without it the gallery showed no host shadow, and a second,
    /// black shadow under Liquid Glass (a dark ring on a dark theme; Leo 2026-11-22: "this hover
    /// preview of the tabs situation has a black border") never showed here. It overhangs this view by
    /// the shadow band, as the panel's window does.
    private let host: PopupHostView

    /// - Parameter cornerRadius: the real card's shape, so the gallery shows what a hover shows: nil
    ///   is the floating panels' (`HoverCardPanel.cornerRadius`); a tab's card passes the tab's.
    public init(body: NSView, cornerRadius: CGFloat? = nil, recolor: @escaping () -> Void) {
        self.recolor = recolor
        self.body = body
        let radius = cornerRadius ?? HoverCardPanel.cornerRadius
        let glass = Glass.makeOverlayPanel(cornerRadius: radius, interactive: false, cardFill: false)
        // The shared hover surface the real card draws (``HoverSurfaceLook``).
        HoverSurfaceLook.current.apply(to: glass)
        body.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            body.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
        ])
        host = PopupHostView(card: glass)
        host.cornerRadius = radius
        super.init(frame: .zero)
        addSubview(host)
    }

    /// The card's own size; the host's shadow band lies outside it.
    public override var intrinsicContentSize: NSSize { body.fittingSize }

    public override func layout() {
        super.layout()
        let band = PopupStyle.standard.shadowMargin
        let nextFrame = bounds.insetBy(dx: -band, dy: -band)
        if host.frame != nextFrame { host.frame = nextFrame }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A theme switch that keeps light or dark changes no appearance: hear the nearest scope's
        // theme itself (the app's when the page has none of its own).
        observedScope?.removeResponder(self)
        observedScope = nil
        if window != nil {
            let scope = ThemeScopeRegistry.resolve(self)
            scope.addResponder(self)
            observedScope = scope
        }
        recolor()
    }

    public func themeDidChange() {
        recolor()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }
}
#endif

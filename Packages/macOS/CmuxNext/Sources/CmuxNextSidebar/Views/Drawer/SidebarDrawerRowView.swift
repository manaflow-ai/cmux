import AppKit
import CmuxAgentBrands
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// One rich item row inside a sidebar drawer mode (agent thread, activity item, terminal inbox row,
/// workspace space row, or archived session).
final class SidebarDrawerRowView: NSView {
    private(set) var item: SidebarDrawerItem
    var onAction: ((SidebarDrawerAction) -> Void)?

    private let iconView = DecorativeImageView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let ageLabel = ChromeLabel(labelWithString: "")
    private let stateChip = ChromeLabel(labelWithString: "")
    private let subtitleLabel = ChromeLabel(labelWithString: "")
    private let previewLabel = ChromeLabel(wrappingLabelWithString: "")
    private let indicator = StatusIndicatorView()
    private let unreadDot = CALayer()
    private let markReadButton = SidebarIconButton(symbol: "checkmark.circle", label: Strings.priorityMarkRead)
    private let restoreButton = SidebarIconButton(symbol: "arrow.uturn.backward", label: Strings.priorityRestore)
    private let answers = SidebarAnswerButtons()
    private var hasBrandMark = false
    private var pointerHover: PointerHover?
    private var isHovered = false { didSet { if oldValue != isHovered { needsLayout = true; needsDisplay = true } } }
    private var isPressed = false { didSet { if oldValue != isPressed { needsDisplay = true } } }

    init(item: SidebarDrawerItem, now: Date = Date()) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail
        stateChip.lineBreakMode = .byTruncatingTail
        ageLabel.alignment = .right
        previewLabel.maximumNumberOfLines = 2
        previewLabel.truncatesLastVisibleLine = true
        unreadDot.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(unreadDot)
        [iconView, titleLabel, ageLabel, indicator, stateChip, subtitleLabel, previewLabel,
         markReadButton, restoreButton, answers].forEach(addSubview)
        markReadButton.onPress = { [weak self] in
            guard let self else { return }
            self.onAction?(.markRead(self.item))
        }
        restoreButton.onPress = { [weak self] in
            guard let self else { return }
            self.onAction?(.restoreArchived(self.item.targetID))
        }
        answers.onAnswer = { [weak self] allow in
            guard let self, let request = self.item.answerRequest else { return }
            self.onAction?(.answer(sessionID: self.item.targetID, requestID: request, allow: allow))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
        configure(item, now: now)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static func height(for item: SidebarDrawerItem) -> CGFloat {
        let titleH = ceil(SidebarStyle.titleFont.boundingRectForFont.height)
        let metaH = ceil(SidebarStyle.subtitleFont.boundingRectForFont.height)
        let hasMeta = item.subtitle?.isEmpty == false || Self.chipText(for: item) != nil
        let hasPreview = item.preview?.isEmpty == false
        let previewH = hasPreview ? metaH * 2 + Metrics.space1 : 0
        let answerH = item.answerRequest != nil ? SidebarPriorityRowView.answerLine + Metrics.space1 : 0
        return Metrics.space2 * 2 + titleH + (hasMeta ? metaH + 2 : 0) + previewH + answerH
    }

    func configure(_ item: SidebarDrawerItem, now: Date) {
        self.item = item
        titleLabel.stringValue = item.title
        ageLabel.stringValue = item.timestamp.flatMap { Self.relativeAge(from: $0, to: now) } ?? ""
        let chip = Self.chipText(for: item)
        stateChip.stringValue = chip ?? ""
        stateChip.isHidden = chip == nil
        subtitleLabel.stringValue = item.subtitle ?? ""
        subtitleLabel.isHidden = item.subtitle?.isEmpty != false
        previewLabel.stringValue = item.preview ?? ""
        previewLabel.isHidden = item.preview?.isEmpty != false

        let glyphSize = SidebarStyle.kindGlyphSize
        switch item.kind {
        case .agent, .archivedChat:
            let brandMark = item.brand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: glyphSize) }
            hasBrandMark = brandMark != nil
            iconView.image = brandMark ?? NSImage.icon(symbol: "sparkles", size: glyphSize)
        case .terminal:
            hasBrandMark = false
            iconView.image = NSImage.icon(symbol: "terminal", size: glyphSize)
        case .workspace:
            hasBrandMark = false
            iconView.image = NSImage.icon(symbol: "square.stack", size: glyphSize)
        }
        indicator.configure(Self.indicatorState(item.state))
        answers.isHidden = item.answerRequest == nil
        answers.target = item.answerRequest.map { "\(item.id)\u{1F}\($0)" }
        setAccessibilityLabel([item.title, chip, item.subtitle, item.preview].compactMap(\.self).joined(separator: ", "))
        needsLayout = true
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        for button in [markReadButton, restoreButton] where !button.isHidden && button.frame.contains(local) {
            return button.hitTest(local) ?? button
        }
        if !answers.isHidden {
            let inAnswers = answers.convert(local, from: self)
            for button in [answers.allow, answers.deny] where button.frame.contains(inAnswers) { return button }
        }
        return self
    }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = SidebarStyle.rowCornerRadius
            layer?.cornerCurve = .continuous
            if isPressed {
                layer?.backgroundColor = Palette.selectionFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = Palette.hoverFill.cgColor
            } else {
                layer?.backgroundColor = nil
            }
            titleLabel.textColor = item.unread || item.needsAttention ? Palette.textPrimary : Palette.sidebarTitle
            ageLabel.textColor = Palette.textTertiary
            subtitleLabel.textColor = Palette.textTertiary
            previewLabel.textColor = Palette.textSecondary
            stateChip.textColor = switch item.state {
            case .needsYou: Palette.attention
            case .failed, .ciFailing: Palette.danger
            case .unread: Palette.notificationBlue
            case .working, .idle, .archived: Palette.textTertiary
            }
            unreadDot.backgroundColor = Palette.notificationBlue.cgColor
            if hasBrandMark {
                iconView.contentTintColor = Palette.textPrimary
            } else if let color = item.agentColor {
                iconView.contentTintColor = color.markColor
            } else {
                iconView.contentTintColor = Palette.textSecondary
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let padX = Metrics.space2 + 2
        let padY = Metrics.space2
        titleLabel.font = SidebarStyle.titleFont
        ageLabel.font = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.detail, weight: TypeScale.regular)
        stateChip.font = NSFont.systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
        subtitleLabel.font = SidebarStyle.subtitleFont
        previewLabel.font = SidebarStyle.subtitleFont
        indicator.dotDiameter = SidebarStyle.statusDotSize

        let lineH = ceil(SidebarStyle.titleFont.boundingRectForFont.height)
        let metaH = ceil(SidebarStyle.subtitleFont.boundingRectForFont.height)
        let iconSide = SidebarStyle.kindGlyphSize
        let dotSize: CGFloat = 6

        unreadDot.isHidden = !item.unread
        unreadDot.frame = CGRect(x: 3, y: padY + (lineH - dotSize) / 2, width: dotSize, height: dotSize)
        unreadDot.cornerRadius = dotSize / 2

        let iconX = padX + 4
        iconView.frame = NSRect(x: iconX, y: padY + (lineH - iconSide) / 2, width: iconSide, height: iconSide)
        let textX = iconX + iconSide + Metrics.space2
        var trailing = b.width - padX

        let showsMarkRead = isHovered && item.canMarkRead
        let showsRestore = isHovered && item.kind == .archivedChat
        markReadButton.isHidden = !showsMarkRead
        restoreButton.isHidden = !showsRestore
        let actionSide = lineH + 2
        if showsMarkRead {
            markReadButton.frame = NSRect(x: trailing - actionSide, y: padY - 1, width: actionSide, height: actionSide)
            trailing = markReadButton.frame.minX - Metrics.space1
        }
        if showsRestore {
            restoreButton.frame = NSRect(x: trailing - actionSide, y: padY - 1, width: actionSide, height: actionSide)
            trailing = restoreButton.frame.minX - Metrics.space1
        }

        let showsActions = showsMarkRead || showsRestore
        ageLabel.isHidden = showsActions || ageLabel.stringValue.isEmpty
        if !ageLabel.isHidden {
            let ageW = ceil(ageLabel.naturalSize.width)
            ageLabel.frame = NSRect(x: trailing - ageW, y: padY + (lineH - metaH) / 2, width: ageW, height: metaH)
            trailing = ageLabel.frame.minX - Metrics.space1
        }

        indicator.isHidden = showsActions || !indicator.state.isVisible
        if !indicator.isHidden {
            let mark = SidebarStyle.indicatorSize
            indicator.frame = NSRect(x: trailing - mark, y: padY + (lineH - mark) / 2, width: mark, height: mark)
            trailing = indicator.frame.minX - Metrics.space1
        }

        titleLabel.frame = NSRect(x: textX, y: padY, width: max(0, trailing - textX), height: lineH)
        var y = padY + lineH

        let hasChip = !stateChip.isHidden
        let hasSubtitle = !subtitleLabel.isHidden
        if hasChip || hasSubtitle {
            y += 2
            var metaX = textX
            let metaEnd = b.width - padX
            if hasChip {
                let chipW = min(ceil(stateChip.naturalSize.width), max(0, metaEnd - metaX))
                stateChip.frame = NSRect(x: metaX, y: y, width: chipW, height: metaH)
                metaX += chipW + Metrics.space2
            }
            if hasSubtitle {
                subtitleLabel.frame = NSRect(x: metaX, y: y, width: max(0, metaEnd - metaX), height: metaH)
            }
            y += metaH
        }

        if !previewLabel.isHidden {
            y += Metrics.space1
            previewLabel.frame = NSRect(x: textX, y: y, width: max(0, b.width - padX - textX), height: metaH * 2)
            y += metaH * 2
        }

        if !answers.isHidden {
            y += Metrics.space1
            answers.frame = NSRect(x: textX, y: y, width: max(0, b.width - padX - textX), height: SidebarPriorityRowView.answerLine)
        }
    }

    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onAction?(.open(item))
    }

    override func accessibilityPerformPress() -> Bool {
        onAction?(.open(item))
        return true
    }

    private static func chipText(for item: SidebarDrawerItem) -> String? {
        switch item.state {
        case .needsYou: Strings.priorityNeedsYou
        case .failed: Strings.priorityFailed
        case .ciFailing: Strings.priorityCIFailing
        case .working: Strings.priorityWorking
        case .unread: item.kind == .terminal ? Strings.drawerKindTerminal : Strings.priorityDone
        case .idle: item.kind == .terminal ? Strings.drawerKindTerminal : nil
        case .archived: Strings.drawerSectionArchived
        }
    }

    private static func indicatorState(_ state: SidebarDrawerItem.State) -> StatusIndicatorState {
        switch state {
        case .needsYou: .waiting
        case .working: .working
        case .failed, .ciFailing: .error
        case .unread, .idle, .archived: .idle
        }
    }

    private static func relativeAge(from start: Date, to now: Date) -> String? {
        let seconds = max(0, now.timeIntervalSince(start))
        if seconds < 60 { return "now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }
}

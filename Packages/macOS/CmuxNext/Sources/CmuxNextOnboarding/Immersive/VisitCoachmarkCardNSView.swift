import AppKit
import CmuxNextDesign
import QuartzCore

/// Pure AppKit Beat 2 omnibar popover coachmark with integrated top-center caret and quick-fill button.
@MainActor
final class VisitCoachmarkCardNSView: NSView {
    override var isFlipped: Bool { true }

    let bubbleLayer = CAShapeLayer()
    private var lastBubbleRect: CGRect?
    private var appliedLayoutBounds: CGRect?
    private var appliedNudged: Bool?
    private var cachedTitleHeight: CGFloat?
    private var cachedSubtitleHeight: CGFloat?
    private let titleLabel = NSTextField(labelWithString: "Type any URL & press ↵")
    private let subtitleLabel = NSTextField(labelWithString: "Try cmux.com or any site you like.")
    private let actionButton = NSButton(title: "cmux.com →", target: nil, action: nil)
    private let onQuickFill: @MainActor () -> Void
    var onSetNudged: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    init(frame: NSRect, onQuickFill: @escaping @MainActor () -> Void) {
        self.onQuickFill = onQuickFill
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        bubbleLayer.fillColor = NSColor(white: 0.115, alpha: 0.97).cgColor // colour-allow: approved immersive onboarding studio palette
        bubbleLayer.strokeColor = NSColor.white.withAlphaComponent(0.16).cgColor
        bubbleLayer.lineWidth = 0.9
        bubbleLayer.shadowColor = NSColor.black.cgColor
        bubbleLayer.shadowOpacity = 0.46
        bubbleLayer.shadowRadius = 14
        bubbleLayer.shadowOffset = CGSize(width: 0, height: 7)
        layer?.addSublayer(bubbleLayer)
        appliedNudged = false

        titleLabel.font = .systemFont(ofSize: TypeScale.Base.body, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: TypeScale.Base.caption, weight: .regular)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.60)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        addSubview(subtitleLabel)

        actionButton.isBordered = false
        actionButton.wantsLayer = true
        actionButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.94).cgColor
        actionButton.attributedTitle = NSAttributedString(
            string: "cmux.com →",
            attributes: [
                .font: NSFont.systemFont(ofSize: TypeScale.Base.caption, weight: .semibold),
                .foregroundColor: NSColor(white: 0.08, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            ]
        )
        actionButton.target = self
        actionButton.action = #selector(handleQuickFill)
        addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleQuickFill() {
        onQuickFill()
    }

    func setNudged(_ nudged: Bool) {
        guard appliedNudged != nudged else { return }
        appliedNudged = nudged
        bubbleLayer.strokeColor = NSColor.white.withAlphaComponent(nudged ? 0.52 : 0.16).cgColor
        bubbleLayer.lineWidth = nudged ? 1.25 : 0.9
        onSetNudged?()
    }

    override func layout() {
        super.layout()
        if appliedLayoutBounds == bounds, bubbleLayer.shadowPath != nil { return }
        let cardW: CGFloat = 392
        let cardH: CGFloat = 68
        let cardX = (bounds.width - cardW) * 0.5
        let cardY: CGFloat = 12
        let cardRect = CGRect(x: cardX, y: cardY, width: cardW, height: cardH)
        if bubbleLayer.frame != bounds { bubbleLayer.frame = bounds }
        if lastBubbleRect != cardRect || bubbleLayer.shadowPath == nil {
            lastBubbleRect = cardRect
            let path = Self.bubblePath(in: cardRect, cornerRadius: 13, caretWidth: 14, caretHeight: 7)
            bubbleLayer.path = path
            bubbleLayer.shadowPath = path
        }

        let titleH = cachedTitleHeight ?? {
            titleLabel.sizeToFit()
            let h = titleLabel.frame.height
            cachedTitleHeight = h
            return h
        }()
        let subtitleH = cachedSubtitleHeight ?? {
            subtitleLabel.sizeToFit()
            let h = subtitleLabel.frame.height
            cachedSubtitleHeight = h
            return h
        }()
        let textX = cardX + 16
        let titleFrame = NSRect(x: textX, y: cardY + 19, width: 240, height: titleH)
        if titleLabel.frame != titleFrame { titleLabel.frame = titleFrame }
        let subtitleFrame = NSRect(x: textX, y: cardY + 19 + titleH + 3, width: 240, height: subtitleH)
        if subtitleLabel.frame != subtitleFrame { subtitleLabel.frame = subtitleFrame }

        let btnW: CGFloat = 96
        let btnH: CGFloat = 28
        let btnFrame = NSRect(x: cardRect.maxX - 16 - btnW, y: cardY + 7 + (cardH - 7 - btnH) * 0.5, width: btnW, height: btnH)
        if actionButton.frame != btnFrame { actionButton.frame = btnFrame }
        if actionButton.layer?.cornerRadius != btnH * 0.5 {
            actionButton.layer?.cornerRadius = btnH * 0.5 // radius-allow: full-pill onboarding coachmark CTA
        }
        appliedLayoutBounds = bounds
        onLayoutPass?()
    }

    private static func bubblePath(in rect: CGRect, cornerRadius: CGFloat, caretWidth: CGFloat, caretHeight: CGFloat) -> CGPath {
        let r = min(cornerRadius, min(rect.width, rect.height - caretHeight) * 0.5)
        let top = rect.minY + caretHeight
        let midX = rect.midX
        let halfCaret = caretWidth * 0.5
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + r, y: top))
        path.addLine(to: CGPoint(x: midX - halfCaret, y: top))
        path.addLine(to: CGPoint(x: midX, y: rect.minY))
        path.addLine(to: CGPoint(x: midX + halfCaret, y: top))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: top))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: top + r), radius: r, startAngle: -.pi * 0.5, endAngle: 0, clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: .pi * 0.5, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .pi * 0.5, endAngle: .pi, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: top + r))
        path.addArc(center: CGPoint(x: rect.minX + r, y: top + r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        path.closeSubpath()
        return path
    }
}

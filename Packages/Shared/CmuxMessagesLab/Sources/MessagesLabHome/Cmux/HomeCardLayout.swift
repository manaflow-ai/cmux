import AppKit
import CmuxHomeCore

/// Where a chat card's parts sit in its bubble (body top-left origin), for drawing and for clicks: one pure
/// function of the payload and the width, so a click hits what was drawn.
struct HomeCardLayout {
    /// What a click on a part of the card does.
    enum Action: Equatable, Sendable {
        /// Screen Sharing to the card's machine.
        case openScreen
        /// The page, beside the chat (never the focused pane).
        case openPage
        /// The page's thumbnail: taken now (a page elsewhere loads only on this click), or shown larger or
        /// smaller in place.
        case thumbnail
        /// A question's option, by index.
        case answer(Int)
    }

    /// A drawn button.
    struct Button {
        var action: Action
        var title: String
        var frame: CGRect
        /// Filled with the accent (the card's main action, a chosen answer).
        var filled: Bool
        var destructive = false
        /// Dimmed: it takes no click now.
        var enabled = true
    }

    static let pad: CGFloat = 12
    static let gap: CGFloat = 8
    static let buttonHeight: CGFloat = 28
    static let screenWidth: CGFloat = 300
    static let pageWidth: CGFloat = 340
    static let questionWidth: CGFloat = 340
    static let iconSize: CGFloat = 36
    static var titleFont: NSFont { HomeFonts.system(ofSize: 13, weight: .semibold) }
    static var detailFont: NSFont { HomeFonts.system(ofSize: 11) }
    static var buttonFont: NSFont { HomeFonts.system(ofSize: 12, weight: .medium) }

    var size: CGSize
    var buttons: [Button] = []
    /// The screen card's icon; the page card's thumbnail.
    var picture: CGRect = .zero
    var title: String = ""
    var titleOrigin: CGPoint = .zero
    var detail: String = ""
    var detailOrigin: CGPoint = .zero
    /// Whether the detail line is good news (a green dot before it: online).
    var detailDot: Bool?
    /// A question's words, wrapped.
    var text: TextLayout?
    var textTop: CGFloat = 0

    /// The action at `point`, if a part that takes clicks is under it.
    func action(at point: CGPoint) -> Action? {
        if let button = buttons.first(where: { $0.enabled && $0.frame.insetBy(dx: -2, dy: -3).contains(point) }) { return button.action }
        if picture.contains(point), case .openPage? = buttons.first?.action { return .thumbnail }
        return nil
    }

    init(_ payload: HomeCardPayload, width: CGFloat) {
        size = CGSize(width: min(width, 120), height: 44)
        switch payload.card {
        case .screen(let card)?: self = Self.screen(card, payload.live, width: width)
        case .preview(let card)?: self = Self.page(card, payload.live, width: width)
        case .question(let card)?: self = Self.question(card, payload.live, width: width)
        case .compare?, nil: break
        }
    }

    private init(size: CGSize) { self.size = size }

    /// `text` cut with an ellipsis to fit `width` in `font`.
    static func fit(_ text: String, font: NSFont, width: CGFloat) -> String {
        guard TextDraw.width(text, font: font) > width else { return text }
        var shown = text
        while !shown.isEmpty, TextDraw.width(shown + "…", font: font) > width { shown.removeLast() }
        return shown + "…"
    }

    static func buttonWidth(_ title: String) -> CGFloat {
        ceil(TextDraw.width(title, font: buttonFont)) + 24
    }

    /// The machine's icon, its name, whether it is online, and Open.
    static func screen(_ card: ChatCardScreen, _ live: HomeCardPayload.Live, width: CGFloat) -> HomeCardLayout {
        let w = max(160, min(screenWidth, width))
        var l = HomeCardLayout(size: CGSize(width: w, height: pad * 2 + iconSize))
        l.picture = CGRect(x: pad, y: pad, width: iconSize, height: iconSize)
        let open = CmuxStrings.cardScreenOpen
        let bw = buttonWidth(open)
        let button = CGRect(x: w - pad - bw, y: pad + (iconSize - buttonHeight) / 2, width: bw, height: buttonHeight)
        l.buttons = [Button(action: .openScreen, title: open, frame: button, filled: true)]
        let textX = l.picture.maxX + 10
        let room = max(20, button.minX - gap - textX)
        l.title = fit(card.machine, font: titleFont, width: room)
        l.titleOrigin = CGPoint(x: textX, y: pad + 15)
        let state = live.online.map { $0 ? CmuxStrings.cardScreenOnline : CmuxStrings.cardScreenOffline } ?? CmuxStrings.cardScreenChecking
        l.detailDot = live.online
        let dotRoom: CGFloat = live.online == nil ? 0 : 10
        l.detail = fit(card.note.map { state + " · " + $0 } ?? state, font: detailFont, width: room - dotRoom)
        l.detailOrigin = CGPoint(x: textX + dotRoom, y: pad + 31)
        return l
    }

    /// The page's thumbnail over its title and host, and Open.
    static func page(_ card: ChatCardPreview, _ live: HomeCardPayload.Live, width: CGFloat) -> HomeCardLayout {
        let w = max(180, min(live.expanded ? max(pageWidth, min(width, 680)) : pageWidth, width))
        let thumb = CGRect(x: 0, y: 0, width: w, height: (w * 10 / 16).rounded())
        var l = HomeCardLayout(size: CGSize(width: w, height: thumb.maxY + pad * 2 + 30))
        l.picture = thumb
        let open = CmuxStrings.cardPageOpen
        let bw = buttonWidth(open)
        let button = CGRect(x: w - pad - bw, y: thumb.maxY + pad + 1, width: bw, height: buttonHeight)
        l.buttons = [Button(action: .openPage, title: open, frame: button, filled: false)]
        let room = max(20, button.minX - gap - pad)
        l.title = fit(card.shownTitle, font: titleFont, width: room)
        l.titleOrigin = CGPoint(x: pad, y: thumb.maxY + pad + 12)
        let host = card.url.host().map { h in card.url.port.map { "\(h):\($0)" } ?? h } ?? card.url.absoluteString
        l.detail = fit(card.note.map { host + " · " + $0 } ?? host, font: detailFont, width: room)
        l.detailOrigin = CGPoint(x: pad, y: thumb.maxY + pad + 28)
        return l
    }

    /// The question, then one button per option (side by side when they fit, else one per line), then where
    /// it stands once it is not open.
    static func question(_ card: ChatCardQuestion, _ live: HomeCardPayload.Live, width: CGFloat) -> HomeCardLayout {
        let w = max(180, min(questionWidth, width))
        let text = TextLayout.make(card.question, runs: [], maxWidth: w - 2 * pad, font: titleFont)
        var l = HomeCardLayout(size: .zero)
        l.text = text
        l.textTop = Fixture.bubblePadY
        var y = l.textTop + text.textHeight(hard: Fixture.lineHeight) + 10
        let state = live.question ?? .open
        let open = state == .open
        let chosen: String? = switch state {
        case .answered(let choice): choice
        case .sending(let choice): choice
        default: nil
        }
        let widths = card.options.map { buttonWidth($0.label) }
        let inRow = widths.reduce(0, +) + gap * CGFloat(max(0, widths.count - 1)) <= w - 2 * pad
        var x = pad
        let each = inRow ? (w - 2 * pad - gap * CGFloat(widths.count - 1)) / CGFloat(widths.count) : w - 2 * pad
        for (index, option) in card.options.enumerated() {
            let frame = CGRect(x: x, y: y, width: each, height: buttonHeight)
            l.buttons.append(Button(action: .answer(index), title: fit(option.label, font: buttonFont, width: each - 16), frame: frame,
                                    filled: option.label == chosen, destructive: option.destructive, enabled: open))
            if inRow { x += each + gap } else { y += buttonHeight + 6 }
        }
        y += inRow ? buttonHeight : -6
        switch state {
        case .open: break
        case .answered(let choice?): l.detail = CmuxStrings.cardQuestionChose(choice)
        case .answered(nil): l.detail = CmuxStrings.cardQuestionAnswered
        case .sending: l.detail = CmuxStrings.cardQuestionSending
        case .replaced: l.detail = CmuxStrings.cardQuestionReplaced
        }
        if !l.detail.isEmpty {
            l.detail = fit(l.detail, font: detailFont, width: w - 2 * pad)
            l.detailOrigin = CGPoint(x: pad, y: y + 16)
            y += 22
        }
        l.size = CGSize(width: w, height: ceil(y + pad))
        return l
    }
}

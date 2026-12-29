import AppKit
import CmuxHomeRender
import CmuxNextDesign
import MessagesLabHome

/// Meet Chief's colours: the bubble and the primary pill from the Chief chat's own palette (`HomePalette`: Messages'
/// grey and the sent blue in the iMessage style, the theme's in the theme style); the card, its rows and controls
/// from the lab's measured iMessage set (``HomeChiefOnboardingInk``), dark or light to match the bubble. The chat
/// paints the lab's page behind it while it shows (``HomeNativeTranscriptView``).
extension HomeChiefOnboardingCard {
    struct Colors {
        var ink: HomeChiefOnboardingInk
        var bubble, bubbleText, accent, onAccent, danger: NSColor
        /// The sent bubble's gradient (top to bottom) and text, for the person's answers.
        var sent: [NSColor]
        var sentStops: [NSNumber]
        var sentText: NSColor
    }

    /// Colours from the chat's palette (caller runs inside `performWithTheme`); the theme's own inks are no longer
    /// read: the card draws in the lab's set, while the bubbles reuse `HomeBubbleStyle`'s measured Messages fill.
    func applyColors(bubbles: HomePalette, measuredAccent: Bool = true, primary: NSColor, secondary: NSColor, tertiary: NSColor,
                     fill: NSColor, hover: NSColor, selection: NSColor, inset: NSColor, border: NSColor, lit: NSColor,
                     danger: NSColor) { // theme-scoped
        func ns(_ color: HomeColor) -> NSColor { NSColor(cgColor: color.cgColor) ?? .clear }
        let outgoing = HomeBubbleStyle.outgoingGradient(palette: bubbles, measuredAccent: measuredAccent)
        let accent = bubbles.outgoingGradient.first.map { ns($0.color) } ?? outgoing.colors.last ?? .clear
        let bubble = ns(bubbles.incomingBubble)
        colors = Colors(ink: HomeChiefOnboardingInk.matching(bubble), bubble: bubble, bubbleText: ns(bubbles.incomingText),
                        accent: accent, onAccent: outgoing.text, danger: danger,
                        sent: outgoing.colors, sentStops: outgoing.stops, sentText: outgoing.text)
        applyStoredColors()
    }

    func applyStoredColors() {
        guard let colors else { return }
        let ink = colors.ink
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        bubble.applyColors(fill: colors.bubble, text: colors.bubbleText)
        askBubble.applyColors(fill: colors.bubble, text: colors.bubbleText)
        noteBubble.applyColors(fill: colors.bubble, text: colors.bubbleText)
        for entry in history {
            entry.message.applyColors(fill: colors.bubble, text: colors.bubbleText)
            entry.ask.applyColors(fill: colors.bubble, text: colors.bubbleText)
            entry.answer.applyColors(gradient: colors.sent, stops: colors.sentStops, text: colors.sentText)
        }
        for entry in retries {
            entry.reply.applyColors(fill: colors.bubble, text: colors.bubbleText)
            entry.sent.applyColors(gradient: colors.sent, stops: colors.sentStops, text: colors.sentText)
        }
        setupView.applyInk(ink)
        let cardBG = ink.card.cgColor
        let borderCG = ink.separatorStrong.cgColor
        let lineWidth = hairline
        if let surfaceLayer = surface.layer {
            if surfaceLayer.backgroundColor != cardBG { surfaceLayer.backgroundColor = cardBG }
            if surfaceLayer.borderColor != borderCG { surfaceLayer.borderColor = borderCG }
            if surfaceLayer.borderWidth != lineWidth { surfaceLayer.borderWidth = lineWidth }
        }
        let sepCG = ink.separator.cgColor
        for view in separators {
            if let sepLayer = view.layer, sepLayer.backgroundColor != sepCG {
                sepLayer.backgroundColor = sepCG
            }
        }
        primary.applyInk(.init(text: colors.onAccent, hoverText: colors.onAccent, fill: colors.accent,
                               hoverFill: colors.accent.blended(withFraction: 0.08, of: .white) ?? colors.accent,
                               pressedFill: colors.accent.blended(withFraction: 0.15, of: .black) ?? colors.accent))
        back.applyInk(.init(text: ink.text, hoverText: ink.text, fill: ink.insetStrong, hoverFill: ink.selection,
                            pressedFill: ink.selection, border: ink.separatorStrong))
        skip.applyInk(.init(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover, pressedFill: ink.selection))
        for label in [modelLabel, effortLabel, autoRouteLabel, permissionsLabel] { label.textColor = ink.text }
        autoRouteDetail.textColor = ink.secondary
        let modeFailed = state?.writeFailed == true || state?.renameFailed == true
        modeHint.textColor = modeFailed ? colors.danger : ink.secondary
        modelPopup.applyInk(ink)
        effortSegments.applyInk(ink, hover: ink.hover)
        modeSegments.applyInk(ink, hover: ink.hover)
        autoRouteSwitch.applyColors(on: ink.switchOn, off: ink.switchOff)
        avatar.applyInk(ink)
        let fieldBG = ink.field.cgColor
        let fieldBorder = ink.fieldBorder.cgColor
        if let fieldLayer = nameFieldBox.layer {
            if fieldLayer.backgroundColor != fieldBG { fieldLayer.backgroundColor = fieldBG }
            if fieldLayer.borderColor != fieldBorder { fieldLayer.borderColor = fieldBorder }
            if fieldLayer.borderWidth != lineWidth { fieldLayer.borderWidth = lineWidth }
        }
        nameField.textColor = ink.text
        let placeholderText = HomeChiefOnboardingStrings.name
        let placeholderFont = nameField.font ?? NSFont.systemFont(ofSize: TypeScale.Base.body)
        if cachedPlaceholderKey?.text != placeholderText
            || cachedPlaceholderKey?.font != placeholderFont
            || cachedPlaceholderKey?.color != ink.tertiary {
            cachedPlaceholderKey = (placeholderText, placeholderFont, ink.tertiary)
            nameField.placeholderAttributedString = NSAttributedString(string: placeholderText, attributes: [
                .foregroundColor: ink.tertiary, .font: placeholderFont,
            ])
        }
        (nameField.currentEditor() as? NSTextView)?.insertionPointColor = ink.text
        for row in features { row.applyColors(primary: ink.text, secondary: ink.secondary, tile: ink.insetStrong) }
        for tile in tiles { tile.applyInk(ink, accent: ink.blue) }
    }
}

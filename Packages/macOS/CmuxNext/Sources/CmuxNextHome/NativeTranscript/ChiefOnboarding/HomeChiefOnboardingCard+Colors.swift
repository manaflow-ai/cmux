import AppKit
import CmuxHomeRender
import CmuxNextDesign

/// Meet Chief's colours: the bubbles from the Chief chat's own palette (`HomePalette`: Messages' grey and the sent
/// blue in the iMessage style, the theme's in the theme style); the labels, prompts and pill from the lab's measured
/// iMessage set (``HomeChiefOnboardingInk``), dark or light to match the bubble. The DEV stage forces the light or
/// dark set and paints its page, with Messages' own bubbles for it.
extension HomeChiefOnboardingCard {
    struct Colors {
        var ink: HomeChiefOnboardingInk
        var bubble, bubbleText, accent, onAccent, danger: NSColor
        /// The sent bubble's gradient (top to bottom) and text, for the person's held message.
        var sent: [NSColor]
        var sentStops: [NSNumber]
        var sentText: NSColor
    }

    /// Colours from the chat's palette (caller runs inside `performWithTheme`).
    func applyColors(bubbles: HomePalette, primary: NSColor, secondary: NSColor, tertiary: NSColor, fill: NSColor, hover: NSColor,
                     selection: NSColor, inset: NSColor, border: NSColor, lit: NSColor, danger: NSColor) { // theme-scoped
        func ns(_ color: HomeColor) -> NSColor { NSColor(cgColor: color.cgColor) ?? .clear }
        let sent = bubbles.outgoingGradient.first?.color ?? HomeColor(red: 0, green: 0.48, blue: 1)
        let bubble = ns(bubbles.incomingBubble)
        let gradient = bubbles.outgoingGradient.map { ns($0.color) }
        colors = Colors(ink: HomeChiefOnboardingInk.matching(bubble), bubble: bubble, bubbleText: ns(bubbles.incomingText),
                        accent: ns(sent), onAccent: ns(bubbles.outgoingText), danger: danger,
                        sent: gradient.count > 1 ? gradient : [ns(sent), ns(sent)],
                        sentStops: gradient.count > 1 ? bubbles.outgoingGradient.map { NSNumber(value: Double($0.location)) } : [0, 1],
                        sentText: ns(bubbles.outgoingText))
        applyStoredColors()
    }

    /// The ink in use: the DEV stage's set, else the one matching the chat's bubble.
    var ink: HomeChiefOnboardingInk {
        switch stage {
        case .light: .light
        case .dark: .dark
        case .system: colors?.ink ?? .dark
        }
    }

    func applyStoredColors() {
        guard let colors else { return }
        let ink = ink
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // The stage's page, and Messages' received grey on it, so a forced appearance reads as it would ship.
        layer?.backgroundColor = isStaged ? ink.page.cgColor : NSColor.clear.cgColor
        layer?.cornerRadius = isStaged ? 18 * scale : 0
        let bubbleFill = isStaged ? ink.card : colors.bubble, bubbleText = isStaged ? ink.text : colors.bubbleText
        for bubble in [greeting, capabilities, detected] { bubble.applyColors(fill: bubbleFill, text: bubbleText) }
        held.applyColors(gradient: colors.sent, stops: colors.sentStops, text: colors.sentText)
        checking.textColor = ink.secondary
        for label in [changeLabel, tryLabel] { label.textColor = ink.secondary }
        pill.applyInk(ink)
        // The prompts: quiet capsules on the inset fill with a hairline; the text in full ink, so they read as
        // something to click and not as hints.
        let prompt = HomeChiefOnboardingButton.Ink(text: ink.text, hoverText: ink.text, fill: ink.inset, hoverFill: ink.hover,
                                                   pressedFill: ink.selection, border: ink.separatorStrong)
        for button in starters { button.applyInk(prompt) }
        particle.applyInk(ink, accent: colors.accent, onAccent: colors.onAccent)
        offers.applyInk(ink)
        devBar?.applyInk(ink)
    }
}

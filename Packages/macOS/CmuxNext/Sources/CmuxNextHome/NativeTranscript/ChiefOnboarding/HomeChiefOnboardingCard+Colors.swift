import AppKit
import CmuxHomeRender
import CmuxNextDesign

/// Meet Chief's colours: the bubbles from the Chief chat's own palette (`HomePalette`: Messages' grey and the sent
/// blue in the iMessage style, the theme's in the theme style); the labels, the pill and the picker from the lab's
/// measured iMessage set (``HomeChiefOnboardingInk``), dark or light to match the bubble. A fixed stage (the DEV
/// bar's Light or Dark) draws all of it in that set on its own page, whatever the chat's theme.
extension HomeChiefOnboardingCard {
    struct Colors {
        var ink: HomeChiefOnboardingInk
        var bubble, bubbleText, accent, onAccent, danger: NSColor
        /// The sent bubble's gradient (top to bottom) and text, for the message held during the check.
        var sent: [NSColor]
        var sentStops: [NSNumber]
        var sentText: NSColor
    }

    /// Colours from the chat's palette (caller runs inside `performWithTheme`); the theme's own inks are not read:
    /// Meet Chief draws in the lab's set.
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
        if let state, let colors { picker.update(context: HomeChiefPickerContext(state), ink: look(colors).ink) }
    }

    /// The ink and Chief's bubble for the stage on screen: the chat's own, or the lab's light or dark set.
    func look(_ colors: Colors) -> (ink: HomeChiefOnboardingInk, bubble: NSColor, bubbleText: NSColor) {
        switch stage {
        case .system: (colors.ink, colors.bubble, colors.bubbleText)
        case .light: (HomeChiefOnboardingInk.light, HomeChiefOnboardingInk.light.card, HomeChiefOnboardingInk.light.text)
        case .dark: (HomeChiefOnboardingInk.dark, HomeChiefOnboardingInk.dark.card, HomeChiefOnboardingInk.dark.text)
        }
    }

    func applyStoredColors() {
        guard let colors else { return }
        let shown = look(colors), ink = shown.ink
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for bubble in bubbles { bubble.applyColors(fill: shown.bubble, text: shown.bubbleText) }
        heldBubble.applyColors(gradient: colors.sent, stops: colors.sentStops, text: colors.sentText)
        stageFill.isHidden = stage == .system
        stageFill.layer?.backgroundColor = ink.page.cgColor
        stageFill.layer?.borderColor = ink.separatorStrong.cgColor
        stageFill.layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        // The system spinner and the pill's glass draw in the look their ink was measured for.
        spinner.appearance = NSAppearance(named: ink.isDark ? .darkAqua : .aqua)
        checkingLabel.textColor = ink.secondary
        tryLabel.textColor = ink.secondary
        pill.applyInk(ink)
        for button in starters {
            button.applyInk(.init(text: ink.text, hoverText: ink.text, fill: ink.inset, hoverFill: ink.selection, pressedFill: ink.selection,
                                  border: ink.separatorStrong))
        }
        particleOption.applyInk(ink, accent: colors.accent, onAccent: colors.onAccent)
        offerList.applyInk(ink)
        dev?.applyInk(ink)
    }
}

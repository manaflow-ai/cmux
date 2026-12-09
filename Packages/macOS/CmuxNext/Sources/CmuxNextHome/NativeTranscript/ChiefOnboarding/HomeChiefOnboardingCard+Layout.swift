import AppKit
import CmuxNextDesign

/// Meet Chief's layout, top down, as Messages groups a run of bubbles: Chief's bubbles 3 points apart (only the
/// last has the tail), the check's line, then 14 points to "You can change the model here:" and the pill, 18 to
/// "Things to try asking me" and its prompts 6 apart, and the DEV bar last. Every number is at the default text
/// size and follows the interface scale; Chief's side is no wider than ``maxWidth``.
extension HomeChiefOnboardingCard {
    static let bubbleGap: CGFloat = 3
    static let sectionGap: CGFloat = 14
    static let promptsGap: CGFloat = 18
    static let labelGap: CGFloat = 6
    static let promptGap: CGFloat = 6
    /// ChromeLabel's own text inset: a label's frame starts this far before its first letter.
    static let labelInset: CGFloat = 2
    /// The DEV stage's page: its padding and radius.
    static let stagePad: CGFloat = 14

    /// Whether the DEV stage paints its own page behind the card.
    var isStaged: Bool { stage != .system }

    /// The frames of everything the card shows, for a view `width` wide, from its top; `height` is the view's.
    func frames(width: CGFloat) -> (height: CGFloat, place: [(NSView, CGRect)]) {
        let s = scale, reach = HomeChiefOnboardingBubble.tailReach * s
        let pad = isStaged ? Self.stagePad * s : 0
        let x0 = pad + reach
        let column = max(0, min(width - 2 * pad, Self.maxWidth * s) - reach)
        var place: [(NSView, CGRect)] = []
        var y = pad
        func chief(_ bubble: HomeChiefOnboardingBubble) {
            let size = bubble.size(maxWidth: column)
            place.append((bubble, CGRect(x: x0, y: y, width: size.width, height: size.height)))
            y += size.height
        }
        func label(_ view: ChromeLabel) {
            let size = view.size(forWidth: column)
            place.append((view, CGRect(x: x0 - Self.labelInset * s, y: y, width: ceil(size.width) + 2 * Self.labelInset * s, height: ceil(size.height))))
            y += ceil(size.height)
        }
        func button(_ view: HomeChiefOnboardingButton) {
            place.append((view, CGRect(x: x0, y: y, width: min(view.fittingWidth, column), height: view.height)))
            y += view.height
        }

        chief(greeting)
        y += Self.bubbleGap * s
        chief(capabilities)
        if !checking.isHidden {
            // The check: a mini spinner and its line, under Chief's last bubble where its next one will land.
            y += Self.labelGap * s
            let side = 12 * s, size = checking.naturalSize
            let rowHeight = max(side, ceil(size.height))
            place.append((spinner, CGRect(x: x0 + 12 * s, y: y + (rowHeight - side) / 2, width: side, height: side)))
            place.append((checking, CGRect(x: x0 + 12 * s + side + 6 * s, y: y + (rowHeight - ceil(size.height)) / 2,
                                           width: ceil(size.width), height: ceil(size.height))))
            y += rowHeight
        }
        if !detected.isHidden {
            y += Self.bubbleGap * s
            chief(detected)
        }
        if !pill.isHidden {
            y += Self.sectionGap * s
            label(changeLabel)
            y += Self.labelGap * s
            place.append((pill, CGRect(x: x0, y: y, width: min(pill.fittingWidth, column), height: pill.height)))
            y += pill.height
        }
        if !particle.isHidden {
            // The clean Mac: Particle-1's capsule, then the person's own agents, no wider than Chief's column.
            let width = min(column, 420 * s)
            y += 10 * s
            place.append((particle, CGRect(x: x0, y: y, width: width, height: particle.height)))
            y += particle.height + 8 * s
            place.append((offers, CGRect(x: x0, y: y, width: width, height: offers.height)))
            y += offers.height
        }
        y += Self.promptsGap * s
        label(tryLabel)
        for (index, view) in starters.enumerated() {
            y += (index == 0 ? Self.labelGap : Self.promptGap) * s
            button(view)
        }
        if !held.isHidden {
            y += 12 * s
            let size = held.size(maxWidth: column)
            place.append((held, CGRect(x: width - pad - reach - size.width, y: y, width: size.width, height: size.height)))
            y += size.height
        }
        if let devBar {
            y += 16 * s
            let height = devBar.height(for: column)
            place.append((devBar, CGRect(x: x0, y: y, width: column, height: height)))
            y += height
        }
        y += pad
        return (ceil(y), place)
    }
}

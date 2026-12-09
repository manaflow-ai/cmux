import AppKit

/// Where Meet Chief's views go: one column down the chat's leading side, as Chief's messages are, at most
/// ``HomeChiefOnboardingCard/column`` wide. The view's frame holds the bubbles' bodies; a tail reaches past it.
extension HomeChiefOnboardingCard {
    /// The frames of the views on screen when the view is `width` wide, and its height. Views of another shape are
    /// hidden and have no frame here.
    func frames(width: CGFloat) -> (place: [(NSView, CGRect)], height: CGFloat) {
        let s = scale
        var place: [(NSView, CGRect)] = []
        // A fixed stage draws its own page: the content sits 12 points inside it.
        let pad: CGFloat = stage == .system ? 0 : 12 * s
        let tail = HomeChiefOnboardingBubble.tailReach * s
        let x = pad + tail
        let full = max(0, width - 2 * pad - 2 * tail)
        let column = min(full, Self.column * s)
        var y = pad
        if let dev {
            let height = dev.height(for: full)
            place.append((dev, CGRect(x: x, y: y, width: full, height: height)))
            y += height + 14 * s
        }
        func put(_ bubble: HomeChiefOnboardingBubble, gap: CGFloat) {
            let size = bubble.size(maxWidth: column)
            place.append((bubble, CGRect(x: x, y: y, width: size.width, height: size.height)))
            y += size.height + gap * s
        }
        // Chief's group: 2 points between its bubbles, as in Messages.
        put(helloBubble, gap: 2)
        switch shape {
        case .checking:
            put(aboutBubble, gap: 10)
            // The spinner stands where Chief's next message will start, in line with a bubble's text.
            let side = 12 * s, textX = x + HomeChiefOnboardingBubble.padX * s
            let label = checkingLabel.naturalSize
            let row = max(side, ceil(label.height))
            place.append((spinner, CGRect(x: textX, y: y + ((row - side) / 2).rounded(), width: side, height: side)))
            place.append((checkingLabel, CGRect(x: textX + side + 7 * s, y: y + ((row - label.height) / 2).rounded(),
                                                width: min(ceil(label.width), max(0, column - side - 7 * s)), height: ceil(label.height))))
            y += row + 6 * s
        case .ready:
            put(aboutBubble, gap: 2)
            put(engineBubble, gap: 2)
            put(changeBubble, gap: 8)
            place.append((pill, CGRect(x: x, y: y, width: min(pill.fittingWidth, column), height: pill.height)))
            y += pill.height + 20 * s
            let label = tryLabel.naturalSize
            place.append((tryLabel, CGRect(x: x + HomeChiefOnboardingBubble.padX * s, y: y, width: min(ceil(label.width), column), height: ceil(label.height))))
            y += ceil(label.height) + 8 * s
            for button in starters {
                place.append((button, CGRect(x: x, y: y, width: min(button.fittingWidth, column), height: button.height)))
                y += button.height + 6 * s
            }
            y -= 6 * s
        case .clean:
            put(aboutBubble, gap: 2)
            put(engineBubble, gap: 10)
            // The two ways on, the column wide: Particle-1's glass capsule, then the person's own agents.
            place.append((particleOption, CGRect(x: x, y: y, width: column, height: particleOption.height)))
            y += particleOption.height + 8 * s
            place.append((offerList, CGRect(x: x, y: y, width: column, height: offerList.height)))
            y += offerList.height
        }
        if state?.held != nil {
            // The person's side: against the trailing edge, its tail past it.
            let size = heldBubble.size(maxWidth: column)
            y += 14 * s
            place.append((heldBubble, CGRect(x: x + full - size.width, y: y, width: size.width, height: size.height)))
            y += size.height
        }
        return (place, y + pad)
    }

    /// The view's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat { frames(width: width).height }
}

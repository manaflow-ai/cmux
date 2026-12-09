import CoreGraphics

/// A workspace chat's bottom inset while the tab grid holds its page (`AgentChatSurface.holdsTranscript`,
/// from the Tabs tap until the page is back).
///
/// Tabs with the keyboard up takes the composer off the page, and the keyboard goes with it in the
/// zoom's first frame. Followed at once, the transcript dropped by the keyboard's height (224 pt on
/// an iPhone 17 Pro) while the page was still full screen. Held, the inset stays where it was until
/// the zoom moves the page, then follows the zoom: at the card it is the resting inset, so the card
/// lands as the grid draws it and the page comes back with nothing left to catch up.
struct TranscriptZoomHold: Equatable {
    /// The bottom inset when the hold began; nil while not held.
    private(set) var held: CGFloat?
    /// How far the zoom has carried the page toward its card: 0 at full size, 1 at the card. It only
    /// grows while held, so the page zooming back finds the inset already at rest.
    private(set) var progress: CGFloat = 0

    /// Holds `inset`, the one on screen. A hold already running keeps its own.
    mutating func hold(_ inset: CGFloat) {
        guard held == nil else { return }
        held = inset
        progress = 0
    }

    mutating func release() {
        held = nil
        progress = 0
    }

    /// The page is drawn at `drawnScale` of its width, zooming into a card `cardScale` of it (nil:
    /// not known, so the inset catches up as soon as the page moves). Returns whether the
    /// progress grew.
    @discardableResult
    mutating func zoomed(drawnScale: CGFloat, cardScale: CGFloat?) -> Bool {
        guard held != nil, progress < 1 else { return false }
        let reached: CGFloat
        if let cardScale, cardScale < 1 {
            reached = min(1, max(0, (1 - drawnScale) / (1 - cardScale)))
        } else {
            reached = drawnScale < 0.999 ? 1 : 0
        }
        // The settled card draws the page at the card's scale, give or take a rounding.
        let progress = reached > 0.995 ? 1 : reached
        guard progress > self.progress else { return false }
        self.progress = progress
        return true
    }

    /// The inset to apply: the held one, carried toward `live` as the zoom moves.
    func bottom(live: CGFloat) -> CGFloat {
        guard let held else { return live }
        return held + (live - held) * progress
    }

    /// The inset still has somewhere to go, so the zoom's frames are worth following.
    func follows(live: CGFloat) -> Bool {
        guard let held, progress < 1 else { return false }
        return abs(live - held) > 0.5
    }
}

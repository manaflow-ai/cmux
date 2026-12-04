#if os(iOS)
import CoreGraphics

/// The keyboard frame the chat's bottom stack follows (`ChatTranscriptController`).
///
/// UIKit's keyboard layout guide comes first: it moves the stack in the keyboard's own animation
/// and with the finger during an interactive dismissal. When the guide does not follow the
/// keyboard, the stack follows the frame the keyboard's notifications last gave instead. That
/// happens when the guide stalls at the bottom edge (seen on the iOS 27 simulator), and when it
/// falls back to its unplaced frame, 0 wide at the bottom edge, while the keyboard stays up.
/// The second case is what I24 hit. A chat New Tab opens here becomes the Mac's chat, and at
/// that moment its transcript's guide read (0, 874, 0, 0) while the keyboard stayed at 546 on an
/// iPhone 17 Pro. Before this fix, the stack then rested as if the keyboard were down. The
/// "What should Claude do?" prompt, centred above the stack, dropped 147 pt behind the composer
/// and stayed there until the keyboard next moved: no keyboard notification came to correct it.
enum ChatKeyboardSource: Equatable {
    /// UIKit's keyboard layout guide.
    case layoutGuide
    /// The keyboard's frame from its last notification.
    case notified

    /// A guide frame worth following: as wide as the view and touching its bottom (a docked
    /// software keyboard, or the guide at rest). Not the guide's unplaced 0-wide frame, nor the
    /// 0-wide 44 pt frame near the top of the screen it reports with a hardware keyboard.
    static func guideApplies(_ guide: CGRect, in bounds: CGRect) -> Bool {
        guide.width >= bounds.width - 1 && guide.maxY >= bounds.maxY - 1
    }

    /// A docked keyboard came to `keyboardTop` and a guide that applies stayed far below it: the
    /// guide stalls (`ChatTranscriptController.layoutGuideStalls`, for every chat from then on).
    /// An unplaced guide is not a stalled one: it is followed by its notified frame already, and
    /// counting it flipped every chat in the app to notifications after a New Tab chat bound (I24).
    static func guideStalls(guide: CGRect, keyboardTop: CGFloat, bounds: CGRect) -> Bool {
        guideApplies(guide, in: bounds) && keyboardTop < bounds.maxY - 40 && guide.minY > keyboardTop + 40
    }

    /// The frame to follow this layout pass. `guideStalls`: the guide has been seen not to move
    /// with a docked keyboard (from then on it is never followed).
    static func current(guideStalls: Bool, guide: CGRect, bounds: CGRect) -> ChatKeyboardSource {
        !guideStalls && guideApplies(guide, in: bounds) ? .layoutGuide : .notified
    }
}
#endif

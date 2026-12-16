#if canImport(UIKit)
import CmuxMobileSupport
import UIKit

/// A pull down on the composer takes the keyboard with the finger (`MobileComposerPull`): UIKit's own
/// interactive dismissal, as a pull on the transcript, so the keyboard, the composer and the newest message
/// follow the finger frame by frame, go on with its speed when it lets go, and come back up when it lets go
/// partway. Before (Aziz, 2026-12-15, "a slight hitch / jarring moment"), the pull was a downward
/// `UISwipeGestureRecognizer` (Messages' entry view has one, ChatKit `CKMessageEntryView`) that resigned the
/// field once it recognized: nothing moved under the finger, a pull could not be called off, and the bar
/// stood still while the keyboard's own hide caught up.
///
/// The swipe stays for the photo drawer in the keyboard's place, which it closes (ChatKit
/// `-[CKChatController messageEntryViewSwipeDownGestureRecognized:]`): no keyboard to pull there.
extension ConversationViewController {
    static let composerSwipeDownName = "conversation.composerSwipeDown"

    func installComposerSwipeDown() {
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleComposerSwipeDown(_:)))
        swipe.direction = .down
        swipe.delegate = self
        swipe.name = Self.composerSwipeDownName
        composerContainer.addGestureRecognizer(swipe)

        let pull = MobileComposerPull(bar: composerContainer, paddingView: view)
        pull.pan.addTarget(self, action: #selector(composerPulled(_:)))
        keyboardDock.trackInteractiveDismissal(of: pull.driver)
        composerPull = pull
    }

    /// Only over the photo drawer, and not while the field scrolls its own overflowing text down.
    func composerSwipeDownShouldBegin() -> Bool {
        guard photoDrawer != nil else { return false }
        let text = composer.textView
        return !(text.isScrollEnabled && text.contentOffset.y > -text.adjustedContentInset.top + 0.5)
    }

    @objc private func handleComposerSwipeDown(_ swipe: UISwipeGestureRecognizer) {
        guard swipe.state == .ended, photoDrawer != nil else { return }
        dismissPhotoDrawer()
    }

    /// Each step of a pull: the composer follows the finger below the safe area, where the keyboard
    /// layout guide stops, and the transcript follows the composer (as `scrollViewDidScroll` does for a
    /// pull on the transcript).
    @objc private func composerPulled(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .changed || pan.state == .began else { return }
        followKeyboardProgress()
        updateInsets()
    }
}
#endif

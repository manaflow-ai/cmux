#if canImport(UIKit)
import CmuxMobileSupport
import UIKit

/// What the DEBUG keyboard pin trace measures `ChatBottomPin` by: the transcript (the reply
/// thread's while one is open) and the composer's top edge as drawn, its accessory rows
/// (reply strip, attachments, link preview) included.
extension ConversationViewController: ChatBottomPinSource {
    public var chatPinTranscript: UIScrollView? {
        replyOverlay?.content ?? collectionView
    }

    public func chatPinComposerTop(in window: UIWindow) -> CGFloat? {
        guard composerContainer.window === window, !composerContainer.isHidden else { return nil }
        return MobileKeyboardProbe().onScreen(composerContainer, in: window).minY
    }
}
#endif

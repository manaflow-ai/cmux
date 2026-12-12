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

/// What the DEBUG scroll indicator probe measures the thumb against: the header's bottom edge and
/// the field's top edge as drawn (`ScrollIndicatorEdges`).
extension ConversationViewController: ScrollIndicatorEdgesSource {
    public var indicatorScrollView: UIScrollView? {
        replyOverlay == nil ? collectionView : nil
    }

    public func indicatorEdges(in window: UIWindow) -> (chromeBottom: CGFloat, composerTop: CGFloat)? {
        guard view.window === window, composerContainer.window === window, !composerContainer.isHidden else { return nil }
        let probe = MobileKeyboardProbe()
        return (probe.onScreen(view, in: window).minY + indicatorChromeBottom,
                probe.onScreen(composerContainer, in: window).minY + (indicatorComposerTop - composerContainer.frame.minY))
    }
}
#endif

// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import UIKit

/// The phone's look for the Metal transcript: the UIKit chat's sizes (ChatNativeLayout, ChatNativeWidgets,
/// ChatTokens), not the Mac's. Mac and phone share the renderer, not the design.
@MainActor
enum MetalChatLook {
    /// Body 17 (UIKit body at the Large text size), code 13 (SF Mono, footnote-scaled), 20 pt side margins,
    /// 12 pt between blocks, list indent 20.
    static var metrics: TranscriptMetrics {
        var metrics = TranscriptMetrics.phone
        metrics.bodySize = UIFont.preferredFont(forTextStyle: .body).pointSize
        metrics.codeSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 13)
        metrics.horizontalInset = 20
        metrics.blockGap = 12
        metrics.itemGap = 16
        metrics.listIndent = 20
        metrics.cardPadding = 16
        return metrics
    }

    static func makeView() -> MetalTranscriptUIView? {
        MetalTranscriptUIView(metrics: metrics, presenter: PhoneChatPresenter())
    }
}
#endif

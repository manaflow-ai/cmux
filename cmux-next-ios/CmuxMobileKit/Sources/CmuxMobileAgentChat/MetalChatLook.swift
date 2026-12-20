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

    /// One presenter for every phone transcript (it keeps no state per view).
    static let presenter = PhoneChatPresenter()

    static func makeView() -> MetalTranscriptUIView? {
        MetalTranscriptUIView(metrics: metrics, presenter: presenter)
    }

    /// `markdown` with each fence past UIKit's 480 pt cap cut to the lines the card shows, then the presenter's
    /// "Show all N lines" foot (UIKit lays out only those lines too). `open`: the fences (by their place in the
    /// message, from 0) the reader showed in full.
    static func cappingFences(_ markdown: String, open shown: Set<Int> = []) -> String {
        guard markdown.contains("```") || markdown.contains("~~~") else { return markdown }
        var out: [Substring] = []
        var fence: (marker: Character, length: Int)?
        var code: [Substring] = []
        var ordinal = 0
        func flush(closing: Substring?) {
            defer { ordinal += 1 }
            if !shown.contains(ordinal), let kept = presenter.cappedCodeLines(code.count) {
                out += code.prefix(kept)
                out.append(Substring(PhoneChatPresenter.codeFoot + "\(code.count) \(kept)"))
            } else {
                out += code
            }
            code = []
            if let closing { out.append(closing) }
        }
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            let run = trimmed.prefix { $0 == "`" || $0 == "~" }
            if let open = fence {
                if run.count >= open.length, run.allSatisfy({ $0 == open.marker }),
                   trimmed.dropFirst(run.count).allSatisfy({ $0 == " " }) {
                    flush(closing: line)
                    fence = nil
                } else {
                    code.append(line)
                }
            } else if run.count >= 3, let marker = run.first, run.allSatisfy({ $0 == marker }) {
                fence = (marker, run.count)
                out.append(line)
            } else {
                out.append(line)
            }
        }
        if fence != nil { flush(closing: nil) }
        return out.joined(separator: "\n")
    }
}
#endif

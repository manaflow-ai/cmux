#if os(iOS)
import CmuxAgentChatUI
import CmuxMobileShellModel
import SwiftUI
import UIKit

/// Inline expansion keeps its loading state outside the already-large Feed row.
struct AgentFeedInlineFullTextContent: View {
    let item: MobileAgentFeedItem
    let preview: String
    let hasMoreText: Bool
    let lineLimit: Int
    var textStyle: UIFont.TextStyle = .subheadline
    var monospaced = false
    var color: UIColor = .label
    let load: @MainActor (MobileAgentFeedItem) async throws -> String

    @State private var expandedText: String?
    @State private var loadFailed = false
    @State private var isLoading = false

    var body: some View {
        Group {
            if let expandedText {
                ChatArtifactEmbeddedMarkdown(markdown: expandedText, rendering: .native)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("MobileAgentFeedInlineFullTextBody")
            } else {
                AgentFeedInlineText(
                    text: preview,
                    hasMoreText: hasMoreText,
                    lineLimit: lineLimit,
                    itemID: item.itemID,
                    textStyle: textStyle,
                    monospaced: monospaced,
                    color: color,
                    open: beginLoad
                )
                if isLoading {
                    ProgressView(String(localized: "mobile.agentFeed.fullText.loading",
                                        defaultValue: "Loading full text…", bundle: .module))
                        .font(.caption)
                } else if loadFailed {
                    Button(String(localized: "mobile.agentFeed.fullText.retry",
                                  defaultValue: "Try again", bundle: .module)) {
                        beginLoad()
                    }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("MobileAgentFeedInlineFullTextRetry")
                }
            }
        }
    }

    @MainActor
    private func beginLoad() {
        guard expandedText == nil, !isLoading else { return }
        loadFailed = false
        isLoading = true
        Task {
            do {
                let text = try await load(item)
                guard !Task.isCancelled else { return }
                expandedText = text
                isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                loadFailed = true
            }
        }
    }
}
#endif

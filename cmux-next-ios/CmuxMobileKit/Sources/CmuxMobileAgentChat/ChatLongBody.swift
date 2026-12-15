#if os(iOS)
import CmuxMobileMarkdown
import SwiftUI

/// A message body that folds when it is long (`ChatLongFold`): acpmux's notices and another agent's
/// messages in their card. Short bodies draw as they are. Folded, the head's first lines fade out over a
/// Show more row; open, the body a chunk at a time with Show more (what is left) and Show less.
///
/// `rowID` keys its state in the transcript's disclosures; with no transcript around it (a preview, a
/// gallery) it keeps its own.
struct ChatLongBody: View {
    let text: String
    let rowID: String?
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var hold
    @State private var localLevel = 0

    private var folds: Bool { ChatLongFold.folds(text) }

    private var level: Int {
        guard let rowID, disclosures != nil else { return localLevel }
        return ChatLongFold.level(rowID: rowID, in: disclosures)
    }

    var body: some View {
        if !folds {
            MarkdownView(markdown: text, margin: 0)
        } else {
            let level = self.level
            let shown = ChatLongFold.shown(text, level: level)
            VStack(alignment: .leading, spacing: 6) {
                if level == 0 {
                    MarkdownView(markdown: shown.text, margin: 0)
                        // Ten lines at most: a preview of long lines (a log's) never draws taller than that.
                        .frame(maxHeight: Self.previewCap, alignment: .top)
                        .clipped()
                        .mask(alignment: .top) { Self.fade }
                } else {
                    MarkdownView(markdown: shown.text, margin: 0)
                }
                foldRow(level: level, shown: shown)
            }
        }
    }

    /// The tallest a folded preview draws.
    static let previewCap: CGFloat = 236

    /// The preview's last line fades out, as the Mac's clamped prompt's mask does.
    private static var fade: some View {
        VStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: 34)
        }
    }

    private func foldRow(level: Int, shown: ChatLongFold.Shown) -> some View {
        HStack(spacing: 18) {
            if !shown.isWhole {
                Button { change(to: level + 1) } label: {
                    HStack(spacing: 5) {
                        Text("Show more").fontWeight(.semibold)
                        if let detail = ChatLongFold.moreDetail(shown) {
                            Text(detail).foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
                .accessibilityIdentifier("chat.longBody.more")
            }
            if level > 0 {
                Button { change(to: 0) } label: {
                    HStack(spacing: 5) {
                        Text("Show less").fontWeight(.semibold)
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
                .accessibilityIdentifier("chat.longBody.less")
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        // The row's 32 pt reach the card's 44 pt tap height in its padding.
        .padding(.vertical, -2)
    }

    /// Opens to `next` chunks (0 folds it): through the transcript's disclosure, so the tapped row's top holds
    /// while it opens or closes and the rows below follow its edge.
    private func change(to next: Int) {
        guard let rowID, let disclosures else {
            withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { localLevel = next }
            return
        }
        let current = level
        // The key whose change the transcript settles: the first chunk's when opening or closing the body,
        // the next chunk's when showing more of an open one.
        let key = next == 0 || current == 0 ? ChatLongFold.key(rowID: rowID) : ChatLongFold.chunkKey(rowID: rowID, current)
        toggleDisclosure(hold, key: key, in: disclosures) {
            if next == 0 {
                disclosures.set(ChatLongFold.key(rowID: rowID), nil)
                for chunk in 1..<max(current, 1) { disclosures.set(ChatLongFold.chunkKey(rowID: rowID, chunk), nil) }
            } else if current == 0 {
                disclosures.set(ChatLongFold.key(rowID: rowID), true)
            } else {
                disclosures.set(ChatLongFold.chunkKey(rowID: rowID, current), true)
            }
        }
    }
}
#endif

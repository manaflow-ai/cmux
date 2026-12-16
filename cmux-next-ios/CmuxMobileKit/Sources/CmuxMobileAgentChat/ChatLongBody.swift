#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import SwiftUI
import UIKit

/// A notice's body that folds when it is long (`ChatLongFold`): acpmux's bookkeeping ("Background command
/// finished …" with its output). An agent's own messages never fold (`AgentIncoming.isNotice`). Short bodies draw as they are. Folded, the head's first lines fade out over a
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

    private var folds: Bool { ChatLongFold.foldsNotice(text) }

    private var level: Int {
        guard let rowID, disclosures != nil else { return localLevel }
        return ChatLongFold.level(rowID: rowID, in: disclosures)
    }

    var body: some View {
        let level = self.level
        // A notice short of the long fold draws whole; opened from its line (`NoticeFoldLine`, any notice
        // of more than one line) it draws whole too, with Show less to fold it back.
        if !folds || (level == 0 && !ChatLongFold.folds(text)) {
            MarkdownView(markdown: text, margin: 0)
        } else {
            let shown = ChatLongFold.shown(text, level: level)
            VStack(alignment: .leading, spacing: 6) {
                // Its text swapped with no animation: two bodies cross-faded, and the one going drew over the
                // rows below at its old size (verifier 001, P1). The transcript grows or shrinks the row
                // (`toggleDisclosure`).
                if level > 0, ChatNativeMarkdownBody.draws(shown.text, code: true) {
                    // Open, a notice (its command's output, kilobytes of it, as a code block) draws in UIKit
                    // labels and the transcript's code card, laid out off the main thread (`NoticeFoldLine` warms
                    // it): as SwiftUI `Text` and `CodeCard`, their layout and the selection's text layout were the
                    // open's 60 to 80 ms frame. The card shows the chunk whole: Show more opens the next one.
                    ChatNativeMarkdownBody(text: shown.text, drawsCode: true)
                } else {
                    MarkdownView(markdown: shown.text, margin: 0)
                        .mask(alignment: .top) { Self.fade(on: level == 0 && !shown.endsInCode) }
                }
                foldRow(level: level, shown: shown)
            }
            .clipped()
            .transaction { $0.animation = nil }
        }
    }

    /// The preview's last line fades out, as the Mac's clamped prompt's mask does (not over a code
    /// block: the preview of a command's output ends in the whole block).
    private static func fade(on: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .black.opacity(on ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: on ? 34 : 0)
        }
    }

    private func foldRow(level: Int, shown: ChatLongFold.Shown) -> some View {
        HStack(spacing: 18) {
            if !shown.isWhole {
                Button { change(to: level + 1) } label: {
                    // The count goes before the row wraps (iPhone SE, with Show less beside it).
                    ViewThatFits(in: .horizontal) {
                        moreLabel(detail: ChatLongFold.moreDetail(shown))
                        moreLabel(detail: nil)
                    }
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
                .accessibilityIdentifier("chat.longBody.more")
            }
            if level > 0 {
                Button { change(to: 0) } label: {
                    HStack(spacing: 5) {
                        Text("Show less", bundle: .module).fontWeight(.semibold)
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
                .accessibilityIdentifier("chat.longBody.less")
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        // The row's 32 pt reach the card's 44 pt tap height in its padding.
        .padding(.vertical, -2)
    }

    private func moreLabel(detail: String?) -> some View {
        HStack(spacing: 5) {
            Text("Show more", bundle: .module).fontWeight(.semibold)
            if let detail { Text(detail).foregroundStyle(.secondary) }
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    /// Opens to `next` chunks (0 folds it): through the transcript's disclosure, so the tapped row's top holds
    /// while it opens or closes and the rows below follow its edge.
    private func change(to next: Int) {
        guard let rowID, let disclosures else {
            localLevel = next
            return
        }
        let current = level
        // The key whose change the transcript settles: the first chunk's when opening or closing the body,
        // the next chunk's when showing more of an open one.
        let key = next == 0 || current == 0 ? ChatLongFold.key(rowID: rowID) : ChatLongFold.chunkKey(rowID: rowID, current)
        toggleDisclosure(hold, key: key, in: disclosures, snaps: true) {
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

/// A long notice, folded: one quiet line in the transcript, as the background task's own line
/// (`BackgroundTaskLine`) and the CLIs draw a command's output: an icon (red when a nonzero exit failed
/// it), the notice's title on one line, how many lines it holds, a chevron. A tap opens the whole card
/// in place, through the transcript's disclosure (the tapped row's top holds); its Show less folds it
/// back to this line.
struct NoticeFoldLine: View {
    let summary: ChatLongFold.Summary
    let rowID: String
    /// The whole notice: what a tap opens, laid out ahead of the tap (`ChatNativeMarkdownBody.warm`).
    var text: String = ""
    @Environment(\.chatDisclosures) private var disclosures
    @Environment(\.transcriptFoldHold) private var hold
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.sizeCategory) private var sizeCategory
    @AppStorage(CmuxMobilePreferences.Key.wrapCode) private var wrapCode = CmuxMobilePreferences.defaultWrapCode

    var body: some View {
        Button {
            guard let disclosures else { return }
            toggleDisclosure(hold, key: ChatLongFold.key(rowID: rowID), in: disclosures, snaps: true) {
                disclosures.set(ChatLongFold.key(rowID: rowID), true)
            }
        } label: {
            HStack(alignment: typeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 14))
                    .foregroundStyle(summary.failed ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
                Text(summary.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                Text(Self.lines(summary.lines))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            // 44 pt hit target on a 32 pt row (the extra overlaps the row gaps), as `BackgroundTaskLine`.
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .padding(.vertical, -6)
        .transaction { $0.animation = nil }
        // The card a tap opens draws its body inside 14 pt sides (`AgentIncomingCard.card`): its first chunk is
        // laid out at that width while the line rests on screen.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard !text.isEmpty else { return }
            ChatNativeMarkdownBody.warm(ChatLongFold.shown(text, level: 1).text, width: width - 28,
                                        category: UIContentSizeCategory(sizeCategory), code: true, wrapCode: wrapCode)
        }
        .accessibilityLabel(summary.title)
        .accessibilityValue(String(localized: "mobile.agentChat.longBody.collapsed", defaultValue: "Collapsed, \(Self.lines(summary.lines))", bundle: .module))
        .accessibilityHint(String(localized: "Shows the whole notice", bundle: .module))
        .accessibilityIdentifier("chat.longBody.line")
    }

    static func lines(_ count: Int) -> String { String(localized: "\(count) lines", bundle: .module) }
}
#endif

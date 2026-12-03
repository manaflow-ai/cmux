import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// A Messages conversation row from plain values: the unread (or needs-you) gutter, the avatar,
/// the title with the date and chevron, where the Chief runs, and a two-line preview. At
/// accessibility text sizes it stacks as Messages does: the title on its own lines, then the date
/// and chevron, then the preview. It draws its own separator, from the text column to its
/// trailing edge.
struct ChiefListRow: View {
    let title: String
    /// Where the Chief runs ("Main · Cloud"), under the title.
    var subtitle: String?
    let preview: String
    let stamp: String
    var isUnread = false
    var isMuted = false
    var needsYou = false
    /// The Chief types or runs: the typing bubble stands in for the preview.
    var isTyping = false
    let avatar: String
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledAvatar: CGFloat = Sizing.avatar

    /// 45 pt at the default size, scaled with the text, at most 64 pt.
    private var avatarSize: CGFloat { min(max(scaledAvatar, Sizing.avatar), ChiefsSizing.avatarMax) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            gutter
                .frame(width: ChiefsSizing.gutter, height: avatarSize)
            ChiefMonogram(text: avatar, size: avatarSize)
                .padding(.trailing, ChiefsSizing.avatarGap)
            Group {
                if typeSize.isAccessibilitySize { stacked } else { standard }
            }
        }
        .padding(.vertical, ChiefsSizing.rowPadding)
        // The separator starts under the text, as in Messages.
        .overlay(alignment: .bottom) {
            ChiefRowSeparator(leading: ChiefsSizing.gutter + avatarSize + ChiefsSizing.avatarGap)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// "Needs you, Chief, Main · Cloud, 1:46 AM, Refactor transport layer".
    private var accessibilityText: String {
        var parts: [String] = []
        if isUnread { parts.append(String(localized: "Unread")) } else if needsYou { parts.append(String(localized: "Needs you")) }
        parts.append(title)
        if let subtitle { parts.append(subtitle) }
        parts.append(stamp)
        if isTyping { parts.append(String(localized: "Typing")) }
        if !preview.isEmpty { parts.append(preview) }
        if isMuted { parts.append(String(localized: "Alerts hidden")) }
        return parts.joined(separator: ", ")
    }

    /// Messages keeps a gutter for the unread dot. Unread wins; then the needs-you dot; then the
    /// muted bell.
    @ViewBuilder private var gutter: some View {
        if isUnread {
            StatusDot(.unread, size: Sizing.unreadDot)
        } else if needsYou {
            StatusDot(.needsYou, size: Sizing.unreadDot)
        } else if isMuted {
            Image(systemName: "bell.slash.fill")
                // A glyph sized to the gutter, not to the text.
                .font(.system(size: Sizing.unreadDot))
                .foregroundStyle(Palette.label2)
                .accessibilityLabel("Alerts hidden")
        } else {
            Color.clear
        }
    }

    private var titleText: some View {
        Text(title)
            .font(Typeface.rowTitleStrong)
            .foregroundStyle(Palette.label)
    }

    @ViewBuilder private var subtitleText: some View {
        if let subtitle, !subtitle.isEmpty {
            Text(subtitle)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var dateAndChevron: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(stamp)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .lineLimit(1)
                .fixedSize()
            Image(systemName: "chevron.right")
                .font(ChiefsTypeface.chevron)
                .foregroundStyle(Palette.label3)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func previewText(lines: Int) -> some View {
        if isTyping {
            ChiefTypingBubble().scaleEffect(0.8, anchor: .leading)
        } else {
            Text(preview.isEmpty ? " " : preview)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .lineLimit(lines, reservesSpace: true)
                .multilineTextAlignment(.leading)
        }
    }

    private var standard: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                titleText.lineLimit(1)
                Spacer(minLength: Spacing.xs)
                dateAndChevron
            }
            subtitleText
            previewText(lines: 2)
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            titleText
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            dateAndChevron
            subtitleText
            Text(preview.isEmpty ? " " : preview)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
    }
}

/// A plain list's separator, one device pixel tall, from `leading` to the trailing edge.
struct ChiefRowSeparator: View {
    let leading: CGFloat
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(Palette.separator)
            .frame(height: 1 / max(displayScale, 1))
            .padding(.leading, leading)
            .accessibilityHidden(true)
    }
}

/// One Chief as a row of the list, with its long-press menu. The list opens it on a tap.
struct ChiefRow: View {
    let chief: Chief
    let stamp: String
    let actions: ChiefRowActions

    var body: some View {
        ChiefListRow(
            title: chief.listTitle, subtitle: chief.tag, preview: chief.preview ?? "", stamp: stamp,
            isUnread: chief.isUnread, isMuted: chief.isMuted, needsYou: chief.needsYou, isTyping: chief.isTyping,
            avatar: chief.monogramText
        )
        .padding(.trailing, Spacing.l)
        .contextMenu { ChiefRowMenu(chief: chief, actions: actions) }
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home.row.\(chief.id)")
    }
}

extension Chief {
    /// The row's title: the Chief's name, else Untitled.
    var listTitle: String { name.isEmpty ? String(localized: "Untitled") : name }
}

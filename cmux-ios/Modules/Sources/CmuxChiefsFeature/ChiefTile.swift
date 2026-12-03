import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The pinned Chiefs as Messages' pinned grid: three across, in the person's pin order.
struct ChiefTileGrid: View {
    let chiefs: [Chief]
    let actions: ChiefRowActions
    let open: @MainActor (Chief) -> Void

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0, alignment: .bottom), count: 3), spacing: Spacing.xs) {
            ForEach(chiefs) { chief in
                ChiefTile(chief: chief, actions: actions) { open(chief) }
            }
        }
        .padding(.horizontal, Spacing.s)
    }
}

/// One tile of the pinned grid: a large avatar, the name (the unread dot before it, the muted
/// bell after it), where the Chief runs, and a typing or preview bubble above the avatar. A button
/// of its own: a tap opens this tile only.
struct ChiefTile: View {
    let chief: Chief
    let actions: ChiefRowActions
    let open: @MainActor () -> Void

    @ScaledMetric(relativeTo: .body) private var scaledClearance: CGFloat = 10
    private var bubbleClearance: CGFloat { min(max(scaledClearance, 10), 18) }
    /// The unread preview, shown in a bubble over the avatar.
    private var bubble: String? {
        guard chief.isUnread, let preview = chief.preview, !preview.isEmpty else { return nil }
        return preview
    }
    private var showsBubble: Bool { chief.isTyping || bubble != nil }

    var body: some View {
        Button(action: open) {
            tile
                .frame(maxWidth: .infinity)
                .padding(.top, showsBubble ? 14 + bubbleClearance : 14)
                .padding(.bottom, 10)
                .contentShape(.rect)
        }
        .buttonStyle(ChiefPressFillStyle())
        .contextMenu { ChiefRowMenu(chief: chief, actions: actions) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("home.pin.\(chief.id)")
        .motion(Motion.snappy, value: chief.isTyping)
        .motion(Motion.snappy, value: bubble)
    }

    private var accessibilityLabel: Text {
        let name = chief.tag.map { "\(chief.listTitle), \($0)" } ?? chief.listTitle
        if chief.isTyping { return Text("\(name), typing") }
        if let bubble { return Text("\(name), \(bubble)") }
        return Text("\(name), pinned")
    }

    private var tile: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topLeading) {
                ChiefMonogram(text: chief.monogramText, size: ChiefsSizing.tileAvatar)
                if chief.isTyping {
                    ChiefTypingBubble()
                        .offset(x: -14, y: -18)
                        .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
                } else if let bubble {
                    Text(bubble)
                        .font(ChiefsTypeface.tileDetail)
                        .foregroundStyle(Palette.label)
                        // A glance, not the message: it stays a small bubble at accessibility sizes too.
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .lineLimit(2)
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, 5)
                        .frame(maxWidth: 100, alignment: .leading)
                        .background(Palette.surfaceRaised, in: .rect(cornerRadius: Radius.codeBox, style: .continuous))
                        .offset(x: -24, y: -26)
                        .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }
            HStack(spacing: Spacing.xs) {
                if chief.isUnread {
                    StatusDot(.unread, size: ChiefsSizing.tileDot)
                }
                Text(chief.listTitle)
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                if chief.isMuted {
                    Image(systemName: "bell.slash.fill")
                        .font(ChiefsTypeface.tileDetail)
                        .foregroundStyle(Palette.label3)
                        .accessibilityLabel("Alerts hidden")
                }
            }
            if let detail = chief.tag {
                Text(detail)
                    .font(ChiefsTypeface.tileDetail)
                    .foregroundStyle(Palette.label2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// The pinned tiles as the list last saw them at its newest end.
///
/// The list holds a window of rows; a reader deep in a long list has the pinned Chiefs out of the
/// window. The tiles then stay as they were (with any newer values the window still holds), so the
/// grid above the reader never changes height because of where they scrolled.
@MainActor
final class PinnedChiefs {
    private var kept: [Chief] = []

    func tiles(in items: [Chief], atNewestEnd: Bool) -> [Chief] {
        if atNewestEnd {
            kept = items.filter(\.isPinned)
        } else if !kept.isEmpty {
            let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            kept = kept.compactMap { old in
                guard let now = current[old.id] else { return old }
                return now.isPinned ? now : nil
            }
        }
        return kept
    }
}

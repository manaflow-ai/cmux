import MessagesLabHome
import SwiftUI

/// Root view of the Chief Thinking & Burst Lab window.
///
/// Opens on all five directions side by side. One store drives every column, so a send, a burst
/// message or a step lands in all five on the same frame. The shared composer, burst-mode switcher and
/// run buttons sit at the bottom; layout and appearance toggles at the top.
struct ChiefThinkingBurstLabView: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            topBar
            hairline
            if store.layoutMode == .sideBySide {
                sideBySideStage
            } else {
                singleStage
            }
            hairline
            bottomDock
        }
        .background(LabPalette.windowCanvas(for: colorScheme))
    }

    private var hairline: some View {
        Rectangle()
            .fill(LabPalette.hairlineBorder(for: colorScheme))
            .frame(height: 0.5)
    }

    // MARK: - Top bar: layout, style (Single), appearance

    private var topBar: some View {
        HStack(spacing: 10) {
            LabSegmented(
                items: LabLayoutMode.allCases,
                selection: store.layoutMode,
                title: \.title,
                select: { store.layoutMode = $0 }
            )
            if store.layoutMode == .single {
                LabSegmented(
                    items: HomeThinkingPresentationStyle.allCases,
                    selection: store.selectedStyle,
                    title: \.shortTitle,
                    select: { store.selectStyle($0) }
                )
            } else {
                Text("Five directions, one conversation: every send reaches all five on the same frame.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Text("⌃⌥1–5")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
                .help("Pick a direction for Home’s live Chief")
            LabSegmented(
                items: LabAppearanceMode.allCases,
                selection: store.appearanceMode,
                title: \.title,
                select: { store.appearanceMode = $0 }
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(LabPalette.topBarBackground(for: colorScheme))
    }

    // MARK: - Side by side (default)

    private var sideBySideStage: some View {
        GeometryReader { geo in
            let inset: CGFloat = 12
            let gap: CGFloat = 8
            let count = CGFloat(HomeThinkingPresentationStyle.allCases.count)
            let fitted = (geo.size.width - inset * 2 - gap * (count - 1)) / count
            let columnWidth = max(276, fitted)
            let scrolls = fitted < 276

            ScrollView(.horizontal, showsIndicators: scrolls) {
                HStack(alignment: .top, spacing: gap) {
                    ForEach(HomeThinkingPresentationStyle.allCases) { style in
                        ChiefPrototypeColumn(
                            store: store,
                            style: style,
                            isLive: store.selectedStyle == style,
                            onZoom: {
                                store.selectStyle(style)
                                store.layoutMode = .single
                            }
                        )
                        .frame(width: columnWidth, height: max(300, geo.size.height - inset * 2))
                    }
                }
                .padding(inset)
            }
            .scrollDisabled(!scrolls)
        }
    }

    // MARK: - Single

    private var singleStage: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(store.selectedStyle.title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(store.selectedStyle.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            ChiefTranscriptPane(store: store, style: store.selectedStyle, compact: false, maxContentWidth: 680)
        }
    }

    // MARK: - Bottom dock: burst mode, run buttons, composer

    private var bottomDock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Burst")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                LabSegmented(
                    items: LabBurstMode.allCases,
                    selection: store.burstMode,
                    title: \.shortTitle,
                    select: { store.burstMode = $0 }
                )
                .help(store.burstMode.summary)
                Spacer(minLength: 8)
                Button { store.runFourMessageBurstDemo() } label: {
                    Text("Run 4-Message Burst")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LabPalette.iMessageBlue))
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
                Button { store.runMultiToolTurnDemo() } label: {
                    Text("Run Multi-Tool Turn")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LabPalette.subtleSurface(for: colorScheme)))
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
                Button { store.reset() } label: {
                    Text("Reset")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
            }
            Text(store.burstMode.summary)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 2)
            ChiefBurstComposerView(store: store)
        }
        .frame(maxWidth: 860)
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background(LabPalette.topBarBackground(for: colorScheme))
    }
}

// MARK: - One column

private struct ChiefPrototypeColumn: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    let isLive: Bool
    let onZoom: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Button { store.selectStyle(style) } label: {
                        HStack(spacing: 6) {
                            Text(style.shortTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isLive {
                                Text("Home")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule(style: .continuous).fill(LabPalette.subtleSurface(for: colorScheme)))
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("Use \(style.title) for Home’s live Chief")
                    Spacer(minLength: 4)
                    Button(action: onZoom) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ChiefTactileButtonStyle())
                    .focusEffectDisabled()
                    .accessibilityLabel("Open \(style.shortTitle) alone")
                    .help("Open \(style.shortTitle) alone")
                }
                Text(style.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 8)

            Rectangle()
                .fill(LabPalette.hairlineBorder(for: colorScheme))
                .frame(height: 0.5)

            ChiefTranscriptPane(store: store, style: style, compact: true, maxContentWidth: nil)
        }
        .background(LabPalette.windowCanvas(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isLive ? Color.primary.opacity(0.22) : LabPalette.hairlineBorder(for: colorScheme),
                    lineWidth: isLive ? 1 : 0.5
                )
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Segmented control

/// A compact segmented control whose selected pill slides between segments.
private struct LabSegmented<Item: Identifiable & Equatable>: View {
    let items: [Item]
    let selection: Item
    let title: (Item) -> String
    let select: (Item) -> Void
    @Namespace private var pill
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let selected = item == selection
                Button { select(item) } label: {
                    Text(title(item))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background {
                            if selected {
                                // Inner radius 5.5 = outer 7.5 - 2pt inset.
                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0 : 0.08), radius: 1, y: 0.5)
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(LabPalette.subtleSurface(for: colorScheme)))
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: selection)
    }
}

import SwiftUI

/// The lab's root: view options on top, the five directions side by side (or one, zoomed), and
/// the one dock that drives them all at the bottom.
struct ChiefThinkingBurstLabView: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            topBar
            rule
            if store.layoutMode == .sideBySide {
                sideBySideStage
            } else {
                singleStage
            }
            rule
            ChiefBurstDock(store: store)
        }
        .background(LabPalette.chrome(for: colorScheme))
    }

    private var rule: some View {
        Rectangle()
            .fill(LabPalette.hairline(for: colorScheme))
            .frame(height: 0.5)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            LabSegmented(
                options: LabLayoutMode.allCases,
                selection: store.layoutMode,
                title: { $0.title },
                onSelect: { store.layoutMode = $0 }
            )
            if store.layoutMode == .single {
                LabSegmented(
                    options: LabDirection.allCases,
                    selection: store.direction,
                    title: { $0.shortTitle },
                    onSelect: { store.direction = $0 }
                )
            }
            Spacer(minLength: 8)
            Text("⌃⌥1–5 zooms a direction · ⌃⌥0 shows all 5")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            LabSegmented(
                options: LabAppearanceMode.allCases,
                selection: store.appearanceMode,
                title: { $0.title },
                onSelect: { store.appearanceMode = $0 }
            )
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    /// All five panes in one row: every pane is a view of the same store, so one send, one step
    /// and one reply land in all of them in the same frame. Narrow windows scroll sideways.
    private var sideBySideStage: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 12
            let gap: CGFloat = 8
            let fitted = (geometry.size.width - inset * 2 - gap * 4) / 5
            let columnWidth = max(284, fitted)
            ScrollView(.horizontal, showsIndicators: fitted < 284) {
                HStack(alignment: .top, spacing: gap) {
                    ForEach(LabDirection.allCases) { direction in
                        LabDirectionColumn(store: store, direction: direction)
                            .frame(width: columnWidth, height: max(240, geometry.size.height - 20))
                    }
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 10)
            }
        }
    }

    private var singleStage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(store.direction.title)
                    .font(.system(size: 12, weight: .semibold))
                Text(store.direction.caption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .frame(height: 34)
            LabTranscriptPane(store: store, direction: store.direction, compact: false)
                .id(store.direction)
        }
        .background(LabPalette.canvas(for: colorScheme))
    }
}

/// One direction's column: its name, what it bets on in a line, and its transcript.
private struct LabDirectionColumn: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(direction.shortTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Text(direction.caption)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                Button {
                    store.zoom(into: direction)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LabPressStyle())
                .focusEffectDisabled()
                .accessibilityLabel("Zoom into \(direction.title)")
                .help("Show only \(direction.shortTitle)")
            }
            .padding(.leading, 11)
            .padding(.trailing, 4)
            .frame(height: 40)
            .background(LabPalette.chrome(for: colorScheme).opacity(0.7))

            Rectangle()
                .fill(LabPalette.hairline(for: colorScheme))
                .frame(height: 0.5)

            LabTranscriptPane(store: store, direction: direction, compact: true)
        }
        .background(LabPalette.canvas(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LabPalette.hairline(for: colorScheme), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }
}

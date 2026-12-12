import SwiftUI

/// The lab's one bottom dock: the burst-mode switcher, the one-click runs and the composer.
/// Everything here drives all five panes at once.
struct ChiefBurstDock: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    burstPicker(full: true)
                    burstPicker(full: false)
                }
                Spacer(minLength: 8)
                Button("Reset") { store.reset() }
                    .buttonStyle(LabDockButtonStyle(rank: .quiet))
                Button("Run Multi-Tool Turn") { store.runMultiToolTurn() }
                    .buttonStyle(LabDockButtonStyle(rank: .secondary))
                Button("Run 4-Message Burst") { store.runFourMessageBurst() }
                    .buttonStyle(LabDockButtonStyle(rank: .primary))
            }
            .focusEffectDisabled()

            ChiefBurstComposerView(store: store)
                .frame(maxWidth: 760)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(LabPalette.chrome(for: colorScheme))
    }

    private func burstPicker(full: Bool) -> some View {
        LabSegmented(
            options: LabBurstMode.allCases,
            selection: store.burstMode,
            title: { full ? $0.title : $0.shortTitle },
            onSelect: { store.burstMode = $0 }
        )
    }
}

struct LabDockButtonStyle: ButtonStyle {
    nonisolated enum Rank {
        case primary
        case secondary
        case quiet
    }

    let rank: Rank
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(foreground)
            .padding(.horizontal, rank == .quiet ? 8 : 12)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(fill))
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : LabMotion.quick, value: configuration.isPressed)
    }

    private var foreground: Color {
        switch rank {
        case .primary: LabPalette.primaryButtonText(for: colorScheme)
        case .secondary: Color.primary
        case .quiet: Color.secondary
        }
    }

    private var fill: Color {
        switch rank {
        case .primary: LabPalette.primaryButtonFill(for: colorScheme)
        case .secondary: LabPalette.subtleSurface(for: colorScheme)
        case .quiet: Color.clear
        }
    }
}

#if DEBUG && os(iOS)
import CmuxAgentBrands
import SwiftUI
import UIKit

/// New Agent Chat's trio mark (``AgentTrioMark``) for screenshots: every size the buttons use and
/// more (14, 16, 20, 28, 44) for no, one, two and three agents and several combinations, light and
/// dark side by side; each row draws the view and, after it, the menu image
/// (``AgentTrio/uiImage(size:)``) a system menu or toolbar shows. Launch with
/// `-cmux-mobile-recovery-gallery trio` (`-cmux-mobile-gallery-appearance` is ignored: both show).
struct AgentTrioGallery: View {
    static let sizes: [CGFloat] = [14, 16, 20, 28, 44]
    static let combos: [[String]] = [
        [], ["claude"], ["codex", "claude"], AgentTrio.placeholder,
        ["codex", "gemini", "opencode"], ["opencode", "amp", "cursor"], ["claude", "my-agent", "zz"],
    ]

    var body: some View {
        HStack(spacing: 0) {
            panel.environment(\.colorScheme, .light)
            panel.environment(\.colorScheme, .dark)
        }
        .ignoresSafeArea(edges: .bottom)
    }

    private var panel: some View {
        TrioPanel(sizes: Self.sizes, combos: Self.combos)
    }
}

private struct TrioPanel: View {
    let sizes: [CGFloat]
    let combos: [[String]]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(scheme == .dark ? "Dark" : "Light").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                // visible-only: a fixed DEBUG screenshot sheet (7 combinations, 5 sizes), never a data list
                ForEach(Array(combos.enumerated()), id: \.offset) { _, agents in
                    TrioRow(agents: agents, sizes: sizes, dark: scheme == .dark)
                }
                // The trio beside a title, as the buttons lay it out.
                Label {
                    Text("New Agent Chat")
                } icon: {
                    AgentTrioMark(agents: AgentTrio.placeholder, size: 16)
                }
                .font(.body)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(uiColor: .systemBackground))
        .accessibilityIdentifier("trioGallery.\(scheme == .dark ? "dark" : "light")")
    }
}
/// One combination: the view at every size, then the menu image a system menu or toolbar shows.
private struct TrioRow: View {
    let agents: [String]
    let sizes: [CGFloat]
    let dark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(agents.isEmpty ? "none" : agents.joined(separator: ", "))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            // Half a phone wide: the small sizes on one line, the large on the next.
            marks(Array(sizes.prefix(3)))
            marks(Array(sizes.dropFirst(3)))
            HStack(alignment: .center, spacing: 6) {
                // visible-only: a fixed DEBUG screenshot sheet (7 combinations, 5 sizes), never a data list
                ForEach(Array(sizes.prefix(3)), id: \.self) { size in
                    menuImage(size)
                }
                Text("menu image").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func marks(_ line: [CGFloat]) -> some View {
        HStack(alignment: .center, spacing: 6) {
            // visible-only: a fixed DEBUG screenshot sheet (7 combinations, 5 sizes), never a data list
            ForEach(line, id: \.self) { size in
                AgentTrioMark(agents: agents, size: size)
            }
        }
    }

    @ViewBuilder
    private func menuImage(_ size: CGFloat) -> some View {
        if let image = AgentTrio(agents).uiImage(size: size, dark: dark) {
            Image(uiImage: image)
        }
    }
}
#endif

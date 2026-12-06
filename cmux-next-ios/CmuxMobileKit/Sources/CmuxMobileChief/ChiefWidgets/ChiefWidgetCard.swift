// DEBUG builds only: the Chief widget mocks (plans/cmux-next/chief-widgets-DESIGN.md) are never
// compiled into Production.
#if DEBUG && os(iOS)
import CmuxHomeCore
import SwiftUI

/// One ``ChiefWidget`` as a Liquid Glass card in Chief's chat on the iPhone: header, blocks, one
/// button bar, one footnote. Quiet by default (grays, the accent only on the one primary button and
/// a picked option), small-radius controls, glass for the card itself. A tap calls `send` with the
/// action's reply, the words the card would send to Chief.
struct ChiefWidgetCard: View {
    let widget: ChiefWidget
    var send: (String) -> Void = { _ in }

    static let radius: CGFloat = 24
    static let padding: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            ForEach(Array(widget.blocks.enumerated()), id: \.offset) { _, block in
                ChiefWidgetBlockView(block: block)
            }
            if !widget.actions.isEmpty { buttons }
            if let footnote = widget.footnote {
                Text(verbatim: footnote).font(.footnote).foregroundStyle(.tertiary)
            }
        }
        .padding(Self.padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: Self.radius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chiefWidget.\(widget.id)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            if let symbol = widget.symbol {
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(widget.tone == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(ChiefWidgetTint.color(widget.tone)))
                    .frame(width: 22)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: widget.title).font(.headline).foregroundStyle(.primary)
                if let subtitle = widget.subtitle {
                    Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Quiet buttons first, the one primary (or destructive) last, sharing the row.
    private var buttons: some View {
        let quiet = widget.actions.filter { $0.role == .secondary }
        let main = widget.actions.first { $0.role != .secondary }
        return HStack(spacing: 10) {
            ForEach(quiet, id: \.id) { action in
                Button { send(action.reply) } label: { label(action).frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .controlSize(.large)
            }
            if let main {
                Button { send(main.reply) } label: { label(main).frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .controlSize(.large)
                    .tint(main.role == .destructive ? .red : nil)
            }
        }
    }

    private func label(_ action: ChiefWidgetAction) -> some View {
        HStack(spacing: 6) {
            if action.confirm == .touchID {
                Image(systemName: "faceid")
            } else if let symbol = action.symbol {
                Image(systemName: symbol)
            }
            Text(verbatim: action.label).lineLimit(1)
        }
        .font(.body.weight(action.role == .secondary ? .regular : .semibold))
    }
}

/// The status colors: only on a dot, a tone glyph, a delta.
struct ChiefWidgetTint {
    static func color(_ tone: ChiefWidgetTone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .success: .green
        case .attention: .orange
        case .danger: .red
        }
    }
}

/// Chief's one line above a card: a quiet glass bubble.
struct ChiefWidgetLead: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.body)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
    }
}
#endif

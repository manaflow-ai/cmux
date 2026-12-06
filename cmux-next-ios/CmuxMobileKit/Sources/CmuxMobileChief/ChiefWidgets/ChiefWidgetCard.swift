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
                    // Phrases joined by " · " break only between phrases, as the big button's detail does.
                    Group {
                        if subtitle.contains(ChiefWidgetPhrases.separator) {
                            ChiefWidgetDetailLines(detail: subtitle)
                        } else {
                            Text(verbatim: ChiefWidgetPhrases.phrases(subtitle).first ?? subtitle).lineLimit(2)
                        }
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// One main button and the quiet ones. A big main button (it has a detail line) spans the card with the
    /// quiet ones under it; otherwise quiet buttons first and the main one last, sharing the row.
    @ViewBuilder
    private var buttons: some View {
        let quiet = widget.actions.filter { $0.role == .secondary }
        let main = widget.actions.first { $0.role != .secondary }
        if let main, main.isBig {
            VStack(spacing: 10) {
                bigButton(main)
                if !quiet.isEmpty {
                    HStack(spacing: 10) { ForEach(quiet, id: \.id) { quietButton($0) } }
                }
            }
        } else {
            HStack(spacing: 10) {
                ForEach(quiet, id: \.id) { quietButton($0) }
                if let main {
                    Button { send(main.reply) } label: { label(main).frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.roundedRectangle(radius: 12))
                        .controlSize(.large)
                        .tint(main.role == .destructive ? .red : nil)
                }
            }
        }
    }

    private func quietButton(_ action: ChiefWidgetAction) -> some View {
        Button { send(action.reply) } label: { label(action).frame(maxWidth: .infinity) }
            .buttonStyle(.glass)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .controlSize(.large)
    }

    /// The big button, as a pull request's "Open dev build": the glyph, what it does in bold, exactly what it
    /// opens or touches under it, and an arrow when it goes somewhere.
    private func bigButton(_ action: ChiefWidgetAction) -> some View {
        Button { send(action.reply) } label: {
            HStack(spacing: 12) {
                if let symbol = Self.symbol(action) { Image(systemName: symbol).font(.title3.weight(.semibold)) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: action.label).font(.body.weight(.semibold)).lineLimit(1)
                    if let detail = action.detail { ChiefWidgetDetailLines(detail: detail).font(.footnote).opacity(0.8) }
                }
                Spacer(minLength: 4)
                if action.opens { Image(systemName: "arrow.up.right").font(.footnote.weight(.bold)).opacity(0.85) }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.roundedRectangle(radius: 14))
        .controlSize(.large)
        .tint(action.role == .destructive ? .red : nil)
        .accessibilityIdentifier("chiefWidget.action.\(action.id)")
    }

    /// The phone proves with Face ID where the Mac uses Touch ID; the action's typed risk decides.
    private static func symbol(_ action: ChiefWidgetAction) -> String? { action.glyph(faceID: true) }

    private func label(_ action: ChiefWidgetAction) -> some View {
        HStack(spacing: 6) {
            if let symbol = Self.symbol(action) { Image(systemName: symbol) }
            Text(verbatim: action.label).lineLimit(1)
        }
        .font(.body.weight(action.role == .secondary ? .regular : .semibold))
    }
}

/// A big button's detail line, broken only between its " · " phrases: the first of
/// ``ChiefWidgetPhrases/layouts(_:maxLines:)`` whose lines all fit, each line on one line that never wraps,
/// so "built 4 min ago" is never split. Only the last layout (the first phrase alone) may truncate.
struct ChiefWidgetDetailLines: View {
    let detail: String

    var body: some View {
        let layouts = ChiefWidgetPhrases.layouts(detail)
        ViewThatFits(in: .horizontal) {
            ForEach(Array(layouts.dropLast().enumerated()), id: \.offset) { _, lines in
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            if let last = layouts.last?.first {
                Text(verbatim: last).lineLimit(1).truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: detail))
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

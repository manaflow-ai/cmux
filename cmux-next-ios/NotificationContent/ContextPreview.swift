import CmuxMobileNotifications
import SwiftUI
import UIKit

/// The long look of a push that carries the Mac's sealed context (I63): a calm, native
/// layout. Who and where as the headline, what happened under it, the detail itself (a
/// command or a path in code type on a quiet fill, a message as text), the agent's reason,
/// and a footer with the folder, branch and Mac. System fonts, colors and symbols only, so
/// it follows Dynamic Type and light and dark like the banner above it.
struct ContextHeader: View {
    let payload: PushPayload
    let context: PushContext

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: ContextStyle.symbol(payload, context))
                .font(.headline)
                .foregroundStyle(ContextStyle.tint(payload, context))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(payload.whoAndWhere).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let phrase = context.phrase(kind: payload.kind) {
                    Text(phrase).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cmux.push.context.header")
    }
}

/// The detail under its caption, then the agent's reason.
struct ContextDetail: View {
    let payload: PushPayload
    let context: PushContext

    var body: some View {
        if let detail = payload.contextDetail {
            VStack(alignment: .leading, spacing: 6) {
                if context.detailIsCode {
                    Text(context.detailLabel).font(.caption).foregroundStyle(.secondary)
                    // What is approved is never cut: it wraps in full (the Mac caps its length).
                    Text(detail)
                        .font(.system(.callout, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Text(detail).font(.body).fixedSize(horizontal: false, vertical: true)
                }
                if let reason = context.reason, reason != detail {
                    Text(reason).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("cmux.push.context.detail")
        }
    }
}

/// Where it happened: folder, branch, Mac. One quiet line that wraps at large sizes.
struct ContextFooter: View {
    let payload: PushPayload
    let context: PushContext

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { items }
            VStack(alignment: .leading, spacing: 4) { items }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cmux.push.context.footer")
    }

    /// At most three fixed items: folder, branch, Mac.
    @ViewBuilder
    private var items: some View {
        if let folder = context.folder { item(folder, "folder") }
        if let branch = context.branch { item(branch, "arrow.triangle.branch") }
        item(payload.macDisplayName, "desktopcomputer")
    }

    private func item(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).lineLimit(1).labelStyle(.titleAndIcon)
    }
}

enum ContextStyle {
    static func symbol(_ payload: PushPayload, _ context: PushContext) -> String {
        switch context.known {
        case .command: "terminal"
        case .edit: "pencil"
        case .read: "doc.text"
        case .fetch: "link"
        case .search: "magnifyingglass"
        case .tool: "wrench.and.screwdriver"
        case .plan: "list.bullet.rectangle"
        case .question: "questionmark.bubble"
        case .finished: "checkmark.circle"
        case .error: "exclamationmark.triangle"
        case nil: payload.kind.isAsk ? "hand.raised" : "bell"
        }
    }

    /// Asks in the accent, an error in red, the rest quiet.
    static func tint(_ payload: PushPayload, _ context: PushContext) -> Color {
        switch context.known {
        case .error: .red
        case .finished: .secondary
        case _ where payload.kind.isAsk: .accentColor
        default: .secondary
        }
    }
}

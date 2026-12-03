#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

// The components of DESIGN-SYSTEM.md §4 as the catalog draws them: plain values in, a state chosen by the
// caller (pressed, disabled, loading … are drawn, not waited for), the direction's tokens applied.

/// A control state the catalog draws without a finger.
enum CatState: String {
    case normal = "default", pressed, disabled, loading, success
}

/// The direction's button shape: A a capsule, B an 8 pt rect.
struct CatButtonShape: InsettableShape {
    let radius: CGFloat?
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset)
        if let radius { return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: r) }
        return Capsule(style: .continuous).path(in: r)
    }

    func inset(by amount: CGFloat) -> CatButtonShape { CatButtonShape(radius: radius, inset: inset + amount) }
}

/// CapsuleButton: primary, secondary, text, destructive; large 52, bar 48, inline 40, compact 34.
struct CatButton: View {
    enum Kind: String, CaseIterable { case primary, secondary, text, destructive }
    let kind: Kind
    var height: CGFloat = 52
    let state: CatState
    var title = "Continue"
    var symbol: String?
    let t: CatalogTokens

    var body: some View {
        let shape = CatButtonShape(radius: t.buttonRadius)
        let disabled = state == .disabled
        ZStack {
            HStack(spacing: 8) {
                if state == .success {
                    Image(systemName: "checkmark")
                    Text(verbatim: "Done")
                } else {
                    if let symbol { Image(systemName: symbol) }
                    Text(verbatim: title)
                }
            }
            .opacity(state == .loading ? 0 : 1)
            if state == .loading { CmuxSpinner(size: 18, tint: ink) }
        }
        .font(.system(.headline, weight: .semibold))
        .foregroundStyle(disabled ? t.label3 : ink)
        .padding(.horizontal, 22)
        .frame(minHeight: height)
        .frame(maxWidth: height >= 48 ? .infinity : nil)
        .background(disabled ? t.fillRest : fill, in: shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state == .loading ? "Signing in" : title))
        .accessibilityAddTraits(.isButton)
    }

    private var ink: Color {
        switch kind {
        case .primary: t.onAccent
        case .secondary, .text: t.label
        case .destructive: kind == .destructive && t.dark ? .white : .white
        }
    }

    private var fill: Color {
        let pressed = state == .pressed
        switch kind {
        case .primary: return pressed ? t.accent.opacity(0.78) : t.accent
        case .secondary: return pressed ? t.fillPressed : t.fillRest
        case .text: return pressed ? t.fillPressed : .clear
        case .destructive: return pressed ? t.danger.opacity(0.78) : t.danger
        }
    }
}

/// GlassCircleButton (44, 36 with a 44 hit area) and FloatingActionButton (56).
struct CatCircle: View {
    enum Look: String { case normal = "default", pressed, disabled, badged, working }
    let symbol: String
    var size: CGFloat = 44
    let look: Look
    let t: CatalogTokens

    var body: some View {
        ZStack {
            if look == .working {
                CmuxSpinner(size: 16, tint: t.label)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size >= 56 ? 22 : 17, weight: .regular))
                    .foregroundStyle(look == .disabled ? t.label3 : t.label)
            }
        }
        .frame(width: size, height: size)
        .background {
            if look == .pressed { Circle().fill(t.fillPressed) }
        }
        .catalogGlass(Circle(), t, interactive: true)
        .overlay(alignment: .topTrailing) {
            if look == .badged { CatBadge(count: 3, t: t).offset(x: 4, y: -4) }
        }
        .frame(width: max(size, 44), height: max(size, 44))
        .contentShape(.circle)
    }
}

/// Badge: a count, 99+, or a dot (8 status, 10 unread).
struct CatBadge: View {
    var count: Int?
    var dot: CGFloat?
    let t: CatalogTokens

    var body: some View {
        if let dot {
            Circle().fill(t.unread).frame(width: dot, height: dot)
        } else {
            let text = (count ?? 0) > 99 ? "99+" : "\(count ?? 0)"
            Text(verbatim: text)
                .catalogType(.badge, t.direction)
                .foregroundStyle(t.onAccent)
                .padding(.horizontal, 5)
                .frame(minWidth: 18, minHeight: 18)
                .background(t.accent, in: Capsule())
        }
    }
}

/// Agent state (the Mac's five): A a dot, plus a tinted word only for needs-you and error;
/// B a solid chip for needs-you and error.
enum CatAgentState: String, CaseIterable {
    case running, idle, needsInput, error, done

    var word: String {
        switch self {
        case .running: "Working"
        case .idle: "Idle"
        case .needsInput: "Needs you"
        case .error: "Failed"
        case .done: "Done"
        }
    }

    func color(_ t: CatalogTokens) -> Color {
        switch self {
        case .running: t.label2
        case .idle: t.label3
        case .needsInput: t.needsYou
        case .error: t.danger
        case .done: t.success
        }
    }
}

struct CatStatusMark: View {
    let state: CatAgentState
    let t: CatalogTokens
    var showsWord = true

    var body: some View {
        let speaks = state == .needsInput || state == .error
        if t.statusChips && speaks {
            Text(verbatim: state.word)
                .font(.system(.caption, weight: .bold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(state == .needsInput ? Color.black : .white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(state.color(t), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            HStack(spacing: 5) {
                switch state {
                case .running: CmuxSpinner(size: 12, tint: t.label2)
                case .done: Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(t.success)
                default: Circle().fill(state.color(t)).frame(width: 8, height: 8)
                }
                if showsWord && speaks {
                    Text(verbatim: state.word)
                        .font(.system(.footnote, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(state == .error ? t.dangerText : t.needsYou)
                }
            }
        }
    }
}

/// Avatar: initials on a monogram gradient (45; 64 at most at AX5), and the team avatar (36).
struct CatAvatar: View {
    let initials: String
    var size: CGFloat = 45
    var hue: ModeColor = CatalogColors.team[9].1
    let t: CatalogTokens

    var body: some View {
        let base = t.color(hue)
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(LinearGradient(colors: [base.opacity(0.95), base.opacity(0.6)], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay {
                Text(verbatim: initials)
                    .font(.system(size: size * 0.4, weight: .semibold)) // design-literal: a glyph sized to its avatar
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// Chip / filter: 36 tall, label, optional symbol and count.
struct CatChip: View {
    let title: String
    var symbol: String?
    var count: Int?
    let state: CatState
    var selected = false
    let t: CatalogTokens

    var body: some View {
        let shape = t.isB ? AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous)) : AnyShape(Capsule())
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol) }
            Text(verbatim: title)
            if let count {
                Text(verbatim: "\(count)").monospacedDigit().foregroundStyle(selected ? t.onAccent.opacity(0.7) : t.label2)
            }
        }
        .catalogType(.chip, t.direction)
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(state == .disabled ? t.label3 : (selected ? t.onAccent : t.label))
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(selected ? t.accent : (state == .pressed ? t.fillPressed : t.fillRest), in: shape)
    }
}

/// A list row with a 32 pt gutter mark, title, subtitle and trailing meta (GutterRow, ChiefRow, WorkspaceRow).
struct CatRow<Gutter: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    var meta: String?
    var unread = false
    var background: Color?
    var subtitleItalic = false
    let t: CatalogTokens
    @ViewBuilder var gutter: () -> Gutter
    @ViewBuilder var trailing: () -> Trailing

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // DESIGN-SYSTEM.md §3.2: at accessibility sizes a row stacks (mark, then title, then the rest).
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        layout {
            gutter()
            VStack(alignment: .leading, spacing: 2) {
                if stacked {
                    titleText.lineLimit(4)
                    if let meta { metaText(meta) }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        titleText.lineLimit(2)
                        Spacer(minLength: 8)
                        if let meta { metaText(meta) }
                    }
                }
                if let subtitle {
                    Text(verbatim: subtitle)
                        .catalogType(.rowSubtitle, t.direction)
                        .italic(subtitleItalic)
                        .foregroundStyle(t.label2)
                        .lineLimit(stacked ? 4 : 2)
                }
            }
            trailing()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: subtitle == nil ? t.listRowCompact : t.listRow)
        .background(background ?? .clear)
    }
}

extension CatRow {
    fileprivate var titleText: some View {
        Text(verbatim: title)
            .catalogType(.rowTitle, t.direction)
            .fontWeight(unread ? .semibold : nil)
            .foregroundStyle(t.label)
    }

    fileprivate func metaText(_ meta: String) -> some View {
        Text(verbatim: meta).catalogType(.meta, t.direction).foregroundStyle(t.label2)
    }
}

extension CatRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, meta: String? = nil, unread: Bool = false, background: Color? = nil,
         subtitleItalic: Bool = false, t: CatalogTokens, @ViewBuilder gutter: @escaping () -> Gutter) {
        self.init(title: title, subtitle: subtitle, meta: meta, unread: unread, background: background,
                  subtitleItalic: subtitleItalic, t: t, gutter: gutter, trailing: { EmptyView() })
    }
}

/// A skeleton row: shimmer-band bars where the text will be.
struct CatSkeletonRow: View {
    let t: CatalogTokens

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(t.fillRest).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(t.fillRest).frame(width: 160, height: 12)
                Capsule().fill(t.fillRest).frame(width: 220, height: 10)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: t.listRow)
        .accessibilityLabel(Text(verbatim: "Loading"))
    }
}

/// The list frame rows sit in: a plain list ground (or an inset group) with separators inset to the text column.
struct CatList<Content: View>: View {
    let t: CatalogTokens
    var grouped = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: grouped ? t.radiusGroup : 0, style: .continuous)
        Group(subviews: content()) { rows in
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in // visible-only: a fixed catalog sample of at most 30 items
                    row
                    if index < rows.count - 1 {
                        Rectangle().fill(t.separator).frame(height: t.hairline).padding(.leading, grouped ? 52 : 60)
                    }
                }
            }
        }
        .background(grouped ? t.surface : t.bg, in: shape)
        .clipShape(shape)
        .overlay {
            if !grouped { shape.strokeBorder(t.separator, lineWidth: t.hairline) }
        }
    }
}

/// Toast / banner: `glass.notice` capsule, symbol, text, optional action.
struct CatNotice: View {
    enum Kind: String, CaseIterable { case info, success, warning, error, offline }
    let kind: Kind
    var text: String?
    var action: String?
    let t: CatalogTokens

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(verbatim: text ?? defaultText)
                .font(.system(.subheadline, weight: .medium))
                .foregroundStyle(t.label)
                .lineLimit(2)
            if let action {
                Text(verbatim: action)
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundStyle(t.label)
                    .padding(.leading, 4)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 36)
        .padding(.vertical, 4)
        .catalogGlass(t.isB ? AnyInsettable.rect(10) : AnyInsettable.capsule, t)
    }

    private var symbol: String {
        switch kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "arrow.triangle.2.circlepath"
        case .error: "exclamationmark.triangle.fill"
        case .offline: "wifi.slash"
        }
    }

    private var tint: Color {
        switch kind {
        case .info: t.label
        case .success: t.success
        case .warning: t.warning
        case .error: t.danger
        case .offline: t.label2
        }
    }

    private var defaultText: String {
        switch kind {
        case .info: "Copied to clipboard"
        case .success: "Paired with Mac mini"
        case .warning: "Reconnecting to Mac mini…"
        case .error: "Couldn't send. Tap to retry."
        case .offline: "Offline. Showing saved chats."
        }
    }
}

/// A capsule or a rounded rect, as one insettable shape type.
enum AnyInsettable: InsettableShape {
    case capsule
    case rect(CGFloat)
    case insetCapsule(CGFloat)
    case insetRect(CGFloat, CGFloat)

    func path(in rect: CGRect) -> Path {
        switch self {
        case .capsule: Capsule(style: .continuous).path(in: rect)
        case .rect(let r): RoundedRectangle(cornerRadius: r, style: .continuous).path(in: rect)
        case .insetCapsule(let d): Capsule(style: .continuous).path(in: rect.insetBy(dx: d, dy: d))
        case .insetRect(let r, let d): RoundedRectangle(cornerRadius: max(0, r - d), style: .continuous).path(in: rect.insetBy(dx: d, dy: d))
        }
    }

    func inset(by amount: CGFloat) -> AnyInsettable {
        switch self {
        case .capsule: .insetCapsule(amount)
        case .rect(let r): .insetRect(r, amount)
        case .insetCapsule(let d): .insetCapsule(d + amount)
        case .insetRect(let r, let d): .insetRect(r, d + amount)
        }
    }
}

/// The composer: `glass.composer` card with a text view, controls row (+, model pill, mic, primary circle).
struct CatComposer: View {
    enum Look: String, CaseIterable {
        case empty, typing, multiline = "multi-line", attachments, sending, disabled, collapsed, offline
    }
    let look: Look
    let t: CatalogTokens

    var body: some View {
        if look == .collapsed {
            HStack {
                Text(verbatim: "Message").foregroundStyle(t.label3)
                Spacer()
                Image(systemName: "mic").foregroundStyle(t.label2)
            }
            .font(.body)
            .padding(.horizontal, 18)
            .frame(height: 48)
            .catalogGlass(t.isB ? AnyInsettable.rect(t.radiusComposer) : AnyInsettable.capsule, t)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if look == .attachments {
                    HStack(spacing: 8) {
                        attachment("photo", "Screenshot.png")
                        attachment("doc.text", "plan.md")
                    }
                }
                Group {
                    switch look {
                    case .empty, .disabled, .offline: Text(verbatim: look == .offline ? "Offline. Messages send when the Mac is back." : look == .disabled ? "Connect a Mac to send" : "Message").foregroundStyle(t.label3)
                    case .typing, .attachments: Text(verbatim: "Run the release checklist").foregroundStyle(t.label)
                    case .multiline, .sending: Text(verbatim: "Run the release checklist, then open a PR with the changelog and tag Leo for review when CI is green.").foregroundStyle(t.label)
                    case .collapsed: EmptyView()
                    }
                }
                .font(.body)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .topLeading)
                HStack(spacing: 8) {
                    controlCircle("plus")
                    Text(verbatim: "Opus 5.5")
                        .catalogType(.chip, t.direction)
                        .foregroundStyle(t.label)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(t.fillRest, in: t.isB ? AnyShape(RoundedRectangle(cornerRadius: 8)) : AnyShape(Capsule()))
                    Spacer()
                    controlCircle("mic")
                    primary
                }
            }
            .padding(12)
            .frame(minHeight: 96, alignment: .top)
            .catalogGlass(AnyInsettable.rect(t.radiusComposer), t)
        }
    }

    private var primary: some View {
        let enabled = look == .typing || look == .multiline || look == .attachments || look == .sending
        return Image(systemName: look == .sending ? "stop.fill" : "arrow.up")
            .font(.system(.body, weight: .semibold))
            .foregroundStyle(enabled ? t.onAccent : t.label3)
            .frame(width: 36, height: 36)
            .background(enabled ? t.accent : t.fillRest, in: t.isB ? AnyShape(RoundedRectangle(cornerRadius: 8)) : AnyShape(Circle()))
            .accessibilityLabel(Text(verbatim: look == .sending ? "Stop" : "Send"))
    }

    private func controlCircle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .foregroundStyle(look == .disabled || look == .offline ? t.label3 : t.label)
            .frame(width: 32, height: 32)
            .background(t.fillRest, in: Circle())
    }

    private func attachment(_ symbol: String, _ name: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(verbatim: name).lineLimit(1)
            Image(systemName: "xmark.circle.fill").foregroundStyle(t.label3)
        }
        .font(.footnote)
        .foregroundStyle(t.label)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(t.surfaceRaised, in: RoundedRectangle(cornerRadius: t.radiusPress, style: .continuous))
    }
}
#endif

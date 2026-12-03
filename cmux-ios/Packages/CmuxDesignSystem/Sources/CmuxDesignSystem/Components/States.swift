import SwiftUI

/// An empty or failed screen: a symbol, a title, a message and up to two actions, centered.
public struct EmptyStateView<Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let actions: Actions
    @Environment(\.theme) private var theme

    public init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey? = nil, @ViewBuilder actions: () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: theme.metrics.emptyStateSymbol, weight: .regular))
                .foregroundStyle(theme.colors.label)
                .accessibilityHidden(true)
            Text(title)
                .font(theme.type.emptyTitle)
                .foregroundStyle(theme.colors.label)
                .multilineTextAlignment(.center)
                .padding(.top, 16)
            if let message {
                Text(message)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
            VStack(spacing: theme.metrics.spacing.m) { actions }.padding(.top, 20)
        }
        .frame(maxWidth: theme.metrics.emptyStateMaxWidth)
        .padding(.horizontal, theme.metrics.sideMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyStateView where Actions == EmptyView {
    public init(symbol: String, title: LocalizedStringKey, message: LocalizedStringKey? = nil) {
        self.init(symbol: symbol, title: title, message: message, actions: { EmptyView() })
    }
}

/// An inline failure: a stroked card with what went wrong and one way forward.
public struct FailureCard: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey
    let isLoading: Bool
    let action: () -> Void
    @Environment(\.theme) private var theme

    public init(
        symbol: String = "exclamationmark.triangle",
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        actionTitle: LocalizedStringKey = "Retry",
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.radii.card, style: .continuous)
        VStack(alignment: .leading, spacing: theme.metrics.spacing.m) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: theme.metrics.glassSymbol))
                Text(title).font(theme.type.emptyTitle)
            }
            .foregroundStyle(theme.colors.label)
            Text(message).font(theme.type.rowSubtitle).foregroundStyle(theme.colors.label2)
            CapsuleButton(actionTitle, isLoading: isLoading, action: action).padding(.top, 4)
        }
        .padding(theme.metrics.spacing.l)
        .background(theme.colors.background, in: shape)
        .overlay { shape.strokeBorder(theme.colors.separator, lineWidth: 1) }
    }
}

/// Placeholder rows in a list row's geometry, shown only once a load has run for `delay`.
public struct SkeletonList: View {
    let rows: Int
    let leadingSquare: CGFloat?
    let showsImmediately: Bool
    @State private var isVisible = false
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(rows: Int = 6, leadingSquare: CGFloat? = nil, showsImmediately: Bool = false) {
        self.rows = min(rows, 6)
        self.leadingSquare = leadingSquare
        self.showsImmediately = showsImmediately
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: theme.metrics.spacing.m) {
                    if let leadingSquare {
                        RoundedRectangle(cornerRadius: theme.metrics.radii.avatar, style: .continuous)
                            .fill(theme.colors.surfaceRaised)
                            .frame(width: leadingSquare, height: leadingSquare)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().fill(theme.colors.surfaceRaised).frame(height: 14).containerRelativeFrame(.horizontal) { width, _ in width * 0.5 }
                        Capsule().fill(theme.colors.surfaceRaised).frame(height: 11).containerRelativeFrame(.horizontal) { width, _ in width * 0.32 }
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: theme.metrics.listRowHeight)
                .padding(.horizontal, theme.metrics.sideMargin)
            }
        }
        .shimmer()
        .opacity(isVisible || showsImmediately ? 1 : 0)
        .task {
            guard !showsImmediately else { return }
            try? await Task.sleep(for: theme.motion.skeletonDelay)
            withAnimation(reduceMotion ? nil : theme.motion.snap.animation) { isVisible = true }
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Loading"))
    }
}

extension View {
    /// A light band that sweeps across this view, for placeholders. Still under Reduce Motion.
    public func shimmer() -> some View {
        modifier(Shimmer())
    }
}

private struct Shimmer: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -0.3

    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, theme.colors.shimmerBand.color, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: proxy.size.width * 0.3)
                        .offset(x: phase * proxy.size.width)
                }
                .mask(content)
                .allowsHitTesting(false)
                .onAppear {
                    withAnimation(.linear(duration: theme.motion.shimmerPeriod).repeatForever(autoreverses: false)) { phase = 1 }
                }
            }
        }
    }
}

/// What a toast says.
public struct Toast: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public let symbol: String?
    public let text: String

    public init(_ text: String, symbol: String? = nil) {
        self.symbol = symbol
        self.text = text
    }
}

extension View {
    /// Shows `toast` in a glass capsule under the top safe area for three seconds. The newest replaces.
    public func toast(_ toast: Binding<Toast?>) -> some View {
        overlay(alignment: .top) { ToastHost(toast: toast) }
    }
}

private struct ToastHost: View {
    @Binding var toast: Toast?
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if let value = toast {
                HStack(spacing: 8) {
                    if let symbol = value.symbol { Image(systemName: symbol) }
                    Text(verbatim: value.text)
                }
                .font(theme.type.meta.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 8)
                .transition(.opacity.combined(with: .offset(y: -12)))
                .id(value.id)
                .onTapGesture { toast = nil }
                .task(id: value.id) {
                    try? await Task.sleep(for: theme.motion.toastDuration)
                    if toast?.id == value.id { toast = nil }
                }
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .themeAnimation(\.snappy, value: toast)
    }
}

/// What a connection banner reports.
public enum ConnectionState: Sendable, Hashable, CaseIterable {
    case connecting, reconnecting, offline

    var symbol: String {
        switch self {
        case .connecting, .reconnecting: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .connecting: "Connecting to your Mac…"
        case .reconnecting: "Reconnecting…"
        case .offline: "Your Mac is offline"
        }
    }
}

/// A glass capsule that names the link's state, with Retry when that can help.
public struct ConnectionBanner: View {
    let state: ConnectionState
    let retry: (() -> Void)?
    @Environment(\.theme) private var theme

    public init(_ state: ConnectionState, retry: (() -> Void)? = nil) {
        self.state = state
        self.retry = retry
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: state.symbol)
            Text(state.title)
            if state == .offline, let retry {
                Button("Retry", action: retry).fontWeight(.semibold)
            }
        }
        .font(theme.type.meta.weight(.medium))
        .foregroundStyle(theme.colors.label)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .glassEffect(.regular, in: .capsule)
    }
}

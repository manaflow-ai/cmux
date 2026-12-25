#if os(iOS)
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// One empty or list-level failure state (SPEC 7.2, 7.3): symbol 28, title,
/// message, inline primary capsule, optional text CTA. Vertically centered.
public struct EmptyState: View {
    let symbol: String
    var title: Text
    var message: Text?
    let primaryTitle: LocalizedStringKey?
    let isPrimaryLoading: Bool
    let primary: (() -> Void)?
    let retry: (@MainActor () async -> Void)?
    let secondaryTitle: LocalizedStringKey?
    let secondary: (() -> Void)?

    public init(
        symbol: String,
        title: LocalizedStringKey,
        message: LocalizedStringKey? = nil,
        primaryTitle: LocalizedStringKey? = nil,
        isPrimaryLoading: Bool = false,
        primary: (() -> Void)? = nil,
        retry: (@MainActor () async -> Void)? = nil,
        secondaryTitle: LocalizedStringKey? = nil,
        secondary: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = Text(title)
        self.message = message.map { Text($0) }
        self.primaryTitle = primaryTitle
        self.isPrimaryLoading = isPrimaryLoading
        self.primary = primary
        self.retry = retry
        self.secondaryTitle = secondaryTitle
        self.secondary = secondary
    }

    /// Title and message already resolved (a localized format with a name in it), drawn as they are: a Mac's name
    /// like `mac_mini_2` is not read as Markdown.
    public init(
        symbol: String,
        verbatimTitle: String,
        verbatimMessage: String? = nil,
        primaryTitle: LocalizedStringKey? = nil,
        primary: (() -> Void)? = nil
    ) {
        self.init(symbol: symbol, title: "", primaryTitle: primaryTitle, primary: primary)
        self.title = Text(verbatim: verbatimTitle)
        self.message = verbatimMessage.map { Text(verbatim: $0) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(theme.colors.label)
                .accessibilityHidden(true)
            title
                .font(theme.type.emptyTitle)
                .foregroundStyle(theme.colors.label)
                .multilineTextAlignment(.center)
                .padding(.top, 16)
            if let message {
                message
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
            if let primaryTitle, let primary {
                PrimaryCapsule(primaryTitle, size: .inline, isLoading: isPrimaryLoading, action: primary)
                    .padding(.top, 20)
            }
            if let retry {
                RetryButton(action: retry).padding(.top, 20)
            }
            if let secondaryTitle, let secondary {
                TextCTA(secondaryTitle, action: secondary)
                    .padding(.top, primaryTitle == nil ? 20 : 12)
            }
        }
        .frame(maxWidth: 300)
        .padding(.horizontal, theme.metrics.sideMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The shimmer sweep (SPEC 7.1): a 30% band moving left to right every 1.6 s.
/// Static under Reduce Motion and in a frozen picture (`cmuxMobileDrawsStill`).
public struct ShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cmuxMobileDrawsStill) private var still
    @State private var phase: CGFloat = -0.3

    public init() {}

    public func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion, !still {
                GeometryReader { proxy in
                    LinearGradient(
                        colors: [.clear, theme.colors.shimmerBand.color, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: proxy.size.width * 0.3)
                    .offset(x: phase * proxy.size.width)
                }
                .mask(content)
                .onAppear {
                    withAnimation(.linear(duration: theme.motion.shimmerPeriod).repeatForever(autoreverses: false).unlessReduceMotion) {
                        phase = 1.0
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Applies the skeleton shimmer.
    public func cmuxMobileShimmer() -> some View { modifier(ShimmerModifier()) }
}

/// Skeleton rows matching list row geometry (title 60% x 14, subtitle 40% x 11),
/// shown only after `delay` (250 ms, so a fast load never flashes; zero when
/// the page's title is already drawn). Six rows max.
public struct SkeletonList: View {
    let rows: Int
    let leadingSquare: CGFloat?
    let delay: Duration
    /// Says what loads ("Loading workspaces…"), above the rows and as their
    /// spoken label; nil keeps the plain "Loading".
    let caption: LocalizedStringKey?
    @State private var isVisible = false

    public init(rows: Int = 6, leadingSquare: CGFloat? = nil, delay: Duration = CmuxMobileTheme.standard.motion.skeletonDelay,
                caption: LocalizedStringKey? = nil) {
        self.rows = min(rows, 6)
        self.leadingSquare = leadingSquare
        self.delay = delay
        self.caption = caption
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let caption {
                Text(caption)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: 12) {
                    if let leadingSquare {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.colors.surfaceRaised)
                            .frame(width: leadingSquare, height: leadingSquare)
                    }
                    GeometryReader { proxy in
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(theme.colors.surfaceRaised)
                                .frame(width: proxy.size.width * 0.6, height: 14)
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(theme.colors.surfaceRaised)
                                .frame(width: proxy.size.width * 0.4, height: 11)
                        }
                        .frame(maxHeight: .infinity, alignment: .center)
                    }
                }
                .frame(height: 60)
                .padding(.horizontal, theme.metrics.sideMargin)
            }
        }
        .cmuxMobileShimmer()
        .opacity(isVisible || delay == .zero ? 1 : 0)
        .task {
            guard delay > .zero else { return }
            try? await Task.sleep(for: delay)
            withAnimation(theme.motion.snap.animation.unlessReduceMotion) { isVisible = true }
        }
        .accessibilityElement()
        .accessibilityLabel(caption.map { Text($0) } ?? Text("Loading"))
    }
}

/// Inline failure card (SPEC 7.3): `bg` with a 1 pt `separator` stroke, radius
/// 20, symbol + title + body, then a large primary capsule.
public struct FailureCard: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey
    let isLoading: Bool
    let action: () -> Void

    public init(symbol: String = "exclamationmark.triangle", title: LocalizedStringKey, message: LocalizedStringKey, actionTitle: LocalizedStringKey = "Retry", isLoading: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17))
                Text(title).font(theme.type.emptyTitle)
            }
            .foregroundStyle(theme.colors.label)
            Text(message).font(theme.type.rowSubtitle).foregroundStyle(theme.colors.label2)
            PrimaryCapsule(actionTitle, isLoading: isLoading, action: action)
                .padding(.top, 4)
        }
        .padding(16)
        .background(theme.colors.bg, in: .rect(cornerRadius: theme.metrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: theme.metrics.cardRadius, style: .continuous)
                .strokeBorder(theme.colors.separator, lineWidth: 1)
        }
    }
}

/// A transient toast (SPEC 7.4): glass capsule, optional symbol, 3 s.
public struct CmuxMobileToast: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public let symbol: String?
    public let text: String
    /// A second line under `text`: why, in plain words.
    public let detail: String?
    /// One button beside the text (Retry). A toast with one stays up longer and a tap on its
    /// text doesn't dismiss it.
    public let action: Action?
    /// It holds something the person would lose (unsent text): it stays until they act on it or
    /// dismiss it, instead of going after `lifetime`.
    public let staysUntilDismissed: Bool
    /// How long it stays, when its caller knows better than the default (`lifetime`): a line that
    /// says why the screen moved stays long enough to read it.
    public let shownFor: Duration?

    public struct Action: Sendable, Hashable {
        public let title: String
        public let run: @MainActor @Sendable () -> Void
        private let id = UUID()

        public init(_ title: String, run: @escaping @MainActor @Sendable () -> Void) {
            self.title = title
            self.run = run
        }

        public static func == (lhs: Action, rhs: Action) -> Bool { lhs.id == rhs.id }
        public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    public init(symbol: String? = nil, text: String, detail: String? = nil, action: Action? = nil,
                staysUntilDismissed: Bool = false, shownFor: Duration? = nil) {
        self.symbol = symbol
        self.text = text
        self.detail = detail
        self.action = action
        self.staysUntilDismissed = staysUntilDismissed
        self.shownFor = shownFor
    }

    /// How long it stays up: long enough to read a reason and reach its button.
    public var lifetime: Duration {
        if let shownFor { return shownFor }
        return action != nil ? .seconds(8) : detail != nil ? .seconds(5) : .seconds(3)
    }
}

extension View {
    /// Shows `state` as a banner under the top safe area, entering from
    /// y - 12. It takes its own room: the content below (a list) is inset
    /// by the banner's height at every text size, so it covers nothing (R2-4).
    /// A swipe up or sideways, or a tap, hides it until the state changes.
    ///
    /// SwiftUI content gets the room as a safe-area inset. A UIKit list that runs under the bars
    /// (`ignoresSafeArea`, the Workspaces list) ignores that inset too; it reads the slot's height
    /// from `\.cmuxMobileBannerInset` and carries it with ``BannerContentInset``.
    public func cmuxMobileBanner(_ state: ConnectionBannerState?, retry: (() -> Void)? = nil,
                                 onDismiss: (() -> Void)? = nil) -> some View {
        modifier(BannerSlot(state: state, retry: retry, onDismiss: onDismiss))
    }

    /// Shows a toast for 3 s under the screen's navigation bar and a page's top banner
    /// (``ToastTopEdge``), or the top safe area without either. One at a time; newest replaces.
    /// `screen` names what is on screen under it (a tab, a stack's depth): when it changes while a
    /// toast stays up, the toast moves under the new screen's bar.
    public func cmuxMobileToast(_ toast: Binding<CmuxMobileToast?>, screen: AnyHashable? = nil) -> some View {
        overlay(alignment: .top) { ToastHost(toast: toast, screen: screen) }
    }
}

/// A page's notice (``PageNotice``) as its screen's top toast, over the page: the connection
/// banner's look and dismissal, which ``View/cmuxMobileBanner(_:retry:)`` shows taking its own
/// room above a list. A dismissal hides it until it changes and runs the notice's `dismiss`.
public struct ConnectionToast: View {
    let notice: PageNotice?

    public init(_ notice: PageNotice?) {
        self.notice = notice
    }

    public var body: some View {
        BannerHost(state: notice?.state, retry: notice?.action, onDismiss: notice?.dismiss)
    }
}

/// The connection banner's slot: dismissible like every toast (`cmuxMobileDismissibleToast`); a
/// dismissed state stays hidden until the state changes (to no banner, or to another one).
struct BannerHost: View {
    let state: ConnectionBannerState?
    let retry: (() -> Void)?
    let onDismiss: (() -> Void)?
    @State private var dismissed: ConnectionBannerState?

    var body: some View {
        ZStack {
            if let state, state != dismissed {
                ConnectionBanner(state, retry: retry)
                    // The app's top toast starts under it (ToastTopEdge), never over it.
                    .background { TopBannerMark().allowsHitTesting(false) }
                    .cmuxMobileDismissibleToast(entry: .top, announcement: state.text,
                                               tapDismisses: !(state.offersRetry && retry != nil)) {
                        withAnimation(theme.motion.snappy.animation.unlessReduceMotion) {
                            dismissed = state
                            onDismiss?()
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .offset(y: -12)))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: state)
        .onChange(of: state) { _, new in dismissed = BannerDismissal.remembered(dismissed, after: new) }
    }
}

/// What a dismissed connection banner remembers: only the state it hid. Any other state, no banner
/// included, ends the dismissal, so the next episode of the same state shows again.
enum BannerDismissal {
    static func remembered(_ dismissed: ConnectionBannerState?, after state: ConnectionBannerState?) -> ConnectionBannerState? {
        state == dismissed ? dismissed : nil
    }
}

/// The toast overlay. It is a fileprivate type on purpose: SwiftUI's
/// `.task(id:)` is `@export(implementation)` with an availability-conditional
/// opaque return type, and with -O the default cross-module optimization
/// would serialize a public modifier that calls it into client modules, which
/// then reference the opaque type descriptor without emitting it (an
/// undefined symbol at link time). Code that references a fileprivate type
/// is never serialized, so the descriptor stays inside CmuxMobileDesign.
private struct ToastHost: View {
    @Binding var toast: CmuxMobileToast?
    /// What is on screen under the toast (``View/cmuxMobileToast(_:screen:)``).
    let screen: AnyHashable?
    /// Where the current toast starts below the host's top (``ToastTopEdge``): under the screen's
    /// navigation bar and a page's top banner, never on the bar's row over its title and buttons.
    /// The toast shows once its own inset is measured.
    @State private var placement: Placement?

    private struct Placement: Equatable {
        let id: UUID
        let inset: CGFloat
    }

    var body: some View {
        ZStack {
            if let value = toast, let placement, placement.id == value.id {
                card(value)
                    .padding(.top, 8 + placement.inset)
                    .padding(.horizontal, 16)
                    .transition(.opacity.combined(with: .offset(y: -12)))
                    .id(value.id)
                    .task(id: value.id) {
                        guard !value.staysUntilDismissed else { return }
                        try? await Task.sleep(for: value.lifetime)
                        if toast?.id == value.id { toast = nil }
                    }
                    // Swipe up or sideways (it came from the top), or tap; VoiceOver: Dismiss.
                    .cmuxMobileDismissibleToast(entry: .top, announcement: [value.text, value.detail].compactMap { $0 }.joined(separator: ". "),
                                               tapDismisses: value.action == nil) {
                        if toast?.id == value.id { toast = nil }
                    }
            }
        }
        .background(alignment: .top) {
            ToastTopProbe(toastID: toast?.id, screen: screen) { id, inset in placement = Placement(id: id, inset: inset) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: toast)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: placement)
    }

    /// One line in a capsule; with a reason or a button, a card: the text, its reason under it,
    /// the button on the right (as the connection banner's Retry), centered against the whole
    /// text block when it runs to two lines or more, never pinned to the first (Aziz, 2026-12-17).
    /// The symbol stays on the first line's baseline.
    @ViewBuilder private func card(_ value: CmuxMobileToast) -> some View {
        if value.detail == nil, value.action == nil {
            HStack(spacing: 8) {
                if let symbol = value.symbol { ToastSymbolImage(symbol) }
                Text(value.text)
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .cmuxMobileGlassEffect(.regular, in: .capsule)
        } else {
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let symbol = value.symbol { ToastSymbolImage(symbol) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(value.text)
                        if let detail = value.detail {
                            Text(detail)
                                .font(theme.type.meta)
                                .foregroundStyle(theme.colors.label2)
                                .accessibilityIdentifier("toast.detail")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let action = value.action {
                    Button(action.title) {
                        if toast?.id == value.id { toast = nil }
                        action.run()
                    }
                    .buttonStyle(.cmuxPressFill)
                    .fixedSize()
                    .accessibilityIdentifier("toast.action")
                }
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: theme.metrics.cardRadius, style: .continuous))
            .accessibilityElement(children: .contain)
        }
    }
}

/// An 8 pt presence/status dot (SPEC 4.2).
public struct StatusDot: View {
    /// Dot state.
    public struct State: Sendable, Hashable {
        public let id: Int
        public static let online = State(id: 0)
        public static let offline = State(id: 1)
        public static let busy = State(id: 2)
        public static let error = State(id: 3)
    }

    let state: State
    var size: CGFloat

    public init(_ state: State, size: CGFloat = 8) {
        self.state = state
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .animation(theme.motion.snap.animation.unlessReduceMotion, value: state)
    }

    private var color: CmuxMobileColorToken {
        switch state {
        case .online: theme.colors.success
        case .busy: theme.colors.warning
        case .error: theme.colors.danger
        default: theme.colors.offline
        }
    }
}

/// Horizontal shake (SPEC 2.7 `shake`). Increment `trigger` to play.
public struct ShakeEffect: GeometryEffect {
    public var animatableData: CGFloat

    public init(trigger: Int) {
        animatableData = CGFloat(trigger)
    }

    public func effectValue(size: CGSize) -> ProjectionTransform {
        let offsets = CmuxMobileTheme.standard.motion.shakeOffsets
        let t = animatableData - animatableData.rounded(.down)
        guard t > 0 else { return ProjectionTransform(.identity) }
        let position = t * CGFloat(offsets.count - 1)
        let i = Int(position)
        let frac = position - CGFloat(i)
        let a = offsets[i], b = offsets[min(i + 1, offsets.count - 1)]
        return ProjectionTransform(CGAffineTransform(translationX: a + (b - a) * frac, y: 0))
    }
}
#endif

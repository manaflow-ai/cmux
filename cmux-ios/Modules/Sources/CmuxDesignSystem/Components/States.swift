import SwiftUI

/// One action of an empty or failure state.
public struct StateAction {
    let title: String
    let isLoading: Bool
    let kind: CapsuleButton.Kind
    let action: @MainActor () -> Void

    public init(
        _ title: String,
        isLoading: Bool = false,
        kind: CapsuleButton.Kind = .primary,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.isLoading = isLoading
        self.kind = kind
        self.action = action
    }
}

/// The one empty state, and the one list-level failure: a small glyph, a title, one secondary
/// line, an inline capsule, a Retry capsule and an optional text button, centered in the space
/// it is given.
///
/// A list shows it only once it knows the list is empty or failed. While a first page loads, the
/// list shows ``SkeletonList``; "nothing here" during loading is a lie.
public struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String?
    let primary: StateAction?
    let secondary: StateAction?
    let retry: (@MainActor () async -> Void)?

    /// - Parameter retry: Draws the shared ``RetryButton`` under the message; its spinner holds
    ///   while the closure runs.
    public init(
        symbol: String,
        title: String,
        message: String? = nil,
        primary: StateAction? = nil,
        secondary: StateAction? = nil,
        retry: (@MainActor () async -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.primary = primary
        self.secondary = secondary
        self.retry = retry
    }

    public var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: Sizing.emptyStateSymbol, weight: .regular))
                .foregroundStyle(Palette.label)
                .accessibilityHidden(true)
            Text(title)
                .font(Typeface.emptyTitle)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
                .padding(.top, Spacing.l)
            if let message {
                Text(message)
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
            if let primary {
                CapsuleButton(primary.title, kind: primary.kind, size: .inline, isLoading: primary.isLoading, action: primary.action)
                    .padding(.top, Spacing.xl)
            }
            if let retry {
                RetryButton(action: retry).padding(.top, Spacing.xl)
            }
            if let secondary {
                CapsuleButton(secondary.title, kind: .text, size: .inline, isLoading: secondary.isLoading, action: secondary.action)
                    .padding(.top, primary == nil ? Spacing.xl : Spacing.m)
            }
        }
        .frame(maxWidth: Sizing.emptyStateWidth)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyStateView {
    /// The list-level failure: what could not load, and Retry when trying again can help.
    public static func failure(
        symbol: String = "cloud",
        title: String,
        message: String? = "Check your connection and try again.",
        isRetrying: Bool = false,
        retry: (@MainActor () -> Void)?
    ) -> EmptyStateView {
        EmptyStateView(
            symbol: symbol, title: title, message: message,
            primary: retry.map { StateAction(RetryButton.defaultTitle, isLoading: isRetrying, kind: .tonal, action: $0) }
        )
    }
}

/// An inline failure card: `bg` with a 1 pt `separator` stroke, a symbol and title, the reason,
/// then a large primary capsule.
public struct FailureCard: View {
    let symbol: String
    let title: String
    let message: String
    let actionTitle: String
    let isLoading: Bool
    let action: @MainActor () -> Void

    public init(
        symbol: String = "exclamationmark.triangle",
        title: String,
        message: String,
        actionTitle: String = RetryButton.defaultTitle,
        isLoading: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17)).accessibilityHidden(true)
                Text(title).font(Typeface.emptyTitle)
            }
            .foregroundStyle(Palette.label)
            Text(message).font(Typeface.rowSubtitle).foregroundStyle(Palette.label2)
            CapsuleButton(actionTitle, isLoading: isLoading, action: action)
                .padding(.top, Spacing.xs)
        }
        .padding(Spacing.l)
        .background(Palette.bg, in: .rect(cornerRadius: Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Palette.separator, lineWidth: 1)
        }
    }
}

/// A shimmer sweep over skeleton bars: a soft band 30% of the width crossing left to right every
/// `Motion.shimmerPeriod`, drawn only where the bars are. Still under Reduce Motion.
public struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -0.3

    public init() {}

    public func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                GeometryReader { proxy in
                    LinearGradient(
                        colors: [.clear, Palette.shimmerBand.color, .clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: proxy.size.width * 0.3)
                    .offset(x: phase * proxy.size.width)
                }
                // Only over the bars: the band never crosses the space between them.
                .mask(content)
                .onAppear {
                    withAnimation(.linear(duration: Motion.shimmerPeriod).repeatForever(autoreverses: false).unlessReduceMotion) {
                        phase = 1
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    public func shimmer() -> some View { modifier(Shimmer()) }
}

/// One skeleton row with the geometry of a two-line list row: an optional leading mark, a title
/// bar (60% of the row by 14 pt) and a subtitle bar (40% by 11 pt), 60 pt tall.
public struct SkeletonRow: View {
    public enum Mark: Sendable, Equatable {
        case none, dot, avatar
        /// A rounded square this many points on a side (a team avatar, a thumbnail).
        case square(CGFloat)
    }

    let mark: Mark
    let titleWidth: CGFloat
    let subtitleWidth: CGFloat

    public init(mark: Mark = .none, titleWidth: CGFloat = 0.6, subtitleWidth: CGFloat = 0.4) {
        self.mark = mark
        self.titleWidth = titleWidth
        self.subtitleWidth = subtitleWidth
    }

    public var body: some View {
        HStack(spacing: Spacing.m) {
            switch mark {
            case .none: EmptyView()
            case .dot: Circle().fill(Palette.surfaceRaised).frame(width: Sizing.unreadDot, height: Sizing.unreadDot)
            case .avatar: Circle().fill(Palette.surfaceRaised).frame(width: Sizing.avatar, height: Sizing.avatar)
            case let .square(side):
                RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous)
                    .fill(Palette.surfaceRaised)
                    .frame(width: side, height: side)
            }
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: Spacing.s) {
                    bar(width: proxy.size.width * titleWidth, height: Sizing.skeletonTitleBar)
                    bar(width: proxy.size.width * subtitleWidth, height: Sizing.skeletonSubtitleBar)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
        }
        .frame(height: Sizing.listRow)
        .accessibilityHidden(true)
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(Palette.surfaceRaised)
            .frame(width: width, height: height)
    }
}

/// A first page that is still loading: up to six skeleton rows, shown only after `delay` so a
/// fast load never flashes them.
public struct SkeletonList: View {
    let rows: Int
    let mark: SkeletonRow.Mark
    let delay: Duration
    let caption: String?
    @State private var isVisible = false

    /// - Parameters:
    ///   - delay: Zero when the page's title is already drawn and the rows may show at once.
    ///   - caption: Says what loads ("Loading workspaces…"), above the rows and as their spoken label.
    public init(
        rows: Int = 6,
        mark: SkeletonRow.Mark = .none,
        delay: Duration = Motion.skeletonDelay,
        caption: String? = nil
    ) {
        self.rows = min(max(rows, 1), 6)
        self.mark = mark
        self.delay = delay
        self.caption = caption
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let caption {
                Text(caption)
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.m)
            }
            ForEach(0..<rows, id: \.self) { _ in
                SkeletonRow(mark: mark).padding(.horizontal, Spacing.xl)
            }
            Spacer(minLength: 0)
        }
        .shimmer()
        .opacity(isVisible || delay == .zero ? 1 : 0)
        .task {
            guard delay > .zero else { return }
            try? await Task.sleep(for: delay)
            withAnimation(Motion.snap.animation.unlessReduceMotion) { isVisible = true }
        }
        .accessibilityElement()
        .accessibilityLabel(caption ?? "Loading")
    }
}

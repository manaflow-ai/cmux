import SwiftUI

/// One action of an empty or failure state.
public struct StateAction {
    let title: String
    let isLoading: Bool
    let action: @MainActor () -> Void

    public init(_ title: String, isLoading: Bool = false, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.isLoading = isLoading
        self.action = action
    }
}

/// The one empty state, and the one list-level failure: a small glyph, a title, one secondary
/// line, an inline primary capsule and an optional text button, centered in the space it is given.
///
/// A list shows it only once it knows the list is empty or failed. While a first page loads, the
/// list shows ``SkeletonList``; "nothing here" during loading is a lie.
public struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String?
    let primary: StateAction?
    let secondary: StateAction?

    public init(
        symbol: String,
        title: String,
        message: String? = nil,
        primary: StateAction? = nil,
        secondary: StateAction? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.primary = primary
        self.secondary = secondary
    }

    public var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .regular))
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
                CapsuleButton(primary.title, size: .inline, isLoading: primary.isLoading, action: primary.action)
                    .padding(.top, Spacing.xl)
            }
            if let secondary {
                CapsuleButton(secondary.title, kind: .text, size: .inline, isLoading: secondary.isLoading, action: secondary.action)
                    .padding(.top, primary == nil ? Spacing.xl : Spacing.xs)
            }
        }
        .frame(maxWidth: Sizing.emptyStateWidth)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyStateView {
    /// The list-level failure: what could not load, and Try Again when trying again can help.
    public static func failure(
        symbol: String = "cloud",
        title: String,
        message: String? = "Check your connection and try again.",
        isRetrying: Bool = false,
        retry: (@MainActor () -> Void)?
    ) -> EmptyStateView {
        EmptyStateView(
            symbol: symbol, title: title, message: message,
            primary: retry.map { StateAction("Try Again", isLoading: isRetrying, action: $0) }
        )
    }
}

/// A shimmer sweep over skeleton bars: a soft band crossing left to right every
/// `Motion.shimmerPeriod`. Still under Reduce Motion.
public struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.overlay {
                TimelineView(.animation) { context in
                    let phase = (context.date.timeIntervalSinceReferenceDate / Motion.shimmerPeriod)
                        .truncatingRemainder(dividingBy: 1)
                    GeometryReader { proxy in
                        let band = proxy.size.width * 0.3
                        LinearGradient(
                            colors: [.clear, Palette.shimmerBand.color, .clear],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: band)
                        .offset(x: -band + (proxy.size.width + band) * phase)
                    }
                }
                .allowsHitTesting(false)
            }
            .clipped()
        }
    }
}

extension View {
    public func shimmer() -> some View { modifier(Shimmer()) }
}

/// One skeleton row with the geometry of a two-line list row: an optional leading mark, a title
/// bar and a subtitle bar.
public struct SkeletonRow: View {
    public enum Mark: Sendable { case none, dot, avatar }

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
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                bar(width: titleWidth, height: 14)
                bar(width: subtitleWidth, height: 11)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: Sizing.listRow)
        .accessibilityHidden(true)
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        Capsule()
            .fill(Palette.surfaceRaised)
            .frame(height: height)
            .containerRelativeFrame(.horizontal) { length, _ in length * width }
    }
}

/// A first page that is still loading: up to six skeleton rows, shown only after
/// `Motion.skeletonDelay` so a fast load never flashes them.
public struct SkeletonList: View {
    let rows: Int
    let mark: SkeletonRow.Mark
    @State private var isVisible = false

    public init(rows: Int = 6, mark: SkeletonRow.Mark = .none) {
        self.rows = min(max(rows, 1), 6)
        self.mark = mark
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { index in
                SkeletonRow(mark: mark, titleWidth: index.isMultiple(of: 2) ? 0.6 : 0.45, subtitleWidth: index.isMultiple(of: 3) ? 0.4 : 0.55)
                    .padding(.vertical, Spacing.xs)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xl)
        .shimmer()
        .opacity(isVisible ? 1 : 0)
        .task {
            try? await Task.sleep(for: Motion.skeletonDelay)
            isVisible = true
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

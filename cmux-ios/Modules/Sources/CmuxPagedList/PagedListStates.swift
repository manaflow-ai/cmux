import CmuxDesignSystem
import SwiftUI

/// What a list draws for its first page.
enum PagedListFirstPage: Equatable {
    /// The rows (and headers and footers): the UIKit list.
    case rows
    case loading
    /// Why the first page failed.
    case failed(String)
    case empty

    /// - Parameters:
    ///   - isEmpty: Nothing to draw: no row, header or footer.
    ///   - atEnd: The older edge is at its end (no page left to read).
    ///   - failureShows: The failure has lasted past the quiet bound (``AutoRetry/isQuietLineShown``).
    ///   - lastFailure: Why the first page last failed.
    ///
    /// A failure shorter than the quiet bound keeps the loading state (the list reads again on its
    /// own). Once shown, the failure stays while the page is read again, so its Retry spins in
    /// place and the state does not blink to the spinner on every attempt. A page still loading
    /// never shows the empty state.
    static func resolve(phase: PagedListPhase, isEmpty: Bool, atEnd: Bool, failureShows: Bool, lastFailure: String?) -> Self {
        guard isEmpty else { return .rows }
        switch phase {
        case .failed(let message):
            return failureShows ? .failed(message) : .loading
        case .loading:
            if failureShows, let lastFailure { return .failed(lastFailure) }
            return .loading
        case .loaded:
            return atEnd ? .empty : .rows
        }
    }
}

/// A first page's failure, for the view that draws it (``PagedList/pagedFailedState(_:)``).
public struct PagedListFailure {
    /// Why, as the list's phase says it.
    public let message: String
    /// The person's Retry has not answered yet: the button spins.
    public let isRetrying: Bool
    /// Reads the first page again now. The failure stays on screen until the read succeeds.
    public let retry: @MainActor () -> Void

    public init(message: String, isRetrying: Bool, retry: @escaping @MainActor () -> Void) {
        self.message = message
        self.isRetrying = isRetrying
        self.retry = retry
    }
}

/// The first page's failure once the quiet bound has passed: a glyph, the title, why, and Retry
/// (the list reads the page again on its own too, ``AutoRetry``).
///
/// It has the design system's `EmptyStateView` layout and tokens. It is drawn here because the
/// list's title is a `LocalizedStringKey` (``PagedList/pagedLabels(loading:failure:)``) and
/// `EmptyStateView` takes a `String`.
struct PagedListFailureState: View {
    let title: LocalizedStringKey
    let failure: PagedListFailure

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "exclamationmark.triangle")
                // A glyph sized to its place, as `EmptyStateView`'s is.
                .font(.system(size: Sizing.emptyStateSymbol, weight: .regular))
                .foregroundStyle(Palette.label)
                .accessibilityHidden(true)
            Text(title)
                .font(Typeface.emptyTitle)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
                .padding(.top, Spacing.l)
            Text(failure.message)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            CapsuleButton(String(localized: "Retry"), kind: .primary, size: .inline, isLoading: failure.isRetrying, action: failure.retry)
                .padding(.top, Spacing.xl)
        }
        .frame(maxWidth: Sizing.emptyStateWidth)
        .padding(.horizontal, Spacing.xl)
    }
}

/// The edge's Try Again: the design system's text capsule. Its work belongs to the visible control
/// and is cancelled when it leaves the screen; repeated taps cannot overlap a load.
struct PagedListRetryButton: View {
    let title: String
    let action: @MainActor () async -> Void
    @State private var isRetrying = false

    init(_ title: String, action: @escaping @MainActor () async -> Void) {
        self.title = title
        self.action = action
    }

    /// Once shown, the spinner stays at least this long: a load that answers in a frame or two
    /// otherwise flashes it (and the press) as a flicker.
    static let minimumSpin: Duration = .milliseconds(450)

    var body: some View {
        // The title keeps its place and width while loading; the spinner replaces it in place.
        CapsuleButton(title, kind: .text, size: .inline, isLoading: isRetrying) {
            guard !isRetrying else { return }
            Haptics.send()
            isRetrying = true
        }
        .task(id: isRetrying) {
            guard isRetrying else { return }
            await Self.run(action, holdingFor: Self.minimumSpin, on: ContinuousClock())
            isRetrying = false
        }
    }

    /// Runs `action`, then holds until `minimum` has passed since it started, so a fast answer
    /// reads as a load, not a flicker. A cancelled hold ends at once.
    static func run<C: Clock<Duration>>(_ action: @MainActor () async -> Void, holdingFor minimum: Duration,
                                        on clock: C) async {
        let started = clock.now
        await action()
        try? await clock.sleep(until: started.advanced(by: minimum), tolerance: nil)
    }
}

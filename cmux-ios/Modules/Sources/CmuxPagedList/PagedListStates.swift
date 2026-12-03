import CmuxDesignSystem
import SwiftUI

/// The first page's failure once the quiet bound has passed: a glyph, the title and why, with no
/// button (the list reads the page again on its own, ``AutoRetry``).
///
/// It has the design system's `EmptyStateView` layout and tokens. It is drawn here because the
/// list's title is a `LocalizedStringKey` (``PagedList/pagedLabels(loading:failure:)``) and
/// `EmptyStateView` takes a `String`.
struct PagedListFailureState: View {
    let title: LocalizedStringKey
    let message: String

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "exclamationmark.triangle")
                // A glyph sized to its place, as `EmptyStateView`'s is.
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Palette.label)
                .accessibilityHidden(true)
            Text(title)
                .font(Typeface.emptyTitle)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
                .padding(.top, Spacing.l)
            Text(message)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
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

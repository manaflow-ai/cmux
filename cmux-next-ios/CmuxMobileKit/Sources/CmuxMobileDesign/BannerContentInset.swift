#if os(iOS)
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// The height the connection banner's slot (``SwiftUI/View/cmuxMobileBanner(_:retry:)``) takes
    /// under the top bar: 0 with no banner. SwiftUI content gets that room as a safe-area inset; a
    /// UIKit list that runs under the bars (`ignoresSafeArea`, so UIKit insets it by them) never
    /// sees that inset, so it reads this and carries it with ``BannerContentInset``.
    @Entry public var cmuxMobileBannerInset: CGFloat = 0
}

/// Carries the connection banner's slot as extra top inset on a UIKit list that runs under the
/// bars, so the list's first line rests under the banner, never beneath it (T40: at the largest
/// text sizes the Workspaces pill covered the "Needs You" title and the first row's name).
///
/// - Only the difference goes into `contentInset.top`, so another owner of that inset (pull to
///   refresh's slot) keeps its own.
/// - A list resting at its top stays at its top: the rows slide down with the banner as it comes
///   and back up as it goes, as a SwiftUI list does under a safe-area inset (Home's list).
/// - A list scrolled away from its top does not move: the banner sits over rows already scrolled
///   under the bars' glass (the reader's row stays put, `WorkspacesBannerReaderTests`). A list
///   left inside the banner's room when the banner goes settles on its new top, as at the top.
/// - Nothing moves under a finger or a fling; UIKit settles the new insets when it ends.
@MainActor
public struct BannerContentInset {
    /// The banner inset this list carries now.
    public private(set) var applied: CGFloat = 0

    public init() {}

    /// Applies `inset` (the banner slot's height) to `scrollView`; `animated` slides the rows
    /// with the banner (`smooth`), never with Reduce Motion on.
    public mutating func apply(_ inset: CGFloat, to scrollView: UIScrollView, animated: Bool) {
        let inset = max(0, inset)
        let change = inset - applied
        guard abs(change) > 0.25 else { return }
        applied = inset
        let atTop = scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 0.5
        let held = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
        let move = {
            scrollView.contentInset.top += change
            scrollView.verticalScrollIndicatorInsets.top += change
            guard !held else { return }
            let top = -scrollView.adjustedContentInset.top
            if atTop || scrollView.contentOffset.y < top {
                scrollView.contentOffset.y = top
            }
        }
        guard animated, !held, !UIAccessibility.isReduceMotionEnabled, scrollView.window != nil else {
            move()
            return
        }
        let animator = CmuxMobileTheme.standard.motion.smooth.animator()
        animator.addAnimations(move)
        animator.startAnimation()
    }
}

/// ``SwiftUI/View/cmuxMobileBanner(_:retry:)``: the banner as a top safe-area inset, and its slot's
/// height in the content's environment for the UIKit lists that run under the bars.
struct BannerSlot: ViewModifier {
    let state: ConnectionBannerState?
    let retry: (() -> Void)?
    /// A swipe or tap hid it (a notice that clears itself then).
    var onDismiss: (() -> Void)? = nil
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        let room = Self.takesRoom(state)
        content
            .environment(\.cmuxMobileBannerInset, room ? height : 0)
            .safeAreaInset(edge: .top, spacing: 0) {
                if room {
                    BannerHost(state: state, retry: retry, onDismiss: onDismiss)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
            }
            .overlay(alignment: .top) {
                if !room { BannerHost(state: state, retry: retry, onDismiss: onDismiss) }
            }
    }

    /// Whether `state`'s banner takes room above the content (no banner, or one drawn over the
    /// content, ``ConnectionBannerState/overlaysContent``: none, so the rows never move for it).
    static func takesRoom(_ state: ConnectionBannerState?) -> Bool {
        guard let state else { return false }
        return !state.overlaysContent
    }
}
#endif

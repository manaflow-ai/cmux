#if os(iOS)
import SwiftUI
import UIKit

/// Where the app's top toast (``View/cmuxMobileToast(_:)``) starts: under the screen's navigation
/// bar and under a page's own top banner (``BannerHost``), as every other top banner sits, never on
/// the bar's row. The toast is laid over the whole shell, outside each tab's navigation stack, so it
/// cannot read the bar's height from SwiftUI; it reads the visible bar and banners from the window
/// when it appears instead.
enum ToastTopEdge {
    /// A bar counts when it starts at the toast's top (the screen's own bar, not a sheet's lower down).
    static let barSlack: CGFloat = 2
    /// A banner counts when it starts within this of what is above it (its own 8 pt gap and some).
    static let bannerReach: CGFloat = 24

    /// How far below `top` the toast must start: past every bar that starts at `top`, then past
    /// each banner that follows on from there. Frames are in one coordinate space (the window's).
    static func inset(top: CGFloat, bars: [CGRect], banners: [CGRect]) -> CGFloat {
        var bottom = top
        for bar in bars where bar.minY <= top + barSlack && bar.maxY > bottom {
            bottom = bar.maxY
        }
        for banner in banners.sorted(by: { $0.minY < $1.minY })
        where banner.minY <= bottom + bannerReach && banner.maxY > bottom {
            bottom = banner.maxY
        }
        return bottom - top
    }

    /// ``inset(top:bars:banners:)`` for `probe`'s place in its window: the bars and banner marks
    /// shown on screen now (none hidden, none faded out, none off the window).
    @MainActor
    static func inset(below probe: UIView) -> CGFloat {
        guard let window = probe.window else { return 0 }
        var bars: [CGRect] = []
        var banners: [CGRect] = []
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            if view is UINavigationBar || view is TopBannerMarkView {
                let frame = view.convert(view.bounds, to: window)
                // Hidden or faded ancestors were skipped above, so a bar seen here is on screen.
                if !frame.isEmpty, frame.intersects(window.bounds) {
                    if view is UINavigationBar { bars.append(frame) } else { banners.append(frame) }
                }
                if view is TopBannerMarkView { continue }
            }
            stack.append(contentsOf: view.subviews)
        }
        return inset(top: probe.convert(CGPoint.zero, to: window).y, bars: bars, banners: banners)
    }

    /// The navigation transition under way in `window`, when a stack on screen is pushing or popping.
    @MainActor
    static func transition(in window: UIWindow?) -> (any UIViewControllerTransitionCoordinator)? {
        guard let window else { return nil }
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            if let bar = view as? UINavigationBar, let coordinator = (bar.delegate as? UINavigationController)?.transitionCoordinator {
                return coordinator
            }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// Marks a page's top banner for ``ToastTopEdge``: a plain view behind it that draws and takes nothing.
struct TopBannerMark: UIViewRepresentable {
    func makeUIView(context: Context) -> TopBannerMarkView {
        let view = TopBannerMarkView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: TopBannerMarkView, context: Context) {}
}

/// The mark itself. A UIKit screen whose own header hangs below its navigation bar (the Chief
/// conversation's name under the avatar) puts one behind that header, so the top toast starts
/// under the header instead of over it. It draws nothing and takes no touches.
public final class TopBannerMarkView: UIView {
    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Measures ``ToastTopEdge`` for each new toast (`toastID`), once it is laid out, and hands the
/// inset back with the toast's id; the toast shows only once its own inset is in. A toast that stays
/// up is measured again when the screen under it changes (`screen`: a tab switch, a push or a pop),
/// once the navigation transition that change starts has finished, so it moves to the new bar.
struct ToastTopProbe: UIViewRepresentable {
    let toastID: UUID?
    let screen: AnyHashable?
    let onMeasure: (UUID, CGFloat) -> Void

    func makeUIView(context: Context) -> ToastTopProbeView {
        let view = ToastTopProbeView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: ToastTopProbeView, context: Context) {
        uiView.onMeasure = onMeasure
        uiView.request(toastID, screen: screen)
    }
}

final class ToastTopProbeView: UIView {
    var onMeasure: ((UUID, CGFloat) -> Void)?
    private var requested: UUID?
    private var screen: AnyHashable?
    /// A report waits for a navigation transition's end (one hook at a time).
    private var awaitingTransition = false

    func request(_ id: UUID?, screen: AnyHashable?) {
        guard id != requested || screen != self.screen else { return }
        requested = id
        self.screen = screen
        guard id != nil else { return }
        // After this update's layout: the bar and banners are where the person sees them.
        Task { @MainActor [weak self] in self?.report() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { report() }
    }

    private func measure() {
        guard let id = requested else { return }
        onMeasure?(id, ToastTopEdge.inset(below: self))
    }

    /// Measures now and, when a push or pop is under way, once more when it ends: its bar settles
    /// then (a taller or shorter bar, or none). The end only measures; it never hooks again.
    private func report() {
        measure()
        guard !awaitingTransition, let coordinator = ToastTopEdge.transition(in: window) else { return }
        awaitingTransition = true
        let queued = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.awaitingTransition = false
                self?.measure()
            }
        }
        if !queued { awaitingTransition = false }
    }
}
#endif

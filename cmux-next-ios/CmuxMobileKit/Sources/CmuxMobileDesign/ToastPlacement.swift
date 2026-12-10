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
                if !frame.isEmpty, frame.intersects(window.bounds), shown(view) {
                    if view is UINavigationBar { bars.append(frame) } else { banners.append(frame) }
                }
                if view is TopBannerMarkView { continue }
            }
            stack.append(contentsOf: view.subviews)
        }
        return inset(top: probe.convert(CGPoint.zero, to: window).y, bars: bars, banners: banners)
    }

    /// No ancestor hides it.
    @MainActor
    private static func shown(_ view: UIView) -> Bool {
        var next = view.superview
        while let ancestor = next {
            if ancestor.isHidden || ancestor.alpha <= 0.01 { return false }
            next = ancestor.superview
        }
        return true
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

final class TopBannerMarkView: UIView {}

/// Measures ``ToastTopEdge`` for each new toast (`toastID`), once it is laid out, and hands the
/// inset back with the toast's id; the toast shows only once its own inset is in.
struct ToastTopProbe: UIViewRepresentable {
    let toastID: UUID?
    let onMeasure: (UUID, CGFloat) -> Void

    func makeUIView(context: Context) -> ToastTopProbeView {
        let view = ToastTopProbeView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: ToastTopProbeView, context: Context) {
        uiView.onMeasure = onMeasure
        uiView.request(toastID)
    }
}

final class ToastTopProbeView: UIView {
    var onMeasure: ((UUID, CGFloat) -> Void)?
    private var requested: UUID?

    func request(_ id: UUID?) {
        guard id != requested else { return }
        requested = id
        guard id != nil else { return }
        // After this update's layout: the bar and banners are where the person sees them.
        Task { @MainActor [weak self] in self?.report() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { report() }
    }

    private func report() {
        guard let id = requested else { return }
        onMeasure?(id, ToastTopEdge.inset(below: self))
    }
}
#endif

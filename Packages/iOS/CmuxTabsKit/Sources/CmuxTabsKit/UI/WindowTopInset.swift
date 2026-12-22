#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// The strip sits in the navigation bar's row. The iPad tab bar can occupy a separate
    /// row above it, so the window's status bar inset alone is insufficient.
    /// `bottom`: the window's own bottom inset (the home indicator's, never a bar's), as it changes.
    func onToolbarTopInsetChange(metrics: TabsKitTheme.Metrics, _ action: @escaping (CGFloat) -> Void,
                                 bottom: @escaping (CGFloat) -> Void = { _ in }) -> some View {
        background {
            WindowTopInsetProbe(rowCenter: metrics.topBarGap + metrics.control / 2, action: action, bottomAction: bottom)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct WindowTopInsetProbe: UIViewRepresentable {
    let rowCenter: CGFloat
    let action: (CGFloat) -> Void
    var bottomAction: (CGFloat) -> Void = { _ in }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.rowCenter = rowCenter
        view.action = action
        view.bottomAction = bottomAction
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.rowCenter = rowCenter
        view.action = action
        view.bottomAction = bottomAction
        view.report()
    }

    /// The host bar row's top inset before the probe has a window to read: on iPhone the app's
    /// active window scene's key window's status bar inset (0 in landscape), the value
    /// `Probe.report()` reads there; nil on iPad, where the row is measured from the navigation
    /// bar's frame, and with no laid-out window yet.
    @MainActor static func seed() -> CGFloat? {
        seed(idiom: UIDevice.current.userInterfaceIdiom, windowSafeTop: appWindow.map(top))
    }

    /// Where the window's bars begin: under the status bar, and under what the app keeps free above its own
    /// bars (its root's additional inset, 0 but for a bar over the whole app).
    @MainActor static func top(of window: UIWindow) -> CGFloat {
        window.safeAreaInsets.top + (window.rootViewController?.additionalSafeAreaInsets.top ?? 0)
    }

    /// The window's own bottom inset before the probe reads it (`TabsKitTheme.Metrics.ownsBottomEdge`);
    /// nil with no laid-out window yet.
    @MainActor static func seedBottom() -> CGFloat? { appWindow?.safeAreaInsets.bottom }

    /// The app's active window scene's key window, once laid out.
    @MainActor private static var appWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let window = scene?.keyWindow ?? scene?.windows.first, !window.bounds.isEmpty else { return nil }
        return window
    }

    static func seed(idiom: UIUserInterfaceIdiom, windowSafeTop: CGFloat?) -> CGFloat? {
        idiom == .pad ? nil : windowSafeTop
    }

    /// The inline items occupy the first 44 points. On iPadOS 26 and 27 the
    /// 54-point navigation bar includes another 10 below them. Use the same
    /// row even while Select Tabs replaces the native items.
    static func iPadInlineCenter(in bar: CGRect) -> CGFloat {
        bar.minY + min(bar.height, 44) / 2
    }

    final class Probe: UIView {
        var rowCenter: CGFloat = 0
        var action: ((CGFloat) -> Void)?
        var bottomAction: ((CGFloat) -> Void)?
        private var last: CGFloat?
        private var lastBottom: CGFloat?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            guard let window else { return }
            let bottom = window.safeAreaInsets.bottom
            if bottom != lastBottom {
                lastBottom = bottom
                // Never inside SwiftUI's update, as the top below.
                DispatchQueue.main.async { [bottomAction] in bottomAction?(bottom) }
            }
            var top = WindowTopInsetProbe.top(of: window)
            if traitCollection.userInterfaceIdiom == .pad, let bar = enclosingNavigationBar,
               bar.window === window, !bar.isHidden, !bar.bounds.isEmpty {
                let frame = bar.convert(bar.bounds, to: self)
                top = max(0, WindowTopInsetProbe.iPadInlineCenter(in: frame) - rowCenter)
            }
            guard top != last else { return }
            last = top
            // Never inside SwiftUI's update: the value feeds layout state.
            DispatchQueue.main.async { [action] in action?(top) }
        }
    }
}
#endif

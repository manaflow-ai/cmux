#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Calls `action` with the window's own top safe-area inset (the status bar's room), whatever a
    /// navigation bar over this view adds to the safe area SwiftUI reports here. With a host bar
    /// (`TabsKitTheme.Metrics.hostBar`) the kit's top row sits in that bar's row, so it lays out
    /// against the window's top, not the bar's bottom.
    func onWindowTopInsetChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background { WindowTopInsetProbe(action: action).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

struct WindowTopInsetProbe: UIViewRepresentable {
    let action: (CGFloat) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.action = action
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.action = action
        view.report()
    }

    /// The key window's top inset now (the status bar's, or the Dynamic Island's): what the probe
    /// reports a main-queue turn after it is in its window. Nil with no window on screen.
    @MainActor static func keyWindowTop() -> CGFloat? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow?.safeAreaInsets.top
    }

    /// The key window's bottom inset now (the home indicator's): what the safe area's bottom is once a
    /// host's bottom bar has left.
    @MainActor static func keyWindowBottom() -> CGFloat? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow?.safeAreaInsets.bottom
    }

    final class Probe: UIView {
        var action: ((CGFloat) -> Void)?
        private var last: CGFloat?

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
            let top = window.safeAreaInsets.top
            guard top != last else { return }
            last = top
            // Never inside SwiftUI's update: the value feeds layout state.
            DispatchQueue.main.async { [action] in action?(top) }
        }
    }
}
#endif

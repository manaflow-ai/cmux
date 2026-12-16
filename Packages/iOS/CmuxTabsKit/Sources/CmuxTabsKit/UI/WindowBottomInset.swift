#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// The window's own bottom inset (the home indicator's, never a bar's), as it changes.
    func onWindowBottomInsetChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background {
            WindowBottomInsetProbe(action: action).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct WindowBottomInsetProbe: UIViewRepresentable {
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

    /// The window's own bottom inset before the probe reads it (`TabsKitTheme.Metrics.ownsBottomEdge`):
    /// the app's active window scene's key window's; nil with no laid-out window yet.
    @MainActor static func seed() -> CGFloat? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let window = scene?.keyWindow ?? scene?.windows.first, !window.bounds.isEmpty else { return nil }
        return window.safeAreaInsets.bottom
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
            let bottom = window.safeAreaInsets.bottom
            guard bottom != last else { return }
            last = bottom
            // Never inside SwiftUI's update: the value feeds layout state.
            DispatchQueue.main.async { [action] in action?(bottom) }
        }
    }
}
#endif

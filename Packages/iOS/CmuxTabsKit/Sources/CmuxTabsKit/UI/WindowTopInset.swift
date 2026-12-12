#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// The strip sits in the navigation bar's row. The iPad tab bar can occupy a separate
    /// row above it, so the window's status bar inset alone is insufficient.
    func onToolbarTopInsetChange(metrics: TabsKitTheme.Metrics, _ action: @escaping (CGFloat) -> Void) -> some View {
        background {
            WindowTopInsetProbe(rowCenter: metrics.topBarGap + metrics.control / 2, action: action)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct WindowTopInsetProbe: UIViewRepresentable {
    let rowCenter: CGFloat
    let action: (CGFloat) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.rowCenter = rowCenter
        view.action = action
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.rowCenter = rowCenter
        view.action = action
        view.report()
    }

    final class Probe: UIView {
        var rowCenter: CGFloat = 0
        var action: ((CGFloat) -> Void)?
        private var last: CGFloat?
        private var itemOffset: CGFloat?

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

        // On iPad the bar can include extra space below the row of buttons. Its
        // bounds then put a centered chip 5 pt below both the list and detail items.
        // Measure a visible bar button, using only public view types.
        private func itemCenter(in view: UIView, bar: UINavigationBar) -> CGFloat? {
            for child in view.subviews where !child.isHidden && child.alpha > 0 && !child.bounds.isEmpty {
                if child is UIControl {
                    let frame = child.convert(child.bounds, to: bar)
                    if bar.bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) { return frame.midY }
                }
                if let center = itemCenter(in: child, bar: bar) { return center }
            }
            return nil
        }

        func report() {
            guard let window else { return }
            var top = window.safeAreaInsets.top
            if traitCollection.userInterfaceIdiom == .pad, let bar = enclosingNavigationBar,
               bar.window === window, !bar.isHidden, !bar.bounds.isEmpty {
                // Select Tabs temporarily removes both items. Keep their alignment
                // while its own controls occupy the row, including across rotation.
                if let center = itemCenter(in: bar, bar: bar) {
                    itemOffset = center - bar.bounds.midY
                }
                let middle = bar.convert(bar.bounds, to: self).midY
                top = max(0, middle + (itemOffset ?? 0) - rowCenter)
            }
            guard top != last else { return }
            last = top
            // Never inside SwiftUI's update: the value feeds layout state.
            DispatchQueue.main.async { [action] in action?(top) }
        }
    }
}
#endif

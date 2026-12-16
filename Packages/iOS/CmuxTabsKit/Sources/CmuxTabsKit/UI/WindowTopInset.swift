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

    /// The inline items occupy the first 44 points. On iPadOS 26 and 27 the
    /// 54-point navigation bar includes another 10 below them. Use the same
    /// row even while Select Tabs replaces the native items.
    static func iPadInlineCenter(in bar: CGRect) -> CGFloat {
        bar.minY + min(bar.height, 44) / 2
    }

    final class Probe: UIView {
        var rowCenter: CGFloat = 0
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
            var top = window.safeAreaInsets.top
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

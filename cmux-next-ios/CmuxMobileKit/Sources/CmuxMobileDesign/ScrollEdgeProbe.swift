#if os(iOS) && DEBUG
import SwiftUI
import UIKit

/// DEBUG, `-cmux-scroll-edge-probe`: what UIKit draws for the scroll edge effects on screen, as an
/// invisible element `scroll.edge.probe` whose accessibility value UI tests read
/// (TopScrollEdgeAuditUITests, NewMessageScrollEdgeUITests). Not `EdgeSwipeProbe`
/// (`-cmux-edge-probe`, `edge.probe`), which reads a page's back swipe.
///
/// One line per item, `;`-separated fields, every frame in window points:
/// - `scroll`: each visible scroll view taller than 80 pt: its class, frame, offset, top inset,
///   content height, bottom inset, its top edge effect (`edge=`: `hidden`/`shown`, style) and its
///   bottom one (`bottom-edge=`);
/// - `container`: each `UIScrollEdgeElementContainerInteraction`: its edge, the view it sits on
///   (frame, subview count) and the scroll view it serves (index into the `scroll` lines, or `-`);
/// - `effect`: each view UIKit made for an edge effect (a class whose name has "Pocket" or
///   "EdgeEffect"), with its frame and alpha;
/// - `bar`: each navigation bar or toolbar on screen.
///
/// A tap on it hides every top and bottom edge effect on screen; the next tap shows them again.
@available(iOS 26, *)
public final class ScrollEdgeProbe: UIView {
    public static let enabled = CommandLine.arguments.contains("-cmux-scroll-edge-probe")

    static func install(in window: UIWindow?) {
        guard enabled, let window, !window.subviews.contains(where: { $0 is ScrollEdgeProbe }) else { return }
        // Halfway down, off the screen's edge (where the system defers touches for its own gestures).
        let probe = ScrollEdgeProbe(frame: CGRect(x: 60, y: window.bounds.midY, width: 4, height: 4))
        probe.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin]
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "scroll.edge.probe"
        probe.accessibilityLabel = "Scroll edge probe"
        probe.accessibilityTraits = .button
        probe.addGestureRecognizer(UITapGestureRecognizer(target: probe, action: #selector(toggle)))
        window.addSubview(probe)
    }

    override public var accessibilityValue: String? {
        get {
            // Over a sheet presented since (its container is a later subview of the window), so a tap
            // still reaches the probe and not the sheet's dimming view.
            superview?.bringSubviewToFront(self)
            let shown = Self.hidden.allObjects.isEmpty && Self.hiddenBottom.allObjects.isEmpty && Self.masked.allObjects.isEmpty
            return window.map { "edges=\(shown ? "shown" : "hidden")\n" + Self.report($0) } ?? ""
        }
        set {}
    }

    private static let hidden = NSHashTable<UIScrollView>.weakObjects()
    private static let hiddenBottom = NSHashTable<UIScrollView>.weakObjects()
    private static let masked = NSHashTable<UIView>.weakObjects()

    /// A tap hides every top and bottom edge effect on screen; the next shows them again. A UI test
    /// takes a frame without the edges at the same scroll place this way. Each scroll view's top and
    /// bottom edges are hidden, and each edge effect view on screen is masked out too: SwiftUI sets
    /// its lists' edges again on its next update.
    @objc private func toggle() {
        guard Self.hidden.allObjects.isEmpty, Self.hiddenBottom.allObjects.isEmpty, Self.masked.allObjects.isEmpty else {
            for scroll in Self.hidden.allObjects { scroll.topEdgeEffect.isHidden = false }
            for scroll in Self.hiddenBottom.allObjects { scroll.bottomEdgeEffect.isHidden = false }
            for view in Self.masked.allObjects { view.layer.mask = nil }
            Self.hidden.removeAllObjects()
            Self.hiddenBottom.removeAllObjects()
            Self.masked.removeAllObjects()
            return
        }
        guard let window else { return }
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView {
                if !scroll.topEdgeEffect.isHidden {
                    scroll.topEdgeEffect.isHidden = true
                    Self.hidden.add(scroll)
                }
                if !scroll.bottomEdgeEffect.isHidden {
                    scroll.bottomEdgeEffect.isHidden = true
                    Self.hiddenBottom.add(scroll)
                }
            }
            if NSStringFromClass(type(of: view)) == "UIKit.ScrollEdgeEffectView" {
                view.layer.mask = CALayer()
                Self.masked.add(view)
            }
            view.subviews.forEach(walk)
        }
        walk(window)
    }

    static func report(_ window: UIWindow) -> String {
        var scrolls: [UIScrollView] = []
        var lines: [String] = []
        func rect(_ r: CGRect) -> String { String(format: "%.1f,%.1f,%.1f,%.1f", r.minX, r.minY, r.width, r.height) }
        func isEffect(_ name: String) -> Bool {
            name.range(of: "Pocket", options: .caseInsensitive) != nil || name.range(of: "EdgeEffect", options: .caseInsensitive) != nil
        }
        func walk(_ view: UIView) {
            guard !(view is ScrollEdgeProbe) else { return }
            let frame = view.convert(view.bounds, to: window)
            let name = NSStringFromClass(type(of: view))
            if isEffect(name) {
                lines.append("effect;\(name);\(rect(frame));alpha=\(String(format: "%.2f", view.alpha));hidden=\(view.isHidden)")
            }
            // Layers UIKit adds for an effect without a view of their own.
            for layer in view.layer.sublayers ?? [] where layer.delegate == nil && isEffect(NSStringFromClass(type(of: layer))) {
                lines.append("effect-layer;\(NSStringFromClass(type(of: layer)));\(rect(view.layer.convert(layer.frame, to: window.layer)));opacity=\(String(format: "%.2f", layer.opacity))")
            }
            guard !view.isHidden, view.alpha >= 0.01 else { return }
            if let scroll = view as? UIScrollView, frame.height > 80, frame.intersects(window.bounds) {
                scrolls.append(scroll)
                func state(_ edge: UIScrollEdgeEffect) -> String {
                    "\(edge.isHidden ? "hidden" : "shown"),\(edge.style == .hard ? "hard" : edge.style == .soft ? "soft" : "automatic")"
                }
                lines.append("scroll \(scrolls.count - 1);\(name);\(rect(frame));y=\(Int(scroll.contentOffset.y));top=\(Int(scroll.adjustedContentInset.top));"
                    + "h=\(Int(scroll.contentSize.height));bottom=\(Int(scroll.adjustedContentInset.bottom));"
                    + "edge=\(state(scroll.topEdgeEffect));bottom-edge=\(state(scroll.bottomEdgeEffect))")
            }
            if view is UINavigationBar || view is UIToolbar {
                lines.append("bar;\(name);\(rect(frame))")
            }
            for interaction in view.interactions {
                guard let container = interaction as? UIScrollEdgeElementContainerInteraction else { continue }
                lines.append("container;\(container.edge == .top ? "top" : container.edge == .bottom ? "bottom" : "other");\(name);\(rect(frame));"
                    + "subviews=\(view.subviews.count);scroll=@\(container.scrollView.map { ObjectIdentifier($0).hashValue } ?? 0)")
            }
            for subview in view.subviews { walk(subview) }
        }
        walk(window)
        // Containers name their scroll view by index, once every scroll view is listed.
        let ids = Dictionary(scrolls.enumerated().map { (ObjectIdentifier($0.element).hashValue, $0.offset) }, uniquingKeysWith: { a, _ in a })
        return lines.map { line in
            guard let at = line.range(of: "scroll=@") else { return line }
            let id = Int(line[at.upperBound...]) ?? 0
            return line[..<at.lowerBound] + "scroll=" + (id == 0 ? "none" : ids[id].map(String.init) ?? "offscreen")
        }
        .joined(separator: "\n")
    }
}

/// Installs ``ScrollEdgeProbe`` in the window that shows it (a `.background` of the root view).
@available(iOS 26, *)
public struct ScrollEdgeProbeAnchor: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> Anchor { Anchor() }
    public func updateUIView(_ uiView: Anchor, context: Context) {}

    public final class Anchor: UIView {
        override public func didMoveToWindow() {
            super.didMoveToWindow()
            ScrollEdgeProbe.install(in: window)
        }
    }
}
#endif

#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextWakeups
import QuartzCore

/// Candidate signal (c) of a shown page's first frame (debug marks): the first change of the Chromium page view's layer
/// tree after the show, read at each display frame of the app with public AppKit and Core Animation reads only (each
/// layer's class, contents object, bounds size, hidden state and opacity, through its sublayers). Marks
/// `page_layers_changed_after_show` at the first frame whose tree differs from the tree at the show, and stops then or
/// after 1.5 s. It cannot see whether the window server shows that change yet, nor a native cover over the page.
@MainActor final class PageLayerChangeWatch: NSObject {
    private weak var view: NSView?
    private let start = ProcessInfo.processInfo.systemUptime
    private var shown: [String]
    private var link: CADisplayLink?

    private init(view: NSView) {
        self.view = view
        shown = Self.tree(of: view.layer)
    }

    /// Watches `view` (a Chromium page's content view, told visible now) until its layer tree changes or 1.5 s pass.
    /// The display link keeps the watch alive until it stops.
    static func start(on view: NSView) {
        let watch = PageLayerChangeWatch(view: view)
        let link = view.displayLink(target: watch, selector: #selector(tick(_:)))
        watch.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let view, ProcessInfo.processInfo.systemUptime - start < 1.5 else { return stop() }
        guard Self.tree(of: view.layer) != shown else { return }
        ChatOpenTrace.shared.mark(.pageLayersChangedAfterShow)
        stop()
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    /// One line per layer, depth first: its class, contents object, bounds size, hidden state and opacity.
    private static func tree(of root: CALayer?) -> [String] {
        guard let root else { return [] }
        var lines: [String] = []
        var stack: [(CALayer, Int)] = [(root, 0)]
        while let (layer, depth) = stack.popLast() {
            let contents = layer.contents.map { "\(ObjectIdentifier($0 as AnyObject).hashValue)" } ?? "none"
            lines.append("\(depth) \(type(of: layer)) \(contents) \(layer.bounds.size) \(layer.isHidden) \(layer.opacity)")
            for sublayer in (layer.sublayers ?? []).reversed() { stack.append((sublayer, depth + 1)) }
        }
        return lines
    }
}
#endif

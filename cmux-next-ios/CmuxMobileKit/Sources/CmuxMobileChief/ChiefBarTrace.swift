#if DEBUG && canImport(UIKit)
import QuartzCore
import UIKit

/// A UI test's look at the navigation bar through a push or pop on the Chief tab (DEBUG, with
/// `-cmux-mobile-bar-trace`): each frame, which page's item the bar shows, and when the Chief
/// root's views compute their bodies. The lines go in a 1 pt element's value
/// (`chief.debug.barTrace`), which the test attaches; a fleet run keeps no app log.
@MainActor
enum ChiefBarTrace {
    static let enabled = CommandLine.arguments.contains("-cmux-mobile-bar-trace")
    private static var lines: [String] = []
    private static let start = CACurrentMediaTime()
    private static var probe: UIView?
    private static var watcher: Watcher?

    static func mark(_ event: String) {
        guard enabled else { return }
        lines.append(String(format: "%.3f ", CACurrentMediaTime() - start) + event)
        if lines.count > 600 { lines.removeFirst(lines.count - 600) }
        probe?.accessibilityValue = lines.suffix(160).joined(separator: "\n")
    }

    /// Watches `navigation`'s bar every frame for a while: a push or pop just began.
    static func watch(_ navigation: UINavigationController, _ why: String) {
        guard enabled else { return }
        if probe == nil, let window = navigation.view.window {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = true
            view.accessibilityIdentifier = "chief.debug.barTrace"
            view.accessibilityLabel = "Bar trace"
            window.addSubview(view)
            probe = view
        }
        mark("watch \(why)")
        watcher?.stop()
        watcher = Watcher(navigation)
    }

    @MainActor
    private final class Watcher: NSObject {
        weak var navigation: UINavigationController?
        var link: CADisplayLink?
        var last = ""
        let until = CACurrentMediaTime() + 3

        init(_ navigation: UINavigationController) {
            self.navigation = navigation
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
            tick()
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        /// A short name for an object, the same while it is the same object.
        private func id(_ object: AnyObject?) -> String {
            guard let object else { return "-" }
            return String(UInt(bitPattern: ObjectIdentifier(object).hashValue) & 0xFFFF, radix: 16)
        }

        private func ids(_ items: [UIBarButtonItem]?) -> String {
            guard let items else { return "nil" }
            return "[" + items.map { id($0) + ($0.customView != nil ? "c" : "") }.joined(separator: ",") + "]"
        }

        @objc func tick() {
            guard let navigation, CACurrentMediaTime() < until else {
                stop()
                return
            }
            let bar = navigation.navigationBar
            let pages = navigation.viewControllers
            func page(of item: UINavigationItem?) -> String {
                guard let item else { return "nil" }
                return pages.firstIndex { $0.navigationItem === item }.map { "p\($0)" } ?? "other"
            }
            let top = bar.topItem
            let coordinator = navigation.transitionCoordinator
            let state = "hidden=\(navigation.isNavigationBarHidden) pages=\(pages.count) top=\(page(of: navigation.topViewController?.navigationItem)) "
                + "barItems=\(bar.items?.map { page(of: $0) }.joined(separator: ",") ?? "-") barTop=\(page(of: top)) "
                + "L=\(ids(top?.leftBarButtonItems)) R=\(ids(top?.rightBarButtonItems)) T=\(id(top?.titleView)) "
                + "rootL=\(ids(pages.first?.navigationItem.leftBarButtonItems)) rootR=\(ids(pages.first?.navigationItem.rightBarButtonItems)) "
                + "back=\(top?.hidesBackButton == true ? "hidden" : "shown") "
                + (coordinator.map { "tx \(Int($0.percentComplete * 100))% interactive=\($0.isInteractive) cancelled=\($0.isCancelled)" } ?? "idle")
            guard state != last else { return }
            last = state
            ChiefBarTrace.mark(state)
        }
    }
}
#endif

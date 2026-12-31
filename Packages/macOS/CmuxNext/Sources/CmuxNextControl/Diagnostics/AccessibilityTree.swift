#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxNextSettings

/// `debug.ax_tree` (DEBUG and bench builds): one window's accessibility tree, read in process through
/// `NSAccessibilityProtocol`, so an agent driving the app over its socket (`cmux app inner ax`) reads what a
/// person sees with no Accessibility grant: the app asks its own views, never `AXUIElement`, which needs the
/// TCC grant build and CI Macs do not have.
///
/// The walk is hint mode's (`WindowHintTargets.collect`): hidden and alpha-0 views are skipped, and so are
/// `WKWebView`s and Chromium's views, whose trees live in another process (read a page with
/// `debug.window_snapshot`).
///
/// Params: `window`: a window number (`debug.window_list`), default the key, else main, else first visible
/// window; `text`: keep only nodes whose role or text contains it (case-insensitive); `limit`: the most
/// elements walked (default 4000).
///
/// Reply: `window`, `nodes`: [{depth, role, subrole?, text, x, y, w, h, enabled?, focused?}] in reading
/// order, with `x`,`y` the top-left corner in the window-local top-left points `debug.mouse` takes (a node's
/// center clicks it), and `truncated` when `limit` stopped the walk.
public struct AccessibilityTree {
    public init() {}
    public static let defaultLimit = 4000
    private static let remoteViewNames = ["WKWebView", "CEF", "Chromium", "RenderWidgetHost"]

    public struct Node: Equatable, Sendable {
        public var depth: Int
        public var role: String
        public var subrole: String?
        public var text: String
        /// Window-local, top-left origin, in points.
        public var rect: CGRect
        public var enabled: Bool?
        public var focused: Bool?
    }

    static var method: ControlMethod {
        .mainActor("debug.ax_tree") { call in .value(reply(call.params)) }
    }

    @MainActor
    static func reply(_ params: [String: JSONValue]) -> JSONValue {
        guard let window = window(params), let content = window.contentView else {
            return .object(["error": .string("no such window")])
        }
        let walked = walk(content, in: window, limit: max(1, params["limit"]?.intValue ?? defaultLimit))
        var nodes = walked.nodes
        if let filter = params["text"]?.stringValue?.lowercased(), !filter.isEmpty {
            nodes = nodes.filter { $0.role.lowercased().contains(filter) || $0.text.lowercased().contains(filter) }
        }
        return .object([
            "window": JSONValue(window.windowNumber),
            "nodes": .array(nodes.map(json)),
            "truncated": .bool(walked.truncated),
        ])
    }

    @MainActor
    static func window(_ params: [String: JSONValue]) -> NSWindow? {
        if let id = params["window"]?.intValue ?? params["window"]?.stringValue.flatMap({ Int($0) }) {
            return NSApp.windows.first { $0.windowNumber == id }
        }
        return NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first { $0.isVisible }
    }

    /// Depth-first in reading order from `root`, at most `limit` elements visited.
    @MainActor
    public static func walk(_ root: NSView, in window: NSWindow, limit: Int) -> (nodes: [Node], truncated: Bool) {
        var nodes: [Node] = []
        var stack: [(Any, Int)] = [(root, 0)]
        var visited = 0
        while let item = stack.popLast() {
            guard visited < limit else { return (nodes, true) }
            visited += 1
            let (next, depth) = item
            if let view = next as? NSView {
                guard !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0.01 else { continue }
                // main-actor-ok(NSView): the class name says a web or Chromium view, whose tree is its page process's.
                let name = NSStringFromClass(type(of: view))
                guard !remoteViewNames.contains(where: name.contains) else { continue }
            }
            guard let element = next as? any NSAccessibilityProtocol, !element.isAccessibilityHidden() else { continue }
            var childDepth = depth
            if element.isAccessibilityElement(), let role = element.accessibilityRole() {
                nodes.append(Node(depth: depth, role: role.rawValue, subrole: element.accessibilitySubrole()?.rawValue,
                                  text: text(of: element),
                                  rect: topLeft(window.convertFromScreen(element.accessibilityFrame()), in: window),
                                  enabled: (element as? NSControl)?.isEnabled,
                                  focused: element.isAccessibilityFocused() ? true : nil))
                childDepth += 1
            }
            // Reversed, so the stack pops them in reading order.
            stack.append(contentsOf: (element.accessibilityChildren() ?? []).reversed().map { ($0, childDepth) })
        }
        return (nodes, false)
    }

    /// A window-base rect (bottom-left origin) as its top-left corner and size, measured from the top of the
    /// content as `debug.mouse` measures (`InputJournal.topLeftPoint`).
    @MainActor
    static func topLeft(_ rect: CGRect, in window: NSWindow) -> CGRect {
        let height = window.contentView?.bounds.height ?? window.frame.height
        return CGRect(x: rect.minX.rounded(), y: (height - rect.maxY).rounded(), width: rect.width.rounded(),
                      height: rect.height.rounded())
    }

    @MainActor
    private static func text(of element: any NSAccessibilityProtocol) -> String {
        for text in [element.accessibilityTitle(), element.accessibilityLabel(), element.accessibilityValue() as? String] {
            if let text, !text.isEmpty { return text }
        }
        return ""
    }

    private static func json(_ node: Node) -> JSONValue {
        var object: [String: JSONValue] = [
            "depth": JSONValue(node.depth), "role": .string(node.role), "text": .string(node.text),
            "x": .number(node.rect.minX), "y": .number(node.rect.minY),
            "w": .number(node.rect.width), "h": .number(node.rect.height),
        ]
        if let subrole = node.subrole { object["subrole"] = .string(subrole) }
        if let enabled = node.enabled { object["enabled"] = .bool(enabled) }
        if let focused = node.focused { object["focused"] = .bool(focused) }
        return .object(object)
    }
}
#endif

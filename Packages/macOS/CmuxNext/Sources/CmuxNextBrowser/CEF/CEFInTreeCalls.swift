import AppKit
import CmuxNextDesign

/// The fork's in-tree page calls (fork API 36, `include/cef_cmux.h` "In-tree pages"), resolved as optional shim
/// symbols: nil on an older engine, where the mode stays inert (``InTreePages/engineResolved(_:)``). Every name the
/// app uses lives here, so a rename touches one place.
struct CEFInTreeCalls {
    /// The shim's symbol names.
    nonisolated enum Symbol {
        static let setInTreeHosting = "cmux_shim_browser_set_in_tree_hosting"
        static let contentView = "cmux_shim_browser_in_tree_content_view"
        static let widgetDrawing = "cmux_shim_browser_in_tree_widget_drawing"
        static let drawNow = "cmux_shim_browser_in_tree_draw_now"
    }

    /// The first fork API with the in-tree calls.
    nonisolated static let forkAPI: Int32 = 36
    /// The first fork API with ``drawNow``.
    nonisolated static let drawNowForkAPI: Int32 = 37

    /// Puts the page into `container` (its `WebContentsViewCocoa` as the container's bottom subview) and returns the
    /// page's view; nil when the fork refused. A nil container ends it.
    let setInTreeHosting: (_ browser: Int32, _ container: NSView?) -> NSView?
    /// The current main-frame `RenderWidgetHostViewCocoa`; it changes with the renderer, so it is read each time.
    let contentView: (_ browser: Int32) -> NSView?
    /// 0: the headless widget's compositor is stopped; 1: it still draws; -1: not in tree.
    let widgetDrawing: (_ browser: Int32) -> Int32
    /// The window resize fence (``CEFLayerHosting/Fork/resizeFence``), nil when the engine lacks it.
    let resizeFence: ((_ browser: Int32, _ port: mach_port_t, _ timeoutMs: Int32,
                       _ done: @escaping @MainActor (Bool) -> Void) -> Bool)?
    /// Fork API 37 (``drawNowForkAPI``, `cmux_browser_in_tree_draw_now`): after a layout gave the page a new size, its
    /// compositor's frame at that size starts now instead of at its next BeginFrame. 1 it began one, 0 it declined (a
    /// frame still unacked, nothing to commit), -1 not in tree. It never waits. Nil on an older engine.
    let drawNow: ((_ browser: Int32) -> Int32)?

    init(setInTreeHosting: @escaping (_ browser: Int32, _ container: NSView?) -> NSView?,
         contentView: @escaping (_ browser: Int32) -> NSView?,
         widgetDrawing: @escaping (_ browser: Int32) -> Int32 = { _ in 0 },
         resizeFence: ((_ browser: Int32, _ port: mach_port_t, _ timeoutMs: Int32,
                        _ done: @escaping @MainActor (Bool) -> Void) -> Bool)? = nil,
         drawNow: ((_ browser: Int32) -> Int32)? = nil) {
        self.setInTreeHosting = setInTreeHosting
        self.contentView = contentView
        self.widgetDrawing = widgetDrawing
        self.resizeFence = resizeFence
        self.drawNow = drawNow
    }

    /// The shim's calls; nil without a shim, below fork API 36, or when a symbol is missing.
    init?(shim: CEFShimLibrary?, apiVersion: Int32) {
        guard Self.support(shim: shim, apiVersion: apiVersion) == .supported, let shim,
              let set = shim.browserSetInTreeHosting, let view = shim.browserInTreeContentView else { return nil }
        let drawing = shim.browserInTreeWidgetDrawing
        setInTreeHosting = { browser, container in
            set(browser, container.map { Unmanaged.passUnretained($0).toOpaque() })
                .map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() }
        }
        contentView = { browser in view(browser).map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() } }
        widgetDrawing = { browser in drawing?(browser) ?? -1 }
        resizeFence = CEFLayerHosting.Fork(shim: shim, apiVersion: apiVersion)?.resizeFence
        drawNow = apiVersion >= Self.drawNowForkAPI ? shim.browserInTreeDrawNow.map { call in { call($0) } } : nil
    }

    /// Whether an engine can host pages in the tree, and why not.
    static func support(shim: CEFShimLibrary?, apiVersion: Int32) -> InTreePages.Engine {
        guard let shim else { return .unsupported("no engine") }
        guard apiVersion >= forkAPI else { return .unsupported("fork API \(apiVersion) < \(forkAPI)") }
        guard shim.browserSetInTreeHosting != nil, shim.browserInTreeContentView != nil else {
            return .unsupported("shim lacks \(Symbol.setInTreeHosting)")
        }
        return .supported
    }
}

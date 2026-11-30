#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's extension-scene scene (Prototypes/UiLayerHost `cmux-ui-apps --shoot DIR --scene
/// apps-scene`, goal auto-ui-preview-under-60s). It renders one fixed scene tree through ``AppSceneHostingView``, the
/// native renderer every extension widget, panel and status item draws with: a panel holding text, rows with icons and
/// badges, a progress bar, a toggle, a button, a divider and an empty state. A push to CmuxNextApps (a node view, the
/// style, the row metrics, the strings) gets a before and after without the app or a running extension.
@MainActor
public struct AppsUiScene {
    public init() {}

    /// The scene's ops, as an extension's runtime would send them.
    static let ops: AppJSON = [
        ["op": "create", "id": "title", "type": "Text", "props": ["text": "Deploys", "font": "headline"]],
        ["op": "create", "id": "r1", "type": "Row",
         "props": ["title": "web", "subtitle": "main @ 3f2a91c, 2 min ago", "symbol": "checkmark.circle.fill",
                   "badge": "live"]],
        ["op": "create", "id": "r2", "type": "Row",
         "props": ["title": "api", "subtitle": "rolling out, 7 of 12 hosts", "symbol": "arrow.triangle.2.circlepath"]],
        ["op": "create", "id": "p", "type": "ProgressView", "props": ["value": 0.58]],
        ["op": "create", "id": "r3", "type": "Row",
         "props": ["title": "worker", "subtitle": "health check failed", "symbol": "exclamationmark.triangle.fill"]],
        ["op": "create", "id": "b1", "type": "Badge", "props": ["text": "1 failing", "tone": "danger"]],
        ["op": "create", "id": "d", "type": "Divider", "props": [:]],
        ["op": "create", "id": "t", "type": "Toggle", "props": ["label": "Notify on failure", "value": true]],
        ["op": "create", "id": "btn", "type": "Button", "props": ["title": "Open dashboard"]],
        ["op": "create", "id": "stack", "type": "VStack", "props": ["spacing": 8]],
        ["op": "children", "id": "stack", "children": ["title", "r1", "r2", "p", "r3", "b1", "d", "t", "btn"]],
        ["op": "create", "id": "panel", "type": "Panel", "props": ["title": "Status"]],
        ["op": "create", "id": "empty", "type": "EmptyState",
         "props": ["title": "No incidents", "message": "Nothing has paged in 24 hours.", "symbol": "moon.zzz"]],
        ["op": "children", "id": "panel", "children": ["stack", "empty"]],
        ["op": "root", "id": "panel"],
    ]

    /// Opens the scene's window and returns what the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let model = AppSceneModel()
        model.apply(AppSceneOp.batch(ops))
        let host = AppSceneHostingView(model: model, bundleDirectory: nil)
        host.fillsBounds = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Extension scene"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return [model, window]
    }
}
#endif

public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Turns an engine's context menu model into an `NSMenu` and shows it, as
/// Chrome 156 on macOS shows its page menu: Chrome's rows in Chrome's order
/// with Chrome's titles, separators and enabled states and no icons (lane R
/// `C-page.png`, `C-link.png`, `C-image.png`, `C-selection.png`), then the
/// host's own rows, then the rows macOS adds to a context menu (Services,
/// Writing Tools).
public final class BrowserContextMenuBuilder {
    /// The process-wide presenter used by default browser hosts and diagnostics.
    public static let shared = BrowserContextMenuBuilder()

    /// Creates a presenter whose open menu can be inspected by its host.
    public init() {}

    /// The page menu while it is open (diagnostics: `debug.menu`).
    public private(set) weak var presentedMenu: NSMenu?

    /// Row images by icon: an extension's files are read once, not on every
    /// right-click.
    private let images = BrowserContextMenuImages()

    /// Menu items for `request.items`; choosing one completes the request
    /// with its id.
    public func items(for request: BrowserContextMenuRequest) -> [NSMenuItem] {
        var hits: [NSMenuItem] = []
        return items(for: request, hits: &hits)
    }

    /// Menu items for `request.items`. A row with a ``BrowserContextMenuItem/replacement``
    /// takes the host's row for that action out of `hits` (its catalog action runs) and shows
    /// it as Chrome's row: Chrome's title (``BrowserContextMenuItem/keepsCmuxTitle`` aside),
    /// enabled state and no icon. Without that host row, Chromium's command runs.
    private func items(for request: BrowserContextMenuRequest, hits: inout [NSMenuItem]) -> [NSMenuItem] {
        request.items.map { model in
            guard let action = model.replacement,
                  let index = hits.firstIndex(where: { $0.identifier?.rawValue == Self.actionIdentifier(action) }) else {
                return item(for: model, request: request)
            }
            let row = hits.remove(at: index)
            if !BrowserContextMenuItem.keepsCmuxTitle.contains(action) { row.title = model.title }
            row.image = nil
            row.isEnabled = row.isEnabled && model.isEnabled
            return row
        }
    }

    /// The identifier the action registry gives the menu row of a catalog action.
    static func actionIdentifier(_ action: String) -> String { "cmux.action.\(action)" }

    /// Shows the engine's items, then `leading` (the host's link, image and selection rows that
    /// no Chrome row stands for: a row whose action a Chrome row runs shows in that Chrome row's
    /// place) and `extra`, at the request's location in
    /// `view` (the tab's content view) on the next run-loop turn, and
    /// returns at once: the engine asks from inside its own work (a CEF
    /// pump pass), and a menu's tracking loop there would stop all of
    /// Chromium while the menu is open. The request completes when the menu
    /// closes (nil when nothing was chosen).
    public func present(_ request: BrowserContextMenuRequest, in view: NSView, leading: [NSMenuItem] = [], extra: [NSMenuItem] = []) {
        // The engine shows its own menu (WebKit): the rows go into it.
        if let insert = request.insertLeading { return insert(leading) }
        // A background tab's view is in no window; AppKit cannot anchor a
        // menu there (it raises). Dismiss the request instead.
        guard view.window != nil else { return request.complete(nil) }
        MainRunLoopBlock.perform { [weak view] in
            guard let view, view.window != nil else { return request.complete(nil) }
            self.show(request, in: view, leading: leading, extra: extra)
        }
    }

    private func show(_ request: BrowserContextMenuRequest, in view: NSView, leading: [NSMenuItem], extra: [NSMenuItem]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var hits = leading
        for item in items(for: request, hits: &hits) { menu.addItem(item) }
        // The host's rows no Chrome row stands for go after Chrome's rows, never between them.
        for group in [Self.withoutStraySeparators(hits), extra] where group.contains(where: { !$0.isSeparatorItem }) {
            if menu.numberOfItems > 0, menu.items.last?.isSeparatorItem == false, group.first?.isSeparatorItem == false {
                menu.addItem(.separator())
            }
            for item in group { menu.addItem(item) }
        }
        let point = view.isFlipped ? request.location : CGPoint(x: request.location.x, y: view.bounds.height - request.location.y)
        // A standard macOS menu in the tab's light or dark look, as every cmux right-click menu is.
        menu.themeRows(in: view.themeScope.fullStrength)
        // Chrome's page menu is AppKit's context menu: macOS adds its own rows to it (Services, Summarize, Show Writing
        // Tools on Chrome 156, lane R `C-link.png`). cmux's other right-click menus keep them off (`themeRows`).
        menu.allowsContextMenuPlugIns = true
        if #available(macOS 15.2, *) { menu.automaticallyInsertsWritingToolsItems = true }
        presentedMenu = menu
        menu.popUpAtPointer(point, in: view)
        presentedMenu = nil
        // A chosen engine row completed the request with its id inside popUp; this then ends a
        // dismissed menu (or one where a host item ran).
        menu.afterThemedRowRuns { request.complete(nil) }
    }

    private func item(for model: BrowserContextMenuItem, request: BrowserContextMenuRequest) -> NSMenuItem {
        if model.kind == .separator { return .separator() }
        let item = NSMenuItem(title: model.title, action: nil, keyEquivalent: "")
        item.isEnabled = model.isEnabled
        if let icon = model.icon { item.image = images.image(for: icon) }
        item.state = (model.kind == .check || model.kind == .radio) && model.isChecked ? .on : .off
        if model.kind == .submenu {
            let submenu = NSMenu(title: model.title)
            submenu.autoenablesItems = false
            for child in model.children { submenu.addItem(self.item(for: child, request: request)) }
            item.submenu = submenu
        } else {
            let target = ClosureMenuTarget { [weak request] in request?.complete(model.id) }
            item.target = target
            item.action = #selector(ClosureMenuTarget.run)
            item.representedObject = target
        }
        return item
    }
}

extension BrowserContextMenuBuilder {
    /// Pure: `items` with no leading, trailing or doubled separator.
    static func withoutStraySeparators(_ items: [NSMenuItem]) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        for item in items {
            if item.isSeparatorItem, result.last?.isSeparatorItem ?? true { continue }
            result.append(item)
        }
        if result.last?.isSeparatorItem == true { result.removeLast() }
        return result
    }
}

/// Keeps a closure alive as a menu item's target (`representedObject`).
final class ClosureMenuTarget: NSObject {
    private let body: () -> Void

    init(_ body: @escaping () -> Void) {
        self.body = body
    }

    @objc func run() { body() }
}

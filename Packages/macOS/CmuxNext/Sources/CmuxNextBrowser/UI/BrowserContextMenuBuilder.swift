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
        var host = HostRows(leading: nil)
        return items(for: request, host: &host)
    }

    /// Menu items for `request.items`. A row with a ``BrowserContextMenuItem/replacement``
    /// takes the host's row for that action out of `host` (its catalog action runs) and shows
    /// it as Chrome's row: Chrome's title (``BrowserContextMenuItem/keepsCmuxTitle`` aside),
    /// enabled state, no icon and no key equivalent (Chrome's page menu shows none). A host
    /// that gave rows but none for that action (the person hid it, an administrator turned it
    /// off) loses Chrome's link, image or selection row too, as before; with no host rows at
    /// all, Chromium runs it.
    private func items(for request: BrowserContextMenuRequest, host: inout HostRows) -> [NSMenuItem] {
        let rows = request.items.compactMap { model -> NSMenuItem? in
            // Rows that would open a Chromium window run only as the host's action, never as Chromium's command.
            if !host.given, BrowserContextMenuItem.opensChromiumWindow(model.id) { return nil }
            guard let action = model.replacement, host.given else { return item(for: model, request: request) }
            guard let row = host.take(Self.actionIdentifier(action)) else {
                // A page row (Print…) stays Chromium's where the host has no page rows (a popup, a sign-in window).
                return BrowserContextMenuItem.runsInChromiumWithoutHostRow.contains(action) ? item(for: model, request: request) : nil
            }
            if !BrowserContextMenuItem.keepsCmuxTitle.contains(action) { row.title = model.title }
            row.image = nil
            row.keyEquivalent = ""
            row.keyEquivalentModifierMask = []
            row.isEnabled = row.isEnabled && model.isEnabled
            return row
        }
        return Self.withoutStraySeparators(rows)
    }

    /// The identifier the action registry gives the menu row of a catalog action.
    static func actionIdentifier(_ action: String) -> String { "cmux.action.\(action)" }

    /// Shows the engine's items, then `leading` (the host's link, image and selection rows that
    /// no Chrome row stands for: a row whose action a Chrome row runs shows in that Chrome row's
    /// place) and `extra` (the host's page rows; Print… runs behind Chrome's), at the request's
    /// location in `view` (the tab's content view) on the next run-loop turn, and
    /// returns at once: the engine asks from inside its own work (a CEF
    /// pump pass), and a menu's tracking loop there would stop all of
    /// Chromium while the menu is open. The request completes when the menu
    /// closes (nil when nothing was chosen). `leading` nil: the host has no rows of its own,
    /// and Chromium runs every row.
    public func present(_ request: BrowserContextMenuRequest, in view: NSView, leading: [NSMenuItem]? = nil, extra: [NSMenuItem] = []) {
        // The engine shows its own menu (WebKit): the rows go into it.
        if let insert = request.insertLeading { return insert(leading ?? []) }
        // A background tab's view is in no window; AppKit cannot anchor a
        // menu there (it raises). Dismiss the request instead.
        guard view.window != nil else { return request.complete(nil) }
        MainRunLoopBlock.perform { [weak view] in
            guard let view, view.window != nil else { return request.complete(nil) }
            self.show(request, in: view, leading: leading, extra: extra)
        }
    }

    private func show(_ request: BrowserContextMenuRequest, in view: NSView, leading: [NSMenuItem]?, extra: [NSMenuItem]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var host = HostRows(leading: leading, extra: extra)
        for item in items(for: request, host: &host) { menu.addItem(item) }
        // The host's rows no Chrome row stands for go after Chrome's rows, never between them.
        for group in [Self.withoutStraySeparators(host.leading), Self.withoutStraySeparators(host.extra)]
            where group.contains(where: { !$0.isSeparatorItem }) {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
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
    /// The host's rows while Chrome's rows take theirs: its leading (link, image, selection) rows and its extra
    /// (page) rows. A row taken for a Chrome row leaves them (from a submenu the person put it in, too); a submenu
    /// it leaves empty goes.
    struct HostRows {
        private(set) var leading: [NSMenuItem]
        private(set) var extra: [NSMenuItem]
        /// False: the host has no rows of its own (Chromium runs every row).
        let given: Bool

        init(leading: [NSMenuItem]?, extra: [NSMenuItem] = []) {
            self.leading = leading ?? []
            self.extra = extra
            given = leading != nil
        }

        /// Takes the row with `identifier`: the leading rows first, then the extra rows, submenus included.
        mutating func take(_ identifier: String) -> NSMenuItem? {
            Self.take(identifier, from: &leading) ?? Self.take(identifier, from: &extra)
        }

        private static func take(_ identifier: String, from rows: inout [NSMenuItem]) -> NSMenuItem? {
            for (index, row) in rows.enumerated() {
                if row.identifier?.rawValue == identifier {
                    rows.remove(at: index)
                    return row
                }
                if let submenu = row.submenu, let found = take(identifier, from: submenu) {
                    if !submenu.items.contains(where: { !$0.isSeparatorItem }) { rows.remove(at: index) }
                    return found
                }
            }
            return nil
        }

        private static func take(_ identifier: String, from menu: NSMenu) -> NSMenuItem? {
            for (index, row) in menu.items.enumerated() {
                if row.identifier?.rawValue == identifier {
                    menu.removeItem(at: index)
                    tidySeparators(in: menu)
                    return row
                }
                if let submenu = row.submenu, let found = take(identifier, from: submenu) {
                    if !submenu.items.contains(where: { !$0.isSeparatorItem }) {
                        menu.removeItem(at: index)
                        tidySeparators(in: menu)
                    }
                    return found
                }
            }
            return nil
        }

        /// `menu` with no leading, trailing or doubled separator once a row left it.
        private static func tidySeparators(in menu: NSMenu) {
            var index = 0
            while index < menu.items.count {
                let previousIsSeparator = index == 0 || menu.items[index - 1].isSeparatorItem
                if menu.items[index].isSeparatorItem, previousIsSeparator { menu.removeItem(at: index) } else { index += 1 }
            }
            if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
        }
    }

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

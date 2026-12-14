public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
import Foundation

/// Data supplied by the host for opening native New Tab omnibar menus (Extensions, Browser Profile, More).
@MainActor
public struct AgentPaneNewTabToolbarMenuContext {
    public var tabKey: String
    public var registry: ActionRegistry
    public var profileMenu: (ThemeScope) -> NSMenu
    public var extensions: () -> [(id: String, name: String)]
    public var showInToolbar: () -> NSMenuItem?
    public var moreMenuExtras: () -> BrowserMoreMenuExtras

    public init(
        tabKey: String,
        registry: ActionRegistry,
        profileMenu: @escaping (ThemeScope) -> NSMenu,
        extensions: @escaping () -> [(id: String, name: String)],
        showInToolbar: @escaping () -> NSMenuItem?,
        moreMenuExtras: @escaping () -> BrowserMoreMenuExtras = { BrowserMoreMenuExtras() }
    ) {
        self.tabKey = tabKey
        self.registry = registry
        self.profileMenu = profileMenu
        self.extensions = extensions
        self.showInToolbar = showInToolbar
        self.moreMenuExtras = moreMenuExtras
    }
}

/// Builds and presents native menus for the New Tab omnibar's trailing buttons (owned per `AgentPaneView`).
@MainActor
final class AgentPaneNewTabToolbarPresenter {
    private var openGlass: (button: AgentPaneNewTabToolbarButton, menu: GlassMenu)?
    private var lastClosed: (button: AgentPaneNewTabToolbarButton, at: TimeInterval)?
    /// Suppressed during explicit `dismiss()` (tab hide / teardown) so `onClose` never pulls focus back.
    private var suppressFocusRestore = false

    private static let browserOnlyMoreActions: Set<ActionID> = [
        "find",
        "findNext",
        "browser.findPrevious",
        "browserPrint",
        "browserDevice",
        "browserScreenshotSection",
        "browserScreenshotPage",
        "browser.copyURL",
        "browser.savePageAs",
        "browser.createQRCode",
        "browser.cast",
        "palette.browserOpenDefault",
        "toggleBrowserDeveloperTools",
        "showBrowserJavaScriptConsole",
        "inspectBrowserElement",
        "toggleBrowserFocusMode",
        "browser.openInWebKit",
        "browser.openInChromium",
        "bookmark.addPage",
        "bookmark.addAllTabs",
    ]

    func dismiss() {
        suppressFocusRestore = true
        openGlass?.menu.close()
        openGlass = nil
    }

    /// Closes an already-open menu for `button` (toggle click); returns `true` when `button` itself was closed.
    func closeIfOpen(_ button: AgentPaneNewTabToolbarButton) -> Bool {
        guard let open = openGlass, open.menu.isShown else { return false }
        let same = open.button == button
        open.menu.close()
        openGlass = nil
        return same
    }

    @discardableResult
    func present(
        _ button: AgentPaneNewTabToolbarButton,
        context: AgentPaneNewTabToolbarMenuContext,
        anchor: NSView
    ) -> Bool {
        guard anchor.window != nil else { return false }
        let isNativeControl = anchor is any GlassMenuAnchorControl
        if toggleIfOpen(button, isNativeControl: isNativeControl) { return true }
        switch button {
        case .profile:
            return showGlass(context.profileMenu(anchor.themeScope.fullStrength), for: button, anchor: anchor)
        case .more:
            return showGlass(Self.moreMenu(context: context), for: button, anchor: anchor)
        case .extensions:
            return showGlass(Self.extensionsMenu(context: context), for: button, anchor: anchor)
        }
    }

    private func toggleIfOpen(_ button: AgentPaneNewTabToolbarButton, isNativeControl: Bool) -> Bool {
        if closeIfOpen(button) { return true }
        guard !isNativeControl else { return false }
        // A web button's click fires on mouseup right after GlassMenu's mousedown dismiss; do not immediately reopen.
        if let closed = lastClosed, closed.button == button,
           ProcessInfo.processInfo.systemUptime - closed.at < 0.25 {
            lastClosed = nil
            return true
        }
        return false
    }

    private func showGlass(_ menu: NSMenu, for button: AgentPaneNewTabToolbarButton, anchor: NSView) -> Bool {
        guard let window = anchor.window else { return false }
        let glass = GlassMenu(menu: menu)
        if button == .more { glass.chromeStyle = .browserMore }
        let isNativeControl = anchor is any GlassMenuAnchorControl
        weak var focused = window.firstResponder
        glass.onClose = { [weak self, weak window, weak glass, weak anchor] in
            guard let self else { return }
            if let glass, self.openGlass?.menu === glass {
                self.openGlass = nil
                if !isNativeControl {
                    self.lastClosed = (button, ProcessInfo.processInfo.systemUptime)
                }
            }
            guard self.openGlass == nil, !self.suppressFocusRestore, let window, let focused, window.firstResponder !== focused else { return }
            // Only restore focus when nothing else took it (e.g. Escape/toggle); never steal focus from an outside click or tab switch.
            guard window.firstResponder == nil || window.firstResponder === window || window.firstResponder === anchor else { return }
            if let view = focused as? NSView {
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor, !Self.isParked(view) else { return }
            }
            FocusRoute(.person, "the New Tab More menu closed: back to the page it opened over").moveKeyboard(in: window, to: focused)
        }
        guard glass.show(from: anchor, trailing: true) else { return false }
        suppressFocusRestore = false
        openGlass = (button, glass)
        return true
    }

    private static func isParked(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate is AgentPageDrawnParking { return true }
            current = candidate.superview
        }
        return false
    }

    private static func moreMenu(context: AgentPaneNewTabToolbarMenuContext) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: context.tabKey)
        let footer = context.showInToolbar().map { [$0] } ?? []
        let menu = context.registry.makeBrowserMoreMenu(
            tabKey: context.tabKey,
            buttons: [],
            chromium: true,
            toolsFooter: footer,
            extras: context.moreMenuExtras(),
            zoomRow: { _ in nil }
        )
        pruneBrowserOnlyItems(in: menu, target: target, registry: context.registry)
        return menu
    }

    private static func pruneBrowserOnlyItems(in menu: NSMenu, target: ActionTargetRef, registry: ActionRegistry) {
        for index in stride(from: menu.items.count - 1, through: 0, by: -1) {
            let item = menu.items[index]
            if item.identifier?.rawValue == "cmux.browser.more.findAndEdit"
                || item.identifier?.rawValue == "cmux.browser.more.saveAndShare" {
                menu.removeItem(at: index)
                continue
            }
            if let submenu = item.submenu {
                // Delegate-populated lazy submenus (e.g. bookmark folders, Other Bookmarks) fill on open.
                guard submenu.delegate == nil else { continue }
                pruneBrowserOnlyItems(in: submenu, target: target, registry: registry)
                if submenu.items.isEmpty { menu.removeItem(at: index) }
                continue
            }
            guard let id = ActionRegistry.menuRun(of: item)?.id else { continue }
            if id == "browser.downloads.show" {
                if let folder = registry.makeContextMenuItem(
                    for: "browser.downloads.showFolder",
                    in: .browserPage,
                    target: target,
                    title: item.title
                ) {
                    folder.image = item.image
                    menu.removeItem(at: index)
                    menu.insertItem(folder, at: index)
                } else {
                    menu.removeItem(at: index)
                }
            } else if browserOnlyMoreActions.contains(id) {
                menu.removeItem(at: index)
            }
        }
        dropStraySeparators(in: menu)
    }

    private static func isSectionHeader(_ item: NSMenuItem) -> Bool {
        if #available(macOS 14.0, *) { return item.isSectionHeader }
        return false
    }

    private static func dropStraySeparators(in menu: NSMenu) {
        var changed = true
        while changed {
            changed = false
            for index in stride(from: menu.items.count - 1, through: 0, by: -1) {
                let item = menu.items[index]
                if item.isSeparatorItem {
                    if index == 0 || index == menu.items.count - 1 || menu.items[index - 1].isSeparatorItem {
                        menu.removeItem(at: index)
                        changed = true
                    }
                } else if isSectionHeader(item) {
                    let nextIsMissingOrBreak = index == menu.items.count - 1
                        || menu.items[index + 1].isSeparatorItem
                        || isSectionHeader(menu.items[index + 1])
                    if nextIsMissingOrBreak {
                        menu.removeItem(at: index)
                        changed = true
                    }
                }
            }
        }
    }

    private static func extensionsMenu(context: AgentPaneNewTabToolbarMenuContext) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: context.tabKey)
        let enabled = context.extensions()
        let menu = NSMenu()
        if enabled.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "newTab.extensions.none", defaultValue: "No Extensions Installed", table: "NewTab"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for ext in enabled {
                guard let row = context.registry.makeContextMenuItem(
                    for: "browser.extension.details",
                    in: .browserPage,
                    target: target,
                    arguments: ["extension": .string(ext.id)],
                    title: ext.name
                ) else { continue }
                row.image = nil
                menu.addItem(row)
            }
        }
        let footer = context.registry.contextMenuItems(
            for: .browserPage,
            target: target,
            entries: [.action("browser.extensions.manage"), .action("browser.extensions.webStore")]
        )
        if !footer.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in footer {
                item.image = nil
                menu.addItem(item)
            }
        }
        return menu
    }
}

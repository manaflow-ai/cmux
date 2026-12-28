import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextNotifications
import CmuxNextSidebar
import Observation

/// The notifications panel (`showNotifications`, ⌘I): the daemon's
/// notification ledger, newest first, at the top right of the active
/// window. A row opens its tab; its menu and the keyboard run the
/// `notification*` actions with the row's id, the same handlers the palette
/// and the CLI run on the latest unread notification. It reloads on open and whenever a notification
/// arrives or is read while it is shown.
final class NotificationsPanelController {
    /// The argument naming a ledger row (`list-notifications` id).
    static let argument = "notification"

    private let context: AppActionContext
    private var panel: NotificationsPanel?
    private let motion = CornerPanelMotion()
    /// The panel's view, made on first open (REOPEN-F7: building it in AppActions.bind cost 13 ms before the first frame).
    private var card: NotificationsPanelView {
        if let cardView { return cardView }
        let card = NotificationsPanelView()
        card.onMarkAllRead = { [weak self] in self?.perform("markAllNotificationsRead", nil) }
        card.onClearAll = { [weak self] in self?.perform("clearAllNotifications", nil) }
        card.list.open = { [weak self] row in self?.perform("notificationOpen", row) }
        card.list.dismiss = { [weak self] row in self?.perform("notificationDismiss", row) }
        card.list.rowMenu = { [weak self] row in self?.menu(for: row) ?? NSMenu() }
        card.list.hover = { [weak self] row in
            self?.hoveredRow = row
            self?.prewarmByHover = row != nil
            self?.syncPrewarm()
        }
        cardView = card
        return card
    }
    private(set) var cardView: NotificationsPanelView?
    private(set) var rows: [NotificationsPanelRow] = []
    /// Whether the open panel has its first ledger reply.
    private var loaded = false
    private var selection = NotificationsPanelSelection()
    private var hoveredRow: NotificationsPanelRow?
    private var prewarmByHover = false
    private weak var prewarmedSidebar: SidebarBridge?
    private var lastPrewarmedTarget: (WorkspaceID?, String?) = (nil, nil)
    private var watch: Task<Void, Never>?
    /// Bumped per reload, so a slow reply never replaces a newer one.
    private var generation = 0

    init(context: AppActionContext) { self.context = context }

    var isShown: Bool { (panel?.isVisible ?? false) && !motion.isClosing }

    func toggle() {
        if isShown { close() } else { show() }
    }

    /// The row an invocation names; nil when it names none. A row the
    /// panel no longer lists is refused rather than read as "latest unread".
    func row(_ invocation: ActionInvocation) throws -> NotificationsPanelRow? {
        guard let id = invocation[Self.argument]?.stringValue else { return nil }
        guard let row = rows.first(where: { $0.id == id }) else { throw ActionFailure(message: NotificationsPanelStrings.notificationGone) }
        return row
    }

    // MARK: Showing

    private func show() {
        guard let window = context.services.windows.active?.window else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        selection = NotificationsPanelSelection()
        loaded = false
        render()
        // The panel draws in the window's theme scope, like the window under it.
        window.themeScope.adopt(panel)
        place(panel, in: window)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.onResignKey = { [weak self] in self?.close(restoringKey: false) }
        panel.onKeyElsewhere = { [weak self] in self?.close(restoringKey: false) }
        motion.open(panel)
        panel.makeKey()
        panel.makeFirstResponder(card)
        reload()
        startWatching()
    }

    /// Closes the panel. Esc and the row verbs give the keys back to the
    /// window; losing them to another window does not.
    func close(restoringKey: Bool = true) {
        watch?.cancel()
        watch = nil
        rows = []
        hoveredRow = nil
        prewarmByHover = false
        clearPrewarm()
        guard let panel, isShown else { return }
        panel.onResignKey = nil
        if restoringKey, panel.isKeyWindow, let parent = panel.parent, parent.isVisible { parent.makeKey() }
        motion.close(panel) { [weak panel] in
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    private func makePanel() -> NotificationsPanel {
        let panel = NotificationsPanel()
        panel.contentView = card
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        return panel
    }

    /// Top right of the window's content, under the titlebar.
    private func place(_ panel: NSPanel, in window: NSWindow) {
        let size = card.fittingSize
        let content = window.contentLayoutRect
        let inset = Metrics.space3
        let origin = NSPoint(x: content.maxX - size.width - inset, y: content.maxY - size.height - inset)
        let frame = window.convertToScreen(NSRect(origin: origin, size: size))
        panel.setFrame(frame, display: true)
    }

    // MARK: Rows

    /// Re-reads the ledger while the panel is shown.
    private func startWatching() {
        watch?.cancel()
        let store = context.daemon.store
        // task-owner: NotificationsPanelController.watch, cancelled in close()
        watch = Task { [weak self] in
            var first = true
            for await _ in ObservationStream({ (store.notifications.last?.notification.rawValue ?? 0, NotificationCenterService.unreadCount(store)) }) {
                // The open itself already reloaded.
                if first { first = false; continue }
                self?.reload()
            }
        }
    }

    func reload() {
        guard isShown else { return }
        guard context.daemon.connection != nil else {
            rows = []
            loaded = true
            return render()
        }
        generation += 1
        let generation = generation
        context.daemon.send("list-notifications") { [weak self] connection in
            do {
                let entries = try await connection.notificationLedger()
                await MainActor.run { self?.apply(entries, generation: generation) }
            } catch {
                await MainActor.run { self?.failed(generation: generation) }
                throw error
            }
        }
    }

    private func apply(_ entries: [ListNotificationsRequest.Entry], generation: Int) {
        guard generation == self.generation, isShown else { return }
        let store = context.daemon.store
        let notifications = context.services.notifications
        let fresh = NotificationsPanelRow.make(entries) { notifications.locate(surface: $0, in: store)?.workspace.displayName }
        selection.reconcile(old: rows, new: fresh)
        rows = fresh
        loaded = true
        render()
    }

    /// A ledger read failed (and was logged): the rows shown stay, and a
    /// first read shows the empty state rather than nothing.
    private func failed(generation: Int) {
        guard generation == self.generation, isShown, !loaded else { return }
        loaded = true
        render()
    }

    /// Shows the rows: the list keeps the views of rows that did not change.
    private func render() {
        let height = card.show(rows, loaded: loaded, now: Date())
        card.select(selection.id)
        syncPrewarm()
        guard let panel, panel.isVisible else { return }
        let top = panel.frame.maxY
        let frame = NSRect(x: panel.frame.minX, y: top - height, width: NotificationsPanelView.width, height: height)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        motion.resized(panel)
    }

    // MARK: Prewarm

    private func syncPrewarm() {
        let selectedRow = selection.index(in: rows).map { rows[$0] }
        let targetRow = prewarmByHover ? (hoveredRow ?? selectedRow) : (selectedRow ?? hoveredRow)
        let located = targetRow?.surface.flatMap { context.services.notifications.locate(surface: $0, in: context.daemon.store) }
        let workspace = located.map { WorkspaceID($0.workspace.id) }
        let tab = located?.tab.id
        let sidebar = context.services.windows.active?.sidebar
        if prewarmedSidebar !== sidebar {
            clearPrewarm()
        }
        guard workspace != lastPrewarmedTarget.0 || tab != lastPrewarmedTarget.1 else { return }
        guard let sidebar else {
            lastPrewarmedTarget = (nil, nil)
            return
        }
        prewarmedSidebar = (workspace != nil || tab != nil) ? sidebar : nil
        lastPrewarmedTarget = (workspace, tab)
        sidebar.noteHoverWorkspace(workspace)
        sidebar.noteHoverTab(tab)
    }

    private func clearPrewarm() {
        let sidebar = prewarmedSidebar
        prewarmedSidebar = nil
        guard lastPrewarmedTarget.0 != nil || lastPrewarmedTarget.1 != nil else { return }
        lastPrewarmedTarget = (nil, nil)
        sidebar?.noteHoverWorkspace(nil)
        sidebar?.noteHoverTab(nil)
    }

    // MARK: Actions

    private func perform(_ id: ActionID, _ row: NotificationsPanelRow?) {
        let arguments: [String: ActionValue] = row.map { [Self.argument: .string($0.id)] } ?? [:]
        context.registry.perform(id, invocation: ActionInvocation(arguments: arguments))
    }

    private func menu(for row: NotificationsPanelRow) -> NSMenu {
        let menu = NSMenu()
        // The rows come from the catalog's `.notification` placements, as the person arranged
        // them (Settings > Menus); a read row has nothing to mark.
        let ids = ContextMenuCatalog.shared.referencedIDs(context.registry.contextMenuEntries(for: .notification)).filter { row.unread || $0 != "notificationToggleRead" }
        for id in ids {
            let handler = MenuHandler { [weak self] in self?.perform(id, row) }
            let item = NSMenuItem(title: context.registry.descriptor(for: id)?.title ?? id.rawValue,
                                  action: #selector(MenuHandler.fire), keyEquivalent: "")
            // The item's target is weak; its represented object keeps the handler.
            item.target = handler
            item.representedObject = handler
            menu.addItem(item)
        }
        context.registry.appendCustomizeItem(to: menu, for: .notification)
        return menu
    }

    // MARK: Keyboard

    /// Escape closes; Up and Down select; Return opens; Delete clears the selected row, Cmd-Delete all.
    private func handleKey(_ event: NSEvent) -> Bool {
        // A closing panel that kept the keys (no visible window to hand them to) takes none.
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if isShown, modifiers == .command, [51, 117].contains(event.keyCode), !rows.isEmpty { perform("clearAllNotifications", nil); return true }
        guard isShown, modifiers.isEmpty else { return false }
        let selected = selection.index(in: rows).map { rows[$0] }
        switch event.keyCode {
        case 53:
            close()
        case 125, 126:
            selection.move(by: event.keyCode == 125 ? 1 : -1, in: rows)
            card.select(selection.id)
            prewarmByHover = false
            syncPrewarm()
        case 36, 76:
            guard let selected else { return false }
            perform("notificationOpen", selected)
        case 51, 117:
            guard let selected else { return false }
            perform("notificationDismiss", selected)
        default:
            return false
        }
        return true
    }
}

/// Runs a closure when its menu item is chosen.
private final class MenuHandler: NSObject {
    private let run: () -> Void

    init(_ run: @escaping () -> Void) {
        self.run = run
        super.init()
    }

    @objc func fire() { run() }
}

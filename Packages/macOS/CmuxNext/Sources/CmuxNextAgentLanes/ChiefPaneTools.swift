public import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextSidebar
import Foundation
import Observation

/// The Chief's tools in the docked Home's tab row (Leo 2026-10-20: the Chief's pane gets a top-right
/// area like a workspace's; `HomeDockSwitchView.rowTools`): only the Chief's status mark
/// (``ChiefSidebar/status``, what its sidebar item shows; hidden while idle, its slot kept, so a
/// status change never moves the tabs). Chief Actions and Subagents are rows at the top of the
/// selected tab's right-click (``PaneMoreMenuContributing``), not buttons of their own (Lawrence
/// 2026-10-22: "fix it so it's simple, like tf are these buttons for").
public final class ChiefPaneTools: NSView, PaneMoreMenuContributing {
    private struct LayoutKey: Equatable {
        let height: CGFloat
        let slot: CGFloat
        let mark: CGFloat
    }

    public let indicator = StatusIndicatorView()
    /// What Chief Actions lists, in this order (each runs on the shown Chief, as from the palette).
    /// Undock Chief is there too (cmux#37372: "Chief needs an obvious way to undock"); it refuses when not docked.
    public static let actions: [ActionID] = ["home.stopChief", "home.stopAllAgents", "home.toggleChiefSettings",
                                             "chief.openMemoryInspector", "home.undockChief", "home.newChief"]
    private static let subagentsIcon = NSImage(systemSymbolName: "person.2", accessibilityDescription: nil)
    private let chief: ChiefSidebar
    private weak var registry: ActionRegistry?
    private var watch: Task<Void, Never>?
    private var appliedLayoutKey: LayoutKey?
    var layoutApplyCount = 0
    /// The Chief has a subagent now (the Subagents row is enabled).
    public private(set) var hasSubagents = false

    public init(chief: ChiefSidebar = .shared, registry: ActionRegistry) {
        self.chief = chief
        self.registry = registry
        super.init(frame: .zero)
        setAccessibilityIdentifier("cmux.chief.paneTools")
        indicator.tracksWindowOcclusion = true
        addSubview(indicator)
        // task-owner: this view (cancelled in deinit); event-driven (Observation).
        watch = Task { [weak self, chief] in
            for await (status, subagents) in ObservationStream({ (chief.status, chief.allSubagents().count) }) {
                guard let self else { return }
                show(status, subagents: subagents)
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated { watch?.cancel() }
    }

    override public var isFlipped: Bool { true }
    override public var mouseDownCanMoveWindow: Bool { false }

    private static var slot: CGFloat { TitlebarBandButton.side }

    override public var intrinsicContentSize: NSSize { NSSize(width: Self.slot, height: Self.slot) }

    override public func layout() {
        super.layout()
        let side = Self.slot
        let mark = Metrics.smallIconSize
        let key = LayoutKey(height: bounds.height, slot: side, mark: mark)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let y = max(0, (bounds.height - side) / 2)
        let frame = NSRect(x: (side - mark) / 2, y: y + (side - mark) / 2, width: mark, height: mark)
        if indicator.frame != frame { indicator.frame = frame }
    }

    /// The Chief's status on the mark (hidden while idle, its slot kept) and whether it has subagents.
    func show(_ status: ChiefSidebar.Status, subagents: Int) {
        if indicator.state != status.activity { indicator.configure(status.activity) }
        let nextHasSubagents = subagents > 0
        if hasSubagents != nextHasSubagents { hasSubagents = nextHasSubagents }
    }

    /// The pane's more menu's first rows: Chief Actions, then Subagents (a submenu of every
    /// subagent, disabled with none).
    public func paneMoreMenuItems() -> [NSMenuItem] {
        var items = actionsMenu()?.items ?? []
        items.forEach { $0.menu?.removeItem($0) }
        let subagents = NSMenuItem(title: ChiefToolStrings.subagents, action: nil, keyEquivalent: "")
        subagents.identifier = NSUserInterfaceItemIdentifier("cmux.chief.paneTools.subagents")
        subagents.image = Self.subagentsIcon
        let menu = subagentsMenu()
        subagents.submenu = menu
        subagents.isEnabled = !menu.items.isEmpty
        if !items.isEmpty { items.append(.separator()) }
        items.append(subagents)
        return items
    }

    /// Every subagent, with its status; a row runs Open Chief Subagent on its sidebar row's item,
    /// as a click on that row does.
    func subagentsMenu() -> NSMenu {
        let menu = NSMenu()
        guard let registry else { return menu }
        for row in chief.allSubagents() {
            let target = ActionTargetRef(kind: .sidebarItem, id: row.item.id.rawValue)
            let built = registry.makeContextMenu(for: .sidebarItem, target: target, entries: [.action(ChiefSidebar.openSubagentAction)])
            guard let item = built.items.first else { continue }
            built.removeItem(item)
            // The subagent's own row: its title and status, no action icon or key.
            (item.title, item.toolTip, item.image) = (row.info.title.isEmpty ? ChiefToolStrings.subagent : row.info.title,
                                                       row.info.activity.shortLabel, nil)
            (item.keyEquivalent, item.keyEquivalentModifierMask) = ("", [])
            menu.addItem(item)
        }
        return menu
    }

    /// Chief Actions, as the catalog titles and keys them.
    func actionsMenu() -> NSMenu? {
        guard let registry else { return nil }
        let menu = NSMenu()
        for id in Self.actions {
            if id == "home.newChief", registry.unavailableReason(for: id) != nil { continue }
            if let item = registry.makeMenuItem(for: id) { menu.addItem(item) }
        }
        return menu
    }
}

/// Strings of the Chief's pane tools and Open Chief Subagent (Resources/Localizable.xcstrings).
enum ChiefToolStrings {
    static var subagents: String { String(localized: "chief.tools.subagents", defaultValue: "Subagents", bundle: .localizedModule) }
    static var actions: String { String(localized: "chief.tools.actions", defaultValue: "Chief Actions", bundle: .localizedModule) }
    /// A Chief subagent's row or menu item before its chat has a title.
    nonisolated static var subagent: String { String(localized: "chief.subagent.untitled", defaultValue: "Subagent", bundle: .localizedModule) }
    /// Open Chief Subagent's refusal when its run names no subagent row.
    static var noSubagent: String {
        String(localized: "chief.openSubagent.noSubagent", defaultValue: "Choose a subagent from the Subagents menu or the sidebar.", bundle: .localizedModule)
    }
}

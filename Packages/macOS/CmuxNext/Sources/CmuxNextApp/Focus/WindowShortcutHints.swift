import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextFocusUI
import CmuxNextLayout
import CmuxNextSidebar
import CmuxNextTabs
import Observation

/// Composes hint snapshots from this window and its actual binding table.
@MainActor
final class WindowShortcutHints {
    private weak var controller: WindowController?
    private let overlay = ShortcutHintOverlayView()
    private var monitor: WindowScopedShortcutHintModifierMonitor?
    private var settingsTask: Task<Void, Never>?
    private var held: NSEvent.ModifierFlags?
    private var scrollMonitor: Any?
    private var scrollRefresh: Task<Void, Never>?
    private var warmedHold = false

    init(controller: WindowController) {
        self.controller = controller
        guard let window = controller.window else { return }
        controller.root.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.setAccessibilityElement(false)
        monitor = WindowScopedShortcutHintModifierMonitor(window: window, keepsHints: { [weak self] in self?.keepsHints(for: $0) ?? false }) { [weak self] flags in
            self?.held = flags
            self?.refresh()
        }
        // Chips are a snapshot of where rows, tabs and panes are. A scroll moves them without a window
        // layout, so a scroll in this window while chips show re-places them.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window] event in
            if let self, held != nil, event.window === window || event.window == nil { scrollDidChange() }
            return event
        }
        settingsTask = Task { [weak self] in
            for await enabled in ObservationStream({ DesignSettings.shared.showModifierHoldHints }) {
                self?.monitor?.setEnabled(enabled)
            }
        }
    }

    func refresh() {
        guard let controller else { return }
        overlay.frame = controller.root.bounds
        overlay.hints = held.map(hints(held:)) ?? []
        if held == nil { warmedHold = false } else if !warmedHold, !overlay.hints.isEmpty { warmedHold = true; controller.prewarm.digitHold(targets: overlay.hints.compactMap(\.target)) } // once per hold
    }

    /// Content scrolled while chips show: re-place them once the scrolled view has taken the event
    /// (the monitor runs before it), one refresh for any burst of events in the same turn.
    func scrollDidChange() {
        guard held != nil, scrollRefresh == nil else { return }
        scrollRefresh = Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            scrollRefresh = nil
            if held != nil { refresh() }
        }
    }

    /// The chips a hold of `held` shows in this window now, from its resolved binding table.
    func hints(held: NSEvent.ModifierFlags) -> [ShortcutHintOverlayView.Hint] {
        guard let controller else { return [] }
        let root = controller.root
        let registry = controller.services.registry
        let context = controller.services.keyRouter.keyContext(for: controller.focus.state, facts: KeyRouter.Facts())
        let bindings = RegistryKeyBindings(registry)
        let table = bindings.table
        // The resolved table's entries a chip can name (keybindings.json removals and rebindings too): one key that holds `held`, kept once per refresh, not walked for every label.
        let chips = table.entries.filter { $0.keys.count == 1 && $0.keys[0].modifiers.contains(held) && KeyRouter.isChord($0.keys[0].modifiers) }
        func label(_ action: ActionID, digit: Int? = nil) -> String? {
            guard KeyRouter.allows(registry.keyTier(for: action), id: action, focus: controller.focus.state) else { return nil }
            for entry in chips.reversed() where entry.command == action {
                guard digit.map({ entry.argument == String($0) }) ?? (entry.argument == nil),
                      table.resolve(entry.keys, in: context, isRunnable: { bindings.canPerform($0, in: context.bits) }).winner == entry else { continue }
                return entry.keys[0].displayString
            }
            return nil
        }
        var hints: [ShortcutHintOverlayView.Hint] = []
        let sidebar = controller.sidebar.container.sidebarView
        // One source of truth: the digit Cmd-digit selects (SidebarItemOrder.pick's inverse: `number(for:)`'s answers, made once here; it listed and
        // searched the whole order for every drawn row). A sidebar frame is the row's content, so its chip ends on the one trailing edge with no inset; a rail tick's keeps 2.
        let navigation = SidebarNavigation.settings(controller.services), listed = controller.sidebar.model.itemOrder.items(navigation.numbering)
        var digits: [SidebarItem: Int] = [:]; for (index, item) in listed.prefix(navigation.cmd9 == .ninth ? 9 : 8).enumerated() where digits[item] == nil { digits[item] = index + 1 }
        if navigation.cmd9 == .last, listed.count > 8, let last = listed.last, digits[last] == nil, listed.firstIndex(of: last) == listed.count - 1 { digits[last] = 9 }
        // The thin rail (`sidebar.style` = rail) draws each chip beside its tick.
        let container = controller.sidebar.container, rail = container.railView
        let frames: [SidebarItem: CGRect] = container.isRailShown
            ? rail.shortcutHintItemFrames.mapValues { sidebar.convert($0, from: rail) } : sidebar.shortcutHintItemFrames
        for (item, rect) in frames.sorted(by: { $0.value.minY < $1.value.minY }) {
            guard let digit = digits[item], let text = label("selectWorkspaceByNumber", digit: digit) else { continue }
            hints.append(.init(text: text, rect: root.convert(rect, from: sidebar), target: Self.target(item), trailingInset: container.isRailShown ? 2 : 0))
        }
        for (digit, rect) in sidebar.shortcutHintSpaceFrames {
            if let text = label("space.selectByNumber", digit: digit) { hints.append(.init(text: text, rect: root.convert(rect, from: sidebar))) }
        }
        if let pane = controller.content?.panes.values.first(where: { $0.paneKey == controller.focus.state.pane }) {
            let strip = pane.view.stripView
            // Select Tab 1…9 counts the tabs the strip shows: a collapsed group's members take no number.
            let visible = Set(pane.stripModel.visibleOrderedTabs.map(\.id))
            let order = strip.presentedTabIDs.filter(visible.contains)
            for (id, rect) in TabShortcutHintGeometry().frames(in: strip) {
                guard let index = order.firstIndex(of: id) else { continue }
                guard index < 8 || index == order.count - 1 else { continue }
                let digit = index == order.count - 1 && index >= 8 ? 9 : index + 1
                guard digit <= 9, let text = label("selectSurfaceByNumber", digit: digit) else { continue }
                hints.append(.init(text: text, rect: root.convert(rect, from: strip), target: "tab:\(id.rawValue)"))
            }
        }
        // Pane navigation: each pane of the focused screen shows its Focus Pane 1…9 key and the key of
        // every pane-navigation action that moves focus to it from the focused pane (one chip per pane).
        if let content = controller.content,
           let focused = content.panes.values.first(where: { $0.paneKey == controller.focus.state.pane }),
           let screen = content.layoutModel.screen(containing: focused.layoutPaneID) {
            let plan = PaneNavigationHintPlan(order: screen.visualPanes, focused: focused.layoutPaneID) { move in
                let direction: LayoutDirection? = switch move {
                case .left: .left
                case .right: .right
                case .up: .up
                case .down: .down
                case .previous, .next: nil
                }
                return direction.flatMap { PaneHandlers.neighbor(of: focused.layoutPaneID, direction: $0, in: content) }
            }
            for chip in plan.chips(label: { label($0, digit: $1) }) {
                guard let pane = content.panes[chip.pane] else { continue }
                hints.append(.init(text: chip.text, rect: root.convert(pane.view.bounds, from: pane.view), target: "pane:\(pane.paneKey)"))
            }
        }
        for (action, rect) in [(ActionID(rawValue: "toggleSidebar"), root.sidebarToggleFrame),
                               ("focusHistoryBack", root.historyButtonFrame(.back)),
                               ("focusHistoryForward", root.historyButtonFrame(.forward)),
                               ("newTab", container.isRailShown ? nil : sidebar.shortcutHintNewButtonFrame.map { sidebar.convert($0, to: nil) })] { // the sidebar's +
            if let rect, let text = label(action) { hints.append(.init(text: text, rect: root.convert(rect, from: nil), row: .titlebar)) }
        }
        return hints
    }

    /// What a sidebar chip selects, for debug readback (`debug.shortcut_hints`).
    private static func target(_ item: SidebarItem) -> String {
        switch item {
        case .workspace(let id): "workspace:\(id.rawValue)"
        case .group(let id): "group:\(id.rawValue)"
        case .topItem(let id): "item:\(id.rawValue)"
        }
    }

    /// A key-down in this window: a pane-navigation key (by the resolved binding table, so a
    /// rebound one counts and a removed one does not) keeps the chips up while the modifier is
    /// held, and they follow focus once it settles; any other key hides them until release.
    func keyDown(_ event: NSEvent) { monitor?.keyDown(keepsHints: keepsHints(for: event)) }

    /// Whether `event` runs a pane-navigation action here.
    func keepsHints(for event: NSEvent) -> Bool {
        // Typing (no Cmd, Ctrl or Option) never resolves the table: this runs on every key-down.
        guard event.type == .keyDown, KeyRouter.isChord(event.modifierFlags), let controller,
              let candidate = controller.services.keyRouter.candidate(for: event, focus: controller.focus.state) else { return false }
        return PaneNavigationHintPlan<LayoutPaneID>.keepsHintsUp.contains(candidate.id)
    }

    /// Focus settled: chips shown for a held modifier move to the new focus.
    func focusDidSettle() {
        guard held != nil else { return }
        refresh()
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    var shownHints: [ShortcutHintOverlayView.Hint] { overlay.hints }
    /// Shows the chips of a hold (nil: hides them) without the 0.3 s intentional-hold wait or key-window checks.
    @discardableResult func debugShow(_ flags: NSEvent.ModifierFlags?) -> Bool {
        held = flags; refresh(); return true
    }
    func debugHold(_ flags: NSEvent.ModifierFlags) async -> Bool {
        guard let monitor, let window = controller?.window else { return false }
        return await monitor.debugHold(flags, window: window)
    }
    #endif

    func stop() {
        monitor?.stop()
        settingsTask?.cancel()
        scrollRefresh?.cancel()
        scrollRefresh = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        overlay.removeFromSuperview()
    }
}

import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextTabs
import Observation

/// The bottom screen tab bar of one workspace: a `TabStripView` whose tabs
/// are the workspace's screens (tab sizing, hover card, drag reorder,
/// groups). It mirrors the daemon through `ScreenBarMapping` and turns
/// strip intents into `ScreenCommands` / `ScreenGroupCommands`.
@MainActor
final class ScreenBarController {
    let model = TabStripModel(style: .chrome, showsNewTabButton: true, allowsMultiSelection: false) // screen actions take one screen
    let view: TabStripView
    private unowned let content: WorkspaceContentController
    private let preview: ScreenPreviewSource
    private let emojiIcons = ScreenEmojiIcon()
    private var observation: Task<Void, Never>?
    /// Called when the bar should appear (two or more screens) or hide.
    var onVisibilityChange: ((Bool) -> Void)?
    private(set) var isVisible = false
    /// A screen dragged out of the bar (to another workspace or window).
    private var drag: ScreenDragSession?
    /// The remembered screen was restored (once, at the first apply).
    private var restoredScreen = false

    private struct Snapshot: Equatable {
        var bar: ScreenBarMapping.Snapshot
        var active: String?
    }

    init(content: WorkspaceContentController) {
        self.content = content
        view = TabStripView(model: model, isPaneTabRow: false) // the flush corner's tab row is the panes'
        preview = ScreenPreviewSource(content: content)
        view.dragsWindowFromEmptySpace = false
        view.renamesOnDoubleClick = true
        // The screen bar's + is a plain one-click new-screen action. Holding or right-clicking
        // still exposes the existing screen type menu through the strip's context path.
        view.opensNewTabMenuOnPress = false
        view.newTabToolTip = nil // the screen bar's + makes a screen, not a tab
        view.previewProvider = preview
        view.setAccessibilityLabel(ScreenStrings.barAccessibility)
        model.intentHandler = { [weak self] intent in self?.handle(intent) }
        view.contextMenuProvider = { [weak self] target in self?.contextMenu(for: target) }
        // A rest on another screen's tab attaches its shown terminals ahead (plans/cmux-next/workspace-prewarm-DESIGN.md).
        view.onHoverTab = { [weak content] id in
            guard let content, !content.isParked else { return }
            content.services.windows.controller(for: content.state.id)?.prewarm.noteScreen(id?.rawValue)
        }
        apply(Self.snapshot(content, emojiIcons: emojiIcons))
        observation = Task { [weak self] in
            guard let content = self?.content, let emojiIcons = self?.emojiIcons else { return }
            for await snapshot in ObservationStream({ Self.snapshot(content, emojiIcons: emojiIcons) }) { self?.apply(snapshot) }
        }
    }

    func teardown() {
        observation?.cancel()
        view.cancelInlineRename()
    }

    private static func snapshot(_ content: WorkspaceContentController, emojiIcons: ScreenEmojiIcon) -> Snapshot {
        Snapshot(bar: ScreenBarMapping.shared.snapshot(content.workspace, untitled: ScreenStrings.untitled, emojiIcon: emojiIcons.icon,
                                                       assetIcon: IconAssetImages.shared.tabIcon(owner: content.daemon)),
                 active: content.layoutModel.activeScreenID?.rawValue)
    }

    private func apply(_ snapshot: Snapshot) {
        if model.groups != snapshot.bar.groups { model.groups = snapshot.bar.groups }
        if model.tabs != snapshot.bar.items { model.tabs = snapshot.bar.items }
        let selected = snapshot.active.map { StripTabID($0) }
        if model.selectedID != selected { model.selectedID = selected }
        rememberActiveScreen(snapshot.active)
        if isVisible != snapshot.bar.isVisible {
            isVisible = snapshot.bar.isVisible
            if !isVisible { view.cancelInlineRename() }
            onVisibilityChange?(isVisible)
        }
    }

    /// The window remembers the shown screen (persisted in its window
    /// record); the first apply restores the remembered one instead.
    private func rememberActiveScreen(_ active: String?) {
        let state = content.state
        if !restoredScreen {
            restoredScreen = true
            if let saved = state.activeScreenID, saved != active,
               content.layoutModel.screens.contains(where: { $0.id.rawValue == saved }) {
                ScreenCommands.select(LayoutScreenID(saved), in: content)
                return
            }
        }
        guard let active, state.activeScreenID != active else { return }
        state.activeScreenID = active
        content.services.windows.recordSaver.stateDidChange(state)
    }

    /// Opens the inline editor on `screen` when the bar shows it.
    func beginRename(_ screen: ScreenModel) -> Bool {
        guard isVisible, model.tab(StripTabID(screen.id)) != nil else { return false }
        view.beginInlineRename(StripTabID(screen.id))
        return view.inlineRenameField != nil
    }

    // MARK: Intents

    private func screen(_ id: StripTabID) -> ScreenModel? { content.workspace.screens.first { $0.id == id.rawValue } }

    private func ref(_ id: StripTabID) -> ScreenRef? {
        screen(id).map { ScreenRef(workspace: content.workspace, screen: $0, daemon: content.daemon, content: content) }
    }

    private func handle(_ intent: TabStripIntent) {
        let daemon = content.daemon, services = content.services, workspace = content.workspace
        recordScreenIntent(intent, services: services, workspace: workspace)
        switch intent {
        case .select(let id):
            ScreenCommands.select(LayoutScreenID(id.rawValue), in: content)
        case .close(let id, _):
            if let screen = screen(id) { ScreenCommands.close([screen], in: workspace, daemon: daemon, services: services) }
        case .closeOthers(let keep):
            let others = workspace.screens.filter { $0.id != keep.rawValue && !$0.pinned }
            ScreenCommands.close(others, in: workspace, daemon: daemon, services: services)
        case .closeToRight(let id):
            guard let index = workspace.screens.firstIndex(where: { $0.id == id.rawValue }) else { return }
            ScreenCommands.close(Array(workspace.screens[(index + 1)...]), in: workspace, daemon: daemon, services: services)
        case .reorder(let id, _, let to):
            // A daemon without move-screen keeps the daemon's order.
            guard daemon.supports(DaemonCapability.screenMetadata.rawValue), let screen = screen(id) else {
                return view.discardPendingReorder()
            }
            ScreenCommands.move(screen, to: to, daemon: daemon)
        case .newTab:
            ScreenCommands.create(in: workspace, daemon: daemon, content: content)
        case .pin(let id), .unpin(let id):
            let pin = if case .pin = intent { true } else { false }
            if let screen = screen(id) { services.registry.settle(ScreenCommands.setPinned(screen, pin, daemon: daemon), of: "screen.togglePin", ActionInvocation()) }
        case .rename(let id):
            view.beginInlineRename(id)
        case .renameCommitted(let id, let name):
            if let screen = screen(id) { services.registry.settle(ScreenCommands.rename(screen, to: name, daemon: daemon), of: "screen.rename", ActionInvocation()) }
        case .duplicate(let id):
            if let ref = ref(id) { ScreenCommands.duplicate(ref) }
        case .dragBegan(let start):
            guard let screen = screen(start.tabID) else { return view.restoreDetachedTab(start.tabID) }
            let session = ScreenDragSession(services: services, screen: screen, daemon: daemon, source: workspace,
                                            strip: view, tabID: start.tabID)
            session.onEnd = { [weak self] in self?.drag = nil }
            drag = session
            session.begin()
        case .groupDragBegan(let start):
            view.restoreDetachedGroup(start.groupID)
        case .toggleGroupCollapsed, .moveGroup, .addToGroup, .removeFromGroup, .group, .createGroup:
            handleGroup(intent)
        case .moveToNewSplit, .moveToNewColumn, .reorderTabs, .toggleAudioMute, .toggleZoom:
            break
        }
    }

    private func recordScreenIntent(_ intent: TabStripIntent, services: AppServices, workspace: WorkspaceModel) {
        let wsID = workspace.id
        let wsKey = workspace.key?.rawValue
        let winID = content.state.id
        switch intent {
        case .select:
            services.actionJournal.recordUIEvent(kind: .focus, targetKind: "screen", actionID: "screenBar.select", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .close, .closeOthers, .closeToRight:
            services.actionJournal.recordUIEvent(kind: .close, targetKind: "screen", actionID: "screenBar.close", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .reorder:
            services.actionJournal.recordUIEvent(kind: .move, targetKind: "screen", actionID: "screenBar.reorder", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .newTab, .duplicate:
            services.actionJournal.recordUIEvent(kind: .open, targetKind: "screen", actionID: "screenBar.newScreen", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .pin:
            services.actionJournal.recordUIEvent(kind: .pin, targetKind: "screen", actionID: "screenBar.pin", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .unpin:
            services.actionJournal.recordUIEvent(kind: .unpin, targetKind: "screen", actionID: "screenBar.unpin", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .renameCommitted(_, let name):
            services.actionJournal.recordUIEvent(kind: .rename, targetKind: "screen", actionID: "screenBar.rename", workspaceID: wsID, workspaceKey: wsKey, windowID: winID, title: name)
        case .toggleGroupCollapsed, .moveGroup, .addToGroup, .removeFromGroup, .group, .createGroup:
            services.actionJournal.recordUIEvent(kind: .command, targetKind: "screenGroup", actionID: "screenBar.group", workspaceID: wsID, workspaceKey: wsKey, windowID: winID)
        case .rename, .dragBegan, .groupDragBegan, .moveToNewSplit, .moveToNewColumn, .reorderTabs, .toggleAudioMute, .toggleZoom:
            break
        }
    }

    /// The position inside `group` for a drop that puts screen `moving` at
    /// `displayIndex` of the screen bar (`add-screens-to-screen-group`
    /// takes an index inside the group, cmux-tui spec commands.md).
    static func groupIndex(_ displayIndex: Int, moving: StripTabID, group: CmuxNextTabs.TabGroupID,
                            in model: TabStripModel) -> Int {
        let ordered = model.orderedTabs
        let members = Set(ordered.filter { $0.groupID == group }.map(\.id.rawValue))
        return TabMoveIndex.groupIndex(display: ordered.map(\.id.rawValue), members: members, moving: moving.rawValue,
                                       displayIndex: displayIndex)
    }

    private func groupRef(_ id: CmuxNextTabs.TabGroupID) -> ScreenGroupRef? {
        content.workspace.screenGroups.first { $0.id.rawValue == id.rawValue }.map {
            ScreenGroupRef(workspace: content.workspace, group: $0, daemon: content.daemon, content: content)
        }
    }

    private func handleGroup(_ intent: TabStripIntent) {
        let daemon = content.daemon
        switch intent {
        case .toggleGroupCollapsed(let id):
            if let ref = groupRef(id) { ScreenGroupCommands.setCollapsed(ref, !ref.group.collapsed) }
        case .moveGroup(let id, let to):
            ScreenGroupCommands.move(ScreenGroupID(rawValue: id.rawValue), to: to, daemon: daemon)
        case .addToGroup(let id, let group, let index):
            let inGroup = index.map { Self.groupIndex($0, moving: id, group: group, in: model) }
            if let screen = screen(id) { ScreenGroupCommands.add([screen], to: ScreenGroupID(rawValue: group.rawValue), index: inGroup, daemon: daemon) }
        case .removeFromGroup(let id, _):
            if let screen = screen(id) { ScreenGroupCommands.remove([screen], daemon: daemon) }
        case .createGroup(let item, let ids):
            ScreenGroupCommands.create(ids.compactMap(screen), in: content.workspace, name: item.name, color: item.tint, daemon: daemon)
        case .group(let command):
            run(command)
        default:
            break
        }
    }

    /// Editor bubble commands map one to one onto screen group commands.
    private func run(_ command: TabGroupCommand) {
        guard let ref = groupRef(command.groupID) else { return }
        let services = content.services
        switch command {
        case .rename(_, let name): ScreenGroupCommands.update(ref.group.id, name: name, daemon: ref.daemon)
        case .setColor(_, let color): ScreenGroupCommands.update(ref.group.id, color: color, daemon: ref.daemon)
        case .newTab: ScreenGroupCommands.newScreen(in: ref)
        case .ungroup: ScreenGroupCommands.ungroup(ref.group.id, daemon: ref.daemon)
        case .close: ScreenGroupCommands.close(ref, services: services)
        case .moveToNewWindow: ScreenGroupCommands.moveToNewWorkspace(ref.group.id, daemon: ref.daemon, services: services, newWindow: true)
        case .save: ScreenGroupCommands.save(ref.group.id, daemon: ref.daemon)
        case .unsave: ScreenGroupCommands.unsave(ref.group.id, daemon: ref.daemon)
        }
    }

    // MARK: Context menus

    private func contextMenu(for target: TabContextTarget) -> NSMenu? {
        let registry = content.services.registry
        let menu = switch target {
        case .tab(let id, _):
            registry.makeContextMenu(for: .screen, target: ActionTargetRef(kind: .screen, id: id.rawValue))
        case .group(let id), .savedGroup(let id):
            registry.makeContextMenu(for: .screenGroup, target: ActionTargetRef(kind: .screenGroup, id: id.rawValue))
        case .emptyStrip, .newTabButton:
            registry.makeContextMenu(for: .screenBar)
        }
        // A standard macOS menu in the bar's light or dark look, like every right-click menu.
        return menu.themeRows(in: content.themeScope.fullStrength)
    }
}

/// Hover card thumbnails for screens: the preview of the screen's active
/// pane's selected tab (the terminal or page the screen shows first).
@MainActor
final class ScreenPreviewSource: TabPreviewProvider {
    private unowned let content: WorkspaceContentController

    init(content: WorkspaceContentController) { self.content = content }

    func previewImage(for tab: StripTabID, maxPixelSize: CGSize) async -> CGImage? {
        guard let screen = content.workspace.screens.first(where: { $0.id == tab.rawValue }),
              let pane = screen.defaultPane.flatMap(screen.pane) ?? screen.panes.first else { return nil }
        let selected = content.state.selection.selection(in: pane.id)
            ?? (pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex].id : pane.tabs.first?.id)
        guard let key = selected else { return nil }
        let cache = content.services.cache
        return await TabPreviewSource.shown(cache.previewImage(for: key, maxPixelSize: maxPixelSize), key: key, cache: cache)
    }
}

public import AppKit
public import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign

/// The cmux item in the macOS menu bar (`app.showMenuBarIcon`, on by default; user 2026-10-27,
/// after Raycast's): a template cmux icon, with a dot while an agent acts through Computer Use
/// (``computerUseActive``), whose menu (``MenuBarMenuSpec``) shows the Unread and Active chats
/// (each by its name and workspace), opens cmux, shows the account and the agents that work or wait,
/// and offers help, cmux's community, updates, logs and Quit. Active Computer Use controls live
/// exclusively in the dedicated ``ComputerUseStatusItem`` so Computer Use never appears in two menu
/// bars at once. Every fixed row runs a registry action.
///
/// The menu is built as it opens (`menuNeedsUpdate`) from ``MenuBarExtraHost``, so nothing is read
/// or observed while it is closed; while open, its chat rows follow the chats. The App's services own one; it shows while the setting is on.
/// Background mode (``BackgroundActivation``) uses this item instead of adding a second one.
@MainActor
public final class MenuBarExtra: NSObject, NSMenuDelegate {
    private let registry: ActionRegistry
    private let icon: NSImage
    /// The icon with its Computer Use dot (``MenuBarIcon/image(badged:)``); nil draws no dot.
    private let badgedIcon: NSImage?
    private weak var host: (any MenuBarExtraHost)?
    private var item: NSStatusItem?
    /// Dedicated Computer Use status item shown while an agent session is active.
    private var computerUseItem: ComputerUseStatusItem?
    private var following: Task<Void, Never>?
    /// The chat rows' target (a row holds it weakly).
    private lazy var commands = MenuBarCommandTarget { [weak self] command in self?.run(command) }
    /// The open menu (its chat rows follow the chats), nil while closed.
    private weak var openMenu: NSMenu?
    /// Follows the chats while the menu is open (``followChats(in:)``), so a chat renamed,
    /// answered or finished while the menu shows reads right at once; nil while it is closed.
    private var chatFollowing: Task<Void, Never>?
    /// The compact load beside the icon (`app.menuBarLoad`).
    private let load = MenuBarLoadReadout()
    /// An agent acts through Computer Use now (it acted within the last 2 s): the icon shows its dot.
    /// Set by the App from the daemon's `computer-use-activity`; swapping the image is the whole cost.
    public var computerUseActive = false {
        didSet {
            guard computerUseActive != oldValue else { return }
            applyIcon()
            computerUseItem?.sync(active: computerUseActive)
        }
    }
    /// What keeps the Mac awake now, nil while nothing does: `KeepAwakeService` sets it each time its
    /// hold starts, ends or changes why, and the menu's Keeping Mac awake line reads it on open.
    public var keepingAwake: MenuBarMenuState.KeepingAwake?

    /// - Parameters:
    ///   - registry: Runs every row.
    ///   - icon: The item's image (``MenuBarIcon``, cmux-classic's); drawn as a template (monochrome, follows the menu bar).
    ///   - badgedIcon: The same with the Computer Use dot; nil never shows one.
    ///   - host: What the menu reads as it opens; held weakly.
    public init(registry: ActionRegistry, icon: NSImage, badgedIcon: NSImage? = nil, host: any MenuBarExtraHost) {
        self.registry = registry
        self.icon = icon
        self.badgedIcon = badgedIcon
        self.host = host
        icon.isTemplate = true
        icon.accessibilityDescription = NSRunningApplication.current.localizedName
        badgedIcon?.isTemplate = true
        badgedIcon?.accessibilityDescription = MenuBarExtraStrings.computerUseActive(NSRunningApplication.current.localizedName ?? "cmux")
        super.init()
        computerUseItem = ComputerUseStatusItem(registry: registry, icon: MenuBarIcon().computerUseImage(), host: host,
                                                commands: commands) { [weak self] in
            self?.floatingPreview
        }
    }

    /// The image the item shows now: the dot while an agent acts.
    private var currentIcon: NSImage { computerUseActive ? badgedIcon ?? icon : icon }

    private func applyIcon() {
        item?.button?.image = currentIcon
    }

    /// The worker's sessions changed: updates the dedicated Computer Use menu bar item.
    public func computerUseSessionsChanged() {
        computerUseItem?.sync(active: computerUseActive)
    }

    /// Whether the dedicated Computer Use menu bar item is currently shown.
    internal var isComputerUseShown: Bool { computerUseItem?.isShown ?? false }

    /// The floating Computer Use preview's Show/Hide row (`computerUse.floatingPreview`, prototype),
    /// installed by the panel's owner when it starts following (`ComputerUseFloatingPreview`); nil
    /// shows no row.
    public var floatingPreview: FloatingPreview?

    /// What the menu reads and runs for the floating Computer Use preview.
    public struct FloatingPreview {
        /// Nil while `computerUse.floatingPreview` is off (no row), else whether the panel shows now.
        public var shown: @MainActor () -> Bool?
        /// Shows or hides the panel (the row's Show or Hide Floating Preview).
        public var setShown: @MainActor (Bool) -> Void

        public init(shown: @escaping @MainActor () -> Bool?, setShown: @escaping @MainActor (Bool) -> Void) {
            self.shown = shown
            self.setShown = setShown
        }
    }

    /// The item is in the menu bar.
    public var isShown: Bool { item != nil }

    /// Shows the item while `app.showMenuBarIcon` is on, from the first load on, and tells
    /// `background` each time so background mode keeps exactly one way back in the menu bar.
    /// Event-driven (Observation): no polling, nothing runs while the setting stays put.
    public func follow(_ settings: SettingsController, background: BackgroundActivation) {
        following?.cancel()
        // task-owner: replaced by the next follow; ends with this item (the App's services)
        following = Task { [weak self, weak settings, weak background] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await shown in ObservationStream({ settings.snapshot.showMenuBarIcon }) {
                guard let self else { return }
                self.setShown(shown)
                background?.menuBarItemDidChange()
            }
        }
        followingLoad?.cancel()
        // task-owner: replaced by the next follow; ends with this item (the App's services)
        followingLoad = Task { [weak self, weak settings] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await on in ObservationStream({ settings.snapshot.menuBarLoad }) {
                guard let self else { return }
                self.showsLoad = on
            }
        }
    }

    private var followingLoad: Task<Void, Never>?

    /// The compact load beside the icon (`app.menuBarLoad`, off by default): this Mac's processor
    /// and memory use, read every ``MenuBarLoadReadout/interval`` while it is on and the item shows.
    public var showsLoad = false {
        didSet {
            guard showsLoad != oldValue else { return }
            syncLoad()
        }
    }

    /// Starts or stops the readout for ``showsLoad`` and whether the item shows.
    private func syncLoad() {
        load.follow(showsLoad ? item?.button : nil)
    }

    /// Puts the item in the menu bar or takes it out (idempotent).
    public func setShown(_ shown: Bool) {
        if shown { show() } else { hide() }
    }

    private func show() {
        guard item == nil else { return }
        // cmux-classic's item: variable length, image only, scaled down proportionally.
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.imageScaling = .scaleProportionallyDown
        statusItem.button?.image = currentIcon
        statusItem.button?.identifier = NSUserInterfaceItemIdentifier("cmux.menuBarExtra")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        item = statusItem
        syncLoad()
    }

    private func hide() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        syncLoad()
    }

    /// The menu is about to open: its rows for the state now.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        let state = state()
        MenuBarMenuBuilder(registry: registry).fill(menu, state: state, avatar: host?.menuBarAvatar, commands: commands,
                                                    chatImage: { [weak host] in host?.menuBarChatImage($0) },
                                                    extensionRows: host?.menuBarExtensionRows() ?? [])
    }

    public func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        followChats(in: menu)
    }

    public func menuDidClose(_ menu: NSMenu) {
        openMenu = nil
        chatFollowing?.cancel()
        chatFollowing = nil
    }

    /// While `menu` is open, a change to its chats (a rename, a new state, a chat that starts or
    /// stops waiting) rewords their rows in place, or refills the menu when the rows are no longer
    /// the same chats. Event-driven: Observation of the lane stores the host reads, nothing polls.
    private func followChats(in menu: NSMenu) {
        chatFollowing?.cancel()
        // task-owner: the open menu; cancelled in menuDidClose (and by the next open)
        chatFollowing = Task { [weak self, weak menu] in
            var shown: [[MenuBarMenuState.Chat]]?
            for await chats in ObservationStream({ [weak self] in self?.chatLists() ?? [] }) {
                guard let self, let menu, openMenu === menu else { return }
                defer { shown = chats }
                guard let shown, shown != chats else { continue }
                let builder = MenuBarMenuBuilder(registry: registry)
                if !builder.updateChats(in: menu, state: state(), chatImage: { [weak host] in host?.menuBarChatImage($0) }) {
                    menuNeedsUpdate(menu)
                }
            }
        }
    }

    /// The Unread and Active chats as the host has them now (what ``followChats(in:)`` watches).
    private func chatLists() -> [[MenuBarMenuState.Chat]] {
        guard let host else { return [] }
        return [host.menuBarUnread, host.menuBarRunning]
    }

    /// A chat row opens its chat in front; the Computer Use item's rows (``ComputerUseStatusItem``) run here too.
    private func run(_ command: MenuBarMenuSpec.Command) {
        guard let host else { return }
        switch command {
        case .openChat(let id):
            WindowActivation.activateApp()
            host.menuBarOpenChat(id)
        case .computerUseResume(let session):
            host.menuBarResumeComputerUse(session)
        case .computerUseShowCursor(let session):
            host.menuBarShowComputerUseCursor(session)
        case .computerUseFloatingPreview(let shown):
            floatingPreview?.setShown(shown)
        case .focusCmux:
            WindowActivation.activateApp()
            _ = registry.perform("showMainWindow", invocation: ActionInvocation(origin: .user))
            if !host.menuBarComputerUseSessions.isEmpty {
                _ = registry.perform("computerUseFocusCallingTerminal", invocation: ActionInvocation(origin: .user))
            }
        }
    }

    /// The most chats of one list the menu sends Rust, which shows the newest ``MenuBarMenuSpec/chatLimit``.
    public static let listLimit = 100

    /// What the menu shows now (also what a test or the CLI's dump would read).
    public func state() -> MenuBarMenuState {
        guard let host else { return MenuBarMenuState() }
        return MenuBarMenuState(account: host.menuBarAccount, agentsWorking: host.menuBarAgentsWorking,
                                agentsNeedingInput: host.menuBarAgentsNeedingInput, updateReady: host.menuBarUpdateReady,
                                showsGlobalKey: host.menuBarShowsGlobalKey,
                                computerUse: nil,
                                // Whole lists (up to `listLimit`): Rust sorts each newest first, then caps it.
                                unread: .init(host.menuBarUnread, limit: Self.listLimit), running: .init(host.menuBarRunning, limit: Self.listLimit),
                                keepingAwake: keepingAwake, signInBackend: host.menuBarSignInBackend)
    }
}

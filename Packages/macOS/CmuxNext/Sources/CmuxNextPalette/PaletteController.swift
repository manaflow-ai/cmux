public import AppKit
public import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSignposts

/// Which page the palette opens on.
public enum PaletteMode: Sendable, Hashable {
    case commands
    case keyboardShortcuts
    case workspaces
    case tabs
}

/// Owns the floating palette panel and wires the model to the registry and
/// the App's data sources.
///
/// Usage from the App:
/// ```swift
/// let palette = PaletteController(registry: registry, sources: sources)
/// palette.bindRegistryActions()   // Cmd-Shift-P, Cmd-P, shortcut search
/// ```
public final class PaletteController {
    public let registry: ActionRegistry
    public let model: PaletteModel
    public var sources: PaletteSources
    /// Additional rows the app hides from the registry page based on live Labs/debug state.
    public var hiddenActionIDs: (() -> Set<ActionID>)?

    public private(set) var isVisible = false
    /// Called synchronously when the panel opens (true) or closes (false),
    /// before any key-window change it causes, so the owner's focus overlay
    /// stack never lags the panel (plans/cmux-next/input-spec.md bug B7).
    /// The window is the one the panel is a child of, so the owner puts the
    /// overlay on the window the palette is actually over (W5, W6) instead
    /// of guessing it from the active window, which the palette's own
    /// `relativeTo:` and the key window can both disagree with.
    public var onVisibilityChange: ((Bool, NSWindow?) -> Void)?
    /// Work waiting for the palette's first open (``onFirstShow(_:)``); empty after it.
    private var firstShowWork: [@MainActor () -> Void] = []
    /// Work for each open (``onShows(_:)``).
    private var showWork: [@MainActor () -> Void] = []
    /// Main-thread phases of each open, request to committed first frame (the stall bench, `debug.timings`).
    public var onPresented: ((PaletteOpenTiming) -> Void)?
    /// The `systemUptime` timestamp of the input event that opens the palette
    /// (a key-down), or nil when no event caused the open (CLI, socket). Read
    /// at the start of each open so ``PaletteOpenTiming/input`` covers the key
    /// router's time before the palette runs.
    public var openingEventTimestamp: (() -> TimeInterval?)?
    private var openStarted: ContinuousClock.Instant?
    private var openInput: Duration = .zero
    private var modelReady: ContinuousClock.Instant?
    let registryRows = RegistryPaletteRows() // the command rows kept across opens: an open builds only the changed ones

    /// What the user acted on when the palette opened (`PaletteSources.context`).
    public private(set) var capturedTargets: [ActionTargetRef] = []
    /// Cmd-K on an action: records a new shortcut for it. Set its `editor`
    /// (the App's cmux.json writer) to enable it.
    public private(set) lazy var shortcutRecorder = PaletteShortcutRecorder(registry: registry, model: model)
    private var panel: PalettePanel?
    private weak var parentWindow: NSWindow?
    /// The view the palette centers on instead of its whole window (a chat's own pane, so a split opening beside it
    /// leaves the palette over that chat, not over the divider); nil centers on the window.
    private weak var anchorView: NSView?
    private var presentationGeneration = 0
    /// Until when the next lost keys step the palette aside instead of closing it (``stepAsideOnNextResign(within:)``).
    private var stepAsideArmedUntil: TimeInterval?
    /// When the palette stepped aside, while it is off screen with its pages kept (``isSteppedAside``).
    private var steppedAside: TimeInterval?

    public init(
        registry: ActionRegistry,
        sources: PaletteSources = PaletteSources(),
        frecencyPersistence: (any FrecencyPersisting)? = UserDefaultsFrecencyPersistence(),
        usage: (any PaletteUsageStore)? = nil
    ) {
        self.registry = registry
        self.sources = sources
        self.model = PaletteModel(usage: usage ?? LocalPaletteUsageStore(persistence: frecencyPersistence))
        // What an open's first frame does not show (the command page's workspaces and tabs)
        // loads once that frame is committed.
        model.afterFrame = { work in scheduleAfterFrameCommit(work) }
        model.onDismiss = { [weak self] in self?.hide() }
        // A command that refuses shows why on its row instead of beeping,
        // and the palette comes back on the same page.
        model.performer = { [registry] handler in registry.reportingRefusal(handler) }
        model.onRefusal = { [weak self] _ in self?.presentAgain() }
        model.onEditShortcut = { [weak self] id in self?.shortcutRecorder.begin(id) ?? false }
        model.onDropShortcutRecorder = { [weak self] in self?.shortcutRecorder.abandon() }
        model.scopePage = { [weak self] scope, context in self?.page(forScope: scope, context: context) }
        model.onAnnounce = { [weak self] text in
            guard let element = self?.panel else { return }
            NSAccessibility.post(element: element, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// Opens `scope` above the root (`palette.open`, a scope's shortcut).
    /// Returns false for a scope the graph does not have.
    @discardableResult
    public func show(scope: PaletteScopeID, query: String = "", relativeTo window: NSWindow? = nil) -> Bool {
        endStepAside()
        anchorView = nil
        configureScopes()
        guard model.navigation.graph.contains(scope) else { return false }
        markOpenStarted()
        captureContext()
        model.open(scope: scope, query: query)
        modelReady = .now
        present(relativeTo: window)
        return true
    }

    // MARK: Registry wiring

    /// Binds the palette's own catalog actions: Command Palette (toggle),
    /// Go to Workspace (Cmd-P, what is open now), Search (Cmd-Shift-A, everything) and Search
    /// Keyboard Shortcuts. Go to Tab is Search Tabs, which the App binds (`tab.search`).
    public func bindRegistryActions() {
        registry.bind("commandPalette") { [weak self] in self?.toggle(.commands) }
        registry.bind("palette.searchShortcuts") { [weak self] in self?.show(.keyboardShortcuts) }
        // The palette, the Settings button and `cmux settings clear-palette-history`.
        registry.bindEffect("palette.clearSearchHistory", effect: { [weak self] _ in
            self?.model.clearSearchHistory()
            return .done
        })
        // Cmd-Shift-A: Search, which adds history and agent chats to the open items
        // (search-everything-DESIGN.md section 10.1). The id predates the change; user key files name it.
        registry.bind("search.chats", invoke: { [weak self] invocation in
            self?.show(scope: PaletteScopeID.search, query: invocation["query"]?.stringValue ?? "")
        })
        if sources.workspaces != nil {
            // With a workspace (a palette row's typed ref, `palette.run`,
            // the CLI) it switches to it; without one it opens the page.
            registry.bind("goToWorkspace", invoke: { [weak self] invocation in
                if let workspace = invocation["workspace"]?.targetValue?.id ?? invocation["workspace"]?.stringValue {
                    guard let self, let source = self.sources.workspaces else { return }
                    // An id that names no workspace is refused, never a silent success. One lookup, no list.
                    guard source.hasWorkspace(id: workspace) else {
                        return self.registry.refuseNotFound(PaletteStrings.workspaceNotFound(workspace))
                    }
                    source.selectWorkspace(id: workspace)
                } else if self?.show(scope: PaletteScopeID.workspaces) != true {
                    // Cmd-P lists only what is open: workspaces, then their groups, panes and tabs.
                    self?.show(.workspaces)
                }
            })
        }
        registry.argumentCollector = { [weak self] id, invocation in
            self?.collectArguments(for: id, invocation: invocation)
        }
        registry.argumentAsker = { [weak self] id, invocation, ask in
            self?.collectArguments(for: id, invocation: invocation, asking: ask)
        }
    }

    /// Counts a run of `id` from any entrypoint toward palette ranking.
    public func recordUse(of id: ActionID) {
        model.recordUse("action:\(registry.canonicalID(for: id).rawValue)")
    }

    // MARK: Warm-up

    /// Runs `work` once, at the palette's first open from now on, after that open's frame is committed so the panel's
    /// first frame is not held up: work made ahead of something a palette row may open next (the app's web overlay pages,
    /// made on this sign of intent and not at launch, as `MenuTracking.onFirstMenu` does for menus).
    public func onFirstShow(_ work: @escaping @MainActor () -> Void) {
        firstShowWork.append(work)
    }

    /// Runs `work` at each palette open, after that open's frame is committed (as ``onFirstShow(_:)``): work made ahead
    /// of something a palette row may open next that is freed again when unused (the app's web overlay pages), so `work`
    /// makes it again or keeps it, and costs little when it is already made.
    public func onShows(_ work: @escaping @MainActor () -> Void) {
        showWork.append(work)
    }

    /// Loads the palette's localized string tables. Pure and thread-safe:
    /// call it off the main thread at launch so the first open does not
    /// read the tables from disk on the main thread.
    public nonisolated static func prewarmStrings() {
        _ = PaletteStrings.copyActionID
        for category in ActionCategory.allCases { _ = category.title }
    }

    /// Work of the first open, done ahead of it in steps (the App runs one
    /// step per idle moment after the first window shows), so the first open
    /// has its command page ready. The native panel and its views are made by
    /// `show`, never by this idle warm-up, because AppKit view construction
    /// can synchronously take the loader lock. Returns false when there is no
    /// further step.
    @discardableResult
    public func prepare(step: Int) -> Bool {
        guard !isVisible else { return false }
        switch step {
        case 0:
            // Keep the first idle pass free of AppKit construction. In
            // particular, PaletteContentView creates an NSTableView and can
            // enter AppKit metadata while dyld holds its loader lock.
            return true
        case 1:
            configureScopes()
            model.reset(to: commandsPage())
            return false
        default:
            return false
        }
    }

    // MARK: Presentation

    public func toggle(_ mode: PaletteMode = .commands, relativeTo window: NSWindow? = nil) {
        if isVisible {
            hide()
        } else {
            show(mode, relativeTo: window)
        }
    }

    /// Opens the palette over `window` (default: the key or main window).
    public func show(_ mode: PaletteMode = .commands, relativeTo window: NSWindow? = nil) {
        endStepAside()
        anchorView = nil
        configureScopes()
        markOpenStarted()
        captureContext()
        model.reset(to: page(for: mode))
        modelReady = .now
        present(relativeTo: window)
    }

    /// Opens the palette on `page` (a keyboard, menu or CLI run of an action
    /// the palette serves as a page), centered on `anchor` when given (a view in `window`), else on the window.
    public func show(page: PalettePageSpec, relativeTo window: NSWindow? = nil, anchor: NSView? = nil) {
        endStepAside()
        anchorView = anchor
        configureScopes()
        markOpenStarted()
        captureContext()
        model.reset(to: page)
        modelReady = .now
        present(relativeTo: window)
    }

    /// Opens the palette to collect the missing arguments of `id`, then runs
    /// it. Installed as the registry's `argumentCollector`, so a menu item or
    /// shortcut for an argument-taking action asks inline. `ask` also asks for
    /// one optional argument (``ActionRegistry/ask(_:_:_:)``: a menu Rename with
    /// no name asks for it here instead of in a separate dialog).
    public func collectArguments(for id: ActionID, invocation: ActionInvocation, asking ask: ActionArgumentAsk? = nil,
                                 relativeTo window: NSWindow? = nil) {
        guard let descriptor = registry.descriptor(for: id) else { return }
        endStepAside()
        // Without its arguments, an action that opens a scope opens it, as its palette row does.
        if ask == nil, invocation.arguments.isEmpty, let scope = scope(openedBy: id), show(scope: scope, relativeTo: window) { return }
        captureContext()
        let flow = PaletteArgumentFlow(registry: registry, descriptor: descriptor, targets: sources.targets,
                                       captured: capturedTargets, preview: sources.argumentPreview,
                                       swatches: sources.argumentSwatches, ask: ask, creators: sources.targetCreators)
        let effect = flow.effect(collected: invocation)
        if case .perform(let handler) = effect {
            // Nothing left to ask.
            handler()
            return
        }
        configureScopes()
        markOpenStarted()
        model.reset(to: effect, fallback: commandsPage())
        modelReady = .now
        present(relativeTo: window)
    }

    /// Captures the focused objects on open. An open palette keeps what it
    /// captured (its focus overlay hides the content below it).
    func captureContext() {
        guard !isVisible else { return }
        capturedTargets = sources.context?() ?? []
    }

    private func markOpenStarted() {
        openStarted = .now
        let now = ProcessInfo.processInfo.systemUptime
        if let stamp = openingEventTimestamp?(), stamp > 0, stamp <= now {
            openInput = .microseconds(Int64((now - stamp) * 1_000_000))
        } else {
            openInput = .zero
        }
    }

    private func present(relativeTo window: NSWindow?) {
        model.usage.prepare()
        let started = openStarted ?? .now
        let modelDone = modelReady ?? started
        let input = openInput
        openInput = .zero
        openStarted = nil
        modelReady = nil
        let createdPanel = panel == nil
        // The document window, never a Chromium page window over it (a child
        // window): hiding gives the keys back to the window, not the page.
        // `NSApplication.shared`: `NSApp` is nil in package-test processes.
        let app = NSApplication.shared
        var parent = topWindow(window ?? app.keyWindow.flatMap { $0 is PalettePanel ? nil : $0 })
        // A window off every screen (the render window of a page an agent drives in the background, whose page
        // window took the keys) is no anchor: clamped to the screen, the palette sat in its bottom-left corner.
        if let anchor = parent, !isOnAScreen(anchor) { parent = nil }
        if parent == nil { parent = topWindow(app.mainWindow).flatMap { isOnAScreen($0) ? $0 : nil } }
        let panel = self.panel ?? makePanel()
        let panelDone = ContinuousClock.now
        presentationGeneration += 1
        registry.context.insert(.paletteOpen)
        if isVisible {
            // Already open: switch pages in place.
            panel.makeKey()
            return
        }
        isVisible = true
        parentWindow = parent
        onVisibilityChange?(true, parent)
        let due = firstShowWork + showWork
        if !due.isEmpty {
            firstShowWork = []
            scheduleAfterFrameCommit { due.forEach { $0() } }
        }
        // The room (theme) of the window it opens over.
        (parent?.themeScope ?? .app).adopt(panel)
        let size = PaletteLayout.windowSize(model.experiments)
        panel.setFrame(frame(for: parent, size: size), display: false)
        if let parent, panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        // Without the keys while the app is inactive (ActiveAppKeyPanel).
        if panel.alphaValue < 1 { panel.alphaValue = 1 }
        panel.makeKeyAndOrderFront(nil)
        contentView?.focusField()
        contentView?.animateIn()
        if let onPresented {
            let presented = ContinuousClock.now
            // Timed at the frame commit that first shows the panel: right after Core Animation's commit observer
            // (CommitBoundary), before the after-frame work of the open (warm-ups, deferred provider loads), which
            // is not the open's cost. Not the turn's CATransaction completion: that waits for every animation added
            // after it in the turn (the search field's spinner while a provider loads), so an open was reported
            // hundreds of ms after its frame, or after a reader gave up on it.
            CommitBoundary().after { _ in
                let committed = ContinuousClock.now
                onPresented(PaletteOpenTiming(
                    input: input, model: started.duration(to: modelDone), panel: modelDone.duration(to: panelDone),
                    present: panelDone.duration(to: presented), commit: presented.duration(to: committed),
                    createdPanel: createdPanel))
            }
        }
    }

    /// Shows the palette again over the window it was closed from, on the
    /// page it closed on (a refused command's notice).
    private func presentAgain() {
        guard !isVisible else { return }
        steppedAside = nil
        model.didShowAgain()
        // Without a parent (opened while no window was key or main, as in a
        // no-activate run) `present` picks the key or main window again.
        present(relativeTo: parentWindow.flatMap { $0.isVisible ? $0 : nil })
    }

    /// Closes the palette. The parent window becomes key immediately so a
    /// command that runs right after sees the right focus; the panel fades
    /// out, then orders out.
    public func hide() {
        hide(restoringKey: true)
    }

    /// The panel while the palette is open (`debug.key` target `palette`).
    public var visiblePanel: NSWindow? { isVisible ? panel : nil }

    /// The search field's text as drawn while the palette is open (`debug.focus`), which a
    /// capture checks next to the model's `query`: the two can disagree.
    public var visibleFieldText: String? { isVisible ? contentView?.searchBar.field.stringValue : nil }

    /// Key-downs in the panel that reached `noResponder(for:)` (the system
    /// beep) since launch.
    public var unhandledKeyDowns: Int { panel?.unhandledKeyDowns ?? 0 }

    /// Whether `window` is the palette's panel.
    public func owns(_ window: NSWindow) -> Bool { window === panel }

    /// `restoringKey` is false when the panel already lost key to a click
    /// elsewhere: that window keeps the keys (plans/cmux-next/input-spec.md,
    /// bug B5: re-keying the parent stole the click's window).
    private func hide(restoringKey: Bool) {
        stepAsideArmedUntil = nil
        endStepAside()
        guard isVisible, let panel else { return }
        isVisible = false
        registry.context.remove(.paletteOpen)
        onVisibilityChange?(false, parentWindow)
        model.closeActionsMenu()
        shortcutRecorder.abandon()
        model.shortcutRecorder = nil
        model.hover(nil)
        model.didHide()
        presentationGeneration += 1
        let generation = presentationGeneration
        // Only a panel that has the keys gives them back.
        if restoringKey, panel.isKeyWindow, let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
        contentView?.animateOut { [weak self, weak panel] in
            guard let self, let panel, self.presentationGeneration == generation else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.contentView?.resetAnimations()
        }
    }

    // MARK: Stepping aside

    /// The longest the palette waits off screen. Its window's keys after that close it, as any hide does.
    static let stepAsideLimit: TimeInterval = 30 * 60

    /// Off screen with its pages, their state and their owner's session kept, until ``stepBackIfAside()``.
    public var isSteppedAside: Bool { steppedAside != nil }

    /// A page's pick that opens another window of the app for the person arms this (Connect to GitHub opens GitHub's
    /// page in the sign-in panel, cmux#55104). The next time the palette loses the keys, within `seconds`, it steps
    /// aside instead of closing. It leaves the screen as it is, and nothing is left, so the page's owner sees no
    /// close. The app calls ``stepBackIfAside()`` when that window ends.
    public func stepAsideOnNextResign(within seconds: TimeInterval = 5) {
        stepAsideArmedUntil = ProcessInfo.processInfo.systemUptime + seconds
    }

    /// The panel lost the keys (internal for the step-aside tests).
    func resignedKey() {
        let now = ProcessInfo.processInfo.systemUptime
        let armed = stepAsideArmedUntil.map { now <= $0 } ?? false
        stepAsideArmedUntil = nil
        guard armed, isVisible, let panel, let parentWindow, parentWindow.isVisible else {
            return hide(restoringKey: false)
        }
        isVisible = false
        registry.context.remove(.paletteOpen)
        onVisibilityChange?(false, parentWindow)
        model.closeActionsMenu()
        model.hover(nil)
        presentationGeneration += 1
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        contentView?.resetAnimations()
        steppedAside = now
    }

    /// The window the palette stepped aside for ended (the app's sign-in panel closed): after the frame that closes it
    /// (so that window has given up the keys), the palette comes back on the page it stepped aside on, over its window,
    /// with the page's rows as they are now. Past ``stepAsideLimit``, or with its window gone, it ends as a close.
    public func stepBackIfAside() {
        guard steppedAside != nil else { return }
        scheduleAfterFrameCommit { [weak self] in self?.stepBack() }
    }

    func stepBack() {
        guard let since = steppedAside else { return }
        guard ProcessInfo.processInfo.systemUptime - since <= Self.stepAsideLimit, let parentWindow, parentWindow.isVisible else {
            return endStepAside()
        }
        steppedAside = nil
        present(relativeTo: parentWindow)
        model.reload()
    }

    /// Ends a step-aside as a close: its pages are left, and their owner hears the cancel, as after ``hide()``.
    private func endStepAside() {
        guard steppedAside != nil else { return }
        steppedAside = nil
        shortcutRecorder.abandon()
        model.shortcutRecorder = nil
        model.didHide()
    }

    private var contentView: PaletteContentView? { panel?.contentView as? PaletteContentView }

    #if DEBUG
    func preparePanelForPreview(in scope: ThemeScope) {
        guard let panel, let contentView else { return }
        scope.adopt(panel)
        // AppKit's offscreen cache does not composite the glass-hosted palette. Use the
        // existing Reduce Transparency material with the same content and layout.
        contentView.glass.materialOverride = .opaque
        panel.backgroundColor = .windowBackgroundColor
        contentView.focusField()
    }
    #endif

    private func makePanel() -> PalettePanel {
        let panel = PalettePanel(size: PaletteLayout.windowSize(model.experiments))
        let content = PaletteContentView(model: model)
        content.autoresizingMask = [.width, .height]
        content.onPreferredSizeChange = { [weak self, weak panel] size in
            guard let self, let panel, self.isVisible else { return }
            // Keep the top edge fixed when density changes while open.
            var frame = panel.frame
            frame.origin.y += frame.height - size.height
            frame.origin.x += (frame.width - size.width) / 2
            frame.size = size
            panel.setFrame(frame, display: true)
        }
        content.onRecorderOption = { [weak self] option in self?.shortcutRecorder.choose(option) }
        panel.contentView = content
        panel.keyHandler = { [weak self, weak panel] event in self?.handleKeyDown(event, in: panel) ?? false }
        panel.onBecomeKey = { [weak self] in self?.contentView?.focusField() }
        panel.capturesKeyEquivalents = { [weak self] in self?.model.shortcutRecorder != nil }
        panel.capturesKeyEquivalent = { [weak self] event in
            guard let model = self?.model else { return false }
            if PaletteKeyMap.isActionsKey(event) { return model.selectedItem != nil || model.actionsMenu != nil }
            // Cmd-1 to Cmd-3 pick a scope bar segment, not the main menu's item, while the bar shows.
            if model.experiments.look.showsScopeBar, PaletteKeyMap.scopeSegment(for: event) != nil { return true }
            guard PaletteKeyMap.isCloseItem(event) else { return false }
            return model.currentPageOwnsCloseKey || model.selectedItem?.closeCommand != nil
        }
        // Shown without the keys (app inactive): the keys going to another
        // window closes it like a click outside.
        panel.onKeyElsewhere = { [weak self] in self?.hide(restoringKey: false) }
        panel.onResignKey = { [weak self] in
            // Clicking elsewhere closes the palette; the clicked window keeps the keys. A pick that
            // opened the app's own window for the person steps it aside instead (``stepAsideOnNextResign(within:)``).
            self?.resignedKey()
        }
        self.panel = panel
        return panel
    }

    /// The anchor view moved or changed size while the palette is open (its pane's layout): the palette follows it.
    public func anchorMoved() {
        guard isVisible, anchorView != nil, let panel else { return }
        let moved = frame(for: parentWindow, size: panel.frame.size)
        if moved != panel.frame { panel.setFrame(moved, display: true) }
    }

    /// Centered over the anchor view (``show(page:relativeTo:anchor:)``) or else the parent window, the card's top where
    /// Yab's field puts it (``PaletteLayout/cardTop(in:card:)``), clamped to the visible screen.
    private func frame(for parent: NSWindow?, size: CGSize) -> NSRect {
        let screen = parent?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        let anchor = anchorRect(in: parent) ?? parent?.frame ?? visible
        let top = PaletteLayout.cardTop(in: anchor.height, card: size.height - 2 * PaletteLayout.shadowMargin)
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY - top - size.height + PaletteLayout.shadowMargin)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return NSRect(origin: origin, size: size)
    }

    /// The anchor view's frame on screen while it is shown in `parent`, else nil.
    private func anchorRect(in parent: NSWindow?) -> NSRect? {
        guard let view = anchorView, let window = view.window, window === parent, !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    // MARK: Keys

    /// Maps a key-down in the panel to a palette command, else runs the navigation action it is bound to
    /// (``runsNavigationChord(_:)``). Returns true when the event was consumed (so the text field never sees it).
    /// `window`: the panel the key went to (the event's own window when nil).
    func handleKeyDown(_ event: NSEvent, in window: NSWindow? = nil) -> Bool {
        let window = window ?? event.window
        if model.shortcutRecorder != nil {
            return shortcutRecorder.handle(PaletteShortcutRecorder.shortcut(for: event, qwerty: registry.matchesQwertyPositions), keyCode: event.keyCode, event: event)
        }
        if Self.inputMethodOwns(event, in: window) { return false }
        // The v2 rail's categories (⌥↑ / ⌥↓), only while a rail shows.
        if let step = PaletteRailView.step(for: event), model.moveRail(by: step) { return true }
        // The v2 scope bar's segments (⌘1 All, ⌘2 This Workspace, ⌘3 Sessions), only while the bar shows.
        if model.experiments.look.showsScopeBar, let segment = PaletteKeyMap.scopeSegment(for: event) {
            model.chooseScopeSegment(segment)
            return true
        }
        let caret = Self.caret(in: window)
        guard let command = PaletteKeyMap.command(
            for: event,
            actionsMenuOpen: model.actionsMenu != nil,
            queryIsEmpty: model.query.isEmpty,
            registry: registry,
            hierarchical: model.currentPageIsHierarchical,
            caretAtEnd: caret.atEnd,
            caretAtStart: caret.atStart,
            selectedTogglesInPlace: model.selectedItem?.primary.togglesInPlace == true
        ) else { return runsNavigationChord(event) }
        return model.handle(command)
    }
}

/// Phases of one palette open on the main thread.
public struct PaletteOpenTiming: Sendable {
    /// The opening key-down's age when the palette began to open (the key
    /// router and action dispatch); zero without an input event.
    public var input: Duration = .zero
    /// Building the page's items and first results.
    public var model: Duration
    /// Creating the panel and its views (zero once it exists).
    public var panel: Duration
    /// Placing, ordering in and focusing the panel.
    public var present: Duration
    /// Layout, display and the Core Animation commit of the first frame.
    public var commit: Duration
    public var createdPanel: Bool

    public var total: Duration { model + panel + present + commit }
    /// Key-down to the committed first frame: ``input`` plus ``total``.
    public var keyToFrame: Duration { input + total }
}

/// `window`'s top ancestor (a Chromium page window's document window).
@MainActor private func topWindow(_ window: NSWindow?) -> NSWindow? {
    var top = window
    while let owner = top?.parent { top = owner }
    return top
}

/// Whether `window` overlaps a screen (true with no screens: nothing to check against).
@MainActor private func isOnAScreen(_ window: NSWindow) -> Bool {
    let screens = NSScreen.screens
    return screens.isEmpty || screens.contains { $0.frame.intersects(window.frame) }
}

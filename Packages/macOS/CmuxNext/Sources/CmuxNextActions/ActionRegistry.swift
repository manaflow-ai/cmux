public import AppKit
public import Observation
import os

/// A catalog descriptor joined with its bound handler, if any. The palette
/// and shortcut settings list entries; unbound entries have no handler yet.
public struct ActionEntry: Identifiable {
    public let descriptor: ActionDescriptor
    public let action: Action?

    public var id: ActionID { descriptor.id }
    public var isBound: Bool { action != nil }
}

/// Single registry of every action in the app.
///
/// The command palette searches it, menus are built from it, the window's
/// key router asks it first, and the debug socket performs by ID. Register
/// each behavior once here instead of wiring each surface separately.
///
/// Two layers: `descriptors` (the declarative catalog, see `ActionCatalog`)
/// and `actions` (handlers the App binds by ID). Shortcuts resolve as user
/// override, then the bound action's shortcut, then the descriptor default,
/// so menus, the key router, the palette, and settings show one value.
@Observable
public final class ActionRegistry {
    /// Actions with bound handlers, in registration order.
    public private(set) var actions: [Action] = []

    /// Catalog descriptors, in catalog order.
    public private(set) var descriptors: [ActionDescriptor] = []

    /// Focus and session facts published by the App. Drives availability and
    /// which of several actions sharing a default shortcut runs.
    public var context: ActionContext = []
    /// The facts an explicit target brings to a run (`--target pane:…` of an agent
    /// chat's pane: agentPaneFocused), so a script's run of a focus-gated action
    /// does not depend on what the person focuses. Published by the App.
    @ObservationIgnored public var targetContext: (@MainActor (ActionInvocation) -> ActionContext)?

    /// `app.shortcutLayout` is Keep QWERTY Positions: Command and Control shortcuts
    /// match by US QWERTY key position (``shortcuts(for:)``). Observable so
    /// global hot keys re-register. `SettingsApplier` sets it.
    public var matchesQwertyPositions = false

    /// User shortcut overrides (from `cmux.json` `shortcuts`). A stored nil
    /// removes the default shortcut.
    public internal(set) var shortcutOverrides: [ActionID: Shortcut?] = [:] {
        didSet { shortcutIndex = nil }
    }

    /// User chords (`["ctrl+b", "c"]` in cmux.json); an action with one has
    /// no single-key shortcut.
    public internal(set) var chordOverrides: [ActionID: ShortcutChord] = [:] {
        didSet { shortcutIndex = nil }
    }

    /// More keys for an action than its override (`{"any": [...]}` in
    /// cmux.json): each one key or a two-key chord, all running it too. The
    /// override stays the key menus show; replacing it clears these.
    public internal(set) var alternateShortcuts: [ActionID: [[Shortcut]]] = [:] {
        didSet { shortcutIndex = nil }
    }

    /// App and keybindings.json entries, after the defaults and cmux.json (`KeyBindingLoader`).
    public internal(set) var keyBindingLayers = KeyBindingLayers() { didSet { shortcutIndex = nil } }

    /// User key-routing tiers (`cmux.json` `shortcuts.tiers`), see `ActionKeyTier`.
    public internal(set) var keyTierOverrides: [ActionID: ActionKeyTier] = [:]
    /// Features an administrator turned off (`DisabledFeatures`, ActionRegistry+Policy).
    public var disabledFeatures: Set<ActionFeature> = [] { didSet { shortcutIndex = nil } }
    /// The trailing badges this registry drew for keys a menu item's key equivalent cannot hold (a chord, a numbered
    /// family), by item, so a refresh clears its own badge and never another one (`ActionRegistry+MenuShortcuts`).
    @ObservationIgnored let shortcutBadges = NSMapTable<NSMenuItem, NSString>.weakToStrongObjects()
    /// `experiments.menuStyleV2` (prototype; off is today's menus): `makeContextMenu` applies the v2
    /// content rules (ActionRegistry+ContextMenuStyle). The NSMenu stays a real NSMenu.
    @ObservationIgnored public var contextMenuStyleV2 = false
    /// Why a cmux.json setting turns `id` off now (`browser.import.enabled`), or nil. Such an action
    /// leaves the palette, menus and context menus, and a run is refused with this reason (the
    /// person's own choice, not `DisabledFeatures`). Owners add theirs with `addSettingOffReason` (docks, hang reports too).
    @ObservationIgnored public var settingOffReason: @MainActor (ActionID) -> String? = { _ in nil }
    /// Native onboarding mode guard: when set, only actions returning `true` may execute from menus,
    /// toolbars, sidebar buttons, context menus, palette, or keyboard shortcuts. Disallowed actions
    /// are also disabled in the macOS menu bar while onboarding is open.
    @ObservationIgnored public var onboardingActionAllowed: (@MainActor (ActionID, ActionInvocation) -> Bool)?
    /// Called when `perform(...)` rejects an action via `onboardingActionAllowed` (never on passive menu validation).
    @ObservationIgnored public var onOnboardingActionRejected: (@MainActor (ActionID, ActionInvocation) -> Void)?
    /// Debug-only actions: offered to the person only while Internal Developer Mode is on, to scripts
    /// wherever developer tools exist (`DebugActionGate`). The App installs the setting's read.
    @ObservationIgnored public var debugActions = DebugActionGate()
    /// The person's arrangement of each right-click menu (cmux.json `contextMenus.layouts`,
    /// ``ContextMenuLayout``); a menu without one is drawn as generated.
    public var contextMenuLayouts: [ActionMenuContext: ContextMenuLayout] = [:]
    /// Whether a whole right-click menu ends with Customize Menu… (cmux.json `contextMenus.showCustomizeItem`).
    public var showsCustomizeMenuItem = true
    /// Settings > Menus' menus as last built (``contextMenuEditorState()``).
    @ObservationIgnored var editorMenus: ContextMenuEditorMenu.Built?
    /// Called when a bound toggle's `paletteState` changes after its run returned (a cmux.json write that
    /// lands later): the open palette reads its rows again. The palette installs it.
    @ObservationIgnored public var paletteStateDidChange: (@MainActor () -> Void)?
    /// Customize Menu…: opens Settings > Menus on that menu. The App installs it; nil shows no row.
    @ObservationIgnored public var customizeMenu: (@MainActor (ActionMenuContext) -> Void)?
    /// The rows apps add to a whole right-click menu on `target` (`contributes.menus`): drawn
    /// after the built-in rows, before Customize Menu…, and read again at each open. The App installs it.
    @ObservationIgnored public var contributedMenuItems: (@MainActor (ActionMenuContext, ActionTargetRef) -> [NSMenuItem])?

    /// Whether a menu item's key equivalent may run `id` now. The App
    /// installs its `KeyRouter` here so menus follow the same tier rules as
    /// the window (browser focus mode, text fields). Nil allows everything.
    @ObservationIgnored public var menuKeyEquivalentGate: (@MainActor (ActionID) -> Bool)?
    /// Whether the binding table holds the workspaces-as-tabs keys (`KeyBindingDefaults.workspacesAsTabs`).
    /// The App reads its Debug tunable here; off (the default), the table, the shortcut list and its
    /// conflicts are the shipped ones.
    @ObservationIgnored public var includesWorkspaceTabKeys: @MainActor () -> Bool = { false }
    /// True while AppKit dispatches a key-down (a menu key equivalent), not
    /// a click in an open menu. The App installs it from its input dispatch context (`InputDispatchContext`), as
    /// ``dispatchingInputEvent``: `NSApp.currentEvent` keeps the last key after its dispatch, so a
    /// socket or CLI run after a key press would pass for one. False (the default) outside the App;
    /// replaceable in tests.
    @ObservationIgnored public var isDispatchingKeyDown: @MainActor () -> Bool = { false }
    /// The OS input event AppKit is dispatching now (inside `NSApplication.sendEvent`), nil
    /// between dispatches. The App installs it (`InputDispatchContext`: `sendEvent`'s event and the key router's own); the action
    /// signposts read it for a `user` run's `input_age_ms`. Nil (the default) records -1.
    @ObservationIgnored public var dispatchingInputEvent: @MainActor () -> NSEvent? = { nil }
    /// Times each run that does work (``ActionRunTiming``; `action.perform` / `action.commit`), and
    /// each gate (`action.gate`).
    let runTiming: any ActionRunTiming
    /// The end of the gate interval open now (`ActionRegistry+Signposts`), ended before anything
    /// else is timed so a gate never encloses the run it lets through.
    @ObservationIgnored var openGateEnd: (@MainActor () -> Void)?

    /// Collects missing required arguments (the palette installs itself
    /// here) and then calls `perform(_:invocation:)` again. When nil, the
    /// handler runs with what it has.
    @ObservationIgnored public var argumentCollector: (@MainActor (ActionID, ActionInvocation) -> Void)?
    /// Asks for one argument inline, also an optional one (the palette installs itself here), then
    /// calls `perform(_:invocation:)` again with it (`ask(_:_:_:)`).
    @ObservationIgnored public var argumentAsker: (@MainActor (ActionID, ActionInvocation, ActionArgumentAsk) -> Void)?
    /// Called while a choices submenu (`ContextMenuEntry.choices`) is open:
    /// with the hovered value (action, argument name, value, target), and
    /// with a nil value when the menu closes. The App previews themes here.
    @ObservationIgnored public var choicePreview: (@MainActor (ActionID, String, String?, ActionTargetRef?, _ machineID: String?) -> Void)?
    /// Live previews by action (`ActionRegistry+Preview`) and the one on screen.
    @ObservationIgnored var previews: [ActionID: ActionPreview] = [:]
    @ObservationIgnored var activePreview: ActivePreview?
    /// Every known value of a suggested argument (`ActionSuggestions.source`),
    /// supplied by the App.
    @ObservationIgnored public var argumentSuggestions: (@MainActor (String) -> [ActionEnumCase])?
    /// A suggested argument's choices submenu items when the App lists them live (the installed editors of
    /// Open In ▸) instead of the catalog's `pinned`; nil for a source it does not list, which keeps `pinned`.
    @ObservationIgnored public var menuChoices: (@MainActor (String) -> [ActionEnumCase]?)?
    /// A suggested argument whose values are not read yet (a list the daemon has not answered):
    /// the load that answers them, which the palette's step awaits under its loading state instead
    /// of opening on an empty list. Nil, or a nil load, when ``argumentSuggestions`` already has them.
    @ObservationIgnored public var argumentSuggestionsLoad: (@MainActor (String) -> (@MainActor () async -> [ActionEnumCase])?)?
    /// Shortcut recorders open now (`ShortcutRecorder`); any open one sets `.recordingShortcut`.
    @ObservationIgnored var openShortcutRecorders: Set<ObjectIdentifier> = []
    /// Whether free text is a valid value of a suggested argument (a theme
    /// Ghostty accepts); nil accepts any non-empty text.
    @ObservationIgnored public var argumentValidation: (@MainActor (String, String) -> Bool)?
    /// The current value of a choices submenu's argument for a target, shown with a checkmark.
    @ObservationIgnored public var choiceState: (@MainActor (ActionID, ActionTargetRef?) -> String?)?
    @ObservationIgnored public var targetChoices: (@MainActor (_ action: ActionID, _ kind: ActionTargetKind, _ target: ActionTargetRef?) -> ActionTargetChoices?)?
    @ObservationIgnored public let rowSubmenus = ActionRowSubmenus() // Screen Sharing ▸ (ActionRowSubmenus.swift)

    /// Old IDs folded into canonical IDs on register and lookup.
    @ObservationIgnored public private(set) var aliases: [ActionID: ActionID] = [:]

    /// Ways past an unavailable reason that a person's own gesture may take (``ActionRecovery``),
    /// asked in order with the action and its current reason; the first non-nil answer wins.
    @ObservationIgnored public var unavailableRecoveries: [@MainActor (_ action: ActionID, _ reason: String) -> ActionRecovery?] = []
    /// Ways to hold a person's run whose handler refused for a reason that passes by itself (cmux still
    /// starting), asked in order with the run's action, invocation and reason. One that returns true
    /// keeps the run to perform later, and the refusal is not shown (`refuse(_:quiet:)`). The CLI,
    /// MCP, scripts and pages are refused as before.
    @ObservationIgnored public var refusalDeferrals: [@MainActor (_ action: ActionID, _ invocation: ActionInvocation, _ reason: String) -> Bool] = []
    /// The person's innermost run whose handler runs now, while any ``refusalDeferrals`` is set.
    @ObservationIgnored var personRun: PersonRun?
    /// Writes a Copy row's text (the App's `AppActionContext.copy`): to the general pasteboard; a test,
    /// whose host may reach no pasteboard, records it instead.
    @ObservationIgnored public var copyText: @MainActor (String) -> Void = { NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string) }
    /// Sees every `refuse(_:quiet:)` reason and whether it is quiet (the App logs it; a loud one shows the HUD).
    @ObservationIgnored public var refusalObserver: (@MainActor (_ reason: String, _ quiet: Bool) -> Void)?
    /// Sees the remote half of an ``ActionEffect`` fail after its local change was rolled back, with
    /// the localized notice, for a run no caller waits on (a keyboard, menu or palette run): the App
    /// shows it where it shows refusals. A capturing caller (the control socket) reports it itself.
    @ObservationIgnored public var remoteFailureObserver: (@MainActor (_ action: ActionID, _ notice: String) -> Void)?
    /// Runs of ``ActionEffect/waiting(_:_:)`` effects since launch, by action and reason: the
    /// actions that still show nothing until a reply (`debug.action_budget`, the latency report).
    @ObservationIgnored public internal(set) var waitingRuns: [ActionID: [ActionWait: Int]] = [:]

    /// Confirms destructive actions run from the keyboard, menu, or palette
    /// (`ActionRegistry+Confirmation`). Nil refuses them.
    @ObservationIgnored public var confirmationPresenter: ConfirmationPresenter?

    /// Wraps every handler run with its invocation. The App routes the run
    /// to the machine that owns the invocation's explicit target.
    @ObservationIgnored public var invocationScope: (@MainActor (ActionInvocation, () -> Void) -> Void)?
    /// Each sees every handler run just before it runs, with the run's effective origin (a run
    /// nested in a CLI run is the CLI's): the sidebar animates only changes its user asked for.
    @ObservationIgnored public var willRunObservers: [@MainActor (ActionID, ActionOrigin) -> Void] = []
    /// What the App's top pages mean for runs (``install(_:)``); nil: no top pages.
    @ObservationIgnored public internal(set) var topPageRules: ActionTopPageRules?
    /// Sees every handler run after it ran (the tips card's local usage flags).
    @ObservationIgnored public var runObserver: (@MainActor (ActionID, ActionInvocation) -> Void)?
    /// The key window's claim on a run (``KeyWindowRoute``), asked first by `perform` and menu validation.
    @ObservationIgnored public var keyWindowRoute: (@MainActor (ActionID, ActionInvocation) -> KeyWindowRoute?)?
    @ObservationIgnored public internal(set) var isCapturingRefusal = false
    @ObservationIgnored var capturedRefusal: String?
    /// The captured refusal said an explicit target names nothing.
    @ObservationIgnored var capturedRefusalIsNotFound = false
    /// A caller shows refusals itself (the palette): no beep, but unlike
    /// capturing, destructive actions still ask for confirmation.
    @ObservationIgnored public internal(set) var isReportingRefusal = false
    @ObservationIgnored var reportedRefusal: String?
    @ObservationIgnored var capturedWork: [ActionWork]?
    /// The value-producing tasks among ``capturedWork`` (`track(result:)`).
    @ObservationIgnored var capturedResults: [ActionResultWork]?
    @ObservationIgnored private var indexByID: [ActionID: Int] = [:]
    @ObservationIgnored var descriptorIndexByID: [ActionID: Int] = [:]
    /// Keycaps read with no kept answer (``shortcutKeycaps(for:)``), for the cache tests.
    @ObservationIgnored internal(set) var keycapsBuilds = 0
    @ObservationIgnored var shortcutIndex: ShortcutIndex? {
        didSet { if shortcutIndex == nil { askToWarmBindingTable() } }
    }
    /// Builds a stale key-binding table before a key needs it (TYPING UNDER LOAD F3: the first key after a
    /// change paid for `makeTable()`, 27.6 ms on the main thread). The App gives it a budgeted background batch
    /// on its main-thread scheduler, which yields to a person's input; nil (tests, tools): the first key builds
    /// the table, as before.
    @ObservationIgnored public var warmBindingTable: (@MainActor (@escaping @MainActor () -> Void) -> Void)? {
        // A new hook drops the old one's queued work: ask again through the new one.
        didSet { bindingTableWarmQueued = false; if shortcutIndex?.bindingTable == nil { askToWarmBindingTable() } }
    }
    /// The icon pack's drawing that stands in for an SF Symbol at a point size, or nil to draw the symbol: catalog
    /// rows (``rowIcon(_:)``) then draw the glyph the palette and hand-built menus draw (Leo 2026-11-09, of the fork:
    /// "and this fork symbol is so bad"). The App passes `NSImage.packOverride`; this core target cannot read the pack.
    @ObservationIgnored public var symbolOverride: (@MainActor (String, CGFloat) -> NSImage?)?
    /// A warm is queued and has not run yet: further changes need no second one.
    @ObservationIgnored private var bindingTableWarmQueued = false

    private func askToWarmBindingTable() {
        guard let warm = warmBindingTable, !bindingTableWarmQueued else { return }
        bindingTableWarmQueued = true
        warm { [weak self] in
            guard let self else { return }
            self.bindingTableWarmQueued = false
            _ = RegistryKeyBindings(self).table
        }
    }

    /// An empty registry with no catalog whose runs are not timed.
    public convenience init() {
        self.init(catalog: [])
    }

    /// A registry seeded with `catalog` whose runs are not timed (``NoActionRunTiming``): a
    /// test's registry writes no signposts and adds no run-loop observer.
    ///
    /// A separate symbol, not a default argument of ``init(catalog:aliases:runTiming:)``: objects
    /// compiled before the timing was injected call this one (warm fleet build trees link them).
    ///
    /// - Parameters:
    ///   - catalog: The descriptors.
    ///   - aliases: Old ids folded into canonical ids.
    public convenience init(catalog: [ActionDescriptor], aliases: [ActionID: ActionID] = [:]) {
        self.init(catalog: catalog, aliases: aliases, runTiming: NoActionRunTiming())
    }

    /// A registry seeded with `catalog` whose runs `runTiming` times.
    ///
    /// - Parameters:
    ///   - catalog: The descriptors (``ActionCatalog/all`` in the App).
    ///   - aliases: Old ids folded into canonical ids.
    ///   - runTiming: Times every run that does work. The App passes ``SignpostActionRunTiming``
    ///     at its composition root; tests pass a recorder.
    public init(catalog: [ActionDescriptor], aliases: [ActionID: ActionID] = [:],
                runTiming: any ActionRunTiming) {
        self.aliases = aliases
        self.runTiming = runTiming
        seed(catalog)
    }

    // MARK: - Catalog

    /// Adds or replaces descriptors by ID.
    public func seed(_ newDescriptors: [ActionDescriptor]) {
        for descriptor in newDescriptors {
            if let index = descriptorIndexByID[descriptor.id] {
                descriptors[index] = descriptor
            } else {
                descriptorIndexByID[descriptor.id] = descriptors.count
                descriptors.append(descriptor)
            }
        }
        shortcutIndex = nil
    }

    public func canonicalID(for id: ActionID) -> ActionID {
        aliases[id] ?? id
    }

    public func descriptor(for id: ActionID) -> ActionDescriptor? {
        descriptorIndexByID[canonicalID(for: id)].map { descriptors[$0] }
    }

    /// Every descriptor joined with its handler, plus bound actions that have
    /// no descriptor (as `.other`), in catalog then registration order.
    public var entries: [ActionEntry] {
        var result = descriptors.map { ActionEntry(descriptor: $0, action: action(for: $0.id)) }
        for action in actions where descriptorIndexByID[action.id] == nil {
            result.append(ActionEntry(descriptor: Self.synthesizedDescriptor(for: action), action: action))
        }
        return result
    }

    /// Title shown in every surface: the catalog title, else the bound title.
    public func title(for id: ActionID) -> String? {
        descriptor(for: id)?.title ?? action(for: id)?.title
    }

    // MARK: - Binding

    /// Ids bound twice without an `unbind` (two owners; the newer silently wins). Checked by the
    /// `noActionIsBoundTwice` test, never trapped; the app logs a fault. A real bind replacing a
    /// ``bindUnavailable(_:reason:)`` placeholder is no duplicate; anything else bound twice is.
    public private(set) var duplicateBindings: [ActionID] = []
    private var placeholders: Set<ActionID> = []
    @ObservationIgnored private var replacedPlaceholder: Action? // a placeholder a real bind replaces now: `register` keeps its rules
    /// Inside ``bindingFallbacks(_:_:)``: each bind is a fallback a later bind replaces, as a placeholder.
    @ObservationIgnored private var bindsFallbacks = false

    /// Runs `binds`; when `fallback`, each binding it makes is one a later bind replaces with no duplicate (the
    /// catalog request rows at launch, before the binders the App runs after its first frame).
    public func bindingFallbacks(_ fallback: Bool, _ binds: () -> Void) { bindsFallbacks = fallback; defer { bindsFallbacks = false }; binds() }

    /// Ids a handler tried to bind that the catalog does not have, in bind order: a typo, or an
    /// action the Rust source has that the pinned app FFI release does not carry yet (a Swift
    /// step B landed before its re-pin, docs/ci/app-ffi-release.md). The bind returns false and
    /// the action stays unbound. Checked by the `everyBoundActionIsInTheCatalog` test, never
    /// trapped: a Debug build must still launch on a catalog that lags its Swift; the app logs a
    /// fault.
    public private(set) var uncataloguedBindings: [ActionID] = []

    /// One owner per action, and every bound id in the catalog: tests check both (`noActionIsBoundTwice`,
    /// `everyBoundActionIsInTheCatalog`); at runtime a Debug dogfood build must not crash, so only a fault.
    public func logBindingProblems() {
        for (problem, ids) in [("bound twice", duplicateBindings), ("not in the catalog, left unbound", uncataloguedBindings)] where !ids.isEmpty {
            Logger(subsystem: "com.cmuxterm.app.next", category: "actions").fault("actions \(problem, privacy: .public): \(ids.map(\.rawValue).joined(separator: ", "), privacy: .public)")
        }
    }

    /// The descriptor a bind takes for `id`, or nil (noting `id` in ``uncataloguedBindings``)
    /// when the catalog does not have it.
    func bindingDescriptor(for id: ActionID) -> ActionDescriptor? {
        guard let descriptor = descriptor(for: id) else { uncataloguedBindings.append(id); return nil }
        return descriptor
    }

    func noteBinding(_ id: ActionID, placeholder: Bool) {
        let canonical = canonicalID(for: id)
        if indexByID[canonical] != nil, !placeholders.contains(canonical) { duplicateBindings.append(id) }
        replacedPlaceholder = !placeholder && !bindsFallbacks && placeholders.contains(canonical) ? action(for: canonical) : nil
        if placeholder || bindsFallbacks { placeholders.insert(canonical) } else { placeholders.remove(canonical) }
    }

    /// Registers `action`, replacing any action with the same ID. Legacy IDs
    /// are folded into their canonical ID.
    public func register(_ action: Action) {
        let id = canonicalID(for: action.id)
        var stored = id == action.id ? action : action.withID(id)
        if let replaced = replacedPlaceholder.take(), replaced.id == id { stored = stored.keepingRules(of: replaced) } // the launch fallback's rules
        // Interned here, when bound, so a run's timing looks nothing up (ActionBudgetMonitor).
        stored.timingIndex = runTiming.intern(id)
        if let index = indexByID[id] {
            actions[index] = stored
        } else {
            indexByID[id] = actions.count
            actions.append(stored)
        }
        shortcutIndex = nil
    }

    /// Binds a handler to a catalog descriptor, taking title, keywords, and
    /// shortcut from the descriptor. Returns false when `id` is not in the
    /// catalog (register an `Action` for ad hoc actions).
    @discardableResult
    public func bind(
        _ id: ActionID,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        argumentHandler: (@MainActor (String) -> Void)? = nil,
        handler: @escaping @MainActor () -> Void
    ) -> Bool {
        bind(id, isEnabled: isEnabled, argumentHandler: argumentHandler, invoke: nil, handler: handler)
    }

    /// Binds a typed handler that receives the target and arguments.
    @discardableResult
    public func bind(
        _ id: ActionID,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        invoke: @escaping @MainActor (ActionInvocation) -> Void
    ) -> Bool {
        bind(id, isEnabled: isEnabled, argumentHandler: nil, invoke: invoke, handler: {})
    }

    private func bind(
        _ id: ActionID,
        isEnabled: @escaping @MainActor () -> Bool,
        argumentHandler: (@MainActor (String) -> Void)?,
        invoke: (@MainActor (ActionInvocation) -> Void)?,
        handler: @escaping @MainActor () -> Void
    ) -> Bool {
        guard let descriptor = bindingDescriptor(for: id) else { return false }
        noteBinding(descriptor.id, placeholder: false)
        register(Action(
            id: descriptor.id,
            title: descriptor.title,
            keywords: descriptor.keywords,
            isEnabled: isEnabled,
            argumentHandler: argumentHandler,
            invoke: invoke,
            handler: handler
        ))
        return true
    }

    /// Removes the handler for `id`. The descriptor stays in the catalog.
    public func unbind(_ id: ActionID) {
        let id = canonicalID(for: id)
        placeholders.remove(id)
        guard let index = indexByID[id] else { return }
        actions.remove(at: index)
        indexByID = Dictionary(uniqueKeysWithValues: actions.enumerated().map { ($1.id, $0) })
        shortcutIndex = nil
    }

    public func action(for id: ActionID) -> Action? {
        indexByID[canonicalID(for: id)].map { actions[$0] }
    }

    public func isBound(_ id: ActionID) -> Bool {
        indexByID[canonicalID(for: id)] != nil
    }

    // MARK: - Availability

    /// Whether the action applies in `context` (default: the current one): policy allows it, its
    /// required context is present, and it is not debug-only without developer tools (`DevTools`).
    /// A debug-only action is offered to the person only while Internal Developer Mode is on (`debugActions`).
    public func isAvailable(_ id: ActionID, in context: ActionContext? = nil) -> Bool {
        isAvailable(id, in: context, debugActionsOffered: debugActions.offeredToPerson)
    }

    /// `isAvailable(_:in:)`, with whether debug-only actions are offered to this run decided by the caller.
    private func isAvailable(_ id: ActionID, in context: ActionContext?, debugActionsOffered: Bool) -> Bool {
        guard let descriptor = descriptor(for: id) else { return isBound(id) }
        return ActionFeature.turnedOff(descriptor, in: disabledFeatures) == nil && settingOffReason(descriptor.id) == nil
            && Self.isAvailable(descriptor, in: context ?? self.context, debugActionsOffered: debugActionsOffered)
    }

    /// `isAvailable(_:in:)` with the facts the invocation's explicit target
    /// implies (`ActionContext.implied(by:)`).
    /// A run through the control socket (the CLI, MCP) reaches a debug-only action wherever developer
    /// tools exist; Internal Developer Mode only decides what the person is offered (`DebugActionGate`).
    public func isAvailable(_ id: ActionID, for invocation: ActionInvocation) -> Bool {
        let debug = invocation.viaControlSocket ? debugActions.devTools : debugActions.offeredToPerson
        let base = (invocation.keyContext ?? context).union(ActionContext.implied(by: invocation))
        // Asked only when the target is explicit and the run lacks a required fact.
        guard invocation.target != nil, let required = descriptor(for: id)?.requires, !base.isSuperset(of: required),
              let facts = targetContext?(invocation) else { return isAvailable(id, in: base, debugActionsOffered: debug) }
        return isAvailable(id, in: base.union(facts), debugActionsOffered: debug)
    }

    /// `isAvailable(_:for:)` for a run from outside the app (the CLI, MCP): a `pane:` or `tab:`
    /// target decides the facts it brings (`ActionContext.decidedByPaneOrTabTarget`) itself, so
    /// another agent chat or canvas that has the keyboard never stands in for the target's. A
    /// script's Set Agent Chat Model on a terminal pane is refused here, before anything runs,
    /// whatever the person focuses. The App's own runs on a chat's tab (its header, from a chat
    /// that may sit in no pane) keep `isAvailable(_:for:)`.
    public func isAvailable(_ id: ActionID, forScript invocation: ActionInvocation) -> Bool {
        guard let kind = invocation.target?.kind, kind == .pane || kind == .tab,
              let required = descriptor(for: id)?.requires, !required.isDisjoint(with: .decidedByPaneOrTabTarget),
              let targetContext else { return isAvailable(id, for: invocation) }
        let base = (invocation.keyContext ?? context).union(ActionContext.implied(by: invocation))
            .subtracting(.decidedByPaneOrTabTarget)
        let debug = invocation.viaControlSocket ? debugActions.devTools : debugActions.offeredToPerson
        return isAvailable(id, in: base.union(targetContext(invocation).intersection(.decidedByPaneOrTabTarget)),
                           debugActionsOffered: debug)
    }

    /// `debugActionsOffered`: whether this run may reach a debug-only action (`DebugActionGate`).
    public static func isAvailable(_ descriptor: ActionDescriptor, in context: ActionContext, debugActionsOffered: Bool) -> Bool {
        if descriptor.isDebugOnly && !debugActionsOffered { return false }
        return context.isSuperset(of: descriptor.requires)
    }

    /// Bound, available in `context` (default: the current one), and its `isEnabled` predicate passes.
    public func canPerform(_ id: ActionID, in context: ActionContext? = nil) -> Bool {
        guard let action = action(for: id), isAvailable(id, in: context) else { return false }
        return action.isEnabled()
    }

    /// IDs of catalog actions without a handler. The App's conformance test
    /// asserts this is empty.
    public func unboundActionIDs() -> [ActionID] {
        descriptors.map(\.id).filter { !isBound($0) }
    }

    func bestCandidate(_ ids: [ActionID]) -> ActionID? {
        var best: (id: ActionID, specificity: Int)?
        for id in ids where canPerform(id) {
            let specificity = descriptor(for: id)?.requires.rawValue.nonzeroBitCount ?? 0
            if specificity > best?.specificity ?? Int.min {
                best = (id, specificity)
            }
        }
        return best?.id
    }

    @ObservationIgnored lazy var menuTarget = ActionMenuTarget(registry: self)
    /// Delegates of open choices submenus, released with their menu.
    @ObservationIgnored let choiceCoordinators = NSMapTable<NSMenu, ActionChoicesMenuCoordinator>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// A target of an argument's kind supplies that argument when the
    /// action does not act on that kind itself: right-clicking a browser
    /// profile and choosing New Tab with Browser Profile… uses that profile,
    /// while Merge Workspace Into… (which acts on a workspace) still asks
    /// for the other workspace, unless the argument names the target itself
    /// (`isSuppliedByTarget`: New Workspace in Space… on a right-clicked Space).
    public static func target(of invocation: ActionInvocation, supplies argument: ActionArgument, for descriptor: ActionDescriptor) -> Bool {
        guard case .target(let kind) = argument.kind, let target = invocation.target else { return false }
        return target.kind == kind && (argument.isSuppliedByTarget || !descriptor.targets.contains(kind))
    }

    static func synthesizedDescriptor(for action: Action) -> ActionDescriptor {
        ActionDescriptor(
            id: action.id,
            title: action.title,
            keywords: action.keywords,
            defaultShortcut: action.shortcut,
            category: .other
        )
    }
}

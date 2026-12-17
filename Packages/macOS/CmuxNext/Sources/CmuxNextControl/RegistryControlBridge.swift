public import CmuxNextActions
import CmuxNextCompat
import CmuxNextSettings
import Observation

/// Connects the action registry to the control socket: publishes a catalog
/// snapshot to the router whenever descriptors, bindings, shortcut
/// overrides or unavailable reasons change (and just the context bits on
/// focus changes), and runs `action.run` requests through
/// `ActionRegistry.perform` on the main actor.
///
/// The catalog is cached (GPU audit 2026-10-21, offender 3: a new workspace
/// rebuilt it, about 34 ms of main thread). The per-action info, with its
/// shortcut text, is built inside an observation, so a change to anything
/// the build reads (descriptors, bindings, shortcut and chord overrides,
/// disabled features) rebuilds it. Unavailable reasons read app state, such
/// as the sidebar document a new workspace changes, so they are observed
/// apart, each action's on its own: a change there re-reads only the reasons
/// of the actions that read it (SWITCH STALL: every workspace switch re-read
/// all of them, 5 ms, and rebuilt the published catalog, 3.5 ms), patches
/// those in the published catalog, and publishes only when one differs.
/// Changes in one main-actor turn coalesce into one refresh.
@MainActor
public final class RegistryControlBridge: ControlActionExecutor {
    public let registry: ActionRegistry
    private var router: ControlRouter?
    /// The current observation chain (state-audit R1): each attach starts a
    /// new epoch and detach ends it. A chain armed under an older epoch fires
    /// once more at most and then stops, so detach then attach never leaves
    /// two chains republishing every change.
    private var epoch = 0
    private var isObserving = false
    /// The armed trackings: the catalog's structure, the context mask, each action's reason (by index). Each ends when
    /// replaced or on ``detach()``.
    private var structureTracking: CancellableTracking.Held?
    private var contextTracking: CancellableTracking.Held?
    private var reasonTrackings: [Int: CancellableTracking.Held] = [:]
    /// The last built catalog; nil until the first attach.
    private var built: BuiltCatalog?
    private var structureIsStale = true
    /// Every action's reason must be read again (the first build, new ids, a new attach).
    private var reasonsAreStale = true
    private var refreshIsScheduled = false
    /// The current arming of the structure observation; an arming that is no
    /// longer current is ignored when it fires.
    private var structureArming = 0
    /// The reason observations' generation: a full read arms one per action
    /// under a new one, and a firing of an older one is ignored. Each reads
    /// the bound actions, so a binding change fires all of them once.
    private var reasonsGeneration: UInt64 = 0
    /// The actions whose reason observation fired since the last refresh.
    private let firedReasons = FiredReasons()
    /// How many times the per-action info was built, the reasons were read
    /// (a refresh that read any), the reasons read one by one, and a reason
    /// observation fired (tests).
    private(set) var structureBuilds = 0
    private(set) var reasonReads = 0
    private(set) var reasonEntryReads = 0
    var reasonFirings: Int { firedReasons.firings }

    public init(registry: ActionRegistry) {
        self.registry = registry
    }

    /// Publishes the current catalog to `router` and keeps it current.
    public func attach(to router: ControlRouter) {
        self.router = router
        if !isObserving {
            // Nothing was observed while detached: build everything again.
            isObserving = true
            epoch += 1
            structureIsStale = true
            reasonsAreStale = true
            observeContext(epoch: epoch)
        }
        refresh(publish: true)
    }

    public func detach() {
        router = nil
        isObserving = false
        epoch += 1
        // Nothing is observed while detached: end the armed trackings (left armed, each stayed in the registry's
        // registrars and the app state the reasons read, and an attach armed another set beside them).
        (structureTracking, contextTracking, reasonTrackings) = (nil, nil, [:])
    }

    /// Brings the cache up to date and publishes it when it changed (or
    /// when `publish`, for a newly attached router).
    private func refresh(publish: Bool = false) {
        refreshIsScheduled = false
        guard isObserving else { return }
        var changed = publish
        var rebuilt = false
        if structureIsStale || built == nil {
            structureIsStale = false
            let previous = built
            var next = buildObservingStructure()
            if let previous, previous.ids == next.ids, !reasonsAreStale {
                // The same actions: keep their reasons and their armed
                // observations (arming another would leave the old one
                // registered: an observation ends only when it fires). A
                // binding change fired them all, so they are read below.
                next.apply(reasons: previous.reasons)
            } else {
                reasonsAreStale = true
            }
            built = next
            changed = true
            rebuilt = true
        }
        // `built` is patched in place (no second copy of the actions next to the published one).
        if reasonsAreStale, let ids = built?.ids {
            reasonsAreStale = false
            reasonsGeneration &+= 1
            _ = firedReasons.take(generation: reasonsGeneration)
            reasonReads += 1
            reasonTrackings = [:]
            let reasons = ids.enumerated().map { readObservingReason(at: $0.offset, id: $0.element) }
            if built?.apply(reasons: reasons) == true { changed = true }
        } else if let ids = built?.ids {
            let fired = firedReasons.take(generation: reasonsGeneration)
            if !fired.isEmpty { reasonReads += 1 }
            for index in fired {
                guard let id = ids[checked: index] else { continue }
                let reason = readObservingReason(at: index, id: id)
                if built?.setReason(reason, at: index) == true { changed = true }
            }
        }
        guard changed, let current = built else { return }
        // Only a reason changed: the bridge knows the actions differ, so the
        // router skips its comparison of every action.
        router?.updateCatalog(current.catalog(contextMask: registry.context.rawValue), actionsChanged: rebuilt || publish ? nil : true)
    }

    private func scheduleRefresh() {
        guard !refreshIsScheduled else { return }
        refreshIsScheduled = true
        // task-owner: one coalesced catalog refresh; does nothing once detached (isObserving)
        Task { @MainActor [weak self] in self?.refresh() }
    }

    /// Builds the per-action info under observation: whatever the build
    /// reads from the registry marks the structure stale when it changes.
    private func buildObservingStructure() -> BuiltCatalog {
        structureArming += 1
        structureBuilds += 1
        let (epoch, arming) = (epoch, structureArming)
        let (catalog, tracking) = CancellableTracking.track {
            BuiltCatalog(registry: registry)
        } onChange: { [weak self] in
            // onChange runs before the new value is stored; refresh after.
            // task-owner: observation re-arm; ends when its epoch or arming is not current (state-audit R1)
            Task { @MainActor in
                guard let self, self.isObserving, epoch == self.epoch, arming == self.structureArming else { return }
                self.structureIsStale = true
                self.scheduleRefresh()
            }
        }
        structureTracking = tracking.held
        return catalog
    }

    /// Reads one action's unavailable reason under its own observation.
    /// Reasons read observable app state (daemon capabilities, the sidebar),
    /// so a change there re-reads the reasons of the actions that read it,
    /// and no other. It also reads the descriptors and actions the ids come
    /// from, so whenever the ids change every reason observation has fired,
    /// and a full read that arms the next ones leaves none behind.
    private func readObservingReason(at index: Int, id: ActionID) -> String? {
        reasonEntryReads += 1
        let (fired, generation) = (firedReasons, reasonsGeneration)
        let (reason, tracking) = CancellableTracking.track {
            _ = registry.descriptors
            _ = registry.actions
            return registry.unavailableReason(for: id)
        } onChange: { [weak self] in
            // A binding change fires every action's at once: one task refreshes for all of them.
            guard fired.note(index, generation: generation) else { return }
            // task-owner: one coalesced reason refresh; does nothing once detached or after a newer full read (state-audit R1)
            Task { @MainActor in self?.scheduleRefresh() }
        }
        // The index's previous tracking (fired, or left by a full read) ends here.
        reasonTrackings[index] = tracking.held
        return reason
    }

    private func observeContext(epoch: Int) {
        guard isObserving, epoch == self.epoch else { return }
        contextTracking = CancellableTracking.track {
            _ = registry.context
        } onChange: { [weak self] in
            // task-owner: observation re-arm; ends when its epoch is not current (state-audit R1)
            Task { @MainActor in
                guard let self, self.isObserving, epoch == self.epoch else { return }
                self.router?.updateContextMask(self.registry.context.rawValue)
                self.observeContext(epoch: epoch)
            }
        }.registration.held
    }

    // MARK: - Executor

    /// Same as ``performAction(_:)``.
    public func perform(_ request: ControlActionRequest) -> ControlActionOutcome { performAction(request) }

    /// Runs `request` and collects the daemon work its handler started.
    public func performActionTracked(_ request: ControlActionRequest) -> ControlActionRun {
        var outcome = ControlActionOutcome.disabled
        let captured = registry.capturingRun { outcome = performAction(request) }
        return ControlActionRun(outcome: outcome, work: captured.work, results: captured.results)
    }

    /// Runs `request` through the registry. Main actor only.
    public func performAction(_ request: ControlActionRequest) -> ControlActionOutcome {
        let id = registry.canonicalID(for: ActionID(rawValue: request.actionID))
        guard registry.descriptor(for: id) != nil || registry.isBound(id) else { return .unknownAction }
        guard let action = registry.action(for: id) else { return .notBound }
        // Policy first: a turned-off feature's action does not exist for callers.
        if let feature = registry.disabledFeature(for: id) { return .featureDisabled(feature.rawValue) }
        // Every socket run lands here, and its `origin` is the caller's claim.
        if registry.descriptor(for: id)?.isPersonOnly == true {
            return .refused(ControlStrings.text("control.error.personOnly", "Only a person in cmux can run this action"))
        }
        let invocation = Self.invocation(request)
        // The onboarding walk's lock, before the other checks: it is why the run cannot happen now.
        if let reason = ActionLock.reason(in: registry, for: id, invocation) { return .locked(reason: reason) }
        // Reported before the context check, so a context-gated action that
        // cannot exist yet says why instead of "not available here".
        if let reason = registry.unavailableReason(for: id) { return .refused(reason) }
        guard registry.isAvailable(id, forScript: invocation) else { return .unavailable }
        guard action.isEnabled() else { return .disabled }
        if registry.needsConfirmation(id, invocation) { return .confirmationRequired }
        var ran = false
        let refusal = registry.capturingTypedRefusal { ran = registry.perform(id, invocation: invocation) }
        if let refusal { return refusal.isNotFound ? .notFound(refusal.reason) : .refused(refusal.reason) }
        return ran ? .ran : .disabled
    }

    /// The first of `requests` `performAction` would answer `.unavailable` now (its target's
    /// live facts, `ActionRegistry.isAvailable(_:forScript:)`, included). Requests refused for another
    /// reason (unknown, unbound, turned off, person only) answer that when they run.
    public func firstUnavailable(_ requests: [ControlActionRequest]) -> Int? {
        requests.firstIndex { request in
            let id = registry.canonicalID(for: ActionID(rawValue: request.actionID))
            guard registry.action(for: id) != nil, registry.disabledFeature(for: id) == nil,
                  registry.descriptor(for: id)?.isPersonOnly != true, registry.unavailableReason(for: id) == nil else { return false }
            return !registry.isAvailable(id, forScript: Self.invocation(request))
        }
    }

    /// The registry invocation of a socket request.
    static func invocation(_ request: ControlActionRequest) -> ActionInvocation {
        var invocation = ActionInvocation(
            target: request.target.flatMap(Self.actionTarget),
            arguments: request.arguments.compactMapValues(Self.actionValue),
            origin: ActionOrigin(rawValue: request.origin) ?? .cli,
            focusRequested: request.focus
        )
        invocation.viaControlSocket = true
        invocation.callerApp = request.callerApp
        invocation.besideCaller = request.besideCaller
        invocation.newColumnBeside = request.newColumnBeside
        invocation.opensInBackground = request.background
        invocation.callerAgentSession = request.callerAgentSession
        invocation.callerTerminal = request.callerTerminal
        invocation.callerHomeChat = request.callerHomeChat
        return invocation
    }

    static func actionTarget(_ ref: ControlTargetRef) -> ActionTargetRef? {
        ActionTargetKind(rawValue: ref.kind).map { ActionTargetRef(kind: $0, id: ref.id) }
    }

    static func actionValue(_ value: ControlValue) -> ActionValue? {
        switch value {
        case .string(let text): .string(text)
        case .int(let number): .int(number)
        case .bool(let flag): .bool(flag)
        case .target(let ref): actionTarget(ref).map(ActionValue.target)
        }
    }

    // MARK: - Catalog snapshot

    /// A wire snapshot of every registry entry (catalog descriptors plus
    /// ad hoc bound actions).
    public static func catalog(from registry: ActionRegistry) -> ControlCatalog {
        var built = BuiltCatalog(registry: registry)
        built.apply(reasons: built.ids.map { registry.unavailableReason(for: $0) })
        return built.catalog(contextMask: registry.context.rawValue)
    }

    /// Everything about `entry` but its unavailable reason, which reads app
    /// state rather than the registry.
    static func structureInfo(for entry: ActionEntry, in registry: ActionRegistry,
                              categoryTitles: [ActionCategory: String] = [:]) -> ControlActionInfo {
        let descriptor = entry.descriptor
        let shortcut = registry.effectiveShortcut(for: descriptor.id)
        var info = ControlActionInfo(
            id: descriptor.id.rawValue,
            title: descriptor.title,
            category: descriptor.category.rawValue,
            categoryTitle: categoryTitles[descriptor.category] ?? descriptor.category.title,
            cliName: descriptor.cliName,
            symbol: descriptor.symbol,
            keywords: descriptor.keywords,
            shortcut: registry.shortcutDisplay(for: descriptor.id),
            shortcutConfig: descriptor.shortcutLabel == nil
                ? shortcut.map { ShortcutBindingFormat.configString(SettingsApplier.stroke(for: $0)) }
                : nil,
            arguments: descriptor.arguments.map(argumentInfo),
            targets: descriptor.targets.map(\.rawValue),
            requiresMask: descriptor.requires.rawValue,
            requires: contextNames.filter { descriptor.requires.contains($0.0) }.map(\.1),
            isBound: entry.isBound,
            isDebugOnly: descriptor.isDebugOnly,
            mainMenu: descriptor.mainMenu?.rawValue
        )
        let surfaces: [String: Any] = ActionSurfaceExport.object(descriptor)
        info.description = descriptor.description
        info.surfaces = ["palette", "cli", "context_menu", "mcp"].reduce(into: [:]) { $0[$1] = surfaces[$1] as? String }
        info.contextMenus = surfaces["context_menus"] as? [String] ?? []
        info.disabledFeature = registry.disabledFeature(for: descriptor.id)?.rawValue
        info.isDestructive = descriptor.isDestructive
        info.startsTerminal = descriptor.startsTerminal
        info.isCLI = descriptor.cli
        info.waitsForResult = descriptor.waitsForResult
        info.waitsForPerson = descriptor.waitsForPerson
        info.waitsForKeyedCreate = descriptor.waitsForKeyedCreate
        info.focuses = descriptor.focuses
        return info
    }

    static func argumentInfo(_ argument: ActionArgument) -> ControlArgumentInfo {
        switch argument.kind {
        case .string:
            ControlArgumentInfo(name: argument.name, title: argument.title, kind: .string, isRequired: argument.isRequired)
        case .int(let range):
            ControlArgumentInfo(name: argument.name, title: argument.title, kind: .int, isRequired: argument.isRequired, range: range)
        case .bool:
            ControlArgumentInfo(name: argument.name, title: argument.title, kind: .bool, isRequired: argument.isRequired)
        case .enumeration(let cases):
            ControlArgumentInfo(
                name: argument.name, title: argument.title, kind: .enumeration, isRequired: argument.isRequired,
                choices: cases.map { ControlArgumentInfo.Choice(value: $0.value, title: $0.title) }
            )
        case .target(let kind):
            ControlArgumentInfo(name: argument.name, title: argument.title, kind: .target, isRequired: argument.isRequired, targetKind: kind.rawValue,
                                isSuppliedByTarget: argument.isSuppliedByTarget)
        }
    }

    /// Display names for `ActionContext` bits (the option set is not
    /// enumerable). Unknown future bits are simply not named.
    static let contextNames: [(ActionContext, String)] = [
        (.terminalFocused, "terminalFocused"),
        (.browserFocused, "browserFocused"),
        (.canvasLayout, "canvasLayout"),
        (.simulatorFocused, "simulatorFocused"),
        (.agentPaneFocused, "agentPaneFocused"),
        (.checkpointCaptureAvailable, "checkpointCaptureAvailable"),
        (.recordingShortcut, "recordingShortcut"),
        (.omnibarFocused, "omnibarFocused"),
        (.codeEditorFocused, "codeEditorFocused"),
        (.diffViewerFocused, "diffViewerFocused"),
        (.filePreviewFocused, "filePreviewFocused"),
        (.markdownFocused, "markdownFocused"),
        (.markdownReadOnlyFocused, "markdownReadOnlyFocused"),
        (.markdownEditorFocused, "markdownEditorFocused"),
        (.rightSidebarFocused, "rightSidebarFocused"),
        (.fileExplorerFocused, "fileExplorerFocused"),
        (.textBoxFocused, "textBoxFocused"),
        (.paletteOpen, "paletteOpen"),
        (.signedIn, "signedIn"),
        (.signedOut, "signedOut"),
        (.cloudWorkspace, "cloudWorkspace"),
        (.homeChannelsEnabled, "homeChannelsEnabled"),
        (.webViewFocused, "webViewFocused"),
    ]
}

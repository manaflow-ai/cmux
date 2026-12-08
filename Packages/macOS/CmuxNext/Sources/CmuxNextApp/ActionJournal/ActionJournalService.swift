import AppKit
import Carbon.HIToolbox
import CmuxNextActionJournal
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextFocusUI
import Foundation

/// App-level owner of the lock-free user & agent action journal.
///
/// Wires into `ActionRegistry`, `ControlRouter` (off-main agent/MCP/CLI calls),
/// direct UI intents (`SidebarBridge`, `PaneController`, `WorkspaceContentController`),
/// window lifecycle (`WindowManager`), native AppKit `sendAction` (zero `hitTest`),
/// and privacy-safe typing presence (`KeyRouter.onTyping`). Never performs I/O on MainActor.
@MainActor
final class ActionJournalService {
    private static let typingCoalesceNs: UInt64 = 1_000_000_000

    let journal: ActionJournal

    /// Fast-path MainActor coalesce cache so 99%+ of keystrokes return in ~20 ns
    /// without touching Carbon `IsSecureEventInputEnabled()`, `NSStringFromClass`,
    /// or window/workspace lookups.
    private var lastTypingUptimeNs: UInt64 = 0
    private var lastTypingWindowID: ObjectIdentifier?
    private var lastTypingResponderID: ObjectIdentifier?
    /// O(1) MainActor cache for `ActionID -> (kind, targetKind)` so hot shortcuts
    /// (`nextSurface`, `focusRight`, `tab.focus`) allocate zero `lowercased()` strings.
    private var classifiedActionCache: [ActionID: (ActionJournalKind, String)] = [:]

    init(environment: AppEnvironment) {
        let dir = Self.resolveDirectory(environment: environment)
        self.journal = ActionJournal(directory: dir)
    }

    /// Resolves the shared `action-journal/` folder beside the daemon state so both
    /// `app-actions*.jsonl` (this app) and `daemon-actions*.jsonl` (cmux-tui) share one directory.
    static func resolveDirectory(environment: AppEnvironment) -> URL {
        if let daemonDir = environment.daemonStateDirectory {
            return daemonDir.appendingPathComponent("action-journal", isDirectory: true)
        }
        return SidebarSnapshotFile.buildDirectory(launch: environment.launch)
            .appendingPathComponent("action-journal", isDirectory: true)
    }

    /// Installs action registry observation so every menu command, shortcut, palette
    /// pick, and control-socket `action.run` is recorded with its exact action id and actor.
    func install(on services: AppServices) {
        services.registry.actionRunObservers.append { [weak self, weak services] id, invocation in
            guard let self, let services else { return }
            self.recordActionRun(id: id, invocation: invocation, services: services)
        }
    }

    /// Records a privacy-safe typing presence event for the active surface in `window`.
    /// Never inspects or stores typed text, and skips immediately when secure input or
    /// a password field (`NSSecureTextField`) is active.
    func noteTyping(in window: NSWindow?, services: AppServices) {
        guard journal.isEnabled, let window else { return }
        if (NSApp as? CmuxApplication)?.currentEventIsSynthetic == true { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let winObjID = ObjectIdentifier(window)
        let responder = window.firstResponder
        let respObjID = responder.map(ObjectIdentifier.init)
        if winObjID == lastTypingWindowID
            && respObjID == lastTypingResponderID
            && nowNs >= lastTypingUptimeNs
            && (nowNs &- lastTypingUptimeNs) < Self.typingCoalesceNs
        {
            return
        }

        if IsSecureEventInputEnabled() { return }
        if Self.isSecureResponder(responder) { return }

        lastTypingUptimeNs = nowNs
        lastTypingWindowID = winObjID
        lastTypingResponderID = respObjID

        let controller = services.windows.controllers.first { $0.window === window }
        let windowID = controller?.state.id
        let workspaceID = controller?.state.workspaceID
        let workspaceKey = workspaceID.flatMap { services.machines.workspace(id: $0)?.0.key?.rawValue }
        let pane = controller?.focusedPane
        let paneID = pane?.paneKey
        let tab = pane?.selectedTab
        let tabID = tab?.id
        let surfaceKind = Self.classifySurfaceKind(
            firstResponder: responder,
            tabKind: tab?.kind
        )
        let surfaceID = tab.map { "surface_\($0.surface.rawValue)" } ?? tabID ?? paneID

        journal.recordTyping(
            surfaceID: surfaceID,
            surfaceKind: surfaceKind,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            isSecureInput: false
        )
    }

    /// Records real user clicks on native AppKit controls (`NSControl`) and responder-chain
    /// menu items (`NSMenuItem` not already owned by `ActionRegistry`) via `NSApplication.sendAction`.
    /// Zero view-tree `hitTest`, skips 120 Hz scroller/slider drags and private `_` selectors,
    /// and never reads control text values.
    func noteSendAction(action: Selector, sender: Any?, services: AppServices) {
        guard journal.isEnabled else { return }
        if NSApp.currentEvent?.type == .leftMouseDragged { return }
        let selectorName = NSStringFromSelector(action)
        if selectorName.hasPrefix("_") { return }

        let kind: ActionJournalKind
        let targetKind: String
        let actionID: String
        let entrypoint: String
        let window: NSWindow?

        if let menuItem = sender as? NSMenuItem {
            // ActionRegistry menu items are already recorded with canonical id + target.
            if ActionRegistry.menuRun(of: menuItem) != nil { return }
            kind = .command
            targetKind = "menu"
            actionID = "menu.\(selectorName)"
            entrypoint = "menu"
            window = NSApp.keyWindow
        } else if let control = sender as? NSControl {
            if control is NSScroller || control is NSSecureTextField || control is NSTextField { return }
            kind = .click
            targetKind = "control"
            let identifier = control.accessibilityIdentifier()
            actionID = identifier.isEmpty ? "control.\(selectorName)" : "control.\(identifier)"
            entrypoint = "pointer"
            window = control.window ?? NSApp.keyWindow
        } else {
            return
        }

        let controller = window.flatMap { win in services.windows.controllers.first { $0.window === win } }
        let workspaceID = controller?.state.workspaceID

        journal.record(ActionJournalRecord(
            kind: kind,
            targetKind: targetKind,
            actionID: actionID,
            actor: "user",
            actorKind: .user,
            source: "app",
            entrypoint: entrypoint,
            workspaceID: workspaceID,
            windowID: controller?.state.id
        ))
    }

    /// Records a direct UI lifecycle event (e.g. Sidebar / TabStrip / Layout intent or Window lifecycle).
    func recordUIEvent(
        kind: ActionJournalKind,
        targetKind: String,
        actionID: String,
        workspaceID: String? = nil,
        workspaceKey: String? = nil,
        tabID: String? = nil,
        paneID: String? = nil,
        windowID: String? = nil,
        title: String? = nil,
        entrypoint: String = "pointer"
    ) {
        guard journal.isEnabled else { return }
        let (actorKind, actorName) = Self.classifyCurrentScope()
        journal.record(ActionJournalRecord(
            kind: kind,
            targetKind: targetKind,
            actionID: actionID,
            actor: actorName,
            actorKind: actorKind,
            source: "app",
            entrypoint: entrypoint,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            title: title
        ))
    }

    /// Off-main recorder for mutating control-socket methods (`browser.page.*`, `settings.set`,
    /// `notifications.*`, etc.) called by agents, MCP, CLI, or scripts. Adds 0 ns to MainActor
    /// and never records typed text or form values.
    nonisolated static func recordControlMethod(_ event: ControlMethodEvent, into journal: ActionJournal) {
        guard journal.isEnabled else { return }
        let (actorKind, actorName) = classifyControlCaller(event)
        let (kind, targetKind) = classifyControlMethod(event.method)
        journal.record(ActionJournalRecord(
            kind: kind,
            targetKind: targetKind,
            actionID: event.method,
            actor: actorName,
            actorKind: actorKind,
            source: "app",
            entrypoint: event.origin,
            workspaceID: event.workspaceID,
            tabID: event.tabID,
            paneID: event.paneID,
            surfaceID: event.tabID,
            surfaceKind: event.method.hasPrefix("browser.") ? "browser" : nil
        ))
    }

    func flushSync() {
        journal.flushSync()
    }

    private func recordActionRun(id: ActionID, invocation: ActionInvocation, services: AppServices) {
        guard journal.isEnabled else { return }
        // Skip internal nested sub-actions dispatched inside a top-level user action
        // (e.g. `nextSidebarTab` internally triggering `home.openChief` / `home.openConversation`).
        if ActionRunScope.current != nil && invocation.isPersonsOwnRun { return }
        let canonicalID = services.registry.canonicalID(for: id)
        let canonical = canonicalID.rawValue
        let (actorKind, actorName) = Self.classifyActor(invocation: invocation)
        let entrypoint = Self.classifyEntrypoint(invocation: invocation, registry: services.registry)
        let (kind, targetKind): (ActionJournalKind, String)
        if let cached = classifiedActionCache[canonicalID] {
            (kind, targetKind) = cached
        } else {
            let computed = Self.classifyAction(canonicalID: canonical)
            classifiedActionCache[canonicalID] = computed
            (kind, targetKind) = computed
        }

        let activeWindow = services.windows.active
        let windowID: String? = if case .window = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.state.id
        }
        let rawWorkspaceID: String? = if case .workspace = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.state.workspaceID
        }
        // Index lookup avoids `@Observable` tracking; only resolve workspace details on workspace ops.
        let workspaceInfo = targetKind == "workspace"
            ? rawWorkspaceID.flatMap {
                services.machines.local.store.workspace(indexedID: $0)
                    ?? services.machines.workspace(id: $0)?.0
            }
            : nil
        let workspaceID = workspaceInfo?.resourceID?.rawValue ?? rawWorkspaceID
        let workspaceKey = workspaceInfo?.key?.rawValue ?? (targetKind == "workspace" ? rawWorkspaceID : nil)
        let workspaceTitle: String? = {
            guard let info = workspaceInfo else { return nil }
            if let title = info.title, !title.isEmpty { return title }
            return info.name.isEmpty ? nil : info.name
        }()
        let paneID: String? = if case .pane = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.focusedPane?.paneKey
        }
        let tabID: String? = if case .tab = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.focusedPane?.selectedTab?.id
        }

        journal.record(ActionJournalRecord(
            kind: kind,
            targetKind: targetKind,
            actionID: canonical,
            actor: actorName,
            actorKind: actorKind,
            source: "app",
            entrypoint: entrypoint,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            title: workspaceTitle
        ))
    }

    private static func classifyCurrentScope() -> (ActionJournalActorKind, String) {
        if let override = DaemonCommandScope.current?.originOverride,
           let suffix = override.split(separator: ":", maxSplits: 1).dropFirst().first
        {
            return parseOriginSuffix(String(suffix))
        }
        if ActionRunScope.isPersonsAction() {
            return (.user, "user")
        }
        if let session = ActionRunScope.current?.callerAgentSession, !session.isEmpty {
            return (.agent, "agent:\(session)")
        }
        if let app = ActionRunScope.current?.callerApp, !app.isEmpty {
            return (.app, "app:\(app)")
        }
        if let term = ActionRunScope.current?.callerTerminal, !term.isEmpty {
            return (.cli, "terminal:\(term)")
        }
        let kind = mapOrigin(ActionRunScope.current?.origin ?? .cli)
        return (kind, kind.rawValue)
    }

    private static func classifyActor(invocation: ActionInvocation) -> (ActionJournalActorKind, String) {
        if let override = DaemonCommandScope.current?.originOverride,
           let suffix = override.split(separator: ":", maxSplits: 1).dropFirst().first
        {
            return parseOriginSuffix(String(suffix))
        }
        if invocation.isPersonsOwnRun {
            return (.user, "user")
        }
        if let agent = invocation.callerAgentSession, !agent.isEmpty {
            return (.agent, "agent:\(agent)")
        }
        if let app = invocation.callerApp, !app.isEmpty {
            return (.app, "app:\(app)")
        }
        if let term = invocation.callerTerminal, !term.isEmpty {
            return (.cli, "terminal:\(term)")
        }
        let kind = mapOrigin(invocation.origin)
        return (kind, kind.rawValue)
    }

    nonisolated private static func classifyControlCaller(_ event: ControlMethodEvent) -> (ActionJournalActorKind, String) {
        if event.callerHomeChat {
            return (.agent, "chief")
        }
        if let session = event.callerAgentSession, !session.isEmpty {
            return (.agent, "agent:\(session)")
        }
        if let app = event.callerApp, !app.isEmpty {
            return (.app, "app:\(app)")
        }
        if let term = event.callerTerminal, !term.isEmpty {
            return (.cli, "terminal:\(term)")
        }
        return parseOriginSuffix(event.origin)
    }

    nonisolated private static func parseOriginSuffix(_ raw: String) -> (ActionJournalActorKind, String) {
        let lower = raw.lowercased()
        if lower == "chief" || lower.contains("optchat") { return (.agent, "chief") }
        if lower == "mcp" || lower.hasPrefix("mcp:") { return (.mcp, raw) }
        if lower == "agent" || lower.hasPrefix("agent:") { return (.agent, raw) }
        if lower == "app" || lower.hasPrefix("app:") { return (.app, raw) }
        if lower == "script" || lower.hasPrefix("script:") { return (.script, raw) }
        if lower == "remote" || lower.hasPrefix("remote:") { return (.remote, raw) }
        if lower == "page" || lower.hasPrefix("page:") { return (.page, raw) }
        if lower == "user" { return (.user, "user") }
        return (.cli, raw.isEmpty ? "cli" : raw)
    }

    nonisolated private static func classifyControlMethod(_ method: String) -> (ActionJournalKind, String) {
        let lower = method.lowercased()
        if lower.hasPrefix("browser.page.") {
            if lower.hasSuffix(".click") || lower.hasSuffix(".hover") {
                return (.click, "browser")
            }
            if lower.hasSuffix(".fill") || lower.hasSuffix(".type") || lower.hasSuffix(".press") {
                return (.typing, "browser")
            }
            if lower.hasSuffix(".close") { return (.close, "tab") }
            if lower.hasSuffix(".open") { return (.open, "tab") }
            return (.command, "browser")
        }
        if lower.hasPrefix("settings.") { return (.command, "settings") }
        if lower.hasPrefix("notifications.") { return (.command, "notification") }
        if lower.hasPrefix("bookmarks.") { return (.command, "bookmark") }
        if lower.hasPrefix("permissions.") { return (.command, "permission") }
        return (.command, "control")
    }

    private static func mapOrigin(_ origin: ActionOrigin) -> ActionJournalActorKind {
        switch origin {
        case .user: return .user
        case .cli: return .cli
        case .mcp: return .mcp
        case .script: return .script
        case .remote: return .remote
        case .page: return .page
        }
    }

    private static func classifyEntrypoint(invocation: ActionInvocation, registry: ActionRegistry) -> String {
        if invocation.viaControlSocket {
            return invocation.origin.rawValue
        }
        if invocation.menuPick {
            return "menu"
        }
        if registry.isDispatchingKeyDown() {
            return "key"
        }
        if let event = registry.dispatchingInputEvent() {
            switch event.type {
            case .keyDown, .keyUp, .flagsChanged: return "key"
            case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
                return "pointer"
            default: break
            }
        }
        return invocation.origin.rawValue
    }

    private static func classifyAction(canonicalID: String) -> (ActionJournalKind, String) {
        let lower = canonicalID.lowercased()
        // Window
        if lower == "closewindow" || lower == "closeallwindows" || lower.hasPrefix("window.close") {
            return (.close, "window")
        }
        if lower == "newwindow" || lower == "app.newwindow" {
            return (.open, "window")
        }
        // Workspace
        if lower == "reopenclosedworkspace" {
            return (.reopen, "workspace")
        }
        if lower == "closeworkspace" || lower.hasPrefix("workspace.close") {
            return (.close, "workspace")
        }
        if lower == "newtab" || lower == "openfolder" || lower == "newbrowserworkspace"
            || lower == "agent.opensessionworkspace"
            || lower.hasPrefix("workspace.new") || lower.hasPrefix("workspace.duplicate")
        {
            return (.open, "workspace")
        }
        if lower == "renameworkspace" || lower == "palette.clearworkspacename" {
            return (.rename, "workspace")
        }
        if lower.contains("moveworkspace") || lower.hasPrefix("workspace.move") {
            return (.move, "workspace")
        }
        if lower.contains("sidebartab") || lower.hasPrefix("workspace.select") || lower == "selectworkspacebynumber" {
            return (.focus, "workspace")
        }
        if lower == "palette.toggleworkspacepin" || lower == "workspace.toggletop" {
            return (.pin, "workspace")
        }
        // Tab
        if lower == "reopenclosedbrowserpanel" || lower == "screen.reopenclosed" {
            return (.reopen, "tab")
        }
        if lower == "closetab" || lower.hasPrefix("closeothertabs") || lower.hasPrefix("closetabsto") {
            return (.close, "tab")
        }
        if lower == "newsurface" || lower.hasPrefix("newtab.") || lower.hasPrefix("openbrowser") || lower == "duplicatetab" {
            return (.open, "tab")
        }
        if lower == "renametab" || lower == "palette.cleartabname" {
            return (.rename, "tab")
        }
        if lower.hasPrefix("movesurface") || lower.hasPrefix("tab.move") || lower == "palette.movetabtonewworkspace" {
            return (.move, "tab")
        }
        if lower == "nextsurface" || lower == "prevsurface" || lower == "selectsurfacebynumber" || lower == "tab.focus" {
            return (.focus, "tab")
        }
        if lower == "palette.toggletabpin" {
            return (.pin, "tab")
        }
        // Pane
        if lower.hasPrefix("split") || lower == "newpaneautolayout" {
            return (.split, "pane")
        }
        if lower == "closepane" || lower == "pane.closeothers" {
            return (.close, "pane")
        }
        if lower == "renamepane" {
            return (.rename, "pane")
        }
        if lower.hasPrefix("swappane") || lower.hasPrefix("pane.move") {
            return (.move, "pane")
        }
        if lower == "focusleft" || lower == "focusright" || lower == "focusup" || lower == "focusdown" || lower == "pane.focus" {
            return (.focus, "pane")
        }
        return (.command, "action")
    }

    private static func isSecureResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSSecureTextField { return true }
        if let textView = responder as? NSTextView, textView.delegate is NSSecureTextField {
            return true
        }
        let className = NSStringFromClass(type(of: responder))
        return className.contains("SecureText") || className.contains("Password")
    }

    private static func classifySurfaceKind(firstResponder: NSResponder?, tabKind: TabKind?) -> String {
        if let responder = firstResponder {
            let name = NSStringFromClass(type(of: responder))
            if name.contains("Omnibar") || name.contains("AddressBar") { return "omnibar" }
            if name.contains("FindBar") { return "findBar" }
            if responder is NSTextField { return "textField" }
        }
        guard let tabKind else { return "surface" }
        switch tabKind {
        case .pty, .remoteTerminal: return "terminal"
        case .browser: return "browser"
        case .conversation: return "chat"
        case .other(let name): return name.isEmpty ? "surface" : name
        }
    }
}

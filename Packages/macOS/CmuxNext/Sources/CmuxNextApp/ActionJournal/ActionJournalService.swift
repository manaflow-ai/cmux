import AppKit
import Carbon.HIToolbox
import CmuxNextActionJournal
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextFocusUI
import Foundation

/// App-level owner of the lock-free user & agent action journal.
///
/// Wires into `ActionRegistry`, direct UI intents (`SidebarBridge`, `PaneController`,
/// `WorkspaceContentController`), window close (`WindowManager`), UI control clicks,
/// and privacy-safe typing presence (`KeyRouter.onTyping`). Never performs I/O on MainActor.
@MainActor
final class ActionJournalService {
    let journal: ActionJournal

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
        if IsSecureEventInputEnabled() { return }
        guard let window else { return }
        if Self.isSecureResponder(window.firstResponder) { return }
        let app = NSApp as? CmuxApplication
        if app?.currentEventIsSynthetic == true { return }

        let controller = services.windows.controllers.first { $0.window === window }
        let windowID = controller?.state.id
        let workspaceID = controller?.state.workspaceID
        let workspaceKey = workspaceID.flatMap { services.machines.workspace(id: $0)?.0.key?.rawValue }
        let pane = controller?.focusedPane
        let paneID = pane?.paneKey
        let tab = pane?.selectedTab
        let tabID = tab?.id
        let surfaceKind = Self.classifySurfaceKind(
            firstResponder: window.firstResponder,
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

    /// Records real user clicks on AppKit UI controls (`NSControl` / `NSButton` with
    /// accessibility identifier or action selector), never reading text values.
    func noteMouseDown(event: NSEvent, synthetic: Bool, services: AppServices) {
        if synthetic { return }
        guard event.type == .leftMouseDown || event.type == .rightMouseDown else { return }
        guard let window = event.window, let contentView = window.contentView else { return }
        let hitView = contentView.hitTest(event.locationInWindow)
        guard let control = Self.nearestControl(from: hitView) else { return }
        if control is NSSecureTextField || control is NSTextField { return }

        let actionID = Self.controlActionID(for: control)
        let controller = services.windows.controllers.first { $0.window === window }
        let workspaceID = controller?.state.workspaceID
        let workspaceKey = workspaceID.flatMap { services.machines.workspace(id: $0)?.0.key?.rawValue }
        let windowID = controller?.state.id

        journal.record(ActionJournalRecord(
            kind: .click,
            targetKind: "control",
            actionID: actionID,
            actor: "user",
            actorKind: .user,
            entrypoint: "pointer",
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            windowID: windowID
        ))
    }

    /// Records a direct UI lifecycle event (e.g. Sidebar / TabStrip / Layout intent or Window close).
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
        let isPerson = ActionRunScope.isPersonsAction()
        let actorKind: ActionJournalActorKind = isPerson ? .user : Self.mapOrigin(ActionRunScope.current?.origin ?? .cli)
        let actorName = isPerson ? "user" : actorKind.rawValue
        journal.record(ActionJournalRecord(
            kind: kind,
            targetKind: targetKind,
            actionID: actionID,
            actor: actorName,
            actorKind: actorKind,
            entrypoint: entrypoint,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            title: title
        ))
    }

    func flushSync() {
        journal.flushSync()
    }

    private func recordActionRun(id: ActionID, invocation: ActionInvocation, services: AppServices) {
        let canonical = services.registry.canonicalID(for: id).rawValue
        let (actorKind, actorName) = Self.classifyActor(invocation: invocation)
        let entrypoint = Self.classifyEntrypoint(invocation: invocation, registry: services.registry)
        let (kind, targetKind) = Self.classifyAction(canonicalID: canonical)

        let activeWindow = services.windows.active
        let windowID: String? = if case .window = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.state.id
        }
        let workspaceID: String? = if case .workspace = invocation.target?.kind {
            invocation.target?.id
        } else {
            activeWindow?.state.workspaceID
        }
        let workspaceInfo = workspaceID.flatMap { services.machines.workspace(id: $0)?.0 }
        let workspaceKey = workspaceInfo?.key?.rawValue
        let workspaceTitle = workspaceInfo?.title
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
            entrypoint: entrypoint,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            tabID: tabID,
            paneID: paneID,
            windowID: windowID,
            title: targetKind == "workspace" ? workspaceTitle : nil
        ))
    }

    private static func classifyActor(invocation: ActionInvocation) -> (ActionJournalActorKind, String) {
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
        // Window close
        if lower == "closewindow" || lower == "closeallwindows" || lower.hasPrefix("window.close") {
            return (.close, "window")
        }
        if lower == "newwindow" || lower == "app.newwindow" {
            return (.open, "window")
        }
        // Workspace actions
        if lower == "reopenclosedworkspace" {
            return (.reopen, "workspace")
        }
        if lower == "closeworkspace" || lower.hasPrefix("workspace.close") {
            return (.close, "workspace")
        }
        if lower == "newtab" || lower == "openfolder" || lower == "newbrowserworkspace"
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
        // Tab actions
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
        // Pane actions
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
        if className.localizedCaseInsensitiveContains("SecureText") {
            return true
        }
        return false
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

    private static func nearestControl(from view: NSView?) -> NSControl? {
        var current = view
        var depth = 0
        // wakeup-allow: bounded ancestor walk of at most 8 views
        while let node = current, depth < 8 {
            if let control = node as? NSControl { return control }
            current = node.superview
            depth += 1
        }
        return nil
    }

    private static func controlActionID(for control: NSControl) -> String {
        let identifier = control.accessibilityIdentifier()
        if !identifier.isEmpty {
            return "control.\(identifier)"
        }
        if let action = control.action {
            return "control.\(NSStringFromSelector(action))"
        }
        return "control.\(NSStringFromClass(type(of: control)))"
    }
}

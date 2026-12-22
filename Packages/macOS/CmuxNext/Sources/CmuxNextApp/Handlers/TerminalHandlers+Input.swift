import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextHome
import CmuxNextScreenshots
import CmuxNextTerminal
import CmuxNextTerminalFind
import CmuxNextCompat
import CmuxNextWindowRules

// Find (the terminal's find bar over Ghostty search, the browser's find bar, the chat's) and input
// sent through the daemon.
extension TerminalHandlers {
    static func bindFind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("find", invoke: { invocation in
            // A focused internal page with its own search field (Settings,
            // Keyboard Shortcuts, Passwords) focuses and selects that field.
            // An untargeted run that may change the view (Cmd-F, the palette); a CLI run names its pane.
            if invocation.target == nil, invocation.allowsViewChange, let controller = ctx.services.windows.active,
               let page = ctx.services.keyRouter.focusedPage(in: controller),
               page.descriptor.ownsSearchField, page.send(command: "focusSearch") { return }
            guard let (pane, content) = ctx.visibleContent(invocation) else { return }
            if case .page = content, let key = pane.stripModel.selectedID?.rawValue,
               FilePageHandlers.sendFind("find", key, ctx.services, text: invocation["text"]?.stringValue) { return }
            switch content {
            case .agent(let view):
                // The chat's own find bar (Find in Chat).
                AgentPaneFind(view).run("find", takeFocus: invocation.allowsViewChange)
            case .page, .conversation:
                guard let home = home(content) else { return ctx.refuse(RefusalStrings.notATerminal) }
                home.showFind(text: invocation["text"]?.stringValue, takeFocus: invocation.allowsViewChange)
            case .browser:
                guard let window = ctx.services.windowController(showing: pane) else { return }
                window.focus.send(.focusPane(pane.paneKey, source: .intent))
                window.focus.send(.focusTarget(.findBar, source: .intent))
            case .terminal(let entry):
                let find = entry.session.find
                // The text argument, else the last query, else the selection.
                let seed = invocation["text"]?.stringValue ?? (find.query.isEmpty ? selection(of: entry) : nil)
                // A socket or CLI run shows the bar without taking the keyboard.
                find.open(seed: seed, takeFocus: invocation.allowsViewChange)
            case .studio(let page): page.find(.showFindInterface)
            case .placeholder, .notice:
                return
            }
        })
        registry.bind("findNext", invoke: { navigate($0, forward: true, ctx) })
        registry.bind("findPrevious", invoke: { navigate($0, forward: false, ctx) })
        registry.bind("hideFind", invoke: { invocation in
            guard let (pane, content) = ctx.visibleContent(invocation) else { return }
            if sendToFilePage("hideFind", pane, content, ctx) { return }
            if case .agent(let view) = content { return AgentPaneFind(view).run("hideFind", takeFocus: false) }
            if case .studio(let page) = content { return page.find(.hideFindInterface) }
            if let home = home(content) { return home.hideFind(restoringFocus: invocation.allowsViewChange) }
            guard case .terminal(let entry) = content else { return ctx.refuse(RefusalStrings.browserFindClosesWithEscape) }
            // A socket or CLI run leaves focus and the selection alone.
            entry.session.find.close(restoringFocus: invocation.allowsViewChange)
        })
        registry.bind("useSelectionForFind", invoke: { invocation in
            if let (pane, content) = ctx.visibleContent(invocation), sendToFilePage("useSelectionForFind", pane, content, ctx) { return }
            guard let entry = ctx.terminal(invocation) else { return }
            guard let text = selection(of: entry) ?? ctx.refuse(RefusalStrings.nothingSelected) else { return }
            entry.session.find.open(seed: text, takeFocus: invocation.allowsViewChange)
        })
    }

    /// A code editor page tab takes the shared find actions as its page commands (diff-host S7).
    private static func sendToFilePage(_ action: String, _ pane: PaneController, _ content: TabContent, _ ctx: AppActionContext) -> Bool {
        guard case .page = content, let key = pane.stripModel.selectedID?.rawValue else { return false }
        return FilePageHandlers.sendFind(action, key, ctx.services)
    }

    /// The Home chat a Home tab, the dock or a conversation tab shows (its own find bar).
    private static func home(_ c: TabContent) -> HomeNativeTranscriptView? { switch c { case .page, .conversation: .first(in: c.view); default: nil } }

    private static func navigate(_ invocation: ActionInvocation, forward: Bool, _ ctx: AppActionContext) {
        guard let (pane, content) = ctx.visibleContent(invocation) else { return }
        if sendToFilePage(forward ? "findNext" : "findPrevious", pane, content, ctx) { return }
        switch content {
        case .agent(let view):
            AgentPaneFind(view).run(forward ? "findNext" : "findPrevious", takeFocus: invocation.allowsViewChange)
        case .page, .conversation:
            guard let home = home(content) else { return ctx.refuse(RefusalStrings.notATerminal) }
            home.stepFind(forward: forward, takeFocus: invocation.allowsViewChange)
        case .browser(let entry): entry.chrome?.perform(forward ? .findNext : .findPrevious)
        case .terminal(let entry):
            // A closed bar opens: with the last query, else as Find does (seeded with the selection).
            entry.session.find.navigate(forward ? .next : .previous, seed: selection(of: entry), takeFocus: invocation.allowsViewChange)
        case .studio(let page): page.find(forward ? .nextMatch : .previousMatch)
        case .placeholder, .notice: return
        }
    }

    static func bindInput(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("terminal.sendText", invoke: { typeArgument($0, "text", { $0 }, ctx) })
        registry.bindEffect("terminal.goToDirectory", effect: { typeArgument($0, "path", WindowRules().goToDirectoryInput, ctx); return .done })
        registry.bind("sendCtrlFToTerminal", invoke: { send("\u{06}", paste: false, $0, ctx) })
        // Ctrl-L: the shell redraws at the top and the old screen stays in scrollback.
        registry.bind("clearScreenKeepScrollback", invoke: { send("\u{0C}", paste: false, $0, ctx) })
        // The folder read runs off the main actor (a Desktop holds thousands of files, or sits in iCloud).
        registry.bindEffect("pasteLastScreenshot", effect: { invocation in
            guard let (tab, pane) = ctx.daemonTab(invocation) else { return .done }
            guard tab.kind == .pty else { return .refused(RefusalStrings.notATerminal) }
            let surface = tab.surface
            let daemon = ctx.services.daemon(for: pane)
            // action-wait-allow: the path to paste is known only after the screenshot folder is read
            return .waiting(.fileSystem) {
                guard let url = await ScreenshotFolderReader().newestSystemScreenshot() else {
                    return ActionWorkFailure(refusal: .unavailable, reason: RefusalStrings.noScreenshot)
                }
                guard let text = WindowRules().shellQuoted(url.path) else { return ActionWorkFailure(refusal: .unavailable, reason: RefusalStrings.noScreenshot) }
                return await daemon.failure("send") { try await $0.send(surface, text: text, paste: true) }
            }
        })
        InsertPhotoAction(target: { insertPhotoTarget($0, ctx) }, choose: { await InsertPhotoAction.choosePhotos(ctx.services.openPanel, window: ctx.activeWindow?.window) }).bind(into: registry)
        // `app`: an editor id, `finder`, `terminal`, or an app name, bundle id or path (EditorCatalog.openFolder).
        registry.bind("palette.terminalOpenDirectory", invoke: { invocation in
            guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
            guard ctx.services.daemon(for: pane).isLocal else { return ctx.registry.refuse(.remote, "palette.terminalOpenDirectory") }
            guard let cwd = tab.cwd ?? ctx.refuse(RefusalStrings.noWorkingDirectory) else { return }
            if invocation["app"]?.stringValue == "terminal" {
                guard let controller = ctx.paneController(invocation) else { return }
                return controller.newTerminalTab(cwd: cwd)
            }
            let app = invocation["app"]?.stringValue
            if !ctx.services.editorCatalog.openFolder(URL(fileURLWithPath: cwd, isDirectory: true), with: app) { ctx.refuse(MiscHandlerStrings.appNotFound(app ?? "")) }
        })
    }

    /// Insert Photo's pane: a chat takes the pictures through the one external-attach route (`chat.composer.get` reads it back).
    private static func insertPhotoTarget(_ invocation: ActionInvocation, _ ctx: AppActionContext) -> InsertPhotoAction.Target? {
        guard let (_, content) = ctx.visibleContent(invocation) else { return nil }
        if case .agent(let view) = content { return .chat { ctx.services.externalOpen.chatAttach.attach($0, claimed: nil, target: view, openChat: { _ in false }, show: { _ in }) } }
        guard case .terminal = content, let (tab, pane) = ctx.daemonTab(invocation), tab.kind == .pty else { return .refused(InsertPhotoAction.noPictureTarget) }
        let surface = tab.surface, daemon = ctx.services.daemon(for: pane)
        return .terminal(isLocal: daemon.isLocal) { text in await daemon.failure("send") { try await $0.send(surface, text: text, paste: true) } }
    }

    /// Types the KEY argument as INPUT turns it into keys (Go to Directory: a shell `cd` line, so remote terminals too).
    private static func typeArgument(_ invocation: ActionInvocation, _ key: String, _ input: (String) -> String?, _ ctx: AppActionContext) {
        if let text = invocation[key]?.stringValue.flatMap(input) ?? ctx.refuse(RefusalStrings.textArgumentRequired) { send(text, paste: false, invocation, ctx) }
    }
    static func send(_ text: String, paste: Bool, _ invocation: ActionInvocation, _ ctx: AppActionContext) {
        guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
        guard tab.kind == .pty else { return ctx.refuse(RefusalStrings.notATerminal) }
        let surface = tab.surface
        // The tab's own machine: a Cloud terminal's input goes over its link.
        ctx.services.daemon(for: pane).send("send") { try await $0.send(surface, text: text, paste: paste) }
    }
}

import CmuxNextActions
import CmuxNextBrowserImport
import CmuxNextImportSuggestions

/// Who a card's press runs as (moved from ImportSuggestionsCenter.swift, which keeps under its file budget).
extension ImportSuggestionsCenter {
    /// A run a card's button starts for `caller`, as `caller`: its origin and its own caller claims,
    /// so an agent's or a page's press never becomes the person's own. The person's click when nil.
    nonisolated static func forwarded(_ caller: ActionInvocation?) -> ActionInvocation {
        guard let caller else { return ActionInvocation() }
        var invocation = ActionInvocation(origin: caller.origin, focusRequested: caller.focusRequested)
        invocation.callerApp = caller.callerApp
        invocation.callerAgentSession = caller.callerAgentSession
        invocation.callerTerminal = caller.callerTerminal
        return invocation
    }

    /// The run that imports a request's cookies. An agent's request is the agent's ask whoever
    /// presses Import, so it runs as the agent that raised it (the consent panel names that chat
    /// and the site); a request the person raised runs as whoever pressed it. A request kept
    /// before its raiser was recorded counts as a script's.
    nonisolated static func cookieRun(_ request: ImportRequest, caller: ActionInvocation?) -> ActionInvocation {
        let raised = request.raisedBy.map { ActionOrigin(rawValue: $0) ?? .script } ?? .script
        let origin = raised != .user ? raised : caller?.origin ?? .user
        // The consent panel shows the agent's reason; an agent that gave none still gets a line naming the import.
        let reason = request.reason.isEmpty
            ? ImportSuggestionStrings.requestTitle(browser: request.browser.displayName, site: request.site) : request.reason
        var invocation = ActionInvocation(arguments: [
            "from": .string(request.browser.rawValue), "domain": .string(request.site), "reason": .string(reason),
        ], origin: origin)
        invocation.callerAgentSession = raised != .user ? request.agentSession : caller?.callerAgentSession
        invocation.callerTerminal = raised != .user ? request.terminal : caller?.callerTerminal
        // A cmux app's or the socket's press stays theirs: the consent panel asks (isPersonsOwnRun).
        invocation.callerApp = caller?.callerApp
        invocation.viaControlSocket = caller?.viaControlSocket ?? false
        return invocation
    }
}

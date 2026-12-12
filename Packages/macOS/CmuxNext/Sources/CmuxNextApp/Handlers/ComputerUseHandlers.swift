import CmuxNextActions
import CmuxNextComputerUse
import os

nonisolated private let focusLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "computer-use")

/// Focus Computer Use, Focus Calling Terminal and Stop Computer Use (File
/// menu, `cmux agent focus-computer-use|focus-calling-terminal|stop-computer-use`).
/// The focus actions act on the newest live session the host lists, as classic's menu
/// bar item acted on its first row, or on the session a `session` argument names (the menu bar's
/// per-agent Show Window); Stop ends every session, or the one `session` names (the menu bar's
/// per-agent Stop: its calls are refused with `stopped_by_person` until Resume) or a row's `terminals` started
/// (plans/cmux-next/computer-use.md section 6). The work is tracked, so a
/// CLI or MCP run answers when it is done and gets the reason when there is nothing to act on.
enum ComputerUseHandlers {
    static func bind(into registry: ActionRegistry, sessions: any ComputerUseSessionControlling, focus: any ComputerUseFocusing) {
        func work(_ id: ActionID, _ body: @escaping @MainActor (ComputerUseLiveSession) async throws -> Void) {
            registry.bind(id, run: { invocation in
                // A row's drive indicator passes its agent's `terminals` (comma-separated): their session goes first.
                let terminals = Set((invocation.arguments["terminals"]?.stringValue ?? "").split(separator: ",").map(String.init))
                // The menu bar's per-agent rows name their session.
                let named = invocation.arguments["session"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                // task-owner: the action run; a capturing caller (CLI, MCP) awaits it through the registry.
                registry.track(Task { @MainActor in
                    do {
                        let live = try await sessions.liveSessions()
                        let picked = named.map { id in live.first { $0.id == id } } ?? ComputerUseLiveSession.pick(live, terminals: terminals)
                        guard let newest = picked else {
                            throw ComputerUseSessionError.failed(ComputerUseSessionStrings.noLiveSession)
                        }
                        try await body(newest)
                        return nil
                    } catch {
                        let reason = (error as? ComputerUseSessionError)?.reason ?? String(describing: error)
                        registry.refuse(reason)
                        return ActionWorkFailure(refusal: .unavailable, reason: reason)
                    }
                })
            })
        }
        work("computerUseFocus") { session in
            // The window the agent works in first (within its app, by cmux Remote), then its app in
            // front: the person asked to see it. A window the worker cannot raise still brings the app,
            // and the reason is logged rather than dropped.
            do {
                try await sessions.raiseWindow(session.id)
            } catch {
                focusLogger.error("Show Window: the worker did not raise the window: \(String(describing: error), privacy: .public)")
            }
            guard focus.raiseTarget(of: session) else { throw ComputerUseSessionError.failed(ComputerUseSessionStrings.noTarget) }
        }
        work("computerUseFocusCallingTerminal") { session in
            // The reason names what started the session: a terminal agent's terminal, else an agent chat.
            guard focus.revealCallingTerminal(of: session) else {
                throw ComputerUseSessionError.failed(session.terminalID == nil ? ComputerUseSessionStrings.noCallingChat
                                                                               : ComputerUseSessionStrings.noCallingTerminal)
            }
        }
        // Stops the session a `session` argument names (the menu bar's per-agent Stop), else the one a row's drive
        // indicator's `terminals` started, else every session (`stop(terminals:)`).
        _ = registry.bindEffect("computerUseStop", effect: { invocation in
            let named = invocation.arguments["session"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }, terminals = invocation.arguments["terminals"]?.stringValue
            // action-wait-allow: the stop runs in cmux Remote's Computer Use worker, another process, through the daemon.
            return .waiting(.externalProcess) {
                do {
                    if let named { try await sessions.stop(named) } else { try await sessions.stop(terminals: terminals) }
                    return nil
                } catch {
                    return ActionWorkFailure(refusal: .unavailable,
                                             reason: (error as? ComputerUseSessionError)?.reason ?? String(describing: error))
                }
            }
        })
    }
}

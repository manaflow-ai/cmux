import CmuxNextBrowser
import CmuxNextBrowserAutomation
import CmuxNextCompat
import Foundation

/// Every question a page asks (`BrowserPrompt`: opening another app, a permission, a sign-in, "Leave site?") in a
/// tab an agent drives goes to that agent, not to the person's screen (Lawrence, 2026-12-04: "https://
/// appstoreconnect.apple.com wants to open" waited on his screen while the agent that drove the tab saw nothing).
///
/// The provider watches the prompts of each tab an agent called on or leases (`ObservationStream`, no polling), tells the
/// host of each one (`prompt.opened` with its fields, `prompt.closed`), and answers it on the host's
/// `prompt.respond`. The host turns them into the agents' `dialog.opened` / `dialog.respond` and owns the policy
/// of what an agent may answer (cmux-browser-host `provider_prompts.rs`). While the agent's lease drives the tab,
/// its prompts are held off the person's screen (`BrowserPrompt.heldForAgent`); when the person takes over or the
/// lease ends, what is left shows to the person.
///
/// alert, confirm and prompt of a WebKit tab already reach the agent through the WebKit driver (`DialogBroker`),
/// and a Chromium tab's JavaScript dialogs through its DevTools relay (`Page.javascriptDialogOpening`): those are
/// held, not reported twice.
extension BrowserHostProvider {
    /// Starts watching tab `targetID`'s prompts and its lease (idempotent).
    func watchPrompts(_ targetID: String) {
        guard promptWatches[targetID] == nil else { return syncPrompts(targetID) }
        // task-owner: the provider, one per watched tab; cancelled in `stopPrompts` (tab gone, link ended).
        promptWatches[targetID] = Task { [weak self] in
            for await _ in ObservationStream({ [weak self] in self?.promptShape(targetID) ?? [] }) {
                guard let self, !Task.isCancelled else { return }
                self.syncPrompts(targetID)
            }
        }
        syncPrompts(targetID)
    }

    /// The tab left (or the link ended): its prompts show to the person again and the host forgets them.
    func stopPrompts(_ targetID: String) {
        promptWatches.removeValue(forKey: targetID)?.cancel()
        for prompt in promptsHeld.removeValue(forKey: targetID) ?? [] where prompt.heldForAgent { prompt.heldForAgent = false }
        promptsSent[targetID] = nil
    }

    /// The tab's open prompts (its popups' too) and its lease's state: a change re-syncs the tab.
    private func promptShape(_ targetID: String) -> [String] {
        let prompts = tabSource?.prompts(ofTab: targetID) ?? ProviderTabPrompts()
        return (prompts.page + prompts.popups).map(\.id.uuidString) + [leases[targetID].map { $0.state ?? "driving" } ?? "none"]
    }

    /// Reports what changed of the tab's prompts and holds or shows each one. A popup window's prompt is its
    /// opener's: the popup is no tab an agent can drive, so the agent that drives the opener is told (`popup`).
    func syncPrompts(_ targetID: String) {
        guard promptWatches[targetID] != nil else { return }
        let pending = tabSource?.prompts(ofTab: targetID) ?? ProviderTabPrompts()
        let open = pending.page.filter { !$0.isResolved }
        let popupOpen = pending.popups.filter { !$0.isResolved }
        let engine = announced[targetID]?.engine
        // Held only while the agent drives the tab and some route tells it of the prompt: this one, or the
        // engine's own for a JavaScript dialog (the WebKit driver once it drove the tab, a Chromium tab's
        // DevTools relay while one is attached). A prompt no route reports stays on the person's screen.
        // This route reports every popup prompt.
        let drives = Self.agentHolds(leases[targetID]) && connection != nil
        let held = open.filter { prompt in
            guard drives, let engine else { return false }
            if ProviderPromptWire.wire(prompt.kind, engine: engine) != nil { return true }
            return engine == .cef ? relays[targetID] != nil : calledTargets.contains(targetID)
        } + (drives && engine != nil ? popupOpen : [])
        for prompt in open + popupOpen {
            let holds = held.contains { $0 === prompt }
            if prompt.heldForAgent != holds { prompt.heldForAgent = holds }
        }
        let all = open + popupOpen
        for prompt in promptsHeld[targetID] ?? [] where prompt.heldForAgent && !all.contains(where: { $0 === prompt }) {
            prompt.heldForAgent = false
        }
        promptsHeld[targetID] = held
        guard connection != nil, let engine else { return }
        var sent = promptsSent[targetID] ?? [:]
        for (prompt, popup) in open.map({ ($0, false) }) + popupOpen.map({ ($0, true) }) where sent[prompt.id] == nil {
            guard let wire = ProviderPromptWire.wire(prompt.kind, engine: engine, popup: popup) else { continue }
            sent[prompt.id] = prompt
            var payload: [String: DriverJSON] = [
                "targetId": .string(targetID), "promptId": .string(prompt.id.uuidString),
                "origin": .string(prompt.origin), "prompt": wire,
            ]
            if popup { payload["popup"] = .bool(true) }
            send(.event(name: "prompt.opened", payload: .object(payload)))
        }
        let live = Set(all.map(\.id))
        for id in sent.keys where !live.contains(id) {
            sent[id] = nil
            send(.event(name: "prompt.closed", payload: .object([
                "targetId": .string(targetID), "promptId": .string(id.uuidString),
            ])))
        }
        promptsSent[targetID] = sent
    }

    /// `prompt.respond {targetId, promptId, response}`: the host's answer (its policy already applied). Nil when
    /// answered; an error for a gone prompt or an answer an agent may never give.
    func answerPrompt(targetID: String, params: DriverJSON) -> DriverError? {
        guard case .object(let fields) = params, case .string(let raw)? = fields["promptId"], let id = UUID(uuidString: raw),
              let prompt = promptsSent[targetID]?[id], !prompt.isResolved else {
            return DriverError(.notFound, "prompt.respond: the prompt is gone")
        }
        guard let response = ProviderPromptWire.response(fields["response"]) else {
            return DriverError(.invalid, "prompt.respond: an answer an agent cannot give")
        }
        promptsSent[targetID]?[id] = nil
        prompt.heldForAgent = false
        prompt.respond(response)
        return nil
    }

    /// Whether an agent's lease drives the tab now (`driving`; nil reads as driving, as the badge reads it).
    static func agentHolds(_ lease: ProviderLease?) -> Bool {
        guard let lease else { return false }
        return lease.state == nil || lease.state == "driving"
    }
}

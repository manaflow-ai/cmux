public import CoreGraphics
public import Foundation

/// Design mode on a tab (plans/cmux-next/design-mode-DESIGN.md): classic's runtime in cmux's
/// isolated world, its messages arriving as `.designMode` intents.
extension BrowserTab {
    /// Turns design mode on: readies the engine's message path, gives the page world its probe for
    /// React component names (``BrowserDesignModeScript/pageProbe``; a page that refuses it only
    /// loses the names), then installs and enables the runtime. The page draws its own hover outline,
    /// badges and dock from here on.
    /// - Throws: ``BrowserTabError`` when the tab is closed or the page refused the script.
    public func enableDesignMode(_ script: BrowserDesignModeScript = BrowserDesignModeScript()) async throws {
        let chromium = self is CEFTab
        if let tab = self as? CEFTab { try await tab.agentRelay.prepareDesignMode() }
        _ = try? await evaluate(BrowserDesignModeScript.pageProbe, world: .page, gesture: .cmux)
        _ = try await evaluate(try script.enableScript(chromium: chromium), world: .isolated, gesture: .cmux)
    }

    /// Turns design mode off and puts back every edit it made; harmless when it is off.
    public func disableDesignMode() async {
        _ = try? await evaluate(BrowserDesignModeScript.disableScript, world: .isolated, gesture: .cmux)
    }

    /// The page as shown, without design mode's own outlines, pins and bubble; nil when the tab
    /// cannot draw. ``BrowserDesignModeCard/crop(from:)`` cuts each pick from it.
    public func designModeSnapshot() async -> CGImage? {
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.prepareCapture(); true", world: .isolated, gesture: .cmux)
        let image = try? await snapshot()
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.finishCapture(); true", world: .isolated, gesture: .cmux)
        return image
    }

    /// Answers the page's request to capture a drawn region (`message`, a design mode message):
    /// the stroke's own bounds complete it, since cmux crops regions from its own capture.
    /// - Returns: false when `message` is not a capture request, so the caller handles it.
    @discardableResult
    public func completeDesignModeCapture(_ message: Data) -> Bool {
        guard let completion = BrowserDesignModeCards.captureCompletion(message) else { return false }
        Task { [weak self] in _ = try? await self?.evaluate(completion, world: .isolated, gesture: .cmux) }
        return true
    }

    /// Takes the pick at `selector` off the page (its outline and pin) and renumbers the rest:
    /// a chat let go of its card.
    public func removeDesignModePick(_ selector: String) async {
        let selector = DesignModeJSON.string(selector)
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.removeSelection(\(selector)); true",
                                world: .isolated, gesture: .cmux)
    }

    /// Gives each pick's marker the agent chat's number for it (`selector: number`), so the page's
    /// markers and the chat's annotations chip count alike.
    public func setDesignModePinNumbers(_ numbers: [String: Int]) async {
        let json = DesignModeJSON.numbers(numbers)
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.setPinNumbers(\(json)); true",
                                world: .isolated, gesture: .cmux)
    }

    /// Gives the dock's Send its targets (`{targets: [{id, name, detail, kind}], default}`, JSON).
    public func setDesignModeSendTargets(_ json: String) async {
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.setSendTargets(\(json)); true", world: .isolated, gesture: .cmux)
    }

    /// Tells the page its `send_all` was delivered (`ok`): the picks at `selectors` (the ones sent) leave it.
    public func finishDesignModeSend(_ ok: Bool, selectors: [String]) async {
        let list = (try? JSONSerialization.data(withJSONObject: selectors)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.sendFinished(\(ok), \(list)); true", world: .isolated, gesture: .cmux)
    }

    /// Offers Command-Return (send the pick to the agent as a comment thread) in the comment bubble,
    /// or takes it away: the workspace's agent chat keeps comment threads (`diff-comments-threads-v1`) or not.
    public func setDesignModeSendAvailable(_ available: Bool) async {
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.setSendAvailable(\(available)); true", world: .isolated, gesture: .cmux)
    }

    /// Shows the comment thread of the pick at `selector` on the page, next to its pin: `state`
    /// (`sending`, `sent`, `answered` or `failed`) and the agent's `reply`; a nil `state` takes the
    /// thread card away.
    public func setDesignModeThread(_ selector: String, state: String?, reply: String?) async {
        let json = state.map { DesignModeJSON.object(["state": $0, "reply": reply ?? ""]) } ?? "null"
        let selector = DesignModeJSON.string(selector)
        _ = try? await evaluate("globalThis.__cmuxDesignMode?.setThread(\(selector), \(json)); true",
                                world: .isolated, gesture: .cmux)
    }

    /// Puts a kept comment thread back on the page (design mode turned on again, the page reloaded):
    /// the element at `selector` becomes an added pick with `comment`, its thread card showing
    /// `state` and `reply`, and the page reports it as it reports any pick.
    /// - Returns: False when no element has that selector now, or design mode is off.
    public func restoreDesignModeThread(_ selector: String, comment: String, state: String, reply: String?) async -> Bool {
        let thread = DesignModeJSON.object(["state": state, "reply": reply ?? ""])
        let selector = DesignModeJSON.string(selector)
        let comment = DesignModeJSON.string(comment)
        let script = "globalThis.__cmuxDesignMode?.restoreThread(\(selector), \(comment), \(thread)) === true"
        return (try? await evaluate(script, world: .isolated, gesture: .cmux)) == .bool(true)
    }

    /// Drives the open comment bubble through the runtime's own path (captures and tours): types
    /// `draft` into it when given, then adds the pick when `commit` is true.
    /// - Returns: False when the tab is closed, the page refused the script, or design mode is off.
    public func driveDesignMode(draft: String?, commit: Bool) async -> Bool {
        var calls: [String] = []
        if let draft { calls.append("api.draft(\(DesignModeJSON.string(draft)));") }
        if commit { calls.append("api.commit();") }
        let script = "(() => { const api = globalThis.__cmuxDesignMode; if (!api) return false; "
            + calls.joined() + " return true; })()"
        return (try? await evaluate(script, world: .isolated, gesture: .cmux)) == .bool(true)
    }
}

/// The JSON text design mode's page scripts carry: plain value encoding, isolated to no actor.
private enum DesignModeJSON {
    /// `text` as a JavaScript string literal (JSON's quoting, which JavaScript reads the same way).
    nonisolated static func string(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }

    /// `numbers` as a JSON object, keys sorted; `{}` when it cannot be encoded.
    nonisolated static func numbers(_ numbers: [String: Int]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: numbers, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// `fields` as a JSON object; `{}` when it cannot be encoded.
    nonisolated static func object(_ fields: [String: String]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

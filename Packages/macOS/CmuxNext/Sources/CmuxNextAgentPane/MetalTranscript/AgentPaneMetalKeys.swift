import AppKit
import CmuxMetalTranscript
#if DEBUG || CMUX_BENCH_HOOKS

/// The keyboard while the Metal transcript has it, which a click in it gives it: a key it has no use for itself does what it
/// does after a click in the page's own transcript. The page runs each as a key pressed with nothing in it focused (webviews
/// metalRows/appKeys.ts), so a letter starts the prompt, Tab goes there, Esc counts toward stopping the turn and a paste
/// lands in the prompt; once one went to the prompt, the page takes the keyboard. Before this they went nowhere.
///
/// The page also says when its own keyboard or pointer means the transcript: Copy with nothing selected in the page, a press
/// in the page (a page has one selection, so the transcript's goes), and Jump to latest.
@MainActor
final class AgentPaneMetalKeys {
    private weak var side: AgentPaneMetalSide?
    private weak var pane: AgentPaneView?
    /// Runs a script in the page: whether the prompt has the page's focus after it. A test gives its own.
    var ask: (@MainActor (String) async -> Bool)?
    /// Copies the transcript's selection. A test gives its own.
    var copy: (() -> Void)?
    /// The last key on its way to the page, and how many are: they arrive in the order they were typed.
    private(set) var last: Task<Void, Never>?
    private var sent = 0
    private var pasting = false

    func watch(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        (self.side, self.pane) = (side, pane)
        side.view.onKey = { [weak self] event in self?.take(event) ?? false }
        side.view.onPaste = { [weak self] action, sender in self?.paste(action, sender) }
    }

    // MARK: To the page

    private func take(_ event: NSEvent) -> Bool {
        guard let key = Self.name(of: event) else { return false }
        send(["key": key, "repeat": event.isARepeat])
        return true
    }

    /// The `KeyboardEvent.key` of a key the page has a use for with nothing focused; nil for any other. A chord is a
    /// shortcut's, and Option types only in the prompt (composerFocus.ts `routesToComposer`).
    static func name(of event: NSEvent) -> String? {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return nil }
        switch event.keyCode {
        case 48: return event.modifierFlags.contains(.shift) ? nil : "Tab"
        case 51: return "Backspace" // the last letter's, while the prompt has the page's focus and not yet the keyboard
        case 53: return "Escape"
        default: return typedText(of: event)
        }
    }

    private func paste(_ action: Selector, _ sender: Any?) {
        // Sent on below with no page to take it, it came back here.
        guard !pasting else { return }
        send(["key": "v", "code": "KeyV", "metaKey": true]) { [weak self] in
            self?.pasting = true
            NSApplication.shared.sendAction(action, to: nil, from: sender)
            self?.pasting = false
        }
    }

    private func send(_ key: [String: Any], then: (() -> Void)? = nil) {
        guard let pane, let detail = try? JSONSerialization.data(withJSONObject: ["key": key]) else { return }
        AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
        let event = "new CustomEvent('\(AgentPaneMetalPageRows.event)', { cancelable: true, detail: \(String(decoding: detail, as: UTF8.self)) })"
        let before = last
        sent += 1
        let mine = sent
        // task-owner: one key, run in the page after the one before it
        last = Task { [weak self] in
            await before?.value
            guard let self, let pane = self.pane, await self.run("return !window.dispatchEvent(\(event));", in: pane) else { return }
            unselect()
            // The keys typed meanwhile are on their way here still: the page takes the keyboard after the last of them.
            if then != nil || mine == sent { pane.focusChat() }
            then?()
        }
    }

    private func run(_ script: String, in pane: AgentPaneView) async -> Bool {
        if let ask { return await ask(script) }
        return (try? await pane.callPageScript(script)) as? Bool ?? false
    }

    // MARK: From the page

    /// A post of the page's that is no rows (`pane.metalRows`).
    func hear(jump: Bool, copy: Bool, pressed: Bool) {
        if jump { side?.rideToEnd() }
        if copy, let view = side?.view, view.surface.selectedText != nil {
            if let copy = self.copy { copy() } else { view.copy(nil) }
        }
        if pressed { unselect() }
    }

    private func unselect() {
        guard let view = side?.view, view.surface.selection != nil else { return }
        view.surface.selection = nil
        view.setNeedsRedraw()
    }
}
#endif

public import AppKit
import CmuxNextPages
import CmuxNextSettings

extension AgentPaneView {
    /// Start Dictation sent up the responder chain from this pane's page (``AgentPaneDictationKey``):
    /// the pane's own dictation, or macOS's with the `agent.systemDictation` Debug toggle on. The
    /// Dictation key and Edit ▸ Start Dictation go to NSApplication instead, which asks
    /// ``takeStartDictation(in:sender:)``.
    @objc(startDictation:) func startDictation(_ sender: Any?) {
        if usesSystemDictation { dictationKey.system(sender) } else { dictationKey.pane(self) }
    }

    /// Start Dictation as NSApplication gets it (Edit ▸ Start Dictation, its Globe-D key
    /// equivalent): toggles the dictation of the agent pane whose page has the keyboard in
    /// `keyWindow`. False, for macOS's own dictation, when no agent pane has it or the
    /// `agent.systemDictation` Debug toggle is on.
    @discardableResult
    public static func takeStartDictation(in keyWindow: NSWindow?, sender: Any?) -> Bool {
        guard let keyWindow, let pane = dictationOwner(in: keyWindow) else { return false }
        // macOS's dictation takes the microphone: cmux's own session (any pane's) ends first, keeping its words.
        if pane.usesSystemDictation {
            pane.model.dictationHandoff.stopOwnDictation()
            return false
        }
        pane.dictationKey.pane(pane)
        return true
    }

    /// macOS's dictation, not the pane's: the Debug toggle, or `agentPane.dictationSource` `macos`
    /// (whose hand-off sends Start Dictation to NSApplication, which must then not come back here).
    var usesSystemDictation: Bool { dictationKey.usesSystemDictation || model.composer.dictationSource == .macos }

    /// The agent pane whose page has the keyboard in `keyWindow`: the pane holding its first
    /// responder (WebKit), or the pane whose Chromium page window it is (a child of the pane's window).
    static func dictationOwner(in keyWindow: NSWindow) -> AgentPaneView? {
        var view = keyWindow.firstResponder as? NSView
        while let current = view {
            if let pane = current as? AgentPaneView { return pane }
            view = current.superview
        }
        guard let root = keyWindow.parent?.contentView else { return nil }
        return panes(in: root).first { $0.dictationKey.pageWindow($0) === keyWindow }
    }

    /// Wires the shared page host's native context-menu callback so real person picks of
    /// `dictation-source-*` rows earn one dictation hand-off credit (WebKit and Chromium) and
    /// macOS Dictation focuses the composer before starting.
    func installDictationHandoffHooks(on page: PageWebView, editor: @escaping @MainActor (NSMenu) -> Void) {
        page.contextMenuEditor = editor
        model.dictationHandoff.focusForSystemDictation = { [weak self] in self?.focusChat() }
        page.onContextMenuPick = { [weak self] picked in
            guard let self, picked.hasPrefix("dictation-source-"),
                  AgentPanePersonInput.currentIsPerson(sources: self.eventSources) else { return }
            self.model.dictationHandoff.recordMenuPick(in: self.model.transport.gestures)
        }
    }

    func removeDictationHandoffHooks() {
        page?.contextMenuEditor = nil
        page?.onContextMenuPick = nil
        model.dictationHandoff.focusForSystemDictation = {}
    }

    func performToggleDictation(from event: NSEvent?, byPerson: Bool) {
        model.hostTouch.mark("dictation")
        if model.composer.dictationSource == .macos { focusChat() }
        if !dictation.phase.isStartable {
            dictation.toggle(from: event)
            return
        }
        if model.composer.dictationSource == .cmux {
            dictation.toggle(from: event)
            return
        }
        let person = byPerson && (event ?? NSApp.currentEvent).map { AgentPanePersonInput.isPerson($0, sources: eventSources) } == true
        guard person else {
            if pageEvents?.publish(.dictationHandoff(failure: AgentPaneDictationHandoff.code(.notPersons))) != true { NSSound.beep() }
            return
        }
        let setting = model.composer
        // task-owner: one-shot user-triggered dictation handoff; weak self avoids retaining a closed pane.
        Task { [weak self] in
            guard let self else { return }
            switch await model.dictationHandoff.handOff(setting) {
            case nil: return
            case .ownDictation: dictation.toggle(from: nil)
            case let failure?:
                if pageEvents?.publish(.dictationHandoff(failure: AgentPaneDictationHandoff.code(failure))) != true { NSSound.beep() }
            }
        }
    }

    private static func panes(in view: NSView) -> [AgentPaneView] {
        if let pane = view as? AgentPaneView { return [pane] }
        return view.subviews.flatMap { panes(in: $0) }
    }
}

import AppKit
import CmuxNextDesign
import GhosttyNextKit

/// Ghostty's clipboard requests for one terminal view: clipboard reads,
/// and the confirmations for an unsafe paste or an OSC 52 read or write
/// (a cmux dialog that blocks only this terminal). Denial completes a read with an empty
/// string, as Ghostty expects.
@MainActor
final class TerminalClipboardRequests {
    weak var view: TerminalSurfaceView?
    /// Set while a user paste (Cmd-V, Edit > Paste) runs. Ghostty asks for
    /// the clipboard synchronously inside it; only then may a clipboard image
    /// be saved and its path served. A program's OSC 52 read never is.
    var userPasteInProgress = false
    /// True only during a synchronous Ghostty key/binding call initiated by
    /// the user. A copy callback inside that call is not program output.
    private var userClipboardWriteInProgress = false
    /// At most one program-write dialog per surface; later writes are denied
    /// instead of growing the global dialog queue.
    private var writePromptPending = false
    private var writeDialogID: Int?
    private var writeRequestState: UncheckedPointer?
    nonisolated static let maxProgramWriteBytes = 1 << 20

    /// Runs `body` as a user paste (see `userPasteInProgress`).
    func asUserPaste<T>(_ body: () -> T) -> T {
        let previous = userPasteInProgress
        userPasteInProgress = true
        defer { userPasteInProgress = previous }
        return body()
    }

    /// Marks the synchronous Ghostty call made by a user's copy key or menu.
    func asUserClipboardWrite<T>(_ body: () -> T) -> T {
        let previous = userClipboardWriteInProgress
        userClipboardWriteInProgress = true
        defer { userClipboardWriteInProgress = previous }
        return body()
    }

    /// Whether `event` is the Cmd-V paste chord.
    static func isPasteChord(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    init(view: TerminalSurfaceView) {
        self.view = view
    }

    /// Serves a clipboard read with the pasteboard's text (and, when asked,
    /// the list of available types). A system clipboard holding only an
    /// image serves, during a user paste only, the path of that image saved to a temporary file, as in
    /// the shipping cmux. Unavailable when there is nothing to serve, so a
    /// paste binding can fall through to the terminal.
    func completeRead(location: TerminalPasteboardLocation, wantsText: Bool, listAvailable: Bool,
                      state: UncheckedPointer) -> ghostty_clipboard_read_result_e {
        guard let surface = view?.surface else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
        let pasteboard = TerminalPasteboard.pasteboard(location)
        let imagePaste = location == .standard && userPasteInProgress
        if imagePaste, wantsText, view?.session?.handOffFilePaste(pasteboard) == true {
            Self.complete(surface, text: "", available: ["text/plain"], state: state, confirmed: false)
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
        if imagePaste, wantsText {
            let contents = TerminalPasteboardContents(pasteboard: pasteboard)
            if let text = TerminalPasteboard.pasteText(from: contents), !text.isEmpty {
                Self.complete(surface, text: text, available: listAvailable ? ["text/plain"] : [], state: state, confirmed: false)
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }
            guard TerminalPasteboard.hasImageData(contents) else {
                if !listAvailable { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
                Self.complete(surface, text: nil, available: [], state: state, confirmed: false)
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }
            // The image is encoded (a TIFF becomes a PNG; hang-watch 3cbda935f7) and goes to disk off the main
            // thread (a stalled disk would stall main); the read completes after, as a confirmation dialog's does.
            let directory = TerminalPasteboard.imageDirectory
            Task { [weak self] in
                let file = await Task.detached(priority: .userInitiated) {
                    TerminalPasteboard.imageData(from: contents).flatMap {
                        TerminalPastedImageFile.write($0.data, fileExtension: $0.fileExtension, directory: directory)
                    }
                }.value
                let text = file.map { TerminalPasteboard.shellEscaped($0.path) }
                guard let self, let surface = self.view?.surface else { return }
                Self.complete(surface, text: text, available: listAvailable && text != nil ? ["text/plain"] : [],
                              state: state, confirmed: false)
            }
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
        let text: String? = if imagePaste,
                  TerminalPasteboard.pasteText(from: pasteboard) == nil,
                  TerminalPasteboard.hasImage(pasteboard) {
            ""
        } else {
            TerminalPasteboard.pasteText(from: pasteboard)
        }
        let served = wantsText ? text : nil
        if served == nil, !listAvailable { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
        Self.complete(surface, text: served, available: listAvailable && text != nil ? ["text/plain"] : [],
                      state: state, confirmed: false)
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }

    /// Unsafe paste (newlines while bracketed paste is off) or an OSC 52 read
    /// when `clipboard-read = ask`: a cmux dialog that blocks only this
    /// terminal. Denial completes with an empty string, as Ghostty expects.
    func confirm(contents: String, contentBytes: Int, kind: TerminalClipboardRequestKind, state: UncheckedPointer) {
        if case .osc52Write = kind {
            confirmProgramWrite(contents: contents, contentBytes: contentBytes, state: state)
            return
        }
        guard let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else {
            deny(state: state)
            return
        }
        CmuxDialogCenter.shared.present(Self.spec(for: kind, preview: contents), in: .tab(view)) { [weak self] answer in
            guard let self else { return }
            if answer.button == "allow" { complete(state: state, with: contents) } else { deny(state: state) }
        }
    }

    /// OSC 52 write when `clipboard-write = ask`.
    func confirmWrite(items: [TerminalClipboardItem], location: TerminalPasteboardLocation) {
        guard bounded(items), beginWritePrompt(state: nil), let scope = writePromptScope() else { return }
        let text = items.first(where: { $0.mime.hasPrefix("text/plain") })?.text ?? items.first?.text ?? ""
        writeDialogID = CmuxDialogCenter.shared.present(Self.writeSpec(preview: text), in: scope) { [self] answer in
            finishWritePrompt()
            guard answer.button == "allow" else { return }
            TerminalPasteboard.write(items, to: location)
        }
    }

    /// Ghostty's write callback. Ghostty already applied `clipboard-write`:
    /// it asks for confirmation only when the user set `ask` (and drops the
    /// write for `deny`), so an unconfirmed write is committed silently. A
    /// program on another machine always asks, as a clipboard read does
    /// (``ClipboardReadPolicy``), so the remote host cannot replace the
    /// person's clipboard without an answer: no config choice makes a remote
    /// write silent.
    func write(items: [TerminalClipboardItem], location: TerminalPasteboardLocation, requiresConfirmation: Bool) {
        // Nothing to copy: no write, and no dialog asking to copy nothing.
        guard !TerminalPasteboard.isBlank(items) else { return }
        switch Self.writeDecision(userInitiated: userClipboardWriteInProgress,
                                  requiresConfirmation: requiresConfirmation,
                                  remoteHost: view?.session?.io.predictsEcho ?? false) {
        case .write:
            guard userClipboardWriteInProgress || bounded(items) else { return }
            TerminalPasteboard.write(items, to: location)
        case .confirm:
            confirmWrite(items: items, location: location)
        }
    }

    /// What a clipboard write callback does: a user's own copy always
    /// writes; a program write asks when Ghostty's config says `ask` or the
    /// program runs on another machine. `TerminalIO.predictsEcho` is true
    /// when the shell runs on another machine (a Cloud machine, a remote
    /// daemon), the same fact that makes a clipboard read ask.
    nonisolated static func writeDecision(userInitiated: Bool, requiresConfirmation: Bool,
                                          remoteHost: Bool = false) -> TerminalClipboardWriteDecision {
        userInitiated || (!requiresConfirmation && !remoteHost) ? .write : .confirm
    }

    private func confirmProgramWrite(contents: String, contentBytes: Int, state: UncheckedPointer) {
        guard contentBytes <= Self.maxProgramWriteBytes,
              beginWritePrompt(state: state), let scope = writePromptScope() else {
            deny(state: state)
            return
        }
        writeDialogID = CmuxDialogCenter.shared.present(Self.writeSpec(preview: contents), in: scope) { [self] answer in
            finishWritePrompt()
            guard answer.button == "allow" else {
                deny(state: state)
                return
            }
            complete(state: state, with: contents)
        }
    }

    private func beginWritePrompt(state: UncheckedPointer?) -> Bool {
        guard !writePromptPending else { return false }
        writePromptPending = true
        writeRequestState = state
        return true
    }

    /// Ends a write request before this surface closes or is replaced. A
    /// window/app-scoped dialog must not outlive the Ghostty state it answers.
    func cancelPendingWrite() {
        guard writePromptPending else { return }
        if let id = writeDialogID, CmuxDialogCenter.shared.dismiss(id) { return }
        let state = writeRequestState
        finishWritePrompt()
        if let state { deny(state: state) }
    }

    private func finishWritePrompt() {
        writePromptPending = false
        writeDialogID = nil
        writeRequestState = nil
    }

    private func writePromptScope() -> CmuxDialogScope? {
        guard let view else {
            finishWritePrompt()
            return nil
        }
        if view.window != nil, !view.isHiddenOrHasHiddenAncestor { return .tab(view) }
        if let window = view.window { return .window(window) }
        return .app
    }

    private func bounded(_ items: [TerminalClipboardItem]) -> Bool {
        var total = 0
        for item in items {
            let count = item.mime.utf8.count + item.text.utf8.count
            guard count <= Self.maxProgramWriteBytes - total else { return false }
            total += count
        }
        return true
    }

    private static func writeSpec(preview: String) -> CmuxDialogSpec {
        spec(for: .osc52Write, preview: preview)
    }

    /// The dialog for one clipboard request: its question, a preview of the text, Deny on
    /// Escape. The person's own paste follows the dialog keyboard (`CmuxDialogKeys`), as
    /// Ghostty's paste confirmation does: Return presses Allow. A program's OSC 52 request
    /// gives Allow no key: the program picks the moment that dialog opens, so a Return typed
    /// for the terminal must never hand the clipboard over (as in the clipboard-read broker
    /// dialog). No dialog opens with the keyboard on a button (the overlay page's dialog focuses its first text field or the card),
    /// so a typed Space presses neither.
    static func spec(for kind: TerminalClipboardRequestKind, preview text: String) -> CmuxDialogSpec {
        let title: String
        let message: String
        switch kind {
        case .paste:
            title = String(localized: "terminal.clipboard.paste.title", defaultValue: "Paste into the terminal?", bundle: .localizedModule)
            message = String(localized: "terminal.clipboard.paste.message", defaultValue: "The text contains line breaks and may run commands immediately.", bundle: .localizedModule)
        case .osc52Read:
            title = String(localized: "terminal.clipboard.read.title", defaultValue: "Allow a program to read the clipboard?", bundle: .localizedModule)
            message = String(localized: "terminal.clipboard.read.message", defaultValue: "A program running in this terminal asked for the clipboard contents.", bundle: .localizedModule)
        case .osc52Write:
            title = String(localized: "terminal.clipboard.write.title", defaultValue: "Allow a program to change the clipboard?", bundle: .localizedModule)
            message = String(localized: "terminal.clipboard.write.message", defaultValue: "A program running in this terminal wants to copy text to the clipboard.", bundle: .localizedModule)
        }
        let limit = 2_000
        let preview = text.count > limit ? String(text.prefix(limit)) + "…" : text
        return CmuxDialogSpec(usesTransientMaterial: true,
            title: title, lines: [message], fields: [.preview(preview)],
            buttons: [
                CmuxDialogButton(id: "deny", title: String(localized: "terminal.clipboard.deny", defaultValue: "Deny", bundle: .localizedModule), role: .cancel),
                CmuxDialogButton(id: "allow", title: String(localized: "terminal.clipboard.allow", defaultValue: "Allow", bundle: .localizedModule),
                                 role: kind == .paste ? .default : .normal),
            ],
            identifier: "cmux.dialog.terminalClipboard")
    }

    private func complete(state: UncheckedPointer, with text: String) {
        guard let surface = view?.surface else { return }
        Self.complete(surface, text: text, available: [], state: state, confirmed: true)
    }

    /// Denial: Ghostty writes the protocol's denial reply where one exists.
    private func deny(state: UncheckedPointer) {
        guard let surface = view?.surface, let raw = state.raw else { return }
        ghostty_surface_deny_clipboard_request(surface, raw)
    }

    /// `ghostty_surface_complete_clipboard_request` with at most one
    /// text/plain representation. Every pointer is borrowed for the call.
    private static func complete(_ surface: ghostty_surface_t, text: String?, available: [String],
                                 state: UncheckedPointer, confirmed: Bool) {
        guard let raw = state.raw else { return }
        // `withCString` lends each string's UTF-8 bytes (`utf8.count` of them)
        // through a non-null pointer, which the struct needs even for no text.
        let body = text ?? ""
        withCStrings(available[...]) { availablePointers in
            "text/plain".withCString { mime in
                body.withCString { chars in
                    var item = ghostty_clipboard_content_s(mime: mime, data: chars, len: body.utf8.count)
                    availablePointers.withUnsafeBufferPointer { list in
                        withUnsafePointer(to: &item) { itemPointer in
                            var request = ghostty_clipboard_complete_s(
                                contents: text == nil ? nil : itemPointer,
                                contents_len: text == nil ? 0 : 1,
                                available: list.baseAddress,
                                available_len: list.count,
                                confirmed: confirmed,
                                remember: false)
                            ghostty_surface_complete_clipboard_request(surface, &request, raw)
                        }
                    }
                }
            }
        }
    }

    /// Runs `body` with a C string for each of `strings`, all valid for the call.
    private static func withCStrings(_ strings: ArraySlice<String>, _ pointers: [UnsafePointer<CChar>] = [],
                                     _ body: ([UnsafePointer<CChar>]) -> Void) {
        guard let first = strings.first else { return body(pointers) }
        first.withCString { withCStrings(strings.dropFirst(), pointers + [$0], body) }
    }

    /// The text of one clipboard representation (binary-safe, with a length,
    /// not NUL-terminated).
    nonisolated static func string(_ item: ghostty_clipboard_content_s) -> String {
        guard item.len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: item.data, count: item.len), as: UTF8.self)
    }
}

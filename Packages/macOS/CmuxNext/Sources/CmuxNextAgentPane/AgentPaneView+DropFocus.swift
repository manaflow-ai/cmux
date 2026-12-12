public import AppKit
import CmuxNextCompat
import CmuxNextDesign

// Lawrence, 2026-12-06: "if i drag a file or image in to a chat gui input area, it must immediately
// focus the chat input gui area ... even if that pane wasn't focused, we should focus it". The page
// puts the keys in its message box for a drop it takes (webviews composer/dropFocus.ts); the host
// makes the chat's pane the focused one and its window key, so those keys reach it. Home's message
// box does the same after a drop (MessagesLab PaneHost+DropFocus.swift).
extension AgentPaneView {
    /// A file drop the person made on this chat's page (WebKit or Chromium): its pane takes the focus
    /// through the app's focus model. Set by the pane that shows the chat, on each show.
    public var onDropFocus: (@MainActor () -> Void)? {
        get { model.droppedPaths.onDropFocus }
        set { model.droppedPaths.onDropFocus = newValue }
    }

    /// The person dropped files on the page: the pane takes the focus, then the window comes forward
    /// when it is not key (a drop from Finder leaves cmux behind it). The focus first, as Home does:
    /// a window that becomes key gives the keys to its focus model's target, which is then this chat.
    func takeKeysForDrop() {
        onDropFocus?()
        // Key already here: this window, or its Chromium page window (a child window), which the focus
        // model keeps; making the parent key would take the keys from the page (review of cmux#76484).
        guard let window else { return }
        let key = NSApp.keyWindow
        if key === window || key?.parent === window { return }
        if !WindowPlacement.noActivate { NSApp.activate() }
        window.makeKeyAndOrderFront(nil)
    }
}

// DEBUG and bench builds: its caller (CmuxNextApp/Control/DebugAgentPane.swift) and the sibling
// AgentPaneView+DebugClick.swift compile under both, and a bench build (reload.sh --config bench: Release with
// CMUX_BENCH_HOOKS) did not compile while this was DEBUG only.
#if DEBUG || CMUX_BENCH_HOOKS
extension AgentPaneView {
    /// `debug.agent_pane drop_files` (`paths`): the files at `paths` dropped on the chat as a person's drag
    /// from Finder lands, past AppKit's drag session (a scripted run on a capture Mac has no real pointer):
    /// the host's half (the drop's record and ``takeKeysForDrop()``), then the page's (`dragenter`,
    /// `dragover` and `drop` on the document with those files). Nil when it did, else why not.
    public func debugDropFiles(paths: [String]) async -> String? {
        let files = paths.map { URL(fileURLWithPath: $0) }
        var named: [[String: String]] = []
        for file in files {
            guard let data = try? Data(blockingContentsOf: file) else { return "cannot read \(file.path)" }
            named.append(["name": file.lastPathComponent, "bytes": data.base64EncodedString()])
        }
        model.transport.gestures.record()
        model.droppedPaths.stash(files, kind: .drop)
        model.droppedPaths.stashSource(files, items: files.count, claimed: nil, kind: .drop)
        if model.dropsGoAsLocalPaths || model.remoteChat { pushDroppedPaths() } // as a Finder drop does
        takeKeysForDrop()
        let script = """
        const transfer = new DataTransfer();
        for (const f of files) {
          const bytes = Uint8Array.from(atob(f.bytes), (c) => c.charCodeAt(0));
          const type = f.name.endsWith(".png") ? "image/png" : f.name.endsWith(".txt") ? "text/plain" : "";
          transfer.items.add(new File([bytes], f.name, { type }));
        }
        for (const type of ["dragenter", "dragover", "drop"])
          document.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: transfer, clientX: 40, clientY: 40 }));
        return transfer.files.length;
        """
        do { _ = try await callPageScript(script, arguments: ["files": named]) } catch { return "page drop failed: \(error)" }
        return nil
    }
}
#endif

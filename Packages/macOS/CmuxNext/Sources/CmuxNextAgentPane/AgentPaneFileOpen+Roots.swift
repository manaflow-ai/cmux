import Foundation

extension AgentPaneFileOpen {
    /// The file `path` names for the page's `file.open`, or why it is refused. The path comes from
    /// reply text and tool calls, so it is made canonical first (`realpath`: symlinks and `..`
    /// resolved) and must then be under one canonical root, by path components, the same rule as
    /// the relay's frames (``AcpmuxPathPolicy``). A root of `/` counts as no root.
    static func resolve(_ path: String, roots: [String]) -> Result<URL, AgentPaneTransportError> {
        guard let canonical = AcpmuxPathPolicy.canonical(path) else { return .failure(.pathInvalid) }
        let canonicalRoots = roots.compactMap(AcpmuxPathPolicy.canonical).filter { $0 != "/" }
        guard canonicalRoots.contains(where: { AcpmuxPathPolicy.contains(root: $0, path: canonical) }) else {
            return .failure(.pathOutsideRoots)
        }
        guard resolve(canonical) != nil else { return .failure(.pathInvalid) }
        return .success(URL(fileURLWithPath: canonical))
    }
}

extension AgentPaneModel {
    /// The folders a page's `file.open` may name a file under: the pane's own roots, the
    /// folders the user added to it (the add-folder sheet) and the active session's folder.
    /// Stage, Undo and Create PR take the same folders, so a chat reopened after a relaunch
    /// works in the folder it runs in, as Commit and Push do (hq #1893).
    func fileOpenRoots() -> [String] {
        roots() + transport.addedRoots + sessionRoots() + droppedPaths.retainedPaths
    }

    /// The active session's own folder (the cwd the daemon reported for it), when the session is
    /// in the pane's scope (the pane started it or the user opened it here). Never the home folder,
    /// any ancestor above home (such as `/Users` or `/`), or an un-granted sensitive home folder.
    func sessionRoots() -> [String] {
        // Remembered, not read again per call on the main thread (#79699).
        guard let id = sessionId, transport.sessions.contains(id), let folder = transport.sessions.folder(of: id),
              let canonical = transport.sessions.paths.value(folder),
              !isHomeOrAbove(canonical),
              !AgentPaneTransport.isSensitiveHomeFolder(canonical, home: transport.homeFolder) else { return [] }
        return [canonical]
    }

    /// The file a page's `file.open` may open for `target`, or the refusal: under a root
    /// (``AgentPaneFileOpen/resolve(_:roots:)``), a type the target may show, and a real user
    /// gesture in the pane, spent by this open (page script cannot make one). With
    /// `experiments.writtenHTMLOpenBeside` on (off by default), an HTML file also opens in a tab as the
    /// rendered page (``AgentPaneFileOpen/opensAsPageOnClick(_:)``): the gesture makes it the person's
    /// click, as `cmux file open` already renders it for an agent.
    /// The gesture is spent by every open the page asks for, refused or not: a click whose open was
    /// refused (a type the tab may not show) cannot be held by the page for a later open it was not for.
    func checkedFileOpen(_ path: String, target: AgentPaneFileTarget) -> Result<URL, AgentPaneTransportError> {
        let clicked = transport.gestures.consume()
        return AgentPaneFileOpen.resolve(path, roots: fileOpenRoots()).flatMap { url in
            guard target != .tab || AgentPaneFileOpen.showsInTab(url) || opensWrittenPageBeside(url) else {
                return .failure(.pathInvalid)
            }
            return clicked ? .success(url) : .failure(.gestureRequired)
        }
    }

    /// Whether the written-HTML card's Open beside may open `url` in a tab: the
    /// `experiments.writtenHTMLOpenBeside` switch is on and the file is an HTML page
    /// (docs/design/next-rich-output.md, plan item 5).
    func opensWrittenPageBeside(_ url: URL) -> Bool {
        experiments[AgentPaneFileOpen.writtenHTMLOpenBesideSwitch] == true && AgentPaneFileOpen.opensAsPageOnClick(url)
    }
}

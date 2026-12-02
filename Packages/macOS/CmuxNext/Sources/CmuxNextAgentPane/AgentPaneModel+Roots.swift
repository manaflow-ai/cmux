import Foundation

/// The folders a pane's frames may name (``AgentPanePathPolicy``) and where a new chat starts.
extension AgentPaneModel {
    /// The host's own roots for ``AgentPanePathPolicy``: the workspace's local tab folders, the
    /// handshake's cwd and the new tab page's cwd.
    func roots() -> [String] {
        var roots = (chosenFolder.map { [$0] } ?? []) + (workspaceRoots?() ?? [])
        if let handshakeCwd { roots.append(handshakeCwd) }
        // The store's start folder is where the chat runs, so it is a root (cx-9aps), while it
        // is still current (``AgentPaneStartFolders/current(of:)``).
        if let folder = startFolders.current(of: self), !roots.contains(folder) { roots.append(folder) }
        if let cwd = tabsNewTabFolder { roots.append(cwd) }
        return roots
    }

    /// The folders the host handed the page as a new chat's folder, never picked by the person
    /// (``AgentPaneTransport/inheritedFolders``): the handshake's cwd, a restored tab's known cwd,
    /// the new tab page's cwd, the workspace's folders and the store's start folder. After a
    /// reboot any of them can be gone (a wiped temporary folder, a removed worktree).
    func inheritedFolders() -> [String] {
        var folders = [handshakeCwd, seed?.knownCwd, tabsNewTabFolder].compactMap { $0 } + (workspaceRoots?() ?? [])
        if let folder = startFolders.current(of: self) { folders.append(folder) }
        return folders
    }

    /// The folder the engine page opens a new chat in (``EngineBridge/workspaceFolder``): the person's
    /// Choose Folder… pick, else the workspace's agent folder and its terminals' folders, else the
    /// folder the tab was opened with. Never an agent-home folder, the home folder or above it (`/`
    /// would make the whole disk a project), and never for another machine's chat (its folders are
    /// that machine's paths, even where the same path exists here). Nil when there is none: the
    /// bridge then answers the home folder.
    var engineFolder: String? {
        guard !remoteChat else { return nil }
        let candidates = [chosenFolder].compactMap { $0 } + (workspaceRoots?() ?? []) + [seed?.knownCwd, tabsNewTabFolder].compactMap { $0 }
        return candidates.first { !isAgentHome($0) && !isHomeOrAbove($0) }
    }

    /// True when the engine page must not open a new chat on its own: the pane belongs to no tab
    /// yet (a prewarmed spare: its folder comes with the workspace that adopts it, as a push), or it
    /// already holds a chat or a page. The page's URL names that one, so the page opens it and its
    /// landing never runs (``AgentPaneSource/enginePageURL(for:)``); one the pane got after the load
    /// is a command to the open page (``AgentPaneEngineLink``), and this keeps the landing out of its way.
    var engineFolderPending: Bool { workspaceRoots == nil || sessionId != nil || seed?.engineRoute != nil }

    /// The new tab page's project scan and open folders: roots only when the user picks one.
    func gestureRoots() -> [String] {
        guard let newTab else { return [] }
        return newTab.projects + newTab.omnibar.folders
    }

    /// The pane's workspace root: what a `session/new` without a cwd gets.
    /// Never the home folder or above it: an inherited or default `~` (a fresh workspace's New Tab
    /// page, a terminal at `~`) would widen the page's reach to the whole home folder; the chat
    /// starts in the workspace's next folder, else its agent-home.
    /// An agent-home folder (a terminal the user moved there) is no workspace folder either: the
    /// chat still starts in agent-home, and the page still offers Choose Folder….
    func primaryRoot() -> String? {
        primaryRootChoice().resolve()
    }

    /// What ``primaryRoot()`` chooses from, read without touching the disk; choosing may
    /// (`standardizingPath`), so a caller off the main actor resolves it there.
    func primaryRootChoice() -> AgentPanePrimaryRoot {
        // The store's answer when it gave one (cx-9aps): a real folder, else agent-home (nil).
        if startFolders.answer != nil {
            return AgentPanePrimaryRoot(answered: true, candidates: [chosenFolder ?? startFolders.current(of: self)].compactMap { $0 })
        }
        // Compatibility only (a daemon without workspace-agent-start-v1). Remove with cx-6bf9.
        let candidates = [handshakeCwd, chosenFolder] + (workspaceRoots?() ?? []).map(Optional.some) + [tabsNewTabFolder]
        return AgentPanePrimaryRoot(answered: false, candidates: candidates.compactMap { $0 }, home: homeFolder,
                                    agentHome: workspaceAgentHome?()?.home)
    }

    /// Whether `path` is in an agent-home folder: this workspace's base, else the standard one.
    /// Agent-home is only the folder of agent chats (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE).
    func isAgentHome(_ path: String) -> Bool {
        (workspaceAgentHome?()?.home ?? AgentHome.standard)?.contains(path) == true
    }

    /// The chat's folder as the start of another tab (a terminal or split opened from the chat,
    /// #16620). An agent-home folder never leaves the chat: agent-home is never a terminal's
    /// folder and never the workspace's folder. For it the tab gets no folder, and the daemon's
    /// new-terminal resolver decides (NEW-TERMINAL-INHERITS-CWD, cx-zld: the workspace's last
    /// focused terminal, else the spawn default, the home folder for an app launch).
    public func folderForOtherTabs(_ cwd: String?) -> String? {
        guard let cwd, !isAgentHome(cwd) else { return nil }
        return cwd
    }

    /// The chat's exact folder, the one a terminal opened from it inherits (Cmd-D, Cmd-T, Cmd-N,
    /// the header's Terminal, a shell block's Open in Terminal): the folder the chat starts in. Read without asking the page, so a
    /// terminal made in the key's frame gets it too. Nil for agent-home (``folderForOtherTabs(_:)``).
    public var terminalFolder: String? {
        return folderForOtherTabs(pickedFolder ?? chosenFolder ?? startFolders.current(of: self) ?? handshakeCwd)
    }

    /// Starts a `workspace.useFolder` pick or a folder choice: picks still in flight no longer count.
    func beginPick() -> Int {
        pickSequence += 1
        return pickSequence
    }

    /// Keeps a `workspace.useFolder` pick as the terminal folder (Ctrl-` before the first send,
    /// #22225) when the chat may start there: an `ok` for a folder that is a root of this pane, or
    /// one the person's click granted. An `ok` for any other folder drops an earlier pick, so a
    /// page script can only send the terminal back to the pane's own folder, never choose one.
    /// A pick that finishes after a later pick or choice changes nothing.
    func notePicked(_ pick: Int, _ reply: [String: Any]) async -> [String: Any] {
        guard let value = reply["value"] as? [String: Any], value["status"] as? String == "ok",
              let cwd = value["cwd"] as? String else { return reply }
        // The reply to the person's click waits for it.
        let canonical = await Task.detached(priority: .userInitiated) { AgentPanePathPolicy.canonical(cwd) }.value
        guard pick == pickSequence else { return reply }
        let allowed = roots() + addedRoots
        // An agent-home pick replaces an earlier project: it gives no terminal folder (``folderForOtherTabs(_:)``).
        let usable = isAgentHome(cwd) || allowed.contains(cwd) || canonical.map(allowed.contains) == true
        pickedFolder = usable ? cwd : nil
        return reply
    }

    /// "Choose Folder…" (`workspace.chooseFolder`): the native sheet only after a real gesture (it
    /// spends the gesture's grant credit), then the pick as the folder of this pane's new chats.
    func chooseFolder() async -> [String: Any] {
        guard let onChooseFolder else { return Self.unsupported("workspace.chooseFolder") }
        guard gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        switch await onChooseFolder() {
        case .chosen(let folder):
            chosenFolder = folder
            pickedFolder = nil
            _ = beginPick()
            let homeFolder = homeFolder
            let (picked, home) = await Task.detached(priority: .userInitiated) {
                (AgentPanePathPolicy.canonical(folder), homeFolder.flatMap(AgentPanePathPolicy.canonical))
            }.value
            if let picked, !AgentHome.isHomeOrAbove(picked, home: home) {
                grant(picked)
            }
            return AgentPaneReply.success(["cwd": folder])
        case .cancelled:
            return AgentPaneReply.success()
        case .unavailable(let message):
            return AgentPaneReply.failure(code: AgentPaneFolderChoice.unavailableCode, message: message)
        }
    }

    /// Choose Folder… for a chat whose folder is missing (cx-nn3e.1): the sheet only after a real
    /// gesture; a resumable chat comes back as the adopt the page resumes in this pane.
    func chooseChatFolder() async -> [String: Any] {
        guard let needed = seed?.folderNeeded, onChooseChatFolder != nil || Self.chatFolderChooser != nil else {
            return Self.unsupported("chat.folder.choose")
        }
        guard gestures.consume() else { return Self.transportFailure(.gestureRequired) }
        let result: AgentPaneChatFolderResult
        if let onChooseChatFolder { result = await onChooseChatFolder(needed.chat) }
        else if let chooser = Self.chatFolderChooser { result = await chooser(self, needed.chat) }
        else { result = .cancelled }
        switch result {
        case .adopt(let adopt, let cwd):
            seed?.folderNeeded = nil
            if let cwd {
                handshakeCwd = cwd
                pickedFolder = nil
                _ = beginPick()
            }
            var value: [String: Any] = ["adopt": adopt.reply]
            if let cwd { value["cwd"] = cwd }
            return AgentPaneReply.success(value)
        case .opened:
            seed?.folderNeeded = nil
            return AgentPaneReply.success(["opened": true])
        case .needsFolder(let reason):
            seed?.folderNeeded = AgentPaneFolderNeeded(chat: needed.chat, reason: reason)
            return AgentPaneReply.success(["reason": reason])
        case .cancelled:
            return AgentPaneReply.success()
        }
    }

    /// Whether `path` is the user's home folder (``homeFolder``) or above it.
    func isHomeOrAbove(_ path: String) -> Bool {
        AgentHome.isHomeOrAbove(path, home: homeFolder)
    }

    /// Makes `folder` (canonical) a root: the user's answer to a folder question or a pick of theirs.
    func grant(_ folder: String) {
        if !addedRoots.contains(folder) { addedRoots.append(folder) }
    }

    /// A folder the user picked in the native Open panel (`project.browse`): a root from then on, like
    /// Choose Folder…'s pick. Never the home folder or above it: that stays the user's answer to the home
    /// question (`workspace.useFolder`). Returns `path`.
    func pick(_ path: String) async -> String {
        let homeFolder = homeFolder
        let (picked, home) = await Task.detached {
            (AgentPanePathPolicy.canonical(path).flatMap { AgentPanePathPolicy.isDirectory($0) ? $0 : nil },
             homeFolder.flatMap(AgentPanePathPolicy.canonical))
        }.value
        guard let picked, picked != "/" else { return path }
        if let home, AgentPanePathPolicy.contains(root: picked, path: home) { return path }
        grant(picked)
        return path
    }

}

/// The pane's workspace root before it is chosen (``AgentPaneModel/primaryRootChoice()``): the
/// store's answer as it is, or the first candidate that is neither the home folder or above it nor
/// an agent-home folder.
nonisolated struct AgentPanePrimaryRoot: Equatable, Sendable {
    /// The store answered: its folder is the root (none: agent-home).
    var answered: Bool
    var candidates: [String]
    var home: String? = NSHomeDirectory()
    /// The workspace's agent home; nil: the standard one, looked up when it is chosen.
    var agentHome: AgentHome?

    /// The root. May read the disk (`standardizingPath`, the standard agent home's lookup).
    func resolve() -> String? {
        if answered { return candidates.first }
        let agentHome = agentHome ?? AgentHome.standard
        return candidates.first { !AgentHome.isHomeOrAbove($0, home: home) && agentHome?.contains($0) != true }
    }
}

extension AgentPaneModel {
    /// The New Tab page's folder when a tab gave it; a context the spare pool prepared (``newTabPrepared``) names no
    /// tab's folder yet: no root, no start folder (SHORTCUT FRAMES F2 review).
    var tabsNewTabFolder: String? { newTabPrepared ? nil : newTab?.cwd }
}

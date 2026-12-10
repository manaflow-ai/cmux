import Foundation

/// The folders a pane's frames may name (``AcpmuxPathPolicy``) and where a new chat starts.
extension AgentPaneModel {
    /// The host's own roots for ``AcpmuxPathPolicy``: the workspace's local tab folders, the
    /// handshake's cwd and the new tab page's cwd.
    func roots() -> [String] {
        var roots = (chosenFolder.map { [$0] } ?? []) + (workspaceRoots?() ?? [])
        if let handshakeCwd { roots.append(handshakeCwd) }
        // The active pane-scoped session's daemon-reported folder is a root (never home, above home,
        // or a sensitive credential/config folder unless explicitly granted via `addedRoots`), so
        // switching harness or reading files in a spare-adopted or cross-worktree chat passes.
        // Canonicalize first so APFS case variants (`~/library`), `..`, and symlinks cannot bypass
        // `isSensitiveHomeFolder` or `isHomeOrAbove`. The canonical form is remembered
        // (``AcpmuxPaneSessions/paths``) and a frame check reads it fresh off the main actor first
        // (``AgentPaneTransport/preparedRoots()``): never a `realpath` per call on the main thread (#79699).
        if let id = sessionId, transport.sessions.contains(id),
           let folder = transport.sessions.folder(of: id),
           let canonical = transport.sessions.paths.value(folder),
           !isHomeOrAbove(canonical),
           !AgentPaneTransport.isSensitiveHomeFolder(canonical, home: transport.homeFolder),
           !roots.contains(canonical) {
            roots.append(canonical)
        }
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
        return AgentPanePrimaryRoot(answered: false, candidates: candidates.compactMap { $0 }, home: transport.homeFolder,
                                    agentHome: workspaceAgentHome?()?.home ?? standardAgentHome,
                                    canonicalHome: transport.homeFolder.flatMap { transport.sessions.paths.value($0) })
    }

    /// Whether `path` is in an agent-home folder: this workspace's base, else the standard one.
    /// Agent-home is only the folder of agent chats (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE).
    func isAgentHome(_ path: String) -> Bool {
        (workspaceAgentHome?()?.home ?? standardAgentHome)?.contains(path) == true
    }

    /// ``AgentHome/standard`` with its anchors' canonical forms remembered: read on every
    /// `terminalFolder` read, it ran a `realpath` of the home folder each time (#79699).
    var standardAgentHome: AgentHome? { AgentHome.standard(canonical: transport.sessions.paths.value) }

    /// Whether `folder` is a folder, remembered (``AcpmuxPaneSessions/directories``): a new terminal's
    /// folder check never runs a `stat` per read on the main thread (#79699).
    public func isFolder(_ folder: String) -> Bool { transport.sessions.directories.value(folder) }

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
    /// the header's Terminal, a shell block's Open in Terminal): the folder acpmux reported for the
    /// chat's session, else the one the chat starts in. Read without asking the page, so a
    /// terminal made in the key's frame gets it too. Nil for agent-home (``folderForOtherTabs(_:)``).
    public var terminalFolder: String? {
        let session = sessionId.flatMap(transport.sessions.folder(of:))
        let pageFolder = tabsNewTabFolder.flatMap { isHomeOrAbove($0) ? nil : $0 }
        return folderForOtherTabs(session ?? pickedFolder ?? chosenFolder ?? startFolders.current(of: self) ?? handshakeCwd ?? pageFolder)
    }

    /// Whether the user explicitly picked an agent-home folder on this pane: stops window-level
    /// folder inheritance from substituting another workspace's folder.
    public var pickedAgentHome: Bool {
        pickedFolder.map(isAgentHome) == true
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
        let canonical = await Task.detached(priority: .userInitiated) { AcpmuxPathPolicy.canonical(cwd) }.value
        let scope = await transport.preparedRoots() // canonical forms read off the main actor (#79699)
        guard pick == pickSequence else { return reply }
        let allowed = scope + transport.addedRoots + Array(transport.confirmedStartFolders)
        // An agent-home pick replaces an earlier project: it gives no terminal folder (``folderForOtherTabs(_:)``).
        let usable = isAgentHome(cwd) || allowed.contains(cwd) || canonical.map(allowed.contains) == true
        pickedFolder = usable ? cwd : nil
        return reply
    }

    /// "Choose Folder…" (`workspace.chooseFolder`): macOS's native Open sheet is the user
    /// confirmation, guarded against hidden background tabs and concurrent picker spam.
    func chooseFolder() async -> [String: Any] {
        guard let onChooseFolder else { return Self.unsupported("workspace.chooseFolder") }
        if let shown = modalHost.isShownForModal, !shown() {
            return AgentPaneReply.failure(code: "unavailable", message: "This pane is not visible.")
        }
        guard !modalHost.pickerInFlight else { return AgentPaneReply.success() }
        modalHost.pickerInFlight = true
        defer { modalHost.pickerInFlight = false }
        switch await onChooseFolder() {
        case .chosen(let folder):
            let pick = beginPick()
            let homeFolder = transport.homeFolder
            let (picked, home) = await Task.detached(priority: .userInitiated) {
                (AcpmuxPathPolicy.canonical(folder), homeFolder.flatMap(AcpmuxPathPolicy.canonical))
            }.value
            guard pick == pickSequence else { return AgentPaneReply.success() }
            guard let picked else {
                return AgentPaneReply.failure(code: AgentPaneFolderChoice.unavailableCode, message: "Choose an existing folder.")
            }
            // Normal project folders grant immediately from the native Open sheet; `~` and `/`
            // return without widening `addedRoots` so `workspace.useFolder` shows the inline
            // "Trust / Use this folder" confirmation first.
            if !AgentHome.isHomeOrAbove(picked, home: home ?? homeFolder) {
                chosenFolder = folder
                pickedFolder = nil
                await transport.grantPicked(picked)
            }
            return AgentPaneReply.success(["cwd": folder])
        case .cancelled:
            return AgentPaneReply.success()
        case .unavailable(let message):
            return AgentPaneReply.failure(code: AgentPaneFolderChoice.unavailableCode, message: message)
        }
    }

    /// Choose Folder… for a chat whose folder is missing (cx-nn3e.1): macOS's native folder sheet
    /// is the user confirmation, guarded against hidden background tabs and concurrent picker spam.
    func chooseChatFolder() async -> [String: Any] {
        guard let needed = seed?.folderNeeded, onChooseChatFolder != nil || Self.chatFolderChooser != nil else {
            return Self.unsupported("chat.folder.choose")
        }
        if let shown = modalHost.isShownForModal, !shown() {
            return AgentPaneReply.failure(code: "unavailable", message: "This pane is not visible.")
        }
        guard !modalHost.pickerInFlight else { return AgentPaneReply.success() }
        modalHost.pickerInFlight = true
        defer { modalHost.pickerInFlight = false }
        let result: AgentPaneChatFolderResult
        if let onChooseChatFolder { result = await onChooseChatFolder(needed.chat) }
        else if let chooser = Self.chatFolderChooser { result = await chooser(self, needed.chat) }
        else { result = .cancelled }
        switch result {
        case .adopt(let adopt, let cwd):
            if let cwd {
                let homeFolder = transport.homeFolder
                let (picked, home) = await Task.detached(priority: .userInitiated) {
                    (AcpmuxPathPolicy.canonical(cwd), homeFolder.flatMap(AcpmuxPathPolicy.canonical))
                }.value
                guard let picked else {
                    return AgentPaneReply.failure(code: AgentPaneFolderChoice.unavailableCode, message: "Choose an existing folder.")
                }
                if AgentHome.isHomeOrAbove(picked, home: home ?? homeFolder) {
                    transport.grantConfirmedStartFolder(picked, carryGesture: false)
                }
                seed?.folderNeeded = nil
                handshakeCwd = cwd
                pickedFolder = nil
                _ = beginPick()
            } else {
                seed?.folderNeeded = nil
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

    /// Whether `path` is the user's home folder (``AgentPaneTransport/homeFolder``) or above it,
    /// canonicalizing `homeFolder` so APFS case mismatches or symlinked home paths cannot bypass it.
    /// The canonical home is remembered (``AcpmuxPaneSessions/paths``), not read again per call:
    /// a `realpath` on each `terminalFolder` read stalled the main thread for 1144 ms (#79699).
    func isHomeOrAbove(_ path: String) -> Bool {
        let canonicalHome = transport.homeFolder.flatMap { transport.sessions.paths.value($0) }
        if let canonicalHome, AgentHome.isHomeOrAbove(path, home: canonicalHome) { return true }
        return AgentHome.isHomeOrAbove(path, home: transport.homeFolder)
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
    /// `home` in canonical form when the caller knows it (the pane remembers it, #79699); nil reads it.
    var canonicalHome: String?

    /// The root. May read the disk (`standardizingPath`, the standard agent home's lookup).
    func resolve() -> String? {
        if answered { return candidates.first }
        let agentHome = agentHome ?? AgentHome.standard
        let canonicalHome = self.canonicalHome ?? home.flatMap(AcpmuxPathPolicy.canonical)
        return candidates.first { candidate in
            if let canonicalHome, AgentHome.isHomeOrAbove(candidate, home: canonicalHome) { return false }
            return !AgentHome.isHomeOrAbove(candidate, home: home) && agentHome?.contains(candidate) != true
        }
    }
}

extension AgentPaneModel {
    /// The New Tab page's folder when a tab gave it; a context the spare pool prepared (``newTabPrepared``) names no
    /// tab's folder yet: no root, no start folder (SHORTCUT FRAMES F2 review).
    var tabsNewTabFolder: String? { newTabPrepared ? nil : newTab?.cwd }
}

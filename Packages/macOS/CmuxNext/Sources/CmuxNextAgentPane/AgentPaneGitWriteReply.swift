import Foundation

/// The page's git writes: `git.commit` / `git.push` from the changes view, a new chat's
/// `git.worktree.create` (cx-lyqio.2) and a worktree chat's `git.worktree.apply` (cx-lyqio.4) and
/// `git.worktree.remove` (cx-lyqio.5).
/// Its own type, so the pane model only forwards to it.
@MainActor
enum AgentPaneGitWriteReply {
    /// A commit or push runs in the folder of the pane's own session (from the host), never a
    /// folder the page names, and only when the page read the repository for that same session.
    static func reply(to write: AgentPaneGitWrite, in model: AgentPaneModel) async -> [String: Any] {
        let message = AgentPaneModel.gitWriteFailedMessage
        guard let onGitWrite = model.onGitWrite else { return await AgentPaneModel.gitFailure(.notConnected, message: message) }
        // New Worktree runs on the chat's machine: this Mac for a local chat, that machine for a
        // Cloud or SSH chat, never this Mac's disk for one (cmuxterm-hq#7856).
        if case .worktree(let cwd, _, _) = write {
            let onChatMachine = model.remoteChat ? model.gitWritesOnChatMachine?() == true : model.gitWritesHere?() == true
            guard onChatMachine else { return await AgentPaneModel.gitFailure(.noSessionFolder, message: message) }
            return await newWorktree(write, in: cwd, model: model)
        }
        if case .worktreeSetupRun(let cwd, _, _) = write { return await setupRun(write, in: cwd, model: model) }
        // Only a chat whose repository is this Mac's writes (the same rule as Stage, cx-tcwj).
        guard model.gitWritesHere?() == true else { return await AgentPaneModel.gitFailure(.noSessionFolder, message: message) }
        guard let sessionId = model.sessionId else { return await AgentPaneModel.gitFailure(.noSessionFolder, message: message) }
        guard write.sessionId == sessionId else { return await AgentPaneModel.gitFailure(.sessionChanged, message: message) }
        // Apply changes the user's own checkout and Remove deletes a folder: only on their click.
        switch write {
        case .worktreeApply, .worktreeRemove:
            if !model.transport.gestures.consume() { return AgentPaneModel.transportFailure(.gestureRequired) }
        default:
            break
        }
        let folder: AgentPaneSessionFolder?
        do {
            folder = try await model.host.sessionFolder(sessionId: sessionId)
        } catch {
            return await AgentPaneModel.gitFailure(.notConnected, message: message)
        }
        guard let folder, folder.isLocal, folder.cwd.hasPrefix("/") else {
            return await AgentPaneModel.gitFailure(.noSessionFolder, message: message)
        }
        return await AgentPaneModel.gitReply(message: message) { try await onGitWrite(write, folder.cwd) }
    }

    /// New Worktree: a new chat's own worktree of `cwd`, made on the user's click and only before
    /// the chat starts. The folder passes the same check as one the user picks for a chat
    /// (`workspace.useFolder`): a project folder, never the home folder or a folder above it, and
    /// the worktree is made of the folder as that check names it (symlinks resolved). The page then
    /// starts the chat in the worktree through `workspace.useFolder`. A Cloud or SSH chat's folder
    /// is checked by that machine's store, as a folder picked there is, and this Mac's disk is never read.
    /// `gestureSpent`: the click that asked was already counted (a GitHub repository's checkout, which ends here).
    static func newWorktree(_ write: AgentPaneGitWrite, in cwd: String, model: AgentPaneModel, gestureSpent: Bool = false) async -> [String: Any] {
        let message = AgentPaneModel.gitWriteFailedMessage
        guard let onGitWrite = model.onGitWrite else { return await AgentPaneModel.gitFailure(.notConnected, message: message) }
        guard model.sessionId == nil else { return await AgentPaneModel.gitFailure(.sessionChanged, message: message) }
        guard gestureSpent || model.transport.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        // The click checked just above (or the caller's, for a GitHub checkout) is this pick's: the folder is
        // granted on it, never on a second gesture the person never gave (cmux#76281).
        let answer = model.remoteChat
            ? await model.startFolders.useRemote(cwd, confirm: false, transport: model.transport)
            : await model.startFolders.use(cwd, confirm: false, transport: model.transport, gestureSpent: true)
        guard let value = answer["value"] as? [String: Any], value["status"] as? String == "ok",
              let folder = value["cwd"] as? String, folder.hasPrefix("/") else {
            return await AgentPaneModel.gitFailure(.noSessionFolder, message: message)
        }
        guard case .worktree(_, let name, let key) = write else { return await AgentPaneModel.gitFailure(.failed, message: message) }
        let named = AgentPaneGitWrite.worktree(cwd: folder, name: name, key: key)
        let reply = await AgentPaneModel.gitReply(message: message) { try await onGitWrite(named, folder) }
        if !model.remoteChat { await grantMadeWorktree(reply, model: model) }
        return reply
    }

    /// The worktree this Mac's host just made for the chat, on the person's click: a root of the pane, and that click
    /// goes on to the chat that starts there (``AgentPaneTransport/grantPicked(_:carryGesture:trust:)``). The page then
    /// starts the chat in it (`workspace.useFolder`, then `session/new`) with no gesture left: a clone and a worktree can
    /// take minutes, and without this every harness's start was refused ("This folder is outside the folders this pane
    /// may use", cmux#76281). The root is the host's own reply, never a folder the page names, and never the home
    /// folder or above.
    static func grantMadeWorktree(_ reply: [String: Any], model: AgentPaneModel) async {
        // The host's reply is `{value: {root, branch, …}, replayed}` (what the page reads as `reply.value.root`).
        let worktree = (reply["value"] as? [String: Any])?["value"] as? [String: Any]
        guard reply["ok"] as? Bool == true, let root = worktree?["root"] as? String, root.hasPrefix("/") else { return }
        let homeFolder = model.transport.homeFolder
        let (made, home) = await Task.detached(priority: .userInitiated) {
            (AcpmuxPathPolicy.canonical(root).flatMap { AcpmuxPathPolicy.isDirectory($0) ? $0 : nil },
             homeFolder.flatMap(AcpmuxPathPolicy.canonical))
        }.value
        guard let made, !AgentHome.isHomeOrAbove(made, home: home) else { return }
        await model.transport.grantPicked(made)
    }

    /// Run Setup / Retry: runs a repository's setup script, so only on the person's click, only
    /// on this Mac, and only in the worktree this chat is in (its session's folder, or before the
    /// first send the folder it was started in), which the page's `path` must name.
    static func setupRun(_ write: AgentPaneGitWrite, in cwd: String, model: AgentPaneModel) async -> [String: Any] {
        let message = AgentPaneModel.gitWriteFailedMessage
        guard let onGitWrite = model.onGitWrite else { return await AgentPaneModel.gitFailure(.notConnected, message: message) }
        guard model.gitWritesHere?() == true else { return await AgentPaneModel.gitFailure(.noSessionFolder, message: message) }
        let folder: String?
        if let sessionId = model.sessionId {
            do {
                folder = try await model.host.sessionFolder(sessionId: sessionId).flatMap { $0.isLocal ? $0.cwd : nil }
            } catch {
                return await AgentPaneModel.gitFailure(.notConnected, message: message)
            }
        } else {
            folder = model.pickedFolder
        }
        guard let folder, folder == cwd else { return await AgentPaneModel.gitFailure(.noSessionFolder, message: message) }
        guard model.transport.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        return await AgentPaneModel.gitReply(message: message) { try await onGitWrite(write, folder) }
    }
}

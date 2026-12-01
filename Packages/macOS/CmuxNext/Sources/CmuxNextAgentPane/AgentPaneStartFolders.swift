public import Foundation

/// One pane's start folder (cx-9aps): the store's answer (`workspace.agent_start.get`) and the
/// rules that use it for the handshake, a folder the user picks (`workspace.useFolder`), the
/// relay's fill and roots. Its own type, so the pane model only forwards to it.
@MainActor
public final class AgentPaneStartFolders {
    /// Asks the store where a new chat starts, with the folder the pane proposes (a seed, the New
    /// Tab page's folder, a pick). Nil, or a nil answer, means a daemon without
    /// workspace-agent-start-v1: the pane then decides as before (compatibility only, removed
    /// with bead cx-6bf9).
    public var resolve: (@MainActor (_ proposed: String?) async -> AgentPaneStartFolder?)?
    /// The store's last answer for this pane's new chat.
    public internal(set) var answer: AgentPaneStartFolder?
    /// The App's saved environments a New Tab page starts a chat with (`environment.*`).
    public var environments: (any AgentPaneEnvironmentStoring)?

    /// The store's answer asked for alongside the handshake's acpmux connect (``prefetch(for:)``),
    /// with the folder it was asked for: the handshake takes it when it proposes the same folder.
    private var prefetched: Task<(proposed: String?, answer: AgentPaneStartFolder?), Never>?

    public init() {}

    /// Asks the store where `model`'s new chat starts while the handshake still connects to acpmux,
    /// instead of after it: the handshake's own proposal is the seed's folder, else the New Tab
    /// page's, both known before it connects. Nothing is asked for a chat with a session, a seed
    /// whose read is still to come (its folder is not known yet) or a pane without the store's rules.
    func prefetch(for model: AgentPaneModel) {
        // A handshake that already took the last one awaits it on its own; this one is the next's.
        prefetched = nil
        guard model.sessionId == nil, resolve != nil, model.seed?.pending != true else { return }
        let proposed = model.seed?.knownCwd ?? (model.newTab != nil ? model.tabsNewTabFolder : nil)
        // task-owner: one store read the handshake reply awaits (``resolved(_:)``) or drops; replaced by the next prefetch
        prefetched = Task { @MainActor [weak self] in (proposed, await self?.resolve?(proposed)) }
    }

    /// The store's answer for `proposed`: the prefetched one when it was asked for the same folder
    /// and got an answer, else asked now. An empty prefetch (a transient failure, a cold start before
    /// the daemon connected) is asked again rather than taken as "no store rules" (#35415). Nil
    /// without the store's rules (compatibility only, cx-6bf9).
    private func resolved(_ proposed: String?) async -> AgentPaneStartFolder? {
        if let task = prefetched {
            prefetched = nil
            let early = await task.value
            if early.proposed == proposed, let answer = early.answer { return answer }
        }
        guard let resolve else { return nil }
        return await resolve(proposed)
    }

    /// The store's start folder while it is still current: a seed (the pane's own proposal), or a
    /// folder the workspace still has (its agent folder or a tab's folder). A folder the workspace
    /// dropped after the handshake is no root and no fill.
    func current(of model: AgentPaneModel) -> String? {
        guard let answer, let folder = answer.folder else { return nil }
        if answer.kind == .seed { return folder }
        return (model.workspaceRoots?() ?? []).contains(folder) ? folder : nil
    }

    /// The handshake's start folder: the store's answer when the daemon has it (the page shows it;
    /// `startKind`, `chooseFolder` for agent-home), else the pane's own rules (compatibility only,
    /// cx-6bf9). True when the folder was filled in rather than proposed (no root of its own).
    func apply(to handshake: inout AgentPaneHandshake, ready: Bool, model: AgentPaneModel) async -> Bool {
        guard model.sessionId == nil else { return false }
        if let answer = await resolved(handshake.cwd) {
            self.answer = answer
            // A reconnect keeps the page's own pick; it learns the start folder only from `ready`.
            // A proposed folder the store skipped (`~`, above it) never reaches the page.
            if ready || answer.kind == .seed || answer.skipped != nil { handshake.cwd = answer.folder }
            handshake.startKind = answer.kind.rawValue
            if answer.kind == .agentHome, model.onChooseFolder != nil { handshake.chooseFolder = true }
            return answer.kind != .seed
        }
        // Compatibility only (a daemon without workspace-agent-start-v1). Remove with cx-6bf9.
        // An inherited or default `~`, or an agent-home folder, is no chat folder (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE).
        var filled = false
        if let cwd = handshake.cwd, model.isHomeOrAbove(cwd) || model.isAgentHome(cwd) { handshake.cwd = nil }
        if ready, handshake.cwd == nil, let root = model.primaryRoot() {
            handshake.cwd = root
            filled = true
        }
        // A new chat with no folder starts in agent-home; the page offers Choose Folder….
        if handshake.cwd == nil, model.primaryRoot() == nil, model.onChooseFolder != nil, model.workspaceAgentHome?() != nil {
            handshake.chooseFolder = true
        }
        return filled
    }

    /// Where this pane's new chat starts, from what the app already holds, with no daemon read: the
    /// store's rules (cmux-tui-core state/agent_start.rs) over the seed or New Tab folder, the pane's
    /// chosen folder and the workspace's roots, none of them the home folder, above it or in
    /// agent-home; else no folder, with Choose Folder… where ``apply(to:ready:model:)`` offers it. The
    /// page draws it on its first frame; the handshake's answer replaces it when the store differs
    /// (a folder that no longer exists, a symlink's canonical path). Nil for a chat with a session
    /// or on another machine, whose folder is not this Mac's to name.
    func local(of model: AgentPaneModel) -> AgentPaneNewTabStart? {
        guard model.sessionId == nil, !model.remoteChat else { return nil }
        let home = model.homeFolder
        let agentHome = model.workspaceAgentHome?()?.home ?? AgentHome.standard
        let proposed = [model.seed?.knownCwd ?? model.tabsNewTabFolder, model.chosenFolder] + (model.workspaceRoots?() ?? []).map(Optional.some)
        if let folder = proposed.compactMap({ $0 }).first(where: { !AgentHome.isHomeOrAbove($0, home: home) && agentHome?.contains($0) != true }) {
            return AgentPaneNewTabStart(cwd: folder)
        }
        let offers = model.onChooseFolder != nil && model.workspaceAgentHome?() != nil
        return AgentPaneNewTabStart(chooseFolder: offers ? true : nil)
    }

    /// `workspace.useFolder` (cx-nn3e): a folder the user picked for a chat, before any chat starts
    /// there. A project folder is used at once (`ok`), and the person's click makes a folder outside
    /// every root a root (``grantPicked(_:model:)``). The home folder is asked about first
    /// (`confirm`, reason `home`): an agent there can read all of it, and macOS asks for Photos,
    /// Documents and more. The answer (`confirm`) spends its click's gesture and makes the home
    /// folder a root, so the chat starts there at once. `/` and the folders above the home folder are refused (reason `root`).
    func use(_ path: String, confirm: Bool, model: AgentPaneModel) async -> [String: Any] {
        let homeFolder = model.homeFolder
        // The store's rules when the daemon has them (cx-9aps): it names the folder or why not.
        if let resolve, let answer = await resolve(path) {
            if answer.kind == .seed, let cwd = answer.cwd {
                await Self.grantPicked(cwd, model: model)
                return AgentPaneReply.success(["status": "ok", "cwd": cwd])
            }
            // An agent-home folder picked itself (cx-djoj7): the store names it as the chat's.
            if answer.kind == .agentHome, answer.skipped == nil, let home = answer.agentHome {
                return AgentPaneReply.success(["status": "ok", "cwd": home])
            }
            switch answer.skipped?.reason {
            case .home:
                // Granted only when the pick is this Mac's own home folder, checked here again:
                // never a fallback, and never a folder a symlink points at after the store's check.
                let (picked, home) = await Task.detached {
                    (AgentPanePathPolicy.canonical(path), homeFolder.flatMap(AgentPanePathPolicy.canonical))
                }.value
                guard let home, picked == home else { return AgentPaneModel.transportFailure(.pathInvalid) }
                return await Self.answerHome(home, confirm: confirm, model: model)
            case .aboveHome: return AgentPaneReply.success(["status": "refused", "reason": "root", "cwd": path])
            case .agentHome: return AgentPaneReply.success(["status": "ok", "cwd": answer.agentHome ?? path])
            case .missing, nil: return AgentPaneModel.folderMissing(path)
            }
        }
        // Compatibility only (a daemon without workspace-agent-start-v1). Remove with cx-6bf9.
        let (canonical, home) = await Task.detached {
            (AgentPanePathPolicy.canonical(path).flatMap { AgentPanePathPolicy.isDirectory($0) ? $0 : nil },
             homeFolder.flatMap(AgentPanePathPolicy.canonical))
        }.value
        guard let folder = canonical else { return AgentPaneModel.transportFailure(.pathInvalid) }
        guard AgentHome.isHomeOrAbove(folder, home: home) else {
            await Self.grantPicked(folder, model: model)
            return AgentPaneReply.success(["status": "ok", "cwd": folder])
        }
        guard let home, folder == home else { return AgentPaneReply.success(["status": "refused", "reason": "root", "cwd": folder]) }
        return await Self.answerHome(home, confirm: confirm, model: model)
    }

    /// A project folder the person picked (hq#2569 item 1): their click on it makes it a root of
    /// this pane. A pick with no gesture behind it (page script) grants nothing.
    private static func grantPicked(_ path: String, model: AgentPaneModel) async {
        // The store's spelling is not always the canonical one the relay compares (a symlink).
        guard let folder = await Task.detached(operation: { AgentPanePathPolicy.canonical(path) }).value,
              model.gestures.consume() else { return }
        model.grant(folder)
    }

    /// The home folder the user picked: asked about first; the answer (on its click) makes it a
    /// root of this pane, so the chat starts there at once.
    private static func answerHome(_ home: String, confirm: Bool, model: AgentPaneModel) async -> [String: Any] {
        if model.addedRoots.contains(home) { return AgentPaneReply.success(["status": "ok", "cwd": home]) }
        guard confirm else { return AgentPaneReply.success(["status": "confirm", "reason": "home", "cwd": home]) }
        guard model.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        model.grant(home)
        return AgentPaneReply.success(["status": "ok", "cwd": home])
    }
}

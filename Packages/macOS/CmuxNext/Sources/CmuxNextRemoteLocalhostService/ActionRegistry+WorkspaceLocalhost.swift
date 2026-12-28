public import CmuxNextActions
import CmuxNextDaemon
import CmuxNextWakeups

/// Set Workspace Localhost (cx-d0d.41, plans/cmux-next/remote-localhost.md 9):
/// whose localhost a workspace's browser tabs reach is the person's own
/// choice, a personal row of the home daemon (`personal-remote-localhost-v1`),
/// not cmux.json. A palette, menu or key run is the person's. Any other run
/// (the CLI, a script, a page) applies only after the person approves it on a
/// native sheet, so an agent in a terminal cannot change it. MCP never offers it.
extension ActionRegistry {
    /// Runs `workspace.setRemoteLocalhost`. `workspace` resolves the
    /// invocation's workspace (id and name); `approve` shows the native sheet
    /// for a workspace name and choice title and returns whether the person
    /// confirmed it.
    public func setWorkspaceLocalhost(_ invocation: ActionInvocation, workspace: () throws -> (id: String, name: String),
                                      machines: any RemoteLocalhostMachines,
                                      refusals: (unknown: (String) -> String, noWorkspace: String, notApproved: String),
                                      approve: @escaping @MainActor (_ workspace: String, _ choice: String) async -> Bool) throws {
        let raw = invocation["localhost"]?.stringValue ?? ""
        // machine: the workspace's machine; thisMac: this Mac; setting: follow the setting (nil).
        let choices: [String: Bool?] = ["machine": true, "thisMac": false, "setting": nil]
        guard let choice = choices[raw] else { throw ActionFailure.invalidTarget(refusals.unknown(raw)) }
        let model = try workspace()
        guard let address = machines.personalAddress(ofWorkspace: model.id) else {
            throw ActionFailure.invalidTarget(refusals.noWorkspace)
        }
        let request = SetPersonalWorkspaceRequest(sessionID: address.session, workspaceKey: WorkspaceKey(rawValue: address.key),
                                                  remoteLocalhost: choice.map { .set($0) } ?? .clear)
        let home = machines.localRemoteDaemon
        guard invocation.origin != .user else {
            home.send("set-personal-workspace") { try await $0.setPersonalWorkspace(request) }
            return
        }
        let name = Self.quoted(model.name), title = choiceTitle(raw), notApproved = refusals.notApproved
        track(Task {
            // The sheet goes before the caller stops waiting (the router never
            // cancels tracked work): a change nobody waits for never happens.
            let sheet = Task { await approve(name, title) }
            let deadline = DemandTimer(owner: "remote-localhost-approval")
            deadline.schedule(after: ActionDescriptor.resultDeadline - .seconds(5)) { sheet.cancel() }
            defer { deadline.cancel() }
            guard await sheet.value, !sheet.isCancelled else {
                return ActionWorkFailure(refusal: .unavailable, reason: notApproved)
            }
            return await home.failure("set-personal-workspace") { try await $0.setPersonalWorkspace(request) }
        })
    }

    /// The workspace's name for the sheet: one quoted line, so a name an
    /// agent chose cannot read as part of the question.
    private static func quoted(_ name: String) -> String {
        var shown = ""; shown.reserveCapacity(64)
        var count = 0, inNewlines = false, sawContent = false, truncated = false
        for ch in name {
            if ch.isNewline { if sawContent { inNewlines = true }; continue }
            if inNewlines {
                if count == 60 { truncated = true; break }
                shown.append(" "); count += 1; inNewlines = false
            }
            if count == 60 { truncated = true; break }
            shown.append(ch); count += 1; sawContent = true
        }
        let body = truncated ? String(shown.prefix(59)) + "\u{2026}" : shown
        return "\u{201C}\(body)\u{201D}"
    }

    /// The menu title of a choice, for the sheet.
    private func choiceTitle(_ value: String) -> String {
        let argument = descriptor(for: "workspace.setRemoteLocalhost")?.arguments.first { $0.name == "localhost" }
        guard case .enumeration(let cases)? = argument?.kind else { return value }
        return cases.first { $0.value == value }?.title ?? value
    }
}

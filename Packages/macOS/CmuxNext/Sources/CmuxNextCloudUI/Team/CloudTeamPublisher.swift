import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import Foundation

/// Tells the person's team about their Cloud chats (lane D): each chat tab on one of their Cloud
/// machines is published to TeamDO (`team.cloud.session.publish`) when it starts and whenever its
/// title, activity (working, needs attention, idle) or its machine's state changes. It follows the
/// Cloud machines' stores through one ``ObservationStream`` (no timer; an equal value wakes
/// nothing) and sends only what changed (``CloudTeamPublishPlan``), ``width`` at a time from one
/// drain: a machine's state change touches every chat on it, and one call each at once (2026-12-01:
/// 40-95 `cloud.owner.op` at the same instant on every connect or park) filled the daemon's Cloud
/// API workers, so machine calls and Cloud starts were refused "busy". Teammates' machines are never
/// here (CloudMachineShare refuses them), so everything it publishes is the person's own.
@MainActor
final class CloudTeamPublisher {
    private weak var host: (any CloudTeamHost)?
    private let store: CloudTeamSessionStore
    private var plan = CloudTeamPublishPlan()
    private var account: [String?] = []
    private var ids = CloudTeamIDCheck()
    private var watching: Task<Void, Never>?
    private var draining: Task<Void, Never>?

    init(host: any CloudTeamHost, store: CloudTeamSessionStore) {
        self.host = host
        self.store = store
    }

    /// Starts following the Cloud chats (once).
    func start() {
        guard watching == nil else { return }
        // task-owner: the publisher's one observation of the Cloud chats; it lives with the app.
        watching = Task { [weak self] in
            for await _ in ObservationStream({ [weak self] in self?.inputs() ?? [] }) {
                self?.flush()
            }
        }
    }

    /// Publishes in flight at once.
    static let width = 4

    /// Sends every chat whose published state changed (also right after a chat starts): starts the
    /// drain, or has the running one read the chats again when its batch ends.
    func flush() {
        guard let host, host.cloudTeamSignedIn, host.cloudTeamID != nil else { return plan.reset() }
        let now = [host.cloudTeamUserID, host.cloudTeamID]
        if now != account {
            account = now
            plan.reset()
        }
        guard draining == nil else { return }
        // task-owner: CloudTeamPublisher.draining: the one publish drain; it clears itself when nothing is left.
        draining = Task { [weak self] in
            await self?.drain()
            self?.draining = nil
        }
    }

    /// Sends the changes ``width`` at a time, reading the chats again before each batch, until none
    /// is left. A refused publish ends the drain: it is sent again on a chat's next change, never at
    /// once (a "busy" daemon is not asked again in a loop).
    private func drain() async {
        while let host, host.cloudTeamSignedIn, host.cloudTeamID != nil {
            let batch = plan.changes(inputs(), now: Int(Date().timeIntervalSince1970 * 1000), limit: Self.width)
            guard !batch.isEmpty else { return }
            let store = store
            // task-owner: CloudTeamPublisher.drain: one publish of this batch, awaited just below. Plain
            // main-actor tasks, not a task group: `group.addTask { @MainActor in }` here stops the Release
            // compile ("pattern that the region-based isolation checker does not understand how to check").
            let sends = batch.map { input, at in
                Task { () -> String? in
                    do {
                        _ = try await store.publish(input.ref, title: input.title, workspace: input.workspace, harness: input.harness,
                                                    machineState: input.machineState, activity: input.activity, lastActivityAt: at)
                        return nil
                    } catch {
                        return input.ref.key
                    }
                }
            }
            var refused: [String] = []
            for send in sends { if let key = await send.value { refused.append(key) } }
            guard refused.isEmpty else { return refused.forEach { plan.forget($0) } }
        }
    }

    /// Every chat tab with a session on the person's Cloud machines, as it would be published now.
    func inputs() -> [CloudTeamPublishInput] {
        guard let host, let team = host.cloudTeamID else { return [] }
        var out: [CloudTeamPublishInput] = []
        // Only ids TeamDO takes (CloudSessionVm, CloudSessionId): another one would be refused on every change.
        for machine in host.cloudTeamMachines where ids.isVM(machine.vm) {
            let store = machine.store
            let connected = if case .connected = store.connectionState { true } else { false }
            let state = CloudTeamPublishInput.machineState(status: machine.status, connected: connected)
            for tab in store.liveTabs {
                guard let agent = tab.agentSession, let session = agent.session, ids.isSession(session) else { continue }
                let workspace = store.pane(holding: tab).flatMap { store.location(of: $0)?.workspace }
                    .map { $0.resourceID?.rawValue ?? $0.id }.flatMap { ids.isSession($0) ? $0 : nil }
                out.append(CloudTeamPublishInput(
                    ref: .init(team: team, vm: machine.vm, session: session, kind: .chat), title: tab.displayTitle,
                    workspace: workspace, harness: agent.harness, machineState: state,
                    activity: CloudTeamPublishInput.activity(agentState: tab.agent.map(\.state.rawValue), attention: tab.attention != nil)))
            }
        }
        return out
    }
}

import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import Foundation

/// Tells the person's team about their Cloud chats (lane D): each chat tab on one of their Cloud
/// machines is published to TeamDO (`team.cloud.session.publish`) when it starts and whenever its
/// title, activity (working, needs attention, idle) or its machine's state changes. Each tab of the
/// Cloud machines' stores has its own observation (``ObservedItemsFeed``): one chat's change re-reads
/// that chat only and marks it to send, with no pass over every Cloud chat (it read every chat's title,
/// agent and attention at each change of any one). It sends only what changed (``CloudTeamPublishPlan``),
/// ``width`` at a time from one drain: a machine's state change touches every chat on it, and one call each at once (2026-12-01:
/// 40-95 `cloud.owner.op` at the same instant on every connect or park) filled the daemon's Cloud
/// API workers, so machine calls and Cloud starts were refused "busy". Teammates' machines are never
/// here (CloudMachineShare refuses them), so everything it publishes is the person's own.
@MainActor
final class CloudTeamPublisher {
    /// One Cloud tab as the publisher reads it: its id and what it would publish now (nil: not a chat TeamDO takes).
    nonisolated struct Chat: Equatable, Sendable {
        var tab: String
        var input: CloudTeamPublishInput?
    }

    private weak var host: (any CloudTeamHost)?
    private let store: CloudTeamSessionStore
    private var plan = CloudTeamPublishPlan()
    private var account: [String?] = []
    private var ids = CloudTeamIDCheck()
    private var chats: ObservedItemsFeed<TabModel, Chat>?
    private var draining: Task<Void, Never>?
    /// Each listed tab's Cloud machine id and store, by the tab's object, as of the last list.
    private var machines: [ObjectIdentifier: (vm: String, store: DaemonStore)] = [:]
    /// What each Cloud chat would publish now, by tab id.
    private var inputs: [String: CloudTeamPublishInput] = [:]
    /// The tabs whose input changed since the drain last looked at them.
    private var dirty: Set<String> = []
    /// The plan was reset (signed out, another account): every chat is looked at again.
    private var needsAll = false

    init(host: any CloudTeamHost, store: CloudTeamSessionStore) {
        self.host = host
        self.store = store
    }

    /// Starts following the Cloud chats (once).
    func start() {
        guard chats == nil else { return }
        let chats = ObservedItemsFeed<TabModel, Chat>(
            list: { [weak self] in self?.listTabs() },
            // By object: a tab the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" },
            item: { [weak self] tab in self?.chat(tab) },
            update: { [weak self] update in self?.chatsChanged(update) })
        self.chats = chats
        chats.start()
    }

    /// Stops following the Cloud chats (tests; the app's publisher lives with the app).
    func stop() {
        chats?.stop()
        chats = nil
    }

    /// Publishes in flight at once.
    static let width = 4

    /// Sends every chat whose published state changed (also right after a chat starts): starts the
    /// drain, or has the running one read the chats again when its batch ends.
    func flush() {
        guard let host, host.cloudTeamSignedIn, host.cloudTeamID != nil else { return reset() }
        let now = [host.cloudTeamUserID, host.cloudTeamID]
        if now != account {
            account = now
            reset()
        }
        guard draining == nil else { return }
        // task-owner: CloudTeamPublisher.draining: the one publish drain; it clears itself when nothing is left.
        draining = Task { [weak self] in
            await self?.drain()
            self?.draining = nil
        }
    }

    private func reset() {
        plan.reset()
        needsAll = true
    }

    /// Sends the changes ``width`` at a time, taking the changed chats before each batch, until none
    /// is left. A refused publish ends the drain: it is sent again on a chat's next change, never at
    /// once (a "busy" daemon is not asked again in a loop).
    private func drain() async {
        while let host, host.cloudTeamSignedIn, host.cloudTeamID != nil {
            let batch = nextBatch()
            guard !batch.isEmpty else { return }
            let store = store
            // task-owner: CloudTeamPublisher.drain: one publish of this batch, awaited just below. Plain
            // main-actor tasks, not a task group: `group.addTask { @MainActor in }` here stops the Release
            // compile ("pattern that the region-based isolation checker does not understand how to check").
            let sends = batch.map { tab, input, at in
                Task { () -> (tab: String, key: String)? in
                    do {
                        _ = try await store.publish(input.ref, title: input.title, workspace: input.workspace, harness: input.harness,
                                                    machineState: input.machineState, activity: input.activity, lastActivityAt: at)
                        return nil
                    } catch {
                        return (tab, input.ref.key)
                    }
                }
            }
            var refused: [(tab: String, key: String)] = []
            for send in sends { if let failed = await send.value { refused.append(failed) } }
            guard refused.isEmpty else {
                // Sent again with the next change of any chat, as the plan forgot them.
                for failed in refused {
                    plan.forget(failed.key)
                    dirty.insert(failed.tab)
                }
                return
            }
        }
    }

    /// The next changed chats to send, at most ``width``: only the chats marked since the last batch are looked at
    /// (every chat after a reset of the plan).
    private func nextBatch() -> [(tab: String, input: CloudTeamPublishInput, at: Int)] {
        if needsAll {
            needsAll = false
            dirty = Set(inputs.keys)
        }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var batch: [(tab: String, input: CloudTeamPublishInput, at: Int)] = []
        while batch.count < Self.width, let tab = dirty.popFirst() {
            ObservationWork.visited(1, "CloudTeamPublisher.pending")
            guard let input = inputs[tab], let change = plan.changes([input], now: now).first else { continue }
            batch.append((tab, change.0, change.1))
        }
        return batch
    }

    // MARK: Chats

    /// Every tab of the person's Cloud machines (nil while no team is active), keeping each one's machine. Read in
    /// the list's observation: it observes which machines and tabs there are, never a tab's fields or a machine's state.
    private func listTabs() -> [TabModel]? {
        guard let host, host.cloudTeamID != nil else {
            // No team: the chats are told again in full when one is active (as a flush without a team resets the plan).
            reset()
            return nil
        }
        var tabs: [TabModel] = []
        var machines: [ObjectIdentifier: (vm: String, store: DaemonStore)] = [:]
        // Only ids TeamDO takes (CloudSessionVm, CloudSessionId): another one would be refused on every change.
        for vm in host.cloudTeamMachineIDs where ids.isVM(vm) {
            guard let store = host.cloudTeamStore(vm) else { continue }
            for tab in store.liveTabs {
                machines[ObjectIdentifier(tab)] = (vm, store)
                tabs.append(tab)
            }
        }
        self.machines = machines
        return tabs
    }

    /// One tab as it would be published now: its title, agent, attention, workspace and its machine's state.
    private func chat(_ tab: TabModel) -> Chat {
        guard let host, let team = host.cloudTeamID, let machine = machines[ObjectIdentifier(tab)],
              let agent = tab.agentSession, let session = agent.session, ids.isSession(session) else {
            return Chat(tab: tab.id, input: nil)
        }
        let store = machine.store
        let connected = if case .connected = store.connectionState { true } else { false }
        let state = CloudTeamPublishInput.machineState(status: host.cloudTeamStatus(machine.vm) ?? "unknown", connected: connected)
        let workspace = store.pane(holding: tab).flatMap { store.location(of: $0)?.workspace }
            .map { $0.resourceID?.rawValue ?? $0.id }.flatMap { ids.isSession($0) ? $0 : nil }
        return Chat(tab: tab.id, input: CloudTeamPublishInput(
            ref: .init(team: team, vm: machine.vm, session: session, kind: .chat), title: tab.displayTitle,
            workspace: workspace, harness: agent.harness, machineState: state,
            activity: CloudTeamPublishInput.activity(agentState: tab.agent.map(\.state.rawValue), attention: tab.attention != nil)))
    }

    /// Takes one change of the feed: every tab after a pass over the list (a tab or machine came or went), or one tab.
    private func chatsChanged(_ update: ObservedItemsFeed<TabModel, Chat>.Update) {
        switch update {
        case .items(let items):
            ObservationWork.visited(items.count, "CloudTeamPublisher.chats")
            var next: [String: CloudTeamPublishInput] = [:]
            for item in items { if let input = item.input { next[item.tab] = input } }
            for (tab, input) in next where inputs[tab] != input { dirty.insert(tab) }
            dirty = dirty.filter { next[$0] != nil }
            inputs = next
        case .item(let change):
            ObservationWork.visited(1, "CloudTeamPublisher.chat")
            if change.old.tab != change.new.tab { inputs[change.old.tab] = nil }
            inputs[change.new.tab] = change.new.input
            if change.new.input != nil { dirty.insert(change.new.tab) } else { dirty.remove(change.new.tab) }
        }
        flush()
    }
}

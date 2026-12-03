import CmuxDomain
import Foundation
import Observation

/// How far the read of the Mac's agents has got.
enum NewTaskOfferPhase: Equatable {
    case loading
    case loaded(NewTaskOffer)
    case failed(String)
}

/// Where a task the Mac refused went, for the words the app says about it.
public enum NewTaskReturn: Sendable, Equatable {
    /// Back in the composer.
    case composer
    /// Saved in Drafts (the composer holds another task).
    case drafts
    /// Not handed back: the agent's command may already run on the Mac.
    case mayHaveStarted
}

/// The task composer's state: the task it holds, the Mac's offer for it, and what Start sent.
///
/// It outlives the composer's screen (the New Task button's host keeps it), so a task left
/// half-written is there when the composer opens again, and a refused one can come back to it.
@MainActor
@Observable
final class NewTaskModel {
    let source: any NewTaskSource
    /// The task the composer holds.
    var draft: NewTaskDraft
    /// Why the Mac refused the task that came back; shown until the next Start or leave.
    var refusal: String?
    private(set) var phase = NewTaskOfferPhase.loading
    /// What Start sent, shown while the Mac answers and while the screen closes.
    private(set) var sent: NewTaskDraft?

    init(source: any NewTaskSource) {
        self.source = source
        let setup = source.setup
        draft = NewTaskDraft(picks: setup.picks, macID: setup.macID, directory: setup.directory, launch: setup.launch)
    }

    // MARK: What the screen shows

    var shown: NewTaskDraft { sent ?? draft }
    var isSent: Bool { sent != nil }
    var mac: Mac? { source.mac(for: shown) }
    var folders: [String] { mac.map { source.folders(on: $0.id) } ?? [] }
    var folder: String? { mac.flatMap { source.folder(for: shown, on: $0.id) } }

    var offer: NewTaskOffer? {
        if case .loaded(let offer) = phase { return offer }
        return nil
    }

    /// Why Start is off. Start names its agents, so it waits for the Mac's list.
    var blocker: NewTaskBlocker? {
        if let blocker = source.blocker(shown) { return blocker }
        guard let offer else { return .noAgent }
        if shown.picks.isEmpty, offer.defaultAgent == nil { return .noAgent }
        return nil
    }

    /// The agents Start runs: the picks, or the agent the Mac would start.
    func shownAgents(_ offer: NewTaskOffer) -> [NewTaskAgent] {
        if shown.picks.isEmpty { return offer.defaultAgent.map { [$0] } ?? [] }
        return shown.picks.compactMap { offer.agent($0.agentID) }
    }

    /// Whether `agent`'s row is checked: picked, or the one a task with no pick starts.
    func isPicked(_ agent: NewTaskAgent, in offer: NewTaskOffer) -> Bool {
        shown.picks.isEmpty ? offer.defaultAgentID == agent.id : shown.picks.contains { $0.agentID == agent.id }
    }

    /// `agent`'s settings as its pickers show them and as Start sends them.
    func settled(_ agent: NewTaskAgent) -> NewTaskPick {
        let picked = shown.picks.first { $0.agentID == agent.id } ?? NewTaskPick(agent)
        return picked.settled(for: agent, last: source.lastSettings(for: agent.id))
    }

    /// The model `agent` runs, by name; nil for an agent that lists none.
    func modelName(_ agent: NewTaskAgent) -> String? {
        guard !agent.models.isEmpty else { return nil }
        return settled(agent).model.map { id in agent.model(id)?.name ?? id }
    }

    /// "Opus 5.5 · High · Plan": an agent's settings in one line.
    func summary(_ agent: NewTaskAgent) -> String {
        let pick = settled(agent)
        return [pick.model.flatMap { id in agent.model(id)?.name },
                pick.effort.flatMap { id in agent.efforts(model: pick.model).first { $0.id == id }?.name },
                pick.mode.flatMap { id in agent.modes.first { $0.id == id }?.name }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Edits

    func toggle(_ agent: NewTaskAgent, in offer: NewTaskOffer) -> NewTaskDraft.PickChange {
        guard sent == nil else { return .unavailable }
        return draft.toggle(agent, fallback: offer.defaultAgent)
    }

    /// Changes `agent`'s pick (picking it first when the Mac's default agent was shown).
    func update(_ agent: NewTaskAgent, _ change: (inout NewTaskPick) -> Void) {
        guard sent == nil else { return }
        var picks = draft.picks
        if picks.isEmpty { picks = [NewTaskPick(agent)] }
        guard let index = picks.firstIndex(where: { $0.agentID == agent.id }) else { return }
        var pick = picks[index].settled(for: agent, last: source.lastSettings(for: agent.id))
        change(&pick)
        picks[index] = pick
        draft.picks = picks
    }

    /// The composer opened: what the last Start showed while closing is gone.
    func opened() { sent = nil }

    // MARK: The Mac's offer

    /// Reads the Mac's agents, drawing the last known list meanwhile.
    func reload() async {
        guard let mac else {
            phase = .failed(NewTaskBlocker.noMac.message)
            return
        }
        let known = source.knownOffer(on: mac.id)
        phase = known.map { .loaded($0) } ?? .loading
        do throws(UserFacingError) {
            let offer = try await source.offer(on: mac.id)
            // A Mac switched meanwhile: its own read answers.
            guard !Task.isCancelled else { return }
            // Picks the Mac no longer offers (or this phone can't start) are dropped.
            draft.picks = draft.picks.filter { offer.agent($0.agentID)?.canStart == true }
            phase = .loaded(offer)
        } catch {
            guard !Task.isCancelled else { return }
            if let known {
                phase = .loaded(known)
                return
            }
            phase = .failed(error.message ?? error.title)
        }
    }

    // MARK: Start

    /// Starts the task. Returns the workspaces made, or nil when it didn't start (the composer
    /// keeps the task and says why).
    func start() async -> [Workspace]? {
        guard blocker == nil, sent == nil, let offer, let mac, let folder else { return nil }
        var task = draft
        if task.picks.isEmpty, let agent = offer.defaultAgent { task.picks = [NewTaskPick(agent)] }
        // Each agent's model, effort, mode and options by name: what its pickers show, so the Mac
        // runs what the phone said.
        task.picks = task.picks.map { pick in
            guard let agent = offer.agent(pick.agentID) else { return pick }
            var pick = pick.settled(for: agent, last: source.lastSettings(for: agent.id))
            if pick.family == nil { pick.family = agent.family }
            if pick.name == nil { pick.name = agent.name }
            return pick
        }
        task.macID = mac.id
        task.directory = folder
        sent = draft
        refusal = nil
        do throws(UserFacingError) {
            let made = try await source.start(task)
            guard !made.isEmpty else {
                sent = nil
                return nil
            }
            // Sent: it leaves the drafts list, and the next task starts with the same agents and place.
            source.drafts.delete([draft.id])
            draft = NewTaskDraft(picks: draft.picks, macID: mac.id, directory: folder, launch: draft.launch)
            rememberSetup()
            return made
        } catch {
            sent = nil
            refusal = error.message ?? error.title
            return nil
        }
    }

    /// A task the Mac refused after Start comes back: into the composer when it is empty (or
    /// holds the same task, refused by another of its agents), else into Drafts. Never lost.
    func takeBack(_ refused: NewTaskRefusal) async -> NewTaskReturn {
        guard let origin = refused.draft else { return .mayHaveStarted }
        let why = refused.reason?.isEmpty == false ? refused.reason
            : "The Mac couldn't start this task. Check that cmux is running on it, then start it again."
        if draft.id == origin.id {
            // The composer holds this task already: this agent joins it; the person's edits stay.
            draft.picks += origin.picks.filter { !draft.picks.contains($0) }
            refusal = why
            saveDraft()
            return .composer
        }
        if draft.isEmpty, sent == nil {
            draft = origin
            refusal = why
            saveDraft()
            return .composer
        }
        if var saved = await source.drafts.draft(origin.id) {
            // Saved for another of its agents: only this agent joins it.
            saved.picks += origin.picks.filter { !saved.picks.contains($0) }
            source.drafts.save(saved)
        } else {
            source.drafts.save(origin)
        }
        return .drafts
    }

    // MARK: Drafts

    /// How many rows the drafts list has: the saved drafts but the one the composer holds.
    var otherDraftCount: Int {
        max(0, source.drafts.count - (source.drafts.summary(draft.id) == nil ? 0 : 1))
    }

    /// The draft as it is saved: its Mac and folder as they are now (the most recent folder
    /// would change by the time it is resumed).
    private var filled: NewTaskDraft {
        var draft = draft
        if let mac = source.mac(for: draft) {
            draft.macID = draft.macID ?? mac.id
            draft.directory = draft.directory ?? source.folder(for: draft, on: mac.id)
        }
        return draft
    }

    func saveDraft() { source.drafts.save(filled) }

    /// Whether leaving now would lose something: the composer holds a task that Drafts doesn't
    /// have as it is.
    var needsSaving: Bool {
        guard !draft.isEmpty else { return false }
        guard let saved = source.drafts.summary(draft.id) else { return true }
        return !saved.sameContent(as: NewTaskDraftSummary(filled, updatedAt: saved.updatedAt))
    }

    /// Leaves the composer: `keep` saves its task to Drafts, else deletes it there. The next task
    /// starts empty, with the same agents and place.
    func leave(keep: Bool) {
        if keep { saveDraft() } else { source.drafts.delete([draft.id]) }
        draft = NewTaskDraft(picks: draft.picks, macID: draft.macID, directory: draft.directory, launch: draft.launch)
        rememberSetup()
        refusal = nil
    }

    /// Opens a saved draft in the composer, after saving the one it held. False when it is gone.
    func resume(_ id: UUID) async -> Bool {
        guard id != draft.id else { return true }
        guard let saved = await source.drafts.draft(id) else { return false }
        saveDraft()
        draft = saved
        refusal = nil
        return true
    }

    private func rememberSetup() {
        source.remember(NewTaskSetup(
            picks: draft.picks.map { NewTaskPick(agentID: $0.agentID, name: $0.name, family: $0.family) },
            macID: draft.macID, directory: draft.directory, launch: draft.launch
        ))
    }
}

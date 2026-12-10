import Foundation
import Observation
import enum CmuxMobileModel.UserFacingError

/// Presentation state only. RPCs retain the source's parent scope and its normal authorization.
@MainActor @Observable
final class AgentRaceStore {
    let source: any AgentSessionSource
    private(set) var races: [AgentModelRace] = []
    private(set) var loading = false
    private(set) var busy = false
    private(set) var error: String?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false

    init(source: any AgentSessionSource) { self.source = source }

    func observe() async {
        // Install the listener before the read, so an update during the RPC cannot be lost.
        let events = source.raceEvents()
        await refresh()
        for await event in events {
            guard !Task.isCancelled else { return }
            switch event {
            case .changed(let race): receive(race)
            case .refresh: await refresh()
            }
        }
    }

    func refresh() async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        loading = races.isEmpty
        defer { refreshing = false; loading = false }
        repeat {
            refreshAgain = false
            do {
                let heldAtStart = Set(races.map(\.id))
                let listed = try await source.races()
                // Keep a newer live update when a read started before it was persisted.
                races = listed.map { next in
                    if let held = races.first(where: { $0.id == next.id }), held.updatedAt >= next.updatedAt { return held }
                    return next
                } + races.filter { held in !heldAtStart.contains(held.id) && !listed.contains(where: { $0.id == held.id }) }
                sort()
                error = nil
            } catch { self.error = UserFacingError.message(error) }
        } while refreshAgain && !Task.isCancelled
    }

    func receive(_ race: AgentModelRace) {
        if let index = races.firstIndex(where: { $0.id == race.id }) {
            guard race.updatedAt >= races[index].updatedAt else { return }
            races[index] = race
        } else { races.append(race) }
        sort()
        error = nil
    }

    func start(prompt: String, candidates: [AgentRaceTarget], reviewer: AgentRaceTarget) async -> String? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        do {
            let race = try await source.startRace(prompt: prompt, candidates: candidates, reviewer: reviewer)
            receive(race)
            return race.id
        } catch { self.error = UserFacingError.message(error); return nil }
    }

    func cancel(_ id: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { receive(try await source.cancelRace(id)) }
        catch { self.error = UserFacingError.message(error) }
    }

    private func sort() { races.sort { $0.createdAt > $1.createdAt } }
}

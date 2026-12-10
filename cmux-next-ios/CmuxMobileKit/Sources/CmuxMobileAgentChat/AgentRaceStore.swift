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
        // Keep consuming live records while a list RPC is in flight. One refresh worker
        // coalesces reconnect notices without creating a task for every event.
        let events = source.raceEvents()
        let refreshes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                defer { refreshes.continuation.finish() }
                // A source without live events still gets its initial list read.
                refreshes.continuation.yield(())
                for await event in events {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .changed(let race): self.receive(race)
                    case .refresh: refreshes.continuation.yield(())
                    }
                }
            }
            group.addTask { @MainActor in
                for await _ in refreshes.stream {
                    guard !Task.isCancelled else { return }
                    await self.refresh()
                }
            }
            for await _ in group {
                if Task.isCancelled { group.cancelAll() }
            }
        }
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        loading = races.isEmpty
        defer { refreshing = false; loading = false }
        repeat {
            refreshAgain = false
            do {
                let heldAtStart = Dictionary(uniqueKeysWithValues: races.map { ($0.id, $0) })
                let listed = try await source.races()
                guard !Task.isCancelled else { return }
                // Keep a newer live update when a read started before it was persisted.
                let heldByID = Dictionary(uniqueKeysWithValues: races.map { ($0.id, $0) })
                let listedIDs = Set(listed.map(\.id))
                races = listed.map { next in
                    if let held = heldByID[next.id],
                       held.updatedAt > next.updatedAt ||
                       (held.updatedAt == next.updatedAt && heldAtStart[held.id] != held) { return held }
                    return next
                } + races.filter { held in heldAtStart[held.id] != held && !listedIDs.contains(held.id) }
                sort()
                error = nil
            } catch {
                if !Task.isCancelled { self.error = UserFacingError.message(error) }
            }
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

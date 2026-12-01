public import CMUXAuthCore
import Foundation
public import Observation

/// Source of team memberships and selection for `ActiveTeam`.
@MainActor
public protocol ActiveTeamSource: AnyObject {
    var isAuthenticated: Bool { get }
    var availableTeams: [CMUXAuthTeam] { get }
    var resolvedTeamID: String? { get }
    func selectTeam(id: String?) async throws
    func refreshTeams() async
}

/// Active team state for Accounts settings and team selection UI.
@MainActor @Observable
public final class ActiveTeam {
    @ObservationIgnored let source: any ActiveTeamSource
    public var managedTeamID: String?
    public private(set) var isSwitching = false

    public init(source: any ActiveTeamSource) {
        self.source = source
    }

    public var teams: [CMUXAuthTeam] {
        let available = source.availableTeams
        guard let managedTeamID else { return available }
        return available.filter { $0.id == managedTeamID }
    }

    public var id: String? {
        guard let managedTeamID else { return source.resolvedTeamID }
        return source.availableTeams.contains(where: { $0.id == managedTeamID }) ? managedTeamID : nil
    }

    public var team: CMUXAuthTeam? {
        guard let id else { return nil }
        return teams.first { $0.id == id }
    }

    public var canSwitch: Bool { managedTeamID == nil && teams.count > 1 && !isSwitching }

    public enum Refusal: String, Error, Equatable, Sendable {
        case signedOut
        case managed
        case notMember
        case notActive
    }

    public func refusal(requesting requested: String?) -> Refusal? {
        guard let active = id else { return managedTeamID != nil ? .managed : .signedOut }
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = trimmed, !target.isEmpty else { return nil }
        if let managedTeamID, target != managedTeamID { return .managed }
        return target == active ? nil : .notActive
    }

    public func select(_ id: String) async throws {
        guard source.isAuthenticated else { throw Refusal.signedOut }
        guard managedTeamID == nil || id == managedTeamID else { throw Refusal.managed }
        guard teams.contains(where: { $0.id == id }) else { throw Refusal.notMember }
        guard id != self.id else { return }
        isSwitching = true
        defer { isSwitching = false }
        try await source.selectTeam(id: id)
    }

    public func refresh() async {
        await source.refreshTeams()
    }

    public func refreshIfOld(age: Duration, now: ContinuousClock.Instant = .now) -> Task<Void, Never>? {
        nil
    }
}

import CmuxDomain
import Foundation
import Observation

/// An in-memory session. Signing in with any method works after `latency`.
@MainActor
@Observable
public final class FixtureSession: SessionService {
    public private(set) var state: SessionState
    public let methods: [SignInMethod]
    public private(set) var teams: [Team]
    public private(set) var activeTeamID: Team.ID?
    @ObservationIgnored public var latency: Duration
    @ObservationIgnored public var signInFailure: UserFacingError?
    @ObservationIgnored private var pendingEmail: String?

    nonisolated public static let account = Account(id: "fixture-user", displayName: "Ada Lovelace", email: "ada@example.com")
    nonisolated public static let sampleTeams = [
        Team(id: "personal-fixture-user", name: "Personal", isPersonal: true),
        Team(id: "team-engine", name: "Analytical Engine", colorHex: "#5E5CE6"),
        Team(id: "team-looms", name: "Looms", colorHex: "#FF9F0A", glyph: "🧵"),
    ]

    public init(
        state: SessionState = .signedIn(FixtureSession.account),
        methods: [SignInMethod] = SignInMethod.allCases,
        teams: [Team] = FixtureSession.sampleTeams,
        latency: Duration = .zero
    ) {
        self.state = state
        self.methods = methods
        self.teams = teams
        activeTeamID = teams.first?.id
        self.latency = latency
    }

    public func signIn(with method: SignInMethod) async throws(UserFacingError) -> Bool {
        await pause()
        if let signInFailure { throw signInFailure }
        state = .signedIn(Self.account)
        return true
    }

    public func sendCode(to email: String) async throws(UserFacingError) {
        await pause()
        if let signInFailure { throw signInFailure }
        pendingEmail = email
    }

    public func verifyCode(_ code: String) async throws(UserFacingError) {
        await pause()
        guard code.count == 6, code.allSatisfy(\.isNumber), code != "000000" else {
            throw UserFacingError(title: "That code didn't work", message: "Check the code and try again.")
        }
        state = .signedIn(Account(id: Self.account.id, displayName: Self.account.displayName, email: pendingEmail ?? Self.account.email))
    }

    public func selectTeam(_ id: Team.ID) async {
        guard teams.contains(where: { $0.id == id }) else { return }
        activeTeamID = id
    }

    public func signOut() async {
        await pause()
        state = .signedOut
    }

    private func pause() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }
}

@MainActor
@Observable
public final class FixtureMacDirectory: MacDirectory {
    public private(set) var macs: [Mac]
    public private(set) var phase: LoadPhase
    @ObservationIgnored public var latency: Duration

    nonisolated public static let sample = [
        Mac(id: "mac-studio", name: "Ada's Mac Studio", link: .connected, lastSeen: .now),
        Mac(id: "mac-book", name: "Ada's MacBook Pro", link: .connecting, lastSeen: .now),
        Mac(id: "mac-mini", name: "Build mini", link: .waitingForApproval, lastSeen: .now),
        Mac(id: "mac-lab", name: "Lab iMac", link: .trouble("This Mac is online, but the connection keeps dropping."), lastSeen: .now),
        Mac(id: "mac-old", name: "Old MacBook Air", link: .offline, lastSeen: Date(timeIntervalSinceNow: -5 * 86_400)),
    ]

    public init(macs: [Mac] = FixtureMacDirectory.sample, phase: LoadPhase = .loaded, latency: Duration = .zero) {
        self.macs = macs
        self.phase = phase
        self.latency = latency
    }

    public func refresh() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }

    public func remove(_ id: Mac.ID) async throws(UserFacingError) {
        macs.removeAll { $0.id == id }
    }
}

@MainActor
public final class FixtureChiefRepository: FixtureList<Chief>, ChiefRepository {
    public func create() async throws(UserFacingError) -> Chief {
        let chief = Chief(id: "chief-\(UUID().uuidString.prefix(8))", name: "New Chief", home: .cloud, lastActivity: .now)
        insertNewest(chief)
        return chief
    }

    public func rename(_ id: Chief.ID, to name: String) async throws(UserFacingError) {
        update(id) { $0.name = name }
    }

    public func delete(_ id: Chief.ID) async throws(UserFacingError) {
        remove(id)
    }

    public func setMuted(_ muted: Bool, for id: Chief.ID) async throws(UserFacingError) {
        update(id) { $0.isMuted = muted }
    }

    public func markRead(_ id: Chief.ID) async {
        update(id) {
            $0.unreadCount = 0
            $0.needsYou = false
        }
    }
}

@MainActor
public final class FixtureWorkspaceList: FixtureList<Workspace> {}

@MainActor
public final class FixtureWorkspaceRepository: WorkspaceRepository {
    public let all: FixtureWorkspaceList
    private let macs: [Mac]
    private var lists: [FixtureWorkspaceList] = []

    public init(workspaces: [Workspace], macs: [Mac], latency: Duration = .zero, failure: UserFacingError? = nil) {
        all = FixtureWorkspaceList(rows: workspaces, latency: latency, failure: failure)
        self.macs = macs
    }

    public func list(_ query: WorkspaceQuery) -> any WorkspaceList {
        if query == .all { return all }
        let rows = all.rows.filter { workspace in
            (query.macID == nil || workspace.macID == query.macID)
                && (query.search.isEmpty || workspace.name.localizedCaseInsensitiveContains(query.search))
        }
        let list = FixtureWorkspaceList(rows: rows, latency: all.latency, failure: all.failure)
        lists.append(list)
        return list
    }

    public func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace {
        guard let mac = macs.first(where: { $0.id == macID }), mac.link.isConnected else {
            throw UserFacingError(title: "Couldn't create a workspace", message: "That Mac isn't connected.")
        }
        let workspace = Workspace(
            id: "ws-\(UUID().uuidString.prefix(8))", macID: mac.id, macName: mac.name, name: "New workspace",
            lastActivity: .now, tabs: [WorkspaceTab(id: UUID().uuidString, kind: .terminal, title: "zsh")]
        )
        all.insertNewest(workspace)
        for list in lists { list.insertNewest(workspace) }
        return workspace
    }

    public func rename(_ id: Workspace.ID, to name: String) async throws(UserFacingError) {
        all.update(id) { $0.name = name }
        for list in lists { list.update(id) { $0.name = name } }
    }

    public func close(_ id: Workspace.ID) async throws(UserFacingError) {
        all.remove(id)
        for list in lists { list.remove(id) }
    }

    public func needsYouCount() -> AsyncStream<Int> {
        let count = all.rows.count(where: \.needsYou)
        return AsyncStream { continuation in
            continuation.yield(count)
            continuation.finish()
        }
    }
}

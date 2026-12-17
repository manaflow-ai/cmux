public import CmuxHomeCore
import CmuxNextCloud
import CmuxNextCompat
public import CmuxNextHomeModel
public import CmuxNextActions
import Foundation
public import Observation

/// The people and Chiefs behind the Home page's New Message and New Chief
/// (home-messaging.md 4.2 and 16): the members of the active team (its TeamDO's
/// `team.members.list`; one team at a time) and the user's Chiefs (UserDO `chief.*`).
/// Reads and writes go to the API Worker as the signed-in user through
/// `call` (`FeedService.call`, whose origin is `FeedService.apiBaseURL`,
/// `CMUX_NEXT_FEED_API_URL` overrides it), like Add Server's pairing.
/// Conversations themselves never go through here: they stay with
/// HomeStore and the daemon's cloud proxy. The App's `HomeService` owns one.
@Observable @MainActor
public final class HomeDirectory {
    /// One Worker call as the signed-in user: a path (`v1/read`, `v1/ops`) and its JSON body.
    public typealias Call = @MainActor (_ path: String, _ body: [String: Any]) async throws -> [String: Any]
    /// `call` acting in `team` (`x-cmux-team`); a session acts in its personal team otherwise.
    public typealias TeamCall = @MainActor (_ path: String, _ body: [String: Any], _ team: String) async throws -> [String: Any]

    /// The active team's members (``refresh()``), without me.
    public var teamMembers: [HomeContact] = []
    /// My active cloud Chiefs (`chief.list`).
    public private(set) var chiefs: [HomeChiefRecord] = []
    /// My archived and deleted Chiefs' agent ids: the page hides their conversations.
    public var archivedChiefs: Set<String> { hiddenCloudChiefs.union(deletedLocalChiefs).union(chiefArchive.hidden) }
    /// My cloud Chiefs that are archived or deleted (`chief.list` with its tombstones).
    private var hiddenCloudChiefs: Set<String> = []
    /// Archive Chief's cloud Chiefs hidden on this Mac until their cloud archive lands (``HomeChiefArchive``).
    public let chiefArchive: HomeChiefArchive
    /// This Mac's deleted Chiefs (the owner's `chief.profile.list` `deleted`), read with their engines.
    public var deletedLocalChiefs: Set<String> = []
    /// Each of this Mac's Chiefs' own avatar for its list tile, by participant id, the one
    /// its header shows: read by `HomeService.refreshChiefAvatars()` (again after the
    /// header's avatar picker). A Chief not listed draws the bundled default.
    public var chiefAvatars: [String: HomeChiefAvatar] = [:]
    /// The latest ``readChiefAvatars(_:with:)``: a newer read cancels it, so an older answer never lands last.
    @ObservationIgnored private var chiefAvatarRead: Task<Void, Never>?
    /// The engine each of this Mac's Chiefs runs on, by participant id (a Chief on the brain's
    /// own default is not listed), for the Home list's badges: read by `HomeService.refreshChiefHarnesses()`.
    public var chiefHarnesses: [String: String] = [:]
    @ObservationIgnored private let call: Call
    @ObservationIgnored private let teamCall: TeamCall?
    /// The signed-in account's Worker user id (`CloudIdentity.workerUserID`), left out of the contacts.
    @ObservationIgnored private let me: @MainActor () -> String?
    /// The active team's Worker team id (`ActiveTeam`, `CloudIdentity.workerTeamID`), or nil before one loads.
    @ObservationIgnored private let activeTeam: @MainActor () -> String?

    /// `call` and `teamCall` reach the Worker; `activeTeam` and `me` name the active team and the signed-in user.
    public init(call: @escaping Call, teamCall: TeamCall? = nil, activeTeam: @escaping @MainActor () -> String? = { nil },
         me: @escaping @MainActor () -> String?, chiefArchive: HomeChiefArchive = HomeChiefArchive()) {
        self.call = call
        self.teamCall = teamCall
        self.activeTeam = activeTeam
        self.me = me
        self.chiefArchive = chiefArchive
    }

    /// Reads the team and the Chiefs again each time the signed-in session changes: `session` is
    /// a key of the account, its active team and its teams (`user|team|teams`), nil while signed
    /// out or while the stored sign-in is still being restored at launch. Home's first read runs
    /// before that restore ends and fails as signed out, so without this the team stayed unlisted
    /// until a New Message was opened. Signing out (nil), another account or another active team
    /// (Switch Active Team) drops the last team's people at once: Home lists one team at a time.
    public func follow(session: @escaping @MainActor @Sendable () -> String?) {
        sessionWatch?.cancel()
        // task-owner: lives as long as the directory (HomeService's); event-driven (Observation)
        sessionWatch = Task { [weak self] in
            var previous: String?
            for await key in ObservationStream(session) {
                guard let self else { return }
                // `compose.directory.sessionScope`: a new account or team clears the list (no key is its own scope).
                let changed = switch (previous, key) {
                case (nil, nil): false
                case (nil, _), (_, nil): true
                case (let previous?, let key?):
                    HomeComposeRules().call("directory.sessionScope", DirectoryScopeRequest(key: key, previous: previous),
                                            fallback: DirectoryScopeAnswer(changed: true)).changed
                }
                if changed { teamMembers = [] }
                previous = key
                if key != nil { await refresh() }
            }
        }
    }

    @ObservationIgnored private var sessionWatch: Task<Void, Never>?

    /// Reads the team members and the Chiefs again; a read that fails keeps
    /// the last list (signed out, offline). A read that lands after the active team changed is
    /// dropped: the newer team's read replaces it.
    public func refresh() async {
        let team = activeTeam()
        if let members = await readTeamMembers(team: team), activeTeam() == team { teamMembers = members }
        await refreshChiefs()
    }

    /// The members of the active team (the user, 2026-10-29: "should only show for a team at a
    /// time… no multi team"), each person once; with no active team yet, the personal team's.
    /// `user.teams.list` runs first because it mirrors a Stack team its webhook never synced
    /// (72ca5bb), so a new team's members are there to read. A team whose role may not list
    /// members (a guest), or whose read fails, gives nil: never another team's people.
    private func readTeamMembers(team: String?) async -> [HomeContact]? {
        let done = await run(["kind": "members", "team": Self.json(teamCall == nil ? nil : team), "me": Self.json(me())]).done
        guard let list = done["members"] as? [[String: Any]] else { return nil }
        return list.compactMap { member in
            guard let id = member["id"] as? String, let name = member["name"] as? String else { return nil }
            return HomeContact(id: ParticipantID(id), name: name, source: .team)
        }
    }

    /// Reads the Chiefs; then each Chief archived here while offline gets its cloud archive.
    public func refreshChiefs() async {
        if await readChiefs() { await chiefArchive.sync(archiveAccount) }
    }

    /// Archive Chief on one of my cloud Chiefs (``HomeChiefArchive``).
    public func archiveChief(_ id: String) async -> HomeChiefArchive.Outcome {
        await chiefArchive.archive(id, in: archiveAccount)
    }

    /// This account's Chiefs and its `chief.archive` call, for ``HomeChiefArchive``.
    private var archiveAccount: HomeChiefArchive.Account {
        HomeChiefArchive.Account(
            chiefs: { [weak self] in self?.chiefs ?? [] }, gone: { [weak self] in self?.hiddenCloudChiefs ?? [] },
            listed: { [weak self] in self?.chiefsRead ?? false },
            archive: { [weak self] record in await self?.cloudArchive(record) ?? .unreachable },
            reread: { [weak self] in await self?.readChiefs() ?? false },
            archived: { [weak self] id in
                self?.chiefs.removeAll { $0.id == id }
                self?.hiddenCloudChiefs.insert(id)
            })
    }

    /// `chief.archive` at the record's revision (history stays read-only).
    private func cloudArchive(_ record: HomeChiefRecord) async -> HomeChiefArchive.Reply {
        let done = await run(["kind": "archive", "id": record.id, "rev": record.rev]).done
        return switch done["kind"] as? String {
        case "archived": .archived
        case "conflict": .conflict
        case "isDefault": .isDefault
        case "notFound": .notFound
        case "refused": .refused(done["reason"] as? String ?? "")
        default: .unreachable
        }
    }

    /// `chief.list` with the archived ones; false when it did not answer (the last list stays).
    public func readChiefs() async -> Bool {
        guard await run(["kind": "readChiefs"]).done["read"] as? Bool == true else { return false }
        chiefsRead = true
        return true
    }

    /// `chief.list` answered this launch; until then `archivedChiefs` may be the last launch's.
    @ObservationIgnored public private(set) var chiefsRead = false

    /// The last launch's list state (`HomeSidebarLaunchSnapshot`), for what has not been read yet:
    /// the list's first frame hides the same archived Chiefs and draws the same avatars and tags.
    public func seedLaunch(_ snapshot: HomeSidebarLaunchSnapshot) {
        if !chiefsRead, hiddenCloudChiefs.isEmpty { hiddenCloudChiefs = snapshot.archivedChiefs }
        if chiefAvatars.isEmpty { chiefAvatars = snapshot.chiefAvatars }
        if chiefHarnesses.isEmpty { chiefHarnesses = snapshot.chiefHarnesses }
    }

    /// `chief.create` with a display name; the new Chief's main conversation
    /// reaches the inbox through the owner (UserDO's outbox). A refusal that wants `user.ensure`
    /// ensures the user and creates once more, under a new key (the owner keeps a refused key's answer).
    public func createChief(named name: String) async throws -> HomeChiefRecord {
        let done = try await runThrowing(["kind": "create", "name": name])
        guard let record: HomeChiefRecord = Self.decode(done["record"]) else { throw FeedServiceError.badReply }
        return record
    }

    /// Chief channels (plans/cmux-next/chief-channels-DESIGN.md): `channel.create` makes a group the user
    /// owns with its own Chief scoped to it, then each person is invited on the channel (an email gets
    /// `invite.create`, an account `participants.add`). One person's refusal is that person's result; the
    /// channel stays. An empty title throws `validation.invalid` before any call.
    /// - Parameters:
    ///   - title: The channel's name (trimmed, 1 to 200 characters).
    ///   - chiefName: The channel Chief's name; nil: "<title> Chief".
    ///   - people: Who to invite, in order.
    /// - Returns: The channel Chief, the channel and one result per person.
    public func createChannel(title: String, chiefName: String?, people: [HomeChannelPerson]) async throws -> HomeChannelCreation {
        let done = try await runThrowing(["kind": "channel", "title": title, "chiefName": Self.json(chiefName),
                                          "people": people.map(\.flowEntry)])
        guard let record: HomeChiefRecord = Self.decode(done["record"]), let conversation = done["conversation"] as? String,
              let invited: [HomeChannelCreation.Invited] = Self.decode(done["invited"]) else { throw FeedServiceError.badReply }
        return HomeChannelCreation(chief: record, conversation: conversation, invited: invited)
    }

    /// `chief.delete` at the record's revision: the Chief goes for good (only its tombstone stays),
    /// and its conversation leaves the list as an archived one's does.
    public func deleteChief(_ id: String) async throws {
        _ = try await runThrowing(["kind": "delete", "id": id])
    }

    /// Renames the cloud Chief whose main conversation is `conversation`: `chief.update
    /// {display_name}` at the record's revision. UserDO then renames its main conversation too
    /// (`chief.rename`: the title and the Chief's name there). One revision conflict (another
    /// device changed the Chief) reads the list again and retries once. Nil when the name was
    /// saved, else why it was not.
    public func renameChief(conversation: String, to name: String) async -> HomeChiefRenameFailure? {
        Self.changeFailure(await run(["kind": "rename", "conversation": conversation, "name": name]).done)
    }

    /// Makes the cloud Chief `id` the account's primary one, the Chief texts to the cmux line reach:
    /// `chief.update {is_default: true}` at the record's revision; UserDO clears the flag on every
    /// other Chief. Settings' Primary row, `cmux chief primary` and the `/primary` text all set this
    /// one flag. One revision conflict reads the list again and retries once. Nil when it is
    /// primary (already, or now), else why not.
    public func makePrimaryChief(_ id: String) async -> HomeChiefRenameFailure? {
        Self.changeFailure(await run(["kind": "primary", "id": id]).done)
    }

    /// Archives one of my cloud Chiefs; nil when it is gone from the list (the cloud archive may
    /// still wait, ``HomeChiefArchive``), else why not.
    public func archiveChiefReason(_ id: String) async -> String? {
        if chief(for: ParticipantID(id)) == nil { await refreshChiefs() }
        switch await archiveChief(id) {
        case .archived, .hiddenHere: return nil
        case .refused(let reason): return reason
        }
    }

    /// ``setPrimaryChief(_:)`` as the `home.setPrimaryChief` action's work: nil when done, else its refusal.
    public func setPrimaryChiefWork(_ chief: String?) async -> ActionWorkFailure? {
        await setPrimaryChief(chief ?? "").map { ActionWorkFailure(refusal: .unavailable, reason: $0) }
    }

    /// Makes the cloud Chief named or identified by `chief` the primary one: the one path of
    /// Settings' Primary row, `home.setPrimaryChief` and `cmux chief primary`. Nil when it is
    /// primary, else why not (localized).
    public func setPrimaryChief(_ chief: String) async -> String? {
        if chiefNamed(chief) == nil { await refreshChiefs() }
        guard let record = chiefNamed(chief) else { return HomeEngineStrings.primaryUnknown }
        return await makePrimaryChief(record.id).map(HomeEngineStrings.primaryFailed)
    }

    /// The cloud Chief with id `idOrName`, else the one whose name matches it (case and spacing
    /// do not matter); nil when none or several do.
    public func chiefNamed(_ idOrName: String) -> HomeChiefRecord? {
        let request = DirectoryChiefRequest(chiefs: chiefs.map { .init(id: $0.id, name: $0.name) }, text: idOrName)
        let id: String? = HomeComposeRules().call("directory.chiefNamed", request, fallback: nil)
        return id.flatMap { id in chiefs.first { $0.id == id } }
    }

    /// The Chief whose agent id is `participant`, when it is one of mine.
    public func chief(for participant: ParticipantID) -> HomeChiefRecord? {
        chiefs.first { $0.id == participant.rawValue }
    }

    // MARK: Owner calls

    /// Runs one `compose.directory.step` flow: sends each call it names (as the signed-in user, or in its
    /// team), stores the Chief list it answers, and returns its answer with the last error a call threw.
    private func run(_ flow: [String: Any]) async -> (done: [String: Any], error: (any Error)?) {
        var step: Any = NSNull()
        var event: Any = NSNull()
        var thrown: (any Error)?
        // Each turn awaits one owner call; a flow is a few calls plus one per invited person.
        for _ in 0..<Self.maxFlowCalls {
            let request: [String: Any] = ["flow": flow, "chiefs": Self.encode(chiefs), "step": step, "event": event,
                                          "nonce": UUID().uuidString.lowercased()]
            guard let answer = Self.composeRule("directory.step", request) as? [String: Any] else { return (["badReply": true], thrown) }
            if let list: [HomeChiefRecord] = Self.decode(answer["chiefs"]) { chiefs = list }
            if let hidden = answer["hidden"] as? [String] { hiddenCloudChiefs = Set(hidden) }
            hiddenCloudChiefs.formUnion(answer["hide"] as? [String] ?? [])
            if let done = answer["done"] as? [String: Any] { return (done, thrown) }
            guard let next = answer["call"] as? [String: Any], let path = next["path"] as? String,
                  let body = next["body"] as? [String: Any] else { return (["badReply": true], thrown) }
            step = answer["step"] ?? NSNull()
            do {
                let reply = if let team = next["team"] as? String, let teamCall {
                    try await teamCall(path, body, team)
                } else {
                    try await call(path, body)
                }
                event = ["kind": "reply", "reply": reply]
            } catch {
                thrown = error
                event = ["kind": "error", "error": Self.failure(error)]
            }
        }
        return (["badReply": true], thrown)
    }

    private static let maxFlowCalls = 512

    /// ``run(_:)`` for a flow that throws: the owner's refusal, a call's own error, or a reply it could not read.
    private func runThrowing(_ flow: [String: Any]) async throws -> [String: Any] {
        let (done, error) = await run(flow)
        if let owner = done["throw"] as? [String: Any] {
            throw FeedServiceError.owner(code: owner["code"] as? String ?? "", message: owner["message"] as? String ?? "")
        }
        if done["rethrow"] != nil { throw error ?? FeedServiceError.badReply }
        if done["badReply"] != nil { throw FeedServiceError.badReply }
        return done
    }

    /// Reads `chiefs`' own avatars (participant ids) with `reader` into ``chiefAvatars``, replacing any read
    /// still running, so the faces shown are always the latest read's.
    public func readChiefAvatars(_ chiefs: Set<String>, with reader: HomeChiefAvatars) {
        chiefAvatarRead?.cancel()
        // task-owner: one read of a few small files off the main actor; ends when it is set, or a newer read cancels it
        chiefAvatarRead = Task { [weak self] in
            let avatars = await reader.read(chiefs: chiefs)
            guard let self, !Task.isCancelled, chiefAvatars != avatars else { return }
            chiefAvatars = avatars
        }
    }
}

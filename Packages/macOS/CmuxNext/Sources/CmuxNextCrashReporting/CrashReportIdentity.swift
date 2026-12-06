public import Foundation
import CmuxNextCompat

/// Who and what a cmux-next crash or hang report comes from, as Sentry tags
/// (``CrashEventLabels``): this Mac's anonymous install id, the build's commit,
/// and, only for a member of the cmux team itself, that person's name.
///
/// Everyone else stays anonymous: the install id is a random UUID made on the
/// first launch, kept in the app's own defaults, and tells one Mac's reports
/// apart from another's without saying whose Mac it is. The team's own
/// dogfood builds name the person, so the team sees whose hangs arrive.
///
/// ```swift
/// let identity = CrashReportIdentity(installID: CrashReportIdentity.installID(in: .standard),
///                                    commit: Bundle.main.infoDictionary?["CMUXCommit"] as? String)
/// ```
public nonisolated struct CrashReportIdentity: Sendable, Equatable {
    /// The `UserDefaults` key of this Mac's anonymous install id.
    public static let installIDKey = "cmux.next.crashReporting.installID"
    /// The cmux Cloud team whose members' reports carry their name: the
    /// team "cmux" (the people who build cmux).
    public static let cmuxTeamID = "d13acd51-c77d-438a-9610-5369455e2a2f"
    /// The `UserDefaults` key that says this Mac's signed-in account was, at its last change, a
    /// member of the cmux team. The next NIGHTLY launch then sends crash reports unless the person
    /// turned them off (``CrashReportingPolicy/crashReportsOptIn(in:bundleID:isDebugBuild:)``).
    public static let cmuxTeamMemberKey = TeamNightlyCrashReports.memberKey

    /// This Mac's anonymous install id (a UUID string); nil sends no `install` tag.
    public var installID: String?
    /// The build's commit (`CMUXCommit` in Info.plist); nil when the build has none.
    public var commit: String?
    /// The signed-in member of the cmux team, or nil (anyone else, or signed out).
    public var member: CrashTeamMember?

    /// - Parameters:
    ///   - installID: This Mac's anonymous install id.
    ///   - commit: The build's commit.
    ///   - member: The signed-in cmux team member, if any.
    public init(installID: String? = nil, commit: String? = nil, member: CrashTeamMember? = nil) {
        self.installID = installID
        self.commit = commit
        self.member = member
    }

    /// This launch's identity: the install id in `defaults` (made on the first
    /// launch) and the commit in the bundle's `info` (`CMUXCommit`); no member yet.
    /// - Parameters:
    ///   - defaults: The app's own defaults.
    ///   - info: The bundle's Info.plist dictionary.
    public init(defaults: UserDefaults, info: [String: Any]) {
        self.init(installID: Self.installID(in: defaults), commit: info["CMUXCommit"] as? String)
    }

    /// The tags these values add to every event: `install`, `commit`, and for a
    /// team member `reporter` (the name) and `reporter_id` (the cmux account id).
    public var tags: [String: String] {
        var tags: [String: String] = [:]
        if let installID, !installID.isEmpty { tags["install"] = installID }
        if let commit, !commit.isEmpty { tags["commit"] = String(commit.prefix(12)) }
        if let member {
            tags["reporter"] = member.name
            tags["reporter_id"] = member.id
        }
        return tags
    }

    /// Records whether this Mac's signed-in account is a cmux team member, for the next launch.
    /// - Parameters:
    ///   - member: The signed-in cmux team member, or nil (anyone else, or signed out).
    ///   - defaults: The app's own defaults.
    public static func recordTeamMember(_ member: CrashTeamMember?, in defaults: UserDefaults) {
        if member != nil { defaults.set(true, forKey: cmuxTeamMemberKey) } else { defaults.removeObject(forKey: cmuxTeamMemberKey) }
    }

    /// What the account signed in on this Mac says, now, about membership in the cmux team.
    public nonisolated enum TeamMembership: Sendable, Equatable {
        /// Signed in, and a member of the cmux team.
        case member(CrashTeamMember)
        /// Signed out, or signed in with teams loaded and none of them is the cmux team.
        case notMember
        /// The session or its teams are still loading (or a teams reload shows none for now).
        case unknown

        /// The member to name in reports, or nil.
        public var member: CrashTeamMember? { if case .member(let member) = self { member } else { nil } }
    }

    /// The account's membership in `teamID` now. A session that is still being restored, or a
    /// signed-in account whose user or teams have not loaded, is ``TeamMembership/unknown``: no
    /// answer yet, never a "no".
    /// - Parameters:
    ///   - signedIn: Whether an account is signed in.
    ///   - restoring: Whether the saved session is still being restored.
    ///   - userID: The signed-in account id.
    ///   - name: The account's display name.
    ///   - email: The account's email.
    ///   - teamIDs: The ids of the account's loaded teams.
    ///   - teamID: The team whose members are named (``cmuxTeamID``).
    /// - Returns: The membership.
    public static func membership(signedIn: Bool, restoring: Bool, userID: String?, name: String?, email: String?,
                                  teamIDs: [String], teamID: String = cmuxTeamID) -> TeamMembership {
        if signedIn, let member = member(userID: userID, name: name, email: email, teamIDs: teamIDs, teamID: teamID) {
            return .member(member)
        }
        if restoring { return .unknown }
        guard signedIn else { return .notMember }
        return (userID ?? "").isEmpty || teamIDs.isEmpty ? .unknown : .notMember
    }

    /// Records, for the next launch, what a running app learns about the account's membership:
    /// a member sets the record, a known non-member (signed out, or teams loaded without the cmux
    /// team) clears it, and ``TeamMembership/unknown`` keeps it, so a crash while the session
    /// restores at launch still sends at the next launch.
    public nonisolated struct TeamMemberRecord {
        private let defaults: UserDefaults

        /// - Parameter defaults: The app's own defaults.
        public init(defaults: UserDefaults) { self.defaults = defaults }

        /// Notes the account's membership now.
        /// - Parameter membership: The account's membership in the cmux team.
        public func note(_ membership: TeamMembership) {
            switch membership {
            case .member(let member): CrashReportIdentity.recordTeamMember(member, in: defaults)
            case .notMember: CrashReportIdentity.recordTeamMember(nil, in: defaults)
            case .unknown: break
            }
        }
    }

    /// This Mac's install id in `defaults`, made and stored on the first call.
    /// - Parameter defaults: The app's own defaults.
    /// - Returns: A UUID string, the same on every later call.
    public static func installID(in defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: installIDKey), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: installIDKey)
        return id
    }

    /// The team member a signed-in account is, or nil when it is not in
    /// `teamID` (or nobody is signed in).
    /// - Parameters:
    ///   - userID: The signed-in cmux account id.
    ///   - name: The account's display name.
    ///   - email: The account's email: its local part names a member with no display name.
    ///   - teamIDs: The ids of the teams the account is in.
    ///   - teamID: The team whose members are named (``cmuxTeamID``).
    /// - Returns: The member, or nil.
    public static func member(userID: String?, name: String?, email: String?, teamIDs: [String],
                              teamID: String = cmuxTeamID) -> CrashTeamMember? {
        guard let userID, !userID.isEmpty, teamIDs.contains(teamID) else { return nil }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let local = email.flatMap { $0.split(separator: "@").first.map(String.init) } ?? ""
        let shown = !trimmed.isEmpty ? trimmed : !local.isEmpty ? local : userID
        return CrashTeamMember(id: userID, name: shown)
    }
}

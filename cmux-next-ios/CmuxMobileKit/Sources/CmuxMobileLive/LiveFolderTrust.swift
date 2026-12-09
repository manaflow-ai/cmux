import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// The person's Trust Folder for a chat start the Mac's acpmux refused for its folder's trust
/// (``FolderTrustAsk``, T45), and which folders the phone asks about at all.
extension LiveWorkspaceCreationBackend {
    /// Records the person's Trust Folder for `folder` on `macID`'s acpmux (`acp.trust.set`,
    /// `trusted`): their answer to the trust question a start carried (``FolderTrustAsk``).
    public func trustFolder(_ folder: String, on macID: String, homeConfirmed: Bool = false) async throws {
        guard canManage(on: macID) else { throw WorkspaceCreationError("Not connected") }
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        try await recordTrust(folder, on: acpmux)
    }

    /// `acp.trust.set {cwd, level: trusted}` on `acpmux`; the Mac's refusal in the person's words
    /// (T45 review of #75803: it showed as "Something went wrong"). With this iPhone's Full access
    /// off the Mac serves it as a web page, which never records a folder's trust (`trust.remote`).
    /// Never for `/`, a folder above the Mac's home folder, or the home folder itself unless the
    /// person chose it (`homeConfirmed`, sent along for acpmux's own home rule): as the Mac's pane
    /// and daemon refuse them; an acpmux without that rule doesn't check.
    func recordTrust(_ folder: String, on acpmux: AcpmuxHub, homeConfirmed: Bool = false) async throws {
        let place = Self.trustPlace(of: folder, known: Set((sync.tree?.directories ?? [:]).values))
        switch place {
        case .aboveHome: throw WorkspaceCreationError(AgentStartCopy.aboveHome(folder), isForPerson: true)
        case .home where !homeConfirmed: throw WorkspaceCreationError(AgentStartCopy.homeTrustNotRecorded, isForPerson: true)
        case .home, .other, .unknown: break
        }
        do {
            // The person's choice goes along for the home folder only (one the phone can't place may be it).
            try await acpmux.trustFolder(folder, homeConfirmed: homeConfirmed && place != .other)
        } catch let refusal as AcpmuxConnection.RPCError {
            creationLog.error("acp.trust.set refused: \(refusal.message, privacy: .public)")
            throw WorkspaceCreationError(trustRefused(refusal.reason, folder: folder), isForPerson: true)
        }
    }

    /// The person's words for the Mac's refusal of their Trust Folder (acpmux `acp.trust.set`):
    /// above the home folder and an unchosen home folder as the phone says them itself (the Mac's
    /// own home rule, which can know a folder the phone can't place), Full access off
    /// (`trust.remote`), else that the Mac didn't record it.
    func trustRefused(_ reason: String?, folder: String) -> String {
        let mac = link.target?.name ?? "Mac"
        switch reason {
        case "trust.above_home": return AgentStartCopy.aboveHome(folder)
        case "trust.home_unconfirmed": return AgentStartCopy.homeTrustNotRecorded
        case "trust.remote": return AgentStartCopy.trustNotRecordedFullAccess(mac)
        default: return AgentStartCopy.trustNotRecorded(mac)
        }
    }

    /// Where `folder` sits against the Mac's home folder, for its trust question.
    enum TrustPlace: Hashable, Sendable {
        /// Below a home folder, or beside them: the question is asked.
        case other
        /// A user's home folder (`/Users/<name>`, `/home/<name>`).
        case home
        /// `/`, or a folder the home folder sits in (`/Users`).
        case aboveHome
        /// The phone can't tell where the Mac's home folder is (no folder it knows names one), or
        /// `folder` is no absolute path: nothing is asked, never a guess.
        case unknown
    }

    /// Where `folder` (absolute, on the Mac) sits against the Mac's home folder, its parts compared
    /// as the Mac compares them (case aside, `//`, `/./` and a last `/`). A user's home folder
    /// (`/Users/<name>`, `/home/<name>`) is `.home` whoever's it is: never placed by the Mac's
    /// folders the phone knows (`known`), whose most common home can be another one (a remote
    /// machine's `/home/ubuntu` tabs). Those folders and `folder` only tell whether the phone knows
    /// where the Mac's home folder is at all (``macHomeFolder(of:)``): `.other` if so, else `.unknown`.
    nonisolated static func trustPlace(of folder: String, known: Set<String>) -> TrustPlace {
        guard let parts = pathParts(folder) else { return .unknown }
        func same(_ a: Substring, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        let inHomes = parts.first.map { same($0, "Users") || same($0, "home") } ?? false
        // `/`, and the folders every user home folder sits in.
        if parts.isEmpty || (inHomes && parts.count == 1) { return .aboveHome }
        if inHomes, parts.count == 2, !same(parts[1], "Shared") { return .home }
        let normalized = "/" + parts.joined(separator: "/")
        return macHomeFolder(of: known.union([normalized])) == nil ? .unknown : .other
    }

    /// RED (t45-75803-red-6): the new API the tests call, on the old behavior.
    nonisolated static func trustPlace(of folder: String) -> TrustPlace { trustPlace(of: folder, known: []) }
    nonisolated static func refusedFolder(_ resolved: String?, asked: String) -> String {
        guard let resolved, resolved.hasPrefix("/") else { return asked }
        return resolved
    }

    /// `path`'s parts when it is absolute with no `..` part (`.` and empty parts left out), else nil.
    nonisolated static func pathParts(_ path: String) -> [Substring]? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/").filter { $0 != "." }
        return parts.contains("..") ? nil : parts
    }

    /// Whether the phone asks the trust question for a start refused in a folder at `place`: never
    /// for `/` or above the home folder, the home folder itself only after the person chose it
    /// ("Start in your home folder?", `homeConfirmed`), as the Mac's pane and daemon (`home_rule`) do.
    nonisolated static func asksTrust(_ place: TrustPlace, homeConfirmed: Bool) -> Bool {
        switch place {
        case .other: true
        case .home: homeConfirmed
        case .aboveHome, .unknown: false
        }
    }

    /// The refusal of a start the phone doesn't ask the trust question for (``asksTrust(_:homeConfirmed:)``).
    nonisolated static func notAskedHere(_ place: TrustPlace, folder: String, agent: String) -> String {
        switch place {
        case .aboveHome: AgentStartCopy.aboveHome(folder)
        case .home: AgentStartCopy.homeNotTrusted(agent)
        case .unknown, .other: AgentStartCopy.notTrustedOnMac(agent, folder: FolderTrustAsk.name(of: folder))
        }
    }
}

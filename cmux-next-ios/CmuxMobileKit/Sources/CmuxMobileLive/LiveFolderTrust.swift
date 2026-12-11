import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// The person's Trust Folder for a chat start the Mac's acpmux refused for its folder's trust
/// (``FolderTrustAsk``, T45), and which folders the phone asks about at all.
extension LiveWorkspaceCreationBackend {
    /// Records the person's Trust Folder for `folder` on `macID`'s acpmux (`acp.trust.set`,
    /// `trusted`): their answer to the trust question a start carried (``FolderTrustAsk``).
    /// `homeConfirmed`: they chose to start in the home folder itself first (``FolderTrustAsk/home``).
    public func trustFolder(_ folder: String, on macID: String, homeConfirmed: Bool = false) async throws {
        guard canManage(on: macID) else { throw WorkspaceCreationError("Not connected") }
        guard let acpmux = await readyAgents() else { throw WorkspaceCreationError(Self.agentsAway, isForPerson: true) }
        try await recordTrust(folder, on: acpmux, homeConfirmed: homeConfirmed)
    }

    /// `acp.trust.set {cwd, level: trusted}` on `acpmux`; the Mac's refusal in the person's words
    /// (T45 review of #75803: it showed as "Something went wrong"). With this iPhone's Full access
    /// off the Mac serves it as a web page, which never records a folder's trust (`trust.remote`).
    /// Judged on the folder as the Mac keys it (``AcpmuxHub/resolvedFolder(_:)``: a link to `/` or
    /// to the home folder is that folder), which is the one recorded. Never for `/` or a folder
    /// above the Mac's home folder, nor the home folder itself unless the person chose it
    /// (`homeConfirmed`, sent along whenever they did, for acpmux's own home rule): as the Mac's
    /// pane and daemon refuse them; an acpmux without that rule doesn't check.
    func recordTrust(_ folder: String, on acpmux: AcpmuxHub, homeConfirmed: Bool = false) async throws {
        let resolved = await acpmux.resolvedFolder(folder) ?? folder
        switch Self.trustPlace(of: resolved) {
        case .aboveHome: throw WorkspaceCreationError(AgentStartCopy.aboveHome(resolved), isForPerson: true)
        case .home where !homeConfirmed: throw WorkspaceCreationError(AgentStartCopy.homeTrustNotRecorded, isForPerson: true)
        case .home, .other, .unknown: break
        }
        do {
            try await acpmux.trustFolder(resolved, homeConfirmed: homeConfirmed)
        } catch let refusal as AcpmuxConnection.RPCError {
            creationLog.error("acp.trust.set refused: \(refusal.message, privacy: .public)")
            throw WorkspaceCreationError(trustRefused(refusal.reason, folder: refusal.cwd ?? resolved), isForPerson: true)
        }
    }

    /// The person's words for the Mac's refusal of their Trust Folder (acpmux `acp.trust.set`, or
    /// the daemon's `agent-session-trust` for an app tab): above the home folder and an unchosen
    /// home folder as the phone says them itself (the Mac's own home rule, which can know a folder
    /// the phone can't place), else (Full access off, `trust.remote`, among them) that the Mac
    /// didn't record it, worded as the Mac would say it to anyone.
    /// Never the Mac's own words, which name internal parts.
    func trustRefused(_ reason: String?, folder: String) -> String {
        let mac = link.target?.name ?? AgentStartCopy.macFallbackName
        switch reason {
        case "trust.above_home", "agent_session.above_home": return AgentStartCopy.aboveHome(folder)
        case "trust.home_unconfirmed", "agent_session.home_unconfirmed": return AgentStartCopy.homeTrustNotRecorded
        default: return AgentStartCopy.trustNotRecorded(mac)
        }
    }

    /// Where a folder sits against the users' home folders, for its trust question.
    enum TrustPlace: Hashable, Sendable {
        /// Any other folder (in a home folder, beside them, another volume): the question is asked.
        case other
        /// A user's home folder (`/Users/<name>`, `/home/<name>`): asked to start there first.
        case home
        /// `/`, or the folder the home folders sit in (`/Users`): never asked about.
        case aboveHome
        /// No absolute path the phone can read (a `..` part): asked, and the Mac's own home rule
        /// judges the folder it names.
        case unknown
    }

    /// Where `folder` (absolute, on the Mac) sits, its parts compared as the Mac compares them
    /// (case aside, `//`, `/./` and a last `/`). A user's home folder (`/Users/<name>`,
    /// `/home/<name>`) is `.home` whoever's it is: the phone never guesses which one is this Mac
    /// user's from the folders it knows (a remote machine's `/home/ubuntu` tabs outnumber them).
    /// Links are the Mac's to resolve: pass the folder it resolved where it gave one.
    nonisolated static func trustPlace(of folder: String) -> TrustPlace {
        guard let parts = pathParts(folder) else { return .unknown }
        func same(_ a: Substring, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        let inHomes = parts.first.map { same($0, "Users") || same($0, "home") } ?? false
        // `/`, and the folders every user home folder sits in.
        if parts.isEmpty || (inHomes && parts.count == 1) { return .aboveHome }
        if inHomes, parts.count == 2, !same(parts[1], "Shared") { return .home }
        return .other
    }

    /// `path`'s parts when it is absolute with no `..` part (`.` and empty parts left out), else nil.
    nonisolated static func pathParts(_ path: String) -> [Substring]? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/").filter { $0 != "." }
        return parts.contains("..") ? nil : parts
    }

    /// The folder a start was refused in, as the Mac judged it: the one acpmux resolved
    /// (`error.data.cwd`, links followed), else the one the start named.
    nonisolated static func refusedFolder(_ resolved: String?, asked: String) -> String {
        guard let resolved, resolved.hasPrefix("/") else { return asked }
        return resolved
    }
}

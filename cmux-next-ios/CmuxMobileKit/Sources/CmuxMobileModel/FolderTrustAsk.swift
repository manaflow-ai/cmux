import Foundation

/// The Mac's folder trust question for a chat start it refused (acpmux `trust.pending` or
/// `trust.untrusted` on `session/new`: New Task, a started chat's pick of another agent, a new chat
/// tab on an older Mac). The phone asks it, as the Mac's pane does, and the start goes on with Trust Folder (T45,
/// Aziz: "Everything should be allowed by default"; the person's own answer, never the phone's).
public struct FolderTrustAsk: Hashable, Sendable {
    /// The Mac whose acpmux refused the start.
    public var macID: String
    /// The folder on the Mac (absolute).
    public var folder: String
    /// The agent the start named ("Claude Code").
    public var agent: String
    /// The Mac's answer was Don't Trust (`trust.untrusted`), not "not asked yet": the question is
    /// the Mac's receipt, with Trust Folder still offered.
    public var marked: Bool
    /// `folder` is a user's home folder (`/Users/<name>`): the person is asked to start there first,
    /// as the Mac's pane asks "Start in your home folder?" before its trust question, and Trust
    /// Folder then carries that choice (`homeConfirmed`, which the Mac's home rule asks for).
    public var home: Bool
    /// What the start's refusal says when the Mac refuses it for trust again after Trust Folder went
    /// through (it didn't record the answer, "<Mac> didn't record Trust Folder…"); nil: the refusal's
    /// own words. Never "Choose Trust Folder when it asks" just after the person did.
    public var notRecorded: String?

    public init(macID: String, folder: String, agent: String, marked: Bool, home: Bool = false, notRecorded: String? = nil) {
        self.macID = macID
        self.folder = folder
        self.agent = agent
        self.marked = marked
        self.home = home
        self.notRecorded = notRecorded
    }

    /// The folder's own name, as the question names it.
    public var folderName: String { Self.name(of: folder) }

    /// `folder`'s own name (its last part), or `folder` when it has none (`/`).
    public static func name(of folder: String) -> String {
        let name = (folder as NSString).lastPathComponent
        return name.isEmpty ? folder : name
    }

    /// Why the start didn't happen when nothing could show the question (no window to ask in):
    /// the refusal's own words would point at a question the person never saw (T45 review of #75803).
    public var notAskedReason: String {
        marked
            ? String(localized: "mobile.folderTrust.notAsked.marked",
                     defaultValue: "You marked \(folderName) Don't Trust, so \(agent) didn't start.", bundle: .module)
            : String(localized: "mobile.folderTrust.notAsked",
                     defaultValue: "\(agent) isn't trusted in \(folderName) yet, so it didn't start.", bundle: .module)
    }
}

/// The person's answer to the Mac's folder trust question (``FolderTrustAsk``).
public enum FolderTrustAnswer: Hashable, Sendable {
    /// Trust Folder: recorded on the Mac, then the start runs again.
    case trust
    /// Not Now, or a question dropped or replaced unanswered: the refusal as it came.
    case notNow
    /// Nothing could show the question (the shell had no window to ask in): the refusal says
    /// only why the start didn't happen (``FolderTrustAsk/notAskedReason``).
    case notAsked
}

/// A backend that records the person's Trust Folder on a Mac (acpmux `acp.trust.set`, `trusted`).
/// `homeConfirmed`: the person chose to start in the home folder itself first (``FolderTrustAsk/home``).
@MainActor
public protocol FolderTrustRecording: AnyObject {
    func trustFolder(_ folder: String, on macID: String, homeConfirmed: Bool) async throws
}

extension WorkspaceCreator {
    /// Runs `start`; when the Mac refuses it for its folder's trust (``WorkspaceCreationError/trustAsk``),
    /// asks the person (``askTrust``). Trust Folder records the answer on the Mac and runs `start`
    /// once more; Not Now, no way to ask or record: the refusal as it came (a question nothing could
    /// show: why the start didn't happen, ``FolderTrustAsk/notAskedReason``). Refused for trust again
    /// after Trust Folder: the Mac didn't record it (``FolderTrustAsk/notRecorded``), never asked twice.
    /// A start refused for trust made nothing on the Mac, so running it again makes nothing twice.
    /// `parking`: a New Task placeholder, whose task is kept on the drafts list while the question
    /// waits (an app closed meanwhile loses nothing); it leaves the list, on disk, before the start
    /// runs again.
    public func askingTrust<T>(parking placeholderID: String? = nil, _ start: () async throws -> T) async throws -> T {
        do {
            return try await start()
        } catch let refusal as WorkspaceCreationError {
            guard let ask = refusal.trustAsk, let askTrust, let recording = backend as? any FolderTrustRecording else { throw refusal }
            if let placeholderID { parkTask(placeholderID) }
            switch await trustAnswer(ask, askTrust) {
            case .trust:
                break
            case .notNow:
                throw refusal
            case .notAsked:
                var unasked = refusal
                unasked.message = ask.notAskedReason
                throw unasked
            }
            // A home folder's question is answered only after the person chose to start there.
            try await recording.trustFolder(ask.folder, on: ask.macID, homeConfirmed: ask.home)
            if let placeholderID, trustParked[placeholderID] != nil {
                // Off the drafts list on disk before the start reaches the Mac again, as before its
                // first try (`run`): a draft still there after a relaunch would start the task a
                // second time (T45 review of #75803). A refusal now gives the task back as any does.
                // Only a start that kept a task: a chat with none never waits on the drafts list.
                unparkTask(placeholderID, kept: false)
                await taskDrafts.flush()
                if taskDrafts.lastWriteFailed { throw WorkspaceCreationError(Self.draftsNotUpdated, isForPerson: true) }
            }
            do {
                return try await start()
            } catch var again as WorkspaceCreationError where again.trustAsk != nil {
                // Trust Folder went through and the Mac refused the start for trust again: its
                // words would send the person to the question they just answered (T45 review of
                // #75803 at fe8c383a). Not asked again.
                again.message = ask.notRecorded ?? again.message
                again.trustAsk = nil
                throw again
            }
        }
    }

    /// The person's answer to `ask`, asked once for every start that waits on the same Mac and
    /// folder (a New Task for two agents asks one question, and both start after Trust Folder).
    private func trustAnswer(_ ask: FolderTrustAsk,
                             _ askTrust: @MainActor (FolderTrustAsk) async -> FolderTrustAnswer) async -> FolderTrustAnswer {
        let key = ask.macID + "\n" + ask.folder
        if openTrustAsks[key] != nil {
            return await withCheckedContinuation { openTrustAsks[key, default: []].append($0) }
        }
        openTrustAsks[key] = []
        let trust = await askTrust(ask)
        for waiter in openTrustAsks.removeValue(forKey: key) ?? [] { waiter.resume(returning: trust) }
        return trust
    }

    /// Keeps `placeholderID`'s task on the drafts list while its start waits on a trust answer:
    /// Start took it off before the Mac was asked, and until the answer it lives only here.
    func parkTask(_ placeholderID: String) {
        guard let origin = taskOrigins[placeholderID], trustParked[placeholderID] == nil else { return }
        if taskDrafts.entry(origin.id) != nil {
            // Kept already: by another agent of the task waiting too, or given back (to the list or
            // the composer) for one the Mac refused. This agent joins it.
            taskDrafts.addPicks(origin.picks, to: origin.id)
            if !trustParked.values.contains(where: { $0.id == origin.id }) { trustKept.insert(origin.id) }
        } else {
            taskDrafts.save(origin)
        }
        trustParked[placeholderID] = origin
    }

    /// Task `id` was given back (to the composer or the list) for one of its agents: when another
    /// of its agents waits on a trust question, the copy it parked is the one given back now, so
    /// that agent's start takes only itself off it, never the copy (the given-back agent with it).
    func keepGivenBack(_ id: UUID) {
        if trustParked.values.contains(where: { $0.id == id }) { trustKept.insert(id) }
    }

    /// Task `id` was saved to the drafts list from the composer (given back there for one of its
    /// agents), which holds only the agents given back: each of its agents still waiting on a trust
    /// question joins the saved copy again, so an app closed meanwhile loses none of them (T45
    /// review of #75803 at fe8c383a: the waiting agent dropped off the list on disk).
    func keepWaitingPicks(of id: UUID) {
        for origin in trustParked.values where origin.id == id { taskDrafts.addPicks(origin.picks, to: id) }
    }

    /// `placeholderID`'s wait ended. Started (or refused with nothing given back): its agent leaves
    /// the kept copy, and the copy goes with the last one unless a refusal gave the task back
    /// (`kept`: the list or the composer holds it now, with the agents it gave back).
    func unparkTask(_ placeholderID: String, kept: Bool) {
        guard let origin = trustParked.removeValue(forKey: placeholderID) else { return }
        if kept { trustKept.insert(origin.id) }
        let waiting = trustParked.values.contains { $0.id == origin.id }
        if trustKept.contains(origin.id) {
            if !kept { taskDrafts.removePicks(origin.picks, from: origin.id) }
            if !waiting { trustKept.remove(origin.id) }
        } else if waiting {
            taskDrafts.removePicks(origin.picks, from: origin.id)
        } else {
            taskDrafts.delete([origin.id])
        }
    }
}

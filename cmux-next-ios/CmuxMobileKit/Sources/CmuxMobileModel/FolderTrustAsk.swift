import Foundation

/// The Mac's folder trust question for a chat start it refused (acpmux `trust.pending` or
/// `trust.untrusted` on `session/new`: New Task, New Agent Chat With…, a new chat tab on an older
/// Mac). The phone asks it, as the Mac's pane does, and the start goes on with Trust Folder (T45,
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

    public init(macID: String, folder: String, agent: String, marked: Bool) {
        self.macID = macID
        self.folder = folder
        self.agent = agent
        self.marked = marked
    }

    /// The folder's own name, as the question names it.
    public var folderName: String {
        let name = (folder as NSString).lastPathComponent
        return name.isEmpty ? folder : name
    }
}

/// A backend that records the person's Trust Folder on a Mac (acpmux `acp.trust.set`, `trusted`).
@MainActor
public protocol FolderTrustRecording: AnyObject {
    func trustFolder(_ folder: String, on macID: String) async throws
}

extension WorkspaceCreator {
    /// Runs `start`; when the Mac refuses it for its folder's trust (``WorkspaceCreationError/trustAsk``),
    /// asks the person (``askTrust``). Trust Folder records the answer on the Mac and runs `start`
    /// once more; Not Now, no way to ask or record, or a second refusal: the refusal as it came.
    /// A start refused for trust made nothing on the Mac, so running it again makes nothing twice.
    /// `parking`: a New Task placeholder, whose task is kept on the drafts list while the question
    /// waits (an app closed meanwhile loses nothing; the start takes it off again).
    public func askingTrust<T>(parking placeholderID: String? = nil, _ start: () async throws -> T) async throws -> T {
        do {
            return try await start()
        } catch let refusal as WorkspaceCreationError {
            guard let ask = refusal.trustAsk, let askTrust, let recording = backend as? any FolderTrustRecording else { throw refusal }
            if let placeholderID { parkTask(placeholderID) }
            guard await trustAnswer(ask, askTrust) else { throw refusal }
            try await recording.trustFolder(ask.folder, on: ask.macID)
            let started = try await start()
            if let placeholderID { unparkTask(placeholderID, kept: false) }
            return started
        }
    }

    /// The person's answer to `ask`, asked once for every start that waits on the same Mac and
    /// folder (a New Task for two agents asks one question, and both start after Trust Folder).
    private func trustAnswer(_ ask: FolderTrustAsk, _ askTrust: @MainActor (FolderTrustAsk) async -> Bool) async -> Bool {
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

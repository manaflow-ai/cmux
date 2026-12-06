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
    public func askingTrust<T>(_ start: () async throws -> T) async throws -> T {
        do {
            return try await start()
        } catch let refusal as WorkspaceCreationError {
            guard let ask = refusal.trustAsk, let askTrust, let recording = backend as? any FolderTrustRecording,
                  await askTrust(ask) else { throw refusal }
            try await recording.trustFolder(ask.folder, on: ask.macID)
            return try await start()
        }
    }
}

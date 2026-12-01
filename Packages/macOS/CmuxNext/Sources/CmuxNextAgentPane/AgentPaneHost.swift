public import CmuxNextDesign
public import Foundation
import CmuxNextCompat
import os

/// Produces the handshake for a pane. The App picks the engine host or the mock; the pane never
/// knows which.
public nonisolated protocol AgentPaneHostProviding: Sendable {
    func handshake(sessionId: String?) async throws -> AgentPaneHandshake
    /// Starts the engine before a page is visible. Callers may treat this as best effort because
    /// the normal page handshake still reports failures.
    func prewarm() async throws
    /// ``prewarm()`` at launch, for the chats the launch restores.
    func prewarmForRestoredChats() async throws
    /// The handshake for a page that lost its engine.
    func reconnectHandshake(sessionId: String?) async throws -> AgentPaneHandshake
    /// The folder of session `sessionId`, nil when it has none. Never starts the engine.
    func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder?
    /// Saves a file the person dropped into session `sessionId` and answers its path. Throws
    /// ``AgentPaneFilePutFailure``.
    func putFile(sessionId: String, name: String, data: Data) async throws -> String
    func putFile(sessionId: String, name: String, file: URL) async throws -> String
}

extension AgentPaneHostProviding {
    /// Hosts without an engine answer a reconnect like a first handshake.
    public func reconnectHandshake(sessionId: String?) async throws -> AgentPaneHandshake {
        try await handshake(sessionId: sessionId)
    }

    public func prewarm() async throws {}

    /// Hosts that keep nothing for a handshake prewarm as at any other time.
    public func prewarmForRestoredChats() async throws { try await prewarm() }

    /// Hosts without an engine know no session folders.
    public func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? { nil }

    /// Hosts without an engine take no files.
    public func putFile(sessionId: String, name: String, data: Data) async throws -> String {
        throw AgentPaneFilePutFailure.unsupported
    }

    public func putFile(sessionId: String, name: String, file: URL) async throws -> String {
        let data = try await Task.detached(priority: .utility) {
            try Data(contentsOf: file)
        }.value
        return try await putFile(sessionId: sessionId, name: name, data: data)
    }
}

/// A host's own refusal of a handshake, already in the user's language; the pane says it as it is.
public nonisolated protocol AgentPaneHostRefusal: Error {
    var userMessage: String { get }
    /// The machine the refused chat belongs to, for the composer's machine chip. Nil: unknown.
    var machineName: String? { get }
}

public nonisolated extension AgentPaneHostRefusal {
    var machineName: String? { nil }
}

/// Why the engine host could not produce a handshake.
public nonisolated enum AgentPaneHostError: Error, Equatable, Sendable {
    /// This build has no engine bundle (`Contents/Resources/engine`).
    case engineMissing
    /// The engine could not be started or reached; its log (`logPath`) has the details.
    case engineFailed(logPath: String)
    /// The engine is starting; the page retries on its own.
    case engineStarting
    case timedOut
}

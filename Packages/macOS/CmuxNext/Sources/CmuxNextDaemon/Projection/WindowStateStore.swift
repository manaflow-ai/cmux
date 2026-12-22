import Foundation

/// Loads and saves the window-state document with compare-and-swap.
public actor WindowStateStore {
    public static let defaultSubject = "windows"

    private let connection: DaemonConnection
    private let subject: String
    private var revision: UInt64 = 0
    private var unreadableProjection: WindowStateDocument.PersistenceError?
    public private(set) var document = WindowStateDocument()

    /// `subject` scopes the document; use one per profile/device when several
    /// Macs share a daemon.
    public init(connection: DaemonConnection, subject: String = WindowStateStore.defaultSubject) {
        self.connection = connection
        self.subject = subject
    }

    /// Fetches the stored document. An absent projection at revision zero is empty, while an
    /// unreadable saved projection throws and remains protected from subsequent writes. `timeout` replaces the
    /// control-plane deadline (the launch read waits out a daemon still starting, #26681).
    @discardableResult
    public func load(timeout: Duration? = nil) async throws -> WindowStateDocument {
        let projection = if let timeout {
            try await connection.frontendProjection(subject: subject, timeout: timeout)
        } else {
            try await connection.frontendProjection(subject: subject)
        }
        revision = projection.projectionRevision
        if projection.projection == .null, revision == 0 {
            unreadableProjection = nil
            document = WindowStateDocument()
        } else {
            do {
                document = try WindowStateDocument.decodePersisted(
                    storedSchemaVersion: projection.schemaVersion, projection: projection.projection)
                unreadableProjection = nil
            } catch let error as WindowStateDocument.PersistenceError {
                unreadableProjection = error
                throw error
            }
        }
        return document
    }

    /// Applies `change` to the latest document and writes it. On a CAS
    /// conflict (another window or device saved first) it reloads, reapplies
    /// the change, and retries, so per-window upserts from several windows
    /// never overwrite each other.
    @discardableResult
    public func update(_ change: @Sendable (inout WindowStateDocument) -> Void) async throws -> WindowStateDocument {
        if let unreadableProjection { throw unreadableProjection }
        var attempts = 0
        // wakeup-allow: bounded CAS retry (3 attempts), each reloads the document from the daemon
        while true {
            var next = document
            change(&next)
            // Nothing to store: no durable write (a no-op focus or selection
            // action answers without a daemon round trip).
            if next == document { return next }
            do {
                let stored = try await connection.putFrontendProjection(
                    subject: subject, schemaVersion: WindowStateDocument.schemaVersion,
                    projection: try next.jsonValue(), expectedRevision: revision)
                revision = stored.projectionRevision
                document = next
                return next
            } catch DaemonError.command(_, let message, _, _, _) where message.contains("revision conflict") && attempts < 3 {
                attempts += 1
                try await load()
            }
        }
    }

    public func save(window: WindowRecord) async throws {
        try await update { $0.upsert(window) }
    }

    public func removeWindow(id: String) async throws {
        try await update { $0.removeWindow(id: id) }
    }
}

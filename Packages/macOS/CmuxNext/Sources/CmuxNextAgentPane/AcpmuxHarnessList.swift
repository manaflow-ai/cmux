public import CmuxNextCompat
public import Foundation

/// One harness of this app's acpmux daemon as Settings > Agents lists it
/// (`_acpmux/harnesses`): what it is, where it came from, and whether it can
/// start here.
public nonisolated struct AcpmuxHarnessRow: Sendable, Equatable {
    public var id: String
    /// A profile file's display name; nil for a found harness (the page names it by id).
    public var name: String?
    /// `acp`, `claude-stdio` or `terminal`.
    public var kind: String
    /// `managed`, `user-file`, `cmux-json` (profile files), `registry` (an installed ACP
    /// Registry agent), `path` (found on PATH) or `config` (acpmux's config.json).
    public var source: String
    /// Why it cannot start, when acpmux knows (a failed launcher or model probe).
    public var problem: String?
    /// It runs Particle's inference (acpmux `byo_endpoint::is_particle`, or a Particle id or family): every list hides
    /// it while Particle's release gate is closed (``hiddenByReleaseGate(particleOpen:)``; cmux issue
    /// https://github.com/manaflow-ai/cmux/issues/82812).
    public var particle: Bool

    /// cmux's Cloud bridge (`cloud-v2`, the harness a Cloud chat runs through on this Mac): no agent a person
    /// sets up, so no agent list shows it (Leo, of a row named "Cloud v2": "why is it called cloud v2?").
    /// Cloud shows as cmux Cloud in its own place.
    public var isCloudBridge: Bool { id.lowercased() == AgentCloudToolCommand.harness }

    public init(id: String, name: String? = nil, kind: String, source: String, problem: String? = nil, particle: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.source = source
        self.problem = problem
        self.particle = particle
    }

    /// Whether a list leaves this row out now: it is Particle's and Particle's release gate (`particleOpen`) is closed.
    public func hiddenByReleaseGate(particleOpen: Bool) -> Bool { !particleOpen && particle }

    /// The rows of a `_acpmux/harnesses` reply, sorted by id.
    static func rows(from reply: [String: Any]) -> [AcpmuxHarnessRow] {
        guard let harnesses = reply["harnesses"] as? [String: Any] else { return [] }
        return harnesses.compactMap { id, value -> AcpmuxHarnessRow? in
            guard let profile = value as? [String: Any] else { return nil }
            let kind = (profile["kind"] as? String) ?? "acp"
            let description = (profile["description"] as? String) ?? ""
            let source: String
            if let fileSource = profile["source"] as? String, profile["sourcePath"] != nil {
                source = fileSource
            } else if description.contains("ACP Registry") {
                source = "registry"
            } else if description == "found on PATH" || description.hasPrefix("imported from ~/.acpx")
                        || description.contains(" through ") {
                source = "path"
            } else {
                source = "config"
            }
            let name = (profile["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let problem = (profile["unavailable"] as? String) ?? (profile["probeError"] as? String)
            let named = { (value: Any?) -> Bool in
                guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
                return value == "particle" || value.hasPrefix("particle-")
            }
            let particle = (profile["particle"] as? Bool) == true || named(id) || named(profile["family"])
            return AcpmuxHarnessRow(id: id, name: name, kind: kind, source: source, problem: problem, particle: particle)
        }.sorted { $0.id < $1.id }
    }
}

extension AcpmuxStatusClient {
    /// `_acpmux/harnesses`: every harness the daemon offers. Reuses `session` when provided.
    @concurrent static func harnesses(socketPath: String, session: AcpmuxStatusSession? = nil,
                                      deadline: Duration = .seconds(5)) async throws -> ResultBox {
        if let session {
            return ResultBox(try await session.call(method: "_acpmux/harnesses", deadline: deadline))
        }
        return ResultBox(try await call(socketPath: socketPath, method: "_acpmux/harnesses", deadline: deadline))
    }
}

extension AcpmuxEnvironment {
    /// The daemon's harnesses (Settings > Agents). Throws when the daemon does not answer.
    @concurrent public nonisolated func harnessRows(session: AcpmuxStatusSession? = nil) async throws -> [AcpmuxHarnessRow] {
        AcpmuxHarnessRow.rows(from: try await AcpmuxStatusClient.harnesses(socketPath: socketPath, session: session).value)
    }

    /// The daemon's `_acpmux/harnesses` answer as JSON (cmux-cloud-start-core `hybrid_gui` reads
    /// it); nil when the daemon does not answer within `deadline`.
    // timeout: a start-path probe; past it the chat starts the plain way (catalog nil), it never fails.
    @concurrent public nonisolated func harnessCatalog(session: AcpmuxStatusSession? = nil,
                                                       deadline: Duration = .seconds(1)) async -> Data? {
        guard let answer = try? await AcpmuxStatusClient.harnesses(socketPath: socketPath, session: session,
                                                                   deadline: deadline) else { return nil }
        return try? JSONSerialization.data(withJSONObject: answer.value)
    }

    /// True when a `_acpmux/harnesses_changed` notification may have changed harness profiles or models.
    /// Skips `newChatTrio`-only and `startMode`-only notes so catalog watchers do not re-fetch
    /// `_acpmux/harnesses` when neither profiles nor icons changed.
    nonisolated static func isHarnessCatalogChange(_ line: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let params = object["params"] as? [String: Any], !params.isEmpty else { return true }
        if params["harnesses"] != nil { return true }
        return !params.keys.allSatisfy { $0 == "newChatTrio" || $0 == "startMode" }
    }

    /// The shell line that runs this app's acpmux with `arguments` against this daemon's home
    /// (a build's own `~/.acpmux/builds/<key>`), each word single-quoted: Settings types it
    /// into a terminal tab for `harness login` and `harness registry`. Nil when a word holds a
    /// quote, a backslash or a control character: single quotes then mean different things in
    /// bash, zsh and fish, so no typed line is safe.
    public nonisolated func shellLine(_ arguments: [String]) -> String? {
        let unsafe: (Character) -> Bool = { character in
            character == "'" || character == "\\" || character.isNewline
                || character.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }
        let words = [executable.path] + Array(childEnvironment.values) + arguments
        guard !words.contains(where: { $0.contains(where: unsafe) }) else { return nil }
        let quote = { (word: String) in "'" + word + "'" }
        let env = childEnvironment.sorted { $0.key < $1.key }.map { "\($0.key)=\(quote($0.value))" }
        return (env + [quote(executable.path)] + arguments.map(quote)).joined(separator: " ")
    }
}

/// Holds one reusable ``AcpmuxStatusSession`` per `socketPath` for callers that refresh repeatedly.
@MainActor
public final class AcpmuxStatusSessionSlot {
    private var current: (path: String, session: AcpmuxStatusSession)?
    public init() {}

    public func session(for socketPath: String) -> AcpmuxStatusSession {
        if let current, current.path == socketPath { return current.session }
        if let previous = current {
            // task-owner: one-shot teardown of replaced status session; ends immediately
            Task { await previous.session.invalidate() }
        }
        let created = AcpmuxStatusSession(socketPath: socketPath)
        current = (socketPath, created)
        return created
    }

    public func invalidate() {
        guard let previous = current else { return }
        current = nil
        // task-owner: one-shot teardown of owned status session; ends immediately
        Task { await previous.session.invalidate() }
    }

    public func harnessRows(build: BuildIdentity?, mock: Bool) async -> [AcpmuxHarnessRow] {
        guard let acpmux = await AcpmuxEnvironment.resolvedApp(build: build, mock: mock) else { return [] }
        return (try? await acpmux.harnessRows(session: session(for: acpmux.socketPath))) ?? []
    }
}

/// Coalesces overlapping `@MainActor` async refreshes into at most one active pass plus one trailing pass.
@MainActor
public final class AcpmuxRefreshCoalescer {
    private var running = false
    private var pending = false
    public init() {}

    public func run(_ work: @MainActor () async -> Void) async {
        if running { pending = true; return }
        running = true
        defer { running = false }
        // wakeup-allow: bounded by pending, cleared before each pass and only re-set by an overlapping call
        repeat {
            pending = false
            await work()
        } while pending && !Task.isCancelled
    }
}

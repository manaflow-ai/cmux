#if os(iOS) && DEBUG
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile.engine", category: "debug-fixture")

/// DEBUG only (compiled out of Release): `CMUX_ENGINE_DEBUG_FIXTURE=chief-rule` saves one paired
/// computer and an offline copy of its thread list before the engine client starts, so a
/// simulator with no engine server shows the real thread list from the client's own read cache
/// ("Offline. Showing saved lists and history."). The shell goes through the real decode
/// (`OrchestrationV2ShellSnapshot`), presentation and cache, so the list on screen is what a
/// live server's shell would give.
///
/// The `chief-rule` shell holds two listed threads and four that the Chief rule hides: a Chief
/// thread (`cmux.chief=` tag), its subagent, its side chat, and a task delegated from it.
enum EngineDebugFixture {
    static let environmentID = "fixture-environment"

    /// Runs before the engine model exists; blocks the launch until the files are written.
    @MainActor static func installIfRequested(catalogURL: URL) {
        guard ProcessInfo.processInfo.environment["CMUX_ENGINE_DEBUG_FIXTURE"] == "chief-rule" else { return }
        let storageRoot = catalogURL.deletingLastPathComponent()
        let cache = ClientReadCache.shared(directoryURL: storageRoot.appendingPathComponent(
            "client-reads-" + ClientReadCache.Scope.fingerprint(catalogURL.lastPathComponent), isDirectory: true
        ))
        let environment = Environment(
            id: environmentID, label: "Fixture Mac",
            httpBaseURL: URL(string: "http://127.0.0.1:9")!, webSocketBaseURL: URL(string: "ws://127.0.0.1:9")!
        )
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do {
                let store = EnvironmentStore(fileURL: catalogURL)
                _ = try await store.upsert(environment)
                try await store.setActiveEnvironment(id: environmentID)
                let shell = try OrchestrationV2Presentation.shellSnapshot(
                    JSONDecoder.engine.decode(JSONValue.self, from: Data(chiefRuleShell.utf8))
                )
                let lease = try await cache.activate(ClientReadCache.Scope(environment))
                await cache.record(shell: shell, lease: lease)
                try await cache.flush()
                log.notice("chief-rule fixture saved: \(shell.threads.count, privacy: .public) threads")
            } catch {
                log.error("chief-rule fixture failed: \(String(describing: error), privacy: .public)")
            }
        }
        done.wait()
    }

    private static func thread(
        _ id: String, _ title: String, tags: [String] = [], parent: String? = nil, relationship: String? = nil,
        sideChat: Bool = false, delegatedFrom: String? = nil
    ) -> String {
        let tagList = tags.map { "\"\($0)\"" }.joined(separator: ",")
        let parentValue = parent.map { "\"\($0)\"" } ?? "null"
        let relationshipValue = relationship.map { "\"\($0)\"" } ?? "null"
        let delegated = delegatedFrom.map {
            ",\"delegatedFrom\":{\"environmentId\":\"\(environmentID)\",\"threadId\":\"\($0)\",\"title\":\"Chief\"}"
        } ?? ""
        return """
        {"id":"\(id)","projectId":"fixture-project","title":"\(title)","providerInstanceId":"codex",
         "modelSelection":{"instanceId":"codex","model":"gpt-5"},"runtimeMode":"full-access","interactionMode":"default",
         "branch":null,"worktreePath":null,"activeProviderThreadId":null,
         "lineage":{"parentThreadId":\(parentValue),"relationshipToParent":\(relationshipValue),"rootThreadId":"\(parent ?? id)"\(sideChat ? ",\"sideChat\":true" : "")},
         "forkedFrom":null,"createdBy":"user","creationSource":"user","createdAt":"2026-12-01T10:00:00.000Z",
         "updatedAt":"2026-12-01T10:00:00.000Z","archivedAt":null,"deletedAt":null,"tags":[\(tagList)]\(delegated),
         "latestRunId":null,"activeRunId":null,"status":"idle","pendingRuntimeRequest":null,"latestVisibleMessage":null,
         "latestUserMessageAt":null,"hasActionableProposedPlan":false,"itemCount":0,"visibleItemCount":0}
        """
    }

    private static var chiefRuleShell: String {
        let threads = [
            thread("listed-1", "Listed thread one"),
            thread("listed-2", "Listed thread two", tags: ["team=web"]),
            thread("chief-1", "HIDDEN Chief thread", tags: [" cmux.chief=chief-a"]),
            thread("chief-sub", "HIDDEN Chief subagent", parent: "chief-1", relationship: "subagent"),
            thread("chief-side", "HIDDEN Chief side chat", parent: "chief-1", sideChat: true),
            thread("chief-task", "HIDDEN Chief delegated task", delegatedFrom: "chief-1"),
        ]
        return """
        {"schemaVersion":1,"snapshotSequence":1,
         "projects":[{"id":"fixture-project","title":"fixture","workspaceRoot":"/tmp/fixture","defaultModelSelection":null,
           "scripts":[],"createdAt":"2026-12-01T10:00:00.000Z","updatedAt":"2026-12-01T10:00:00.000Z","deletedAt":null}],
         "threads":[\(threads.joined(separator: ","))]}
        """
    }
}
#endif

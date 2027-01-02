import Darwin
import Foundation
import Testing

private final class CLIAntigravityPromptDepthBundleMarker: NSObject {}

@Suite("Antigravity PreInvocation prompt depth", .serialized)
struct CLIAntigravityPromptDepthTests {
    private let workspaceID = "11111111-1111-1111-1111-111111111111"
    private let surfaceID = "22222222-2222-2222-2222-222222222222"

    @Test("Multi-tool turn with repeated PreInvocation callbacks notifies and returns to Idle on Stop")
    func multiToolTurnNotifiesAndReturnsToIdle() throws {
        let root = temporaryRoot("multi-tool")
        let sessionID = "antigravity-multi-tool-session"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        expectSuccess(harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        ))

        let firstSubmit = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        )
        expectSuccess(firstSubmit)
        #expect(firstSubmit.stdout == "{}\n")

        let continuationStartIndex = harness.commands.snapshot().count
        for invocationNum in 1...2 {
            let submit = harness.run(
                "prompt-submit",
                input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":\#(invocationNum)}"#
            )
            expectSuccess(submit)
            #expect(submit.stdout == "{}\n")
        }

        let continuationCommands = Array(harness.commands.snapshot().dropFirst(continuationStartIndex))
        #expect(
            !continuationCommands.contains { $0.contains("\"kind\":\"agent.turn.started\"") },
            "Continuation PreInvocation callbacks must not emit duplicate turn.started journal events, saw \(continuationCommands)"
        )

        let midTurnSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(midTurnSession["activePromptDepth"] as? Int == 1)
        #expect(midTurnSession["runtimeStatus"] as? String == "running")

        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Finished after tool calls"}"#
        )
        expectSuccess(stop)
        #expect(stop.stdout == "{}\n")

        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(
            stopCommands.contains {
                $0.contains("\"kind\":\"agent.turn.completed\"")
                    && $0.contains("\"is_subagent\":false")
            },
            "Root Stop must journal is_subagent=false, saw \(stopCommands)"
        )
        #expect(
            stopCommands.contains {
                $0.contains("notify_target_async \(workspaceID) \(surfaceID) Antigravity|")
                    && $0.contains("Finished after tool calls")
            },
            "Root Stop after multi-tool turn must publish completion notification, saw \(stopCommands)"
        )
        #expect(
            stopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Root Stop after multi-tool turn must set sidebar status to Idle, saw \(stopCommands)"
        )

        let postStopSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(postStopSession["activePromptDepth"] == nil)
        #expect(postStopSession["agentLifecycle"] as? String == "idle")
        #expect(postStopSession["runtimeStatus"] as? String == "idle")
    }

    @Test("Repeated PreInvocation callbacks without invocationNum do not inflate activePromptDepth")
    func repeatedPreInvocationWithoutInvocationNumDoesNotInflateDepth() throws {
        let root = temporaryRoot("no-invocation-num")
        let sessionID = "antigravity-no-invocation-num"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        expectSuccess(harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        ))
        for _ in 0..<3 {
            expectSuccess(harness.run(
                "prompt-submit",
                input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation"}"#
            ))
        }

        let midTurnSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(midTurnSession["activePromptDepth"] as? Int == 1)

        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Turn complete"}"#
        )
        #expect(!stop.timedOut, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))

        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(
            stopCommands.contains { $0.contains("notify_target_async \(workspaceID) \(surfaceID) Antigravity|") },
            "Stop must publish notification even when PreInvocation omitted invocationNum, saw \(stopCommands)"
        )
        #expect(
            stopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Stop must transition status to Idle, saw \(stopCommands)"
        )
        let postStopSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(postStopSession["activePromptDepth"] == nil)
        #expect(postStopSession["agentLifecycle"] as? String == "idle")
    }

    @Test("Stop recovers a pre-existing inflated activePromptDepth in persisted state")
    func stopRecoversLegacyInflatedPromptDepth() throws {
        let root = temporaryRoot("legacy-depth")
        let sessionID = "antigravity-legacy-inflated"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date().timeIntervalSince1970
        let state: [String: Any] = [
            "version": 1,
            "sessions": [
                sessionID: [
                    "sessionId": sessionID,
                    "workspaceId": workspaceID,
                    "surfaceId": surfaceID,
                    "cwd": root.path,
                    "pid": Int(getpid()),
                    "activePromptDepth": 15,
                    "agentLifecycle": "running",
                    "runtimeStatus": "running",
                    "startedAt": now,
                    "updatedAt": now,
                ],
            ],
        ]
        let stateURL = root.appendingPathComponent("antigravity-hook-sessions.json")
        try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys])
            .write(to: stateURL, options: .atomic)

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Recovered turn"}"#
        )
        expectSuccess(stop)

        let stopCommands = harness.commands.snapshot()
        #expect(
            stopCommands.contains {
                $0.contains("notify_target_async \(workspaceID) \(surfaceID) Antigravity|")
                    && $0.contains("Recovered turn")
            },
            "Stop must clear legacy inflated activePromptDepth and notify, saw \(stopCommands)"
        )
        #expect(stopCommands.contains { $0.contains("set_status antigravity Idle") })

        let postStopSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(postStopSession["activePromptDepth"] == nil)
        #expect(postStopSession["agentLifecycle"] as? String == "idle")
        #expect(postStopSession["runtimeStatus"] as? String == "idle")
    }

    @Test("Continuation PreInvocation after a needs-input approval restores Running without inflating depth")
    func continuationPreInvocationAfterApprovalRestoresRunning() throws {
        let root = temporaryRoot("post-approval")
        let sessionID = "antigravity-post-approval"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try initializeGitRepo(at: root)
        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        expectSuccess(harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        ))
        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        ))
        let initialBaseline = try turnDiffBaselineCapturedAt(sessionID: sessionID, root: root)
        expectSuccess(harness.run(
            "notification",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Allow tool execution?"}"#
        ))

        let waitingSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(waitingSession["runtimeStatus"] as? String == "needsInput")

        let resumeStartIndex = harness.commands.snapshot().count
        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":1}"#
        ))

        let resumeCommands = Array(harness.commands.snapshot().dropFirst(resumeStartIndex))
        #expect(
            resumeCommands.contains { $0.contains("set_status antigravity Running") },
            "Continuation PreInvocation after approval must restore Running status, saw \(resumeCommands)"
        )
        let resumedSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(resumedSession["activePromptDepth"] as? Int == 1)
        #expect(resumedSession["runtimeStatus"] as? String == "running")
        #expect(
            try turnDiffBaselineCapturedAt(sessionID: sessionID, root: root) == initialBaseline,
            "Continuation PreInvocation after approval must preserve the turn's original diff baseline"
        )

        let stopStartIndex = harness.commands.snapshot().count
        expectSuccess(harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Approved work done"}"#
        ))
        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(stopCommands.contains { $0.contains("notify_target_async \(workspaceID) \(surfaceID) Antigravity|") })
        #expect(stopCommands.contains { $0.contains("set_status antigravity Idle") })

        // Once the turn has settled to Idle, a subsequent PreInvocation (even with
        // a positive invocationNum) must capture a fresh turn diff baseline.
        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":1}"#
        ))
        #expect(
            try turnDiffBaselineCapturedAt(sessionID: sessionID, root: root) > initialBaseline,
            "PreInvocation after a settled Idle stop must recapture a fresh turn diff baseline"
        )
    }

    @Test("PreInvocation with invocationNum > 0 after background Stop reopens prompt depth and preserves baseline")
    func continuationAfterBackgroundStopReopensPromptDepth() throws {
        let root = temporaryRoot("background-reopen")
        let sessionID = "antigravity-background-reopen"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try initializeGitRepo(at: root)
        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        expectSuccess(harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        ))
        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        ))
        let initialBaseline = try turnDiffBaselineCapturedAt(sessionID: sessionID, root: root)
        expectSuccess(harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","fullyIdle":false}"#
        ))
        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":1}"#
        ))

        let midSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(midSession["activePromptDepth"] as? Int == 1)
        #expect(
            try turnDiffBaselineCapturedAt(sessionID: sessionID, root: root) == initialBaseline,
            "Continuation PreInvocation after a fullyIdle: false background stop must preserve the turn's original diff baseline"
        )

        expectSuccess(harness.run(
            "notification",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Need approval"}"#
        ))
        let finalStopStart = harness.commands.snapshot().count
        let finalStop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop"}"#
        )
        #expect(!finalStop.timedOut, Comment(rawValue: finalStop.stderr))
        #expect(finalStop.status == 0, Comment(rawValue: finalStop.stderr))

        let finalStopCommands = Array(harness.commands.snapshot().dropFirst(finalStopStart))
        #expect(
            !finalStopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Stop after a same-turn needs-input prompt must preserve Needs input instead of flipping to Idle, saw \(finalStopCommands)"
        )
    }

    @Test("Explicit subagent suppression still suppresses Antigravity Stop notifications")
    func managedSubagentStopStillSuppressesNotification() throws {
        let root = temporaryRoot("subagent-suppress")
        let sessionID = "antigravity-subagent-session"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try HookHarness(
            root: root,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            extraEnvironment: ["CMUX_AGENT_HOOK_SUPPRESS_VISIBLE_MUTATIONS": "1"]
        )
        defer { harness.close() }

        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        ))
        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Subagent finished"}"#
        )
        expectSuccess(stop)

        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(!stopCommands.contains { $0.hasPrefix("notify_target_async ") })
        #expect(!stopCommands.contains { $0.contains("set_status antigravity Idle") })
    }

    @Test("Queued compaction of oversized PreInvocation payloads preserves invocationNum")
    func queuedOversizedContinuationPreservesInvocationNum() throws {
        let root = temporaryRoot("queued-compact")
        let sessionID = "antigravity-queued-compact"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        expectSuccess(harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        ))

        let oversizedPadding = String(repeating: "x", count: 80_000)
        let oversizedPayload = #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":2,"padding":"\#(oversizedPadding)"}"#
        let enqueueStart = harness.commands.snapshot().count
        expectSuccess(harness.runEnqueue("prompt-submit", input: oversizedPayload))

        let enqueueCommands = Array(harness.commands.snapshot().dropFirst(enqueueStart))
        let enqueueLine = try #require(enqueueCommands.first { $0.contains("\"agent.hook.enqueue\"") })
        let enqueueObj = try #require(JSONSerialization.jsonObject(with: Data(enqueueLine.utf8)) as? [String: Any])
        let params = try #require(enqueueObj["params"] as? [String: Any])
        let compactedPayload = try #require(params["payload"] as? String)
        #expect(compactedPayload.utf8.count < oversizedPayload.utf8.count)

        let replayStart = harness.commands.snapshot().count
        expectSuccess(harness.run("prompt-submit", input: compactedPayload))
        let replayCommands = Array(harness.commands.snapshot().dropFirst(replayStart))
        #expect(
            !replayCommands.contains { $0.contains("\"kind\":\"agent.turn.started\"") },
            "Compacted continuation PreInvocation must keep invocationNum and skip duplicate turn.started, saw \(replayCommands)"
        )
    }

    private func expectSuccess(_ result: CodexHookProcessRunResult) {
        #expect(!result.timedOut, Comment(rawValue: result.stderr))
        #expect(result.status == 0, Comment(rawValue: result.stderr))
    }

    private func initializeGitRepo(at directory: URL) throws {
        let gitEnv = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "GIT_CONFIG_NOSYSTEM": "1"]
        expectSuccess(runCodexHookProcess(
            executablePath: "/usr/bin/git",
            arguments: ["init", "-q", directory.path],
            environment: gitEnv,
            timeout: 5
        ))
        try "hello\n".write(to: directory.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        expectSuccess(runCodexHookProcess(
            executablePath: "/usr/bin/git",
            arguments: ["-C", directory.path, "add", "note.txt"],
            environment: gitEnv,
            timeout: 5
        ))
        expectSuccess(runCodexHookProcess(
            executablePath: "/usr/bin/git",
            arguments: ["-C", directory.path, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "init"],
            environment: gitEnv,
            timeout: 5
        ))
    }

    private func turnDiffBaselineCapturedAt(sessionID: String, root: URL) throws -> Double {
        let url = root.appendingPathComponent("agent-turn-diff-baselines.json")
        let data = try Data(contentsOf: url)
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try #require(obj["records"] as? [[String: Any]])
        let record = try #require(records.first { $0["sessionId"] as? String == sessionID })
        return try #require(record["capturedAt"] as? Double)
    }

    private func temporaryRoot(_ suffix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-depth-\(suffix)-\(UUID().uuidString)", isDirectory: true)
    }

    private func persistedSession(sessionID: String, root: URL) throws -> [String: Any] {
        let stateURL = root.appendingPathComponent("antigravity-hook-sessions.json")
        let state = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any]
        )
        let sessions = try #require(state["sessions"] as? [String: Any])
        return try #require(sessions[sessionID] as? [String: Any])
    }
}

private final class HookHarness {
    let root: URL
    let workspaceID: String
    let surfaceID: String
    let socketPath: String
    let listenerFD: Int32
    let commands = CodexHookCapturedSocketCommands()
    let cliPath: String
    let extraEnvironment: [String: String]

    init(
        root: URL,
        workspaceID: String,
        surfaceID: String,
        extraEnvironment: [String: String] = [:]
    ) throws {
        self.root = root
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.extraEnvironment = extraEnvironment
        self.socketPath = makeCodexHookSocketPath("antigravity-depth")
        self.listenerFD = try bindCodexHookUnixSocket(at: socketPath)
        self.cliPath = try BundledCLITestSupport.bundledCLIPath(
            for: CLIAntigravityPromptDepthBundleMarker.self
        )
        startCodexHookMockSocketServerAccepting(
            listenerFD: listenerFD,
            commands: commands,
            surfaceId: surfaceID,
            connectionLimit: 128
        )
    }

    func close() {
        Darwin.close(listenerFD)
        unlink(socketPath)
    }

    func run(_ subcommand: String, input: String) -> CodexHookProcessRunResult {
        runArguments(["hooks", "antigravity", subcommand], input: input)
    }

    func runEnqueue(_ subcommand: String, input: String) -> CodexHookProcessRunResult {
        runArguments(["hooks", "enqueue", "antigravity", subcommand], input: input)
    }

    private func runArguments(_ arguments: [String], input: String) -> CodexHookProcessRunResult {
        var env: [String: String] = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceID,
            "CMUX_SURFACE_ID": surfaceID,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        return runCodexHookProcess(
            executablePath: cliPath,
            arguments: arguments,
            environment: env,
            standardInput: input,
            timeout: 5
        )
    }
}

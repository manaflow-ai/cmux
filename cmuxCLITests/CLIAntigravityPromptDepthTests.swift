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

        let start = harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        #expect(!start.timedOut, Comment(rawValue: start.stderr))
        #expect(start.status == 0, Comment(rawValue: start.stderr))

        let firstSubmit = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        )
        #expect(!firstSubmit.timedOut, Comment(rawValue: firstSubmit.stderr))
        #expect(firstSubmit.status == 0, Comment(rawValue: firstSubmit.stderr))
        #expect(firstSubmit.stdout == "{}\n")

        let continuationStartIndex = harness.commands.snapshot().count
        for invocationNum in 1...2 {
            let submit = harness.run(
                "prompt-submit",
                input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":\#(invocationNum)}"#
            )
            #expect(!submit.timedOut, Comment(rawValue: submit.stderr))
            #expect(submit.status == 0, Comment(rawValue: submit.stderr))
            #expect(submit.stdout == "{}\n")
        }

        let continuationCommands = Array(harness.commands.snapshot().dropFirst(continuationStartIndex))
        #expect(
            !continuationCommands.contains { $0.contains("\"kind\":\"agent.turn.started\"") },
            "Continuation PreInvocation callbacks must not emit duplicate turn.started journal events, saw \(continuationCommands)"
        )

        let midTurnSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(
            midTurnSession["activePromptDepth"] as? Int == 1,
            "Repeated PreInvocation callbacks in one turn must not inflate activePromptDepth"
        )
        #expect(midTurnSession["runtimeStatus"] as? String == "running")

        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Finished after tool calls"}"#
        )
        #expect(!stop.timedOut, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))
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

        _ = harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        for _ in 0..<3 {
            let submit = harness.run(
                "prompt-submit",
                input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation"}"#
            )
            #expect(!submit.timedOut, Comment(rawValue: submit.stderr))
            #expect(submit.status == 0, Comment(rawValue: submit.stderr))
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
        #expect(!stop.timedOut, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))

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

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        _ = harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        _ = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        )
        _ = harness.run(
            "notification",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Allow tool execution?"}"#
        )

        let waitingSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(waitingSession["runtimeStatus"] as? String == "needsInput")

        let resumeStartIndex = harness.commands.snapshot().count
        let resume = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":1}"#
        )
        #expect(!resume.timedOut, Comment(rawValue: resume.stderr))
        #expect(resume.status == 0, Comment(rawValue: resume.stderr))

        let resumeCommands = Array(harness.commands.snapshot().dropFirst(resumeStartIndex))
        #expect(
            resumeCommands.contains { $0.contains("set_status antigravity Running") },
            "Continuation PreInvocation after approval must restore Running status, saw \(resumeCommands)"
        )
        let resumedSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(resumedSession["activePromptDepth"] as? Int == 1)
        #expect(resumedSession["runtimeStatus"] as? String == "running")

        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Approved work done"}"#
        )
        #expect(!stop.timedOut, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))
        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(stopCommands.contains { $0.contains("notify_target_async \(workspaceID) \(surfaceID) Antigravity|") })
        #expect(stopCommands.contains { $0.contains("set_status antigravity Idle") })
    }

    @Test("PreInvocation with invocationNum > 0 after background Stop reopens prompt depth so Stop preserves Needs input")
    func continuationAfterBackgroundStopReopensPromptDepth() throws {
        let root = temporaryRoot("background-reopen")
        let sessionID = "antigravity-background-reopen"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = try HookHarness(root: root, workspaceID: workspaceID, surfaceID: surfaceID)
        defer { harness.close() }

        _ = harness.run(
            "session-start",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        _ = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        )
        let bgStop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","fullyIdle":false}"#
        )
        #expect(!bgStop.timedOut, Comment(rawValue: bgStop.stderr))
        #expect(bgStop.status == 0, Comment(rawValue: bgStop.stderr))

        let resumed = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":1}"#
        )
        #expect(!resumed.timedOut, Comment(rawValue: resumed.stderr))
        #expect(resumed.status == 0, Comment(rawValue: resumed.stderr))

        let midSession = try persistedSession(sessionID: sessionID, root: root)
        #expect(midSession["activePromptDepth"] as? Int == 1)

        _ = harness.run(
            "notification",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Need approval"}"#
        )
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

        _ = harness.run(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"PreInvocation","invocationNum":0}"#
        )
        let stopStartIndex = harness.commands.snapshot().count
        let stop = harness.run(
            "stop",
            input: #"{"session_id":"\#(sessionID)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Subagent finished"}"#
        )
        #expect(!stop.timedOut, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))

        let stopCommands = Array(harness.commands.snapshot().dropFirst(stopStartIndex))
        #expect(!stopCommands.contains { $0.hasPrefix("notify_target_async ") })
        #expect(!stopCommands.contains { $0.contains("set_status antigravity Idle") })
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
        var env: [String: String] = [
            "HOME": root.path,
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
            arguments: ["hooks", "antigravity", subcommand],
            environment: env,
            standardInput: input,
            timeout: 5
        )
    }
}

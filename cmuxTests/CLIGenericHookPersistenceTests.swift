import XCTest
import Darwin
import SQLite3
import CMUXAgentLaunch
import CmuxFoundation

// These fixtures exercise the queued hook delivery contract.

extension CLINotifyProcessIntegrationRegressionTests {
    struct GenericHookPersistenceScenario {
        let agent: String
        let subcommand: String
        let sessionId: String
        let executable: String
        let launchArguments: [String]
        let extraEnvironment: [String: String]
        let existingLaunchArguments: [String]?
        let existingLaunchEnvironment: [String: String]?
        let existingLaunchRejectionReason: String?
        let expectedArguments: [String]
        let expectedEnvironment: [String: String]?
        let expectedSource: String?
        let expectedRejectionReason: String?
        let expectExecutablePath: Bool
        let resolveAnyPID: Bool

        init(
            agent: String,
            subcommand: String,
            sessionId: String,
            executable: String,
            launchArguments: [String],
            extraEnvironment: [String: String],
            expectedArguments: [String],
            expectedEnvironment: [String: String]?,
            expectedSource: String? = nil,
            expectedRejectionReason: String? = nil,
            expectExecutablePath: Bool = true,
            resolveAnyPID: Bool = false,
            existingLaunchArguments: [String]? = nil,
            existingLaunchEnvironment: [String: String]? = nil,
            existingLaunchRejectionReason: String? = nil
        ) {
            self.agent = agent
            self.subcommand = subcommand
            self.sessionId = sessionId
            self.executable = executable
            self.launchArguments = launchArguments
            self.extraEnvironment = extraEnvironment
            self.existingLaunchArguments = existingLaunchArguments
            self.existingLaunchEnvironment = existingLaunchEnvironment
            self.existingLaunchRejectionReason = existingLaunchRejectionReason
            self.expectedArguments = expectedArguments
            self.expectedEnvironment = expectedEnvironment
            self.expectedSource = expectedSource
            self.expectedRejectionReason = expectedRejectionReason
            self.expectExecutablePath = expectExecutablePath
            self.resolveAnyPID = resolveAnyPID
        }
    }

    func testGenericHookAgentsPersistSanitizedLaunchCommandsForSessionRestore() throws {
        // Keep these Process/socket integration scenarios in this existing
        // XCTest harness: moving only the new cases to Swift Testing would
        // split the shared fixture and behavior suite.
        let scenarios: [GenericHookPersistenceScenario] = [
            GenericHookPersistenceScenario(
                agent: "cursor",
                subcommand: "prompt-submit",
                sessionId: "cursor-session-123",
                executable: "/Users/example/.local/bin/cursor-agent",
                launchArguments: [
                    "/Users/example/.local/bin/cursor-agent",
                    "agent",
                    "--model",
                    "gpt-5.4",
                    "--resume",
                    "old-chat",
                    "--workspace",
                    "/tmp/old repo",
                    "--sandbox",
                    "enabled",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [:],
                expectedArguments: [
                    "/Users/example/.local/bin/cursor-agent",
                    "--model",
                    "gpt-5.4",
                    "--sandbox",
                    "enabled"
                ],
                expectedEnvironment: nil
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: [
                    "/Users/example/.bun/bin/gemini",
                    "--model",
                    "gemini-2.5-pro",
                    "--resume",
                    "old-session",
                    "--sandbox",
                    "danger-full-access",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "GEMINI_CLI_HOME": "/tmp/gemini home",
                    "GEMINI_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.bun/bin/gemini",
                    "--model",
                    "gemini-2.5-pro",
                    "--sandbox",
                    "danger-full-access"
                ],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini home"]
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-rejected-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: [
                    "/Users/example/.bun/bin/gemini",
                    "--prompt",
                    "one-shot prompt"
                ],
                extraEnvironment: [:],
                expectedArguments: [],
                expectedEnvironment: nil,
                expectedSource: "rejected",
                expectedRejectionReason: "sanitizerRejectedArgv"
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-decode-failed-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: [
                    "CMUX_AGENT_LAUNCH_ARGV_B64": "not-base64",
                    "GEMINI_CLI_HOME": "/tmp/gemini decode-failed home",
                ],
                expectedArguments: [],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini decode-failed home"],
                expectedSource: "rejected",
                expectedRejectionReason: "argvDecodeFailed"
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-decode-failed-empty-environment-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: ["CMUX_AGENT_LAUNCH_ARGV_B64": "not-base64"],
                expectedArguments: [],
                expectedEnvironment: nil,
                expectedSource: "rejected",
                expectedRejectionReason: "argvDecodeFailed"
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-empty-argv-fallback-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: [
                    "CMUX_AGENT_LAUNCH_ARGV_B64": "   ",
                    "GEMINI_CLI_HOME": "/tmp/gemini empty argv home",
                    "CMUX_GEMINI_PID": "999999999",
                ],
                expectedArguments: [],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini empty argv home"],
                expectedSource: "environment",
                expectedRejectionReason: "argvUnavailable",
                expectExecutablePath: false
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-pid-fallback-mismatch-fallback-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: [
                    // The test host is a live, unrelated process. Its argv is
                    // available, but the typed PID verdict must not turn the
                    // env-only fallback into a hard capture rejection.
                    "CMUX_AGENT_LAUNCH_ARGV_B64": "   ",
                    "GEMINI_CLI_HOME": "/tmp/gemini pid fallback home",
                    "CMUX_GEMINI_PID": String(ProcessInfo.processInfo.processIdentifier),
                ],
                expectedArguments: [],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini pid fallback home"],
                expectedSource: "environment",
                expectedRejectionReason: "nativeProcessDoesNotDescribeKind",
                expectExecutablePath: false,
                resolveAnyPID: true
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-rejected-does-not-downgrade-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: [
                    "CMUX_AGENT_LAUNCH_ARGV_B64": "not-base64",
                    "GEMINI_CLI_HOME": "/tmp/gemini rejected home",
                    "CMUX_GEMINI_PID": "999999999",
                ],
                expectedArguments: [
                    "/Users/example/.bun/bin/gemini",
                    "--model",
                    "stable-model",
                ],
                expectedEnvironment: nil,
                expectedSource: "environment",
                existingLaunchArguments: [
                    "/Users/example/.bun/bin/gemini",
                    "--model",
                    "stable-model",
                ]
            ),
            GenericHookPersistenceScenario(
                agent: "gemini",
                subcommand: "session-start",
                sessionId: "gemini-rejected-preserves-env-only-fallback-session-123",
                executable: "/Users/example/.bun/bin/gemini",
                launchArguments: ["/Users/example/.bun/bin/gemini"],
                extraEnvironment: [
                    "CMUX_AGENT_LAUNCH_ARGV_B64": "not-base64",
                    "GEMINI_CLI_HOME": "/tmp/gemini rejected home",
                    "CMUX_GEMINI_PID": "999999999",
                ],
                expectedArguments: [],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini stable home"],
                expectedSource: "environment",
                expectedRejectionReason: "argvUnavailable",
                existingLaunchArguments: [],
                existingLaunchEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini stable home"],
                existingLaunchRejectionReason: "argvUnavailable"
            ),
            GenericHookPersistenceScenario(
                agent: "kiro",
                subcommand: "session-start",
                sessionId: "kiro-session-123",
                executable: "/Users/example/.cargo/bin/kiro-cli",
                launchArguments: [
                    "/Users/example/.cargo/bin/kiro-cli",
                    "chat",
                    "--agent",
                    "cmux",
                    "--resume-id",
                    "old-session",
                    "--trust-tools",
                    "fs_read,fs_write",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "KIRO_HOME": "/tmp/kiro home",
                    "AWS_ACCESS_KEY_ID": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.cargo/bin/kiro-cli",
                    "--agent",
                    "cmux",
                    "--trust-tools",
                    "fs_read,fs_write"
                ],
                expectedEnvironment: ["KIRO_HOME": "/tmp/kiro home"]
            ),
            GenericHookPersistenceScenario(
                agent: "antigravity",
                subcommand: "session-start",
                sessionId: "antigravity-conversation-123",
                executable: "/Users/example/.local/bin/agy",
                launchArguments: [
                    "/Users/example/.local/bin/agy",
                    "--prompt-interactive",
                    "models",
                    "--sandbox",
                    "danger-full-access",
                    "--add-dir",
                    "/tmp/extra repo",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "GEMINI_CLI_HOME": "/tmp/gemini home",
                    "GEMINI_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.local/bin/agy",
                    "--sandbox",
                    "danger-full-access",
                    "--add-dir",
                    "/tmp/extra repo"
                ],
                expectedEnvironment: ["GEMINI_CLI_HOME": "/tmp/gemini home"]
            ),
            GenericHookPersistenceScenario(
                agent: "grok",
                subcommand: "session-start",
                sessionId: "grok-session-123",
                executable: "/Users/example/.grok/bin/grok",
                launchArguments: [
                    "/Users/example/.grok/bin/grok",
                    "--model",
                    "grok-4",
                    "--resume",
                    "old-session",
                    "--permission-mode",
                    "auto",
                    "--cwd",
                    "/tmp/grok repo",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "GROK_HOME": "/tmp/grok home",
                    "XAI_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.grok/bin/grok",
                    "--model",
                    "grok-4",
                    "--permission-mode",
                    "auto",
                    "--cwd",
                    "/tmp/grok repo"
                ],
                expectedEnvironment: ["GROK_HOME": "/tmp/grok home"]
            ),
            GenericHookPersistenceScenario(
                agent: "copilot",
                subcommand: "session-start",
                sessionId: "copilot-session-123",
                executable: "/tmp/cmux-agent-upstreams/copilot-install/bin/copilot",
                launchArguments: [
                    "/tmp/cmux-agent-upstreams/copilot-install/bin/copilot",
                    "--model",
                    "gpt-5.4",
                    "--resume=old-session",
                    "--allow-all-tools",
                    "-i",
                    "old prompt",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "COPILOT_HOME": "/tmp/copilot home",
                    "COPILOT_GITHUB_TOKEN": "secret"
                ],
                expectedArguments: [
                    "/tmp/cmux-agent-upstreams/copilot-install/bin/copilot",
                    "--model",
                    "gpt-5.4",
                    "--allow-all-tools"
                ],
                expectedEnvironment: ["COPILOT_HOME": "/tmp/copilot home"]
            ),
            GenericHookPersistenceScenario(
                agent: "codebuddy",
                subcommand: "session-start",
                sessionId: "codebuddy-session-123",
                executable: "/Users/example/.npm/bin/codebuddy",
                launchArguments: [
                    "/Users/example/.npm/bin/codebuddy",
                    "--model",
                    "gpt-5.4",
                    "--resume",
                    "old-session",
                    "--permission-mode",
                    "plan",
                    "--worktree",
                    "scratch",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "CODEBUDDY_CONFIG_DIR": "/tmp/codebuddy config",
                    "CODEBUDDY_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.npm/bin/codebuddy",
                    "--model",
                    "gpt-5.4",
                    "--permission-mode",
                    "plan"
                ],
                expectedEnvironment: ["CODEBUDDY_CONFIG_DIR": "/tmp/codebuddy config"]
            ),
            GenericHookPersistenceScenario(
                agent: "factory",
                subcommand: "session-start",
                sessionId: "factory-session-123",
                executable: "/Users/example/.npm/bin/droid",
                launchArguments: [
                    "/Users/example/.npm/bin/droid",
                    "--resume",
                    "old-session",
                    "--cwd",
                    "/tmp/factory repo",
                    "--append-system-prompt",
                    "be terse",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "FACTORY_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.npm/bin/droid",
                    "--cwd",
                    "/tmp/factory repo",
                    "--append-system-prompt",
                    "be terse"
                ],
                expectedEnvironment: nil
            ),
            GenericHookPersistenceScenario(
                agent: "qoder",
                subcommand: "session-start",
                sessionId: "qoder-session-123",
                executable: "/Users/example/.npm/bin/qodercli",
                launchArguments: [
                    "/Users/example/.npm/bin/qodercli",
                    "--model",
                    "gemini-2.5-pro",
                    "--resume",
                    "old-session",
                    "--permission-mode",
                    "plan",
                    "--workspace",
                    "/tmp/qoder repo",
                    "initial prompt should not persist"
                ],
                extraEnvironment: [
                    "QODER_CONFIG_DIR": "/tmp/qoder config",
                    "GEMINI_API_KEY": "secret"
                ],
                expectedArguments: [
                    "/Users/example/.npm/bin/qodercli",
                    "--model",
                    "gemini-2.5-pro",
                    "--permission-mode",
                    "plan",
                    "--workspace",
                    "/tmp/qoder repo"
                ],
                expectedEnvironment: ["QODER_CONFIG_DIR": "/tmp/qoder config"]
            ),
        ]

        for scenario in scenarios {
            try XCTContext.runActivity(named: scenario.agent) { _ in
                try runGenericHookPersistenceScenario(scenario)
            }
        }
    }

    func testAntigravityStopAndNotificationsUseGenericNotificationPath() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("antigravity-notification")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-notification-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "antigravity-conversation-123"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        startDetachedMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return "OK"
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        func runAntigravityHook(_ subcommand: String, input: String) -> ProcessRunResult {
            runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "antigravity", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
        }

        let start = runAntigravityHook(
            "session-start",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")

        let backgroundMessage = "Antigravity is waiting on background work"
        let backgroundStopCommandStart = state.commands.count
        let backgroundStop = runAntigravityHook(
            "stop",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"\#(backgroundMessage)","fullyIdle":false}"#
        )
        XCTAssertFalse(backgroundStop.timedOut, backgroundStop.stderr)
        XCTAssertEqual(backgroundStop.status, 0, backgroundStop.stderr)
        XCTAssertEqual(backgroundStop.stdout, "{}\n")

        let backgroundStopCommands = Array(state.commands.dropFirst(backgroundStopCommandStart))
        XCTAssertFalse(
            backgroundStopCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Antigravity Stop with active background work must not publish idle notifications, saw \(backgroundStopCommands)"
        )
        XCTAssertTrue(
            backgroundStopCommands.contains { $0.contains("set_status antigravity Running") },
            "Antigravity Stop with active background work should keep the session running, saw \(backgroundStopCommands)"
        )
        XCTAssertFalse(
            backgroundStopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Antigravity Stop with active background work must not mark idle, saw \(backgroundStopCommands)"
        )

        let backgroundDuplicateCommandStart = state.commands.count
        let backgroundDuplicate = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","message":"Turn complete in 1.0s.","fullyIdle":false}"#
        )
        XCTAssertFalse(backgroundDuplicate.timedOut, backgroundDuplicate.stderr)
        XCTAssertEqual(backgroundDuplicate.status, 0, backgroundDuplicate.stderr)
        XCTAssertEqual(backgroundDuplicate.stdout, "{}\n")

        let backgroundDuplicateCommands = Array(state.commands.dropFirst(backgroundDuplicateCommandStart))
        XCTAssertFalse(
            backgroundDuplicateCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Idle-classified Antigravity notifications must not double-notify while background work is active, saw \(backgroundDuplicateCommands)"
        )
        XCTAssertFalse(
            backgroundDuplicateCommands.contains { $0.contains("set_status antigravity Idle") },
            "Idle-classified Antigravity notifications must not override the running status while background work is active, saw \(backgroundDuplicateCommands)"
        )

        // An empty notification may rebuild the last display summary while
        // the background task is still running. That presentation-only event
        // must preserve the idle completion marker used to recognize the next
        // real turn boundary.
        let rebuiltSummary = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification"}"#
        )
        XCTAssertFalse(rebuiltSummary.timedOut, rebuiltSummary.stderr)
        XCTAssertEqual(rebuiltSummary.status, 0, rebuiltSummary.stderr)
        XCTAssertEqual(rebuiltSummary.stdout, "{}\n")

        let storeURL = root.appendingPathComponent("antigravity-hook-sessions.json", isDirectory: false)
        let rebuiltJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any]
        )
        let rebuiltSessions = try XCTUnwrap(rebuiltJSON["sessions"] as? [String: Any])
        let rebuiltSession = try XCTUnwrap(rebuiltSessions[sessionId] as? [String: Any])
        XCTAssertEqual(rebuiltSession["agentLifecycle"] as? String, "running")
        XCTAssertEqual(rebuiltSession["runtimeStatus"] as? String, "running")
        XCTAssertEqual(rebuiltSession["lastNotificationStatus"] as? String, "idle")

        let missingFullyIdleSessionId = "\(sessionId)-missing-fully-idle"
        let missingFullyIdleStart = runAntigravityHook(
            "session-start",
            input: #"{"session_id":"\#(missingFullyIdleSessionId)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        XCTAssertFalse(missingFullyIdleStart.timedOut, missingFullyIdleStart.stderr)
        XCTAssertEqual(missingFullyIdleStart.status, 0, missingFullyIdleStart.stderr)
        XCTAssertEqual(missingFullyIdleStart.stdout, "{}\n")

        let missingFullyIdleBackgroundStop = runAntigravityHook(
            "stop",
            input: #"{"session_id":"\#(missingFullyIdleSessionId)","cwd":"\#(root.path)","hook_event_name":"Stop","last_assistant_message":"Background work still running","fullyIdle":false}"#
        )
        XCTAssertFalse(missingFullyIdleBackgroundStop.timedOut, missingFullyIdleBackgroundStop.stderr)
        XCTAssertEqual(missingFullyIdleBackgroundStop.status, 0, missingFullyIdleBackgroundStop.stderr)
        XCTAssertEqual(missingFullyIdleBackgroundStop.stdout, "{}\n")

        let missingFullyIdleNotificationCommandStart = state.commands.count
        let missingFullyIdleNotification = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(missingFullyIdleSessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","message":"Turn complete in 2.0s."}"#
        )
        XCTAssertFalse(missingFullyIdleNotification.timedOut, missingFullyIdleNotification.stderr)
        XCTAssertEqual(missingFullyIdleNotification.status, 0, missingFullyIdleNotification.stderr)
        XCTAssertEqual(missingFullyIdleNotification.stdout, "{}\n")

        let missingFullyIdleNotificationCommands = Array(state.commands.dropFirst(missingFullyIdleNotificationCommandStart))
        XCTAssertTrue(
            missingFullyIdleNotificationCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Antigravity idle notifications without fullyIdle must publish instead of staying suppressed, saw \(missingFullyIdleNotificationCommands)"
        )
        XCTAssertFalse(
            missingFullyIdleNotificationCommands.contains { $0.contains("set_status antigravity Idle") },
            "Antigravity idle notifications must not reset the shared status while another background session is running, saw \(missingFullyIdleNotificationCommands)"
        )

        let stopMessage = "Antigravity finished updating docs"
        let stopCommandStart = state.commands.count
        let stop = runAntigravityHook(
            "stop",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"AfterAgent","last_assistant_message":"\#(stopMessage)"}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)
        XCTAssertEqual(stop.stdout, "{}\n")

        let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
        XCTAssertTrue(
            stopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Antigravity|Completed in ")
                    && $0.contains(stopMessage)
            },
            "Expected Antigravity stop to publish a turn-completion notification, saw \(stopCommands)"
        )
        XCTAssertTrue(
            stopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Expected Antigravity stop to leave the session idle, saw \(stopCommands)"
        )

        let sessionEndCommandStart = state.commands.count
        let sessionEnd = runAntigravityHook(
            "session-end",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"SessionEnd"}"#
        )
        XCTAssertFalse(sessionEnd.timedOut, sessionEnd.stderr)
        XCTAssertEqual(sessionEnd.status, 0, sessionEnd.stderr)
        XCTAssertEqual(sessionEnd.stdout, "{}\n")

        let sessionEndCommands = Array(state.commands.dropFirst(sessionEndCommandStart))
        XCTAssertTrue(
            sessionEndCommands.contains { $0.contains("feed.push") },
            "Expected Antigravity SessionEnd to emit feed telemetry, saw \(sessionEndCommands)"
        )
        XCTAssertFalse(
            sessionEndCommands.contains { $0.hasPrefix("clear_agent_pid antigravity.") },
            "Antigravity SessionEnd is a turn boundary and must not clear saved routing, saw \(sessionEndCommands)"
        )

        let duplicateCompletionCommandStart = state.commands.count
        let duplicateCompletion = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","message":"Turn complete in 2.0s."}"#
        )
        XCTAssertFalse(duplicateCompletion.timedOut, duplicateCompletion.stderr)
        XCTAssertEqual(duplicateCompletion.status, 0, duplicateCompletion.stderr)
        XCTAssertEqual(duplicateCompletion.stdout, "{}\n")

        let duplicateCompletionCommands = Array(state.commands.dropFirst(duplicateCompletionCommandStart))
        XCTAssertFalse(
            duplicateCompletionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Antigravity turn-completion notification must not double-notify after stop already did, saw \(duplicateCompletionCommands)"
        )

        let permissionMessage = "Allow shell command?"
        let permissionCommandStart = state.commands.count
        let permission = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","reason":"permission_prompt","message":"\#(permissionMessage)"}"#
        )
        XCTAssertFalse(permission.timedOut, permission.stderr)
        XCTAssertEqual(permission.status, 0, permission.stderr)
        XCTAssertEqual(permission.stdout, "{}\n")

        let permissionCommands = Array(state.commands.dropFirst(permissionCommandStart))
        XCTAssertTrue(
            permissionCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Antigravity|Permission|\(permissionMessage)")
            },
            "Expected Antigravity permission notifications to publish through cmux, saw \(permissionCommands)"
        )
        XCTAssertTrue(
            permissionCommands.contains { $0.contains("set_status antigravity Antigravity needs input") },
            "Expected Antigravity permission notifications to mark needs-input, saw \(permissionCommands)"
        )

        let stopErrorMessage = "Tool crashed"
        let stopErrorCommandStart = state.commands.count
        let stopError = runAntigravityHook(
            "stop",
            input: #"{"conversationId":"\#(sessionId)","workspacePaths":["\#(root.path)"],"hook_event_name":"Stop","terminationReason":"error","error":"\#(stopErrorMessage)","fullyIdle":true}"#
        )
        XCTAssertFalse(stopError.timedOut, stopError.stderr)
        XCTAssertEqual(stopError.status, 0, stopError.stderr)
        XCTAssertEqual(stopError.stdout, "{}\n")

        let stopErrorCommands = Array(state.commands.dropFirst(stopErrorCommandStart))
        XCTAssertTrue(
            stopErrorCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Antigravity|Error|\(stopErrorMessage)")
            },
            "Expected Antigravity Stop errors to publish through cmux, saw \(stopErrorCommands)"
        )
        XCTAssertTrue(
            stopErrorCommands.contains { $0.contains("set_status antigravity Antigravity error") },
            "Expected Antigravity Stop errors to mark error status, saw \(stopErrorCommands)"
        )

        // This is a new failure boundary, not a second description of the
        // Stop error already delivered for the previous turn.
        let nextPrompt = runAntigravityHook(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"UserPromptSubmit","prompt":"try again"}"#
        )
        XCTAssertFalse(nextPrompt.timedOut, nextPrompt.stderr)
        XCTAssertEqual(nextPrompt.status, 0, nextPrompt.stderr)

        let errorMessage = "Execution failed"
        let errorCommandStart = state.commands.count
        let error = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","message":"\#(errorMessage)"}"#
        )
        XCTAssertFalse(error.timedOut, error.stderr)
        XCTAssertEqual(error.status, 0, error.stderr)
        XCTAssertEqual(error.stdout, "{}\n")

        let errorCommands = Array(state.commands.dropFirst(errorCommandStart))
        XCTAssertTrue(
            errorCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Antigravity|Error|\(errorMessage)")
            },
            "Expected Antigravity error notifications to publish through cmux, saw \(errorCommands)"
        )
        XCTAssertTrue(
            errorCommands.contains { $0.contains("set_status antigravity Antigravity error") },
            "Expected Antigravity error notifications to mark error status, saw \(errorCommands)"
        )
    }

    func testAntigravitySuccessNotificationMentioningFailuresIsNotAnError() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("antigravity-negated-failure")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-negated-failure-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "antigravity-negated-failure"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        startDetachedMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return "OK"
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        func runAntigravityHook(_ subcommand: String, input: String) -> ProcessRunResult {
            runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "antigravity", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
        }

        let start = runAntigravityHook(
            "session-start",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"SessionStart"}"#
        )
        XCTAssertEqual(start.status, 0, start.stderr)

        // The success message from #694.
        let message = "No open test failures remain. The QA failures I hit were fixed and re-verified."
        let commandStart = state.commands.count
        let notification = runAntigravityHook(
            "notification",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"Notification","message":"\#(message)"}"#
        )
        XCTAssertFalse(notification.timedOut, notification.stderr)
        XCTAssertEqual(notification.status, 0, notification.stderr)

        let commands = Array(state.commands.dropFirst(commandStart))
        XCTAssertTrue(
            commands.contains {
                $0.hasPrefix("agent_journal_append ")
                    && $0.contains(#""subtitle":"Attention""#)
                    && $0.contains(message)
            },
            "Expected the message to be delivered as a neutral Attention notification, saw \(commands)"
        )
        XCTAssertFalse(
            commands.contains { $0.contains("Antigravity|Error|") },
            "A success message that mentions failures must not be an Error notification, saw \(commands)"
        )
        XCTAssertFalse(
            commands.contains { $0.contains("set_status antigravity Antigravity error") },
            "A success message that mentions failures must not set the error status, saw \(commands)"
        )
    }

    func testHermesAgentNotificationsUseShellHookExtraPayload() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("hermes-notification")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-hermes-notification-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "hermes-session-123"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_HERMES_AGENT_PID": String(getpid()),
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runHermesHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let serverHandled = startAgentHookMockServer(listenerFD: listenerFD, state: state, surfaceId: surfaceId)
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "hermes-agent", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        func storedHermesSession() throws -> [String: Any] {
            let storeURL = root.appendingPathComponent("hermes-agent-hook-sessions.json", isDirectory: false)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
            let sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
            return try XCTUnwrap(sessions[sessionId] as? [String: Any])
        }

        let start = runHermesHook(
            "session-start",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"on_session_start"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")

        let assistantResponse = "Updated README.md and added usage notes."
        let stopCommandStart = state.commands.count
        let stop = runHermesHook(
            "agent-response",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"post_llm_call","extra":{"user_message":"make the docs clearer","assistant_response":"\#(assistantResponse)","model":"gpt-4","platform":"cli"}}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)
        XCTAssertEqual(stop.stdout, "{}\n")

        let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
        XCTAssertTrue(
            stopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Hermes Agent|Completed in ")
                    && $0.contains("|\(assistantResponse)")
            },
            "Expected Hermes completion notification to use extra.assistant_response, saw \(stopCommands)"
        )
        XCTAssertTrue(
            stopCommands.contains { $0.contains("set_status hermes-agent Idle") },
            "Expected Hermes completion to leave status idle, saw \(stopCommands)"
        )

        let approvalCommandStart = state.commands.count
        let approval = runHermesHook(
            "notification",
            input: #"{"session_id":"","cwd":"\#(root.path)","hook_event_name":"pre_approval_request","extra":{"session_key":"\#(sessionId)","command":"rm -rf build","description":"recursive delete","pattern_key":"recursive delete","surface":"cli"}}"#
        )
        XCTAssertFalse(approval.timedOut, approval.stderr)
        XCTAssertEqual(approval.status, 0, approval.stderr)
        XCTAssertEqual(approval.stdout, "{}\n")

        let approvalCommands = Array(state.commands.dropFirst(approvalCommandStart))
        XCTAssertTrue(
            approvalCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Hermes Agent|Permission|recursive delete: rm -rf build")
            },
            "Expected Hermes approval notification to include description and command, saw \(approvalCommands)"
        )
        XCTAssertTrue(
            approvalCommands.contains { $0.contains("set_status hermes-agent Hermes Agent needs input") },
            "Expected Hermes approval notification to mark needs input, saw \(approvalCommands)"
        )
        XCTAssertFalse(
            approvalCommands.contains { $0.contains(#""method":"feed.push""#) },
            "Hermes approval notifications are also installed as feed hooks, so the generic notification handler must not push duplicate feed events. Saw \(approvalCommands)"
        )

        let session = try storedHermesSession()
        XCTAssertEqual(session["lastSubtitle"] as? String, "Permission")
        XCTAssertEqual(session["lastBody"] as? String, "recursive delete: rm -rf build")
        XCTAssertEqual(session["lastNotificationStatus"] as? String, "needsInput")

        let responseCommandStart = state.commands.count
        let response = runHermesHook(
            "approval-response",
            input: #"{"session_id":"","cwd":"\#(root.path)","hook_event_name":"post_approval_response","extra":{"session_key":"\#(sessionId)","surface":"cli","choice":"approve"}}"#
        )
        XCTAssertFalse(response.timedOut, response.stderr)
        XCTAssertEqual(response.status, 0, response.stderr)
        XCTAssertEqual(response.stdout, "{}\n")

        let responseCommands = Array(state.commands.dropFirst(responseCommandStart))
        XCTAssertTrue(
            responseCommands.contains { $0.contains("clear_notifications --tab=\(workspaceId) --panel=\(surfaceId)") },
            "Expected Hermes approval response to clear the approval notification, saw \(responseCommands)"
        )
        XCTAssertTrue(
            responseCommands.contains { $0.contains("set_status hermes-agent Running") },
            "Expected Hermes approval response to restore running status, saw \(responseCommands)"
        )
        XCTAssertFalse(
            responseCommands.contains { $0.contains(#""method":"feed.push""#) },
            "Hermes approval responses are also installed as feed hooks, so the generic approval handler must not push duplicate feed events. Saw \(responseCommands)"
        )

        let responseSession = try storedHermesSession()
        XCTAssertNil(responseSession["lastSubtitle"])
        XCTAssertNil(responseSession["lastBody"])
        XCTAssertNil(responseSession["lastNotificationStatus"])
        XCTAssertEqual(responseSession["runtimeStatus"] as? String, "running")

        // Hermes emits an observer-only smart-approval pair before it decides
        // whether a tool call can proceed automatically. These payloads omit
        // top-level session_id and carry the real session as extra.session_key.
        // They are not user-attention boundaries and must not notify or create
        // a newer surface-keyed running session that suppresses the later,
        // genuine post_llm_call completion.
        let prompt = runHermesHook(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"pre_llm_call","extra":{"turn_id":"turn-2","user_message":"4+4"}}"#
        )
        XCTAssertFalse(prompt.timedOut, prompt.stderr)
        XCTAssertEqual(prompt.status, 0, prompt.stderr)

        let smartApprovalCommandStart = state.commands.count
        let smartApproval = runHermesHook(
            "notification",
            input: #"{"session_id":"","cwd":"\#(root.path)","hook_event_name":"pre_approval_request","extra":{"session_key":"\#(sessionId)","surface":"smart","command":"python3 -c 'print(4+4)'","description":"run arithmetic helper"}}"#
        )
        XCTAssertFalse(smartApproval.timedOut, smartApproval.stderr)
        XCTAssertEqual(smartApproval.status, 0, smartApproval.stderr)
        XCTAssertEqual(smartApproval.stdout, "{}\n")

        let smartApprovalCommands = Array(state.commands.dropFirst(smartApprovalCommandStart))
        XCTAssertFalse(
            smartApprovalCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Hermes smart approval is automatic and must not notify before the turn completes, saw \(smartApprovalCommands)"
        )
        XCTAssertFalse(
            smartApprovalCommands.contains { $0.contains("set_status hermes-agent Hermes Agent needs input") },
            "Hermes smart approval is automatic and must keep the running status, saw \(smartApprovalCommands)"
        )

        let smartResponse = runHermesHook(
            "approval-response",
            input: #"{"session_id":"","cwd":"\#(root.path)","hook_event_name":"post_approval_response","extra":{"session_key":"\#(sessionId)","surface":"smart","choice":"smart_approve","decided_by":"aux_llm"}}"#
        )
        XCTAssertFalse(smartResponse.timedOut, smartResponse.stderr)
        XCTAssertEqual(smartResponse.status, 0, smartResponse.stderr)
        XCTAssertEqual(smartResponse.stdout, "{}\n")

        let finalResponse = "8"
        let finalCommandStart = state.commands.count
        let final = runHermesHook(
            "agent-response",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"post_llm_call","extra":{"turn_id":"turn-2","user_message":"4+4","assistant_response":"\#(finalResponse)","model":"grok-4.5","platform":"cli"}}"#
        )
        XCTAssertFalse(final.timedOut, final.stderr)
        XCTAssertEqual(final.status, 0, final.stderr)
        XCTAssertEqual(final.stdout, "{}\n")

        let finalCommands = Array(state.commands.dropFirst(finalCommandStart))
        XCTAssertTrue(
            finalCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Hermes Agent|Completed in ")
                    && $0.contains("|\(finalResponse)")
            },
            "Hermes must notify from the final post_llm_call after automatic tool approval, saw \(finalCommands)"
        )
        XCTAssertTrue(
            finalCommands.contains { $0.contains("set_status hermes-agent Idle") },
            "Hermes must become idle only after the final response, saw \(finalCommands)"
        )

        let replayCommandStart = state.commands.count
        let replay = runHermesHook(
            "agent-response",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"post_llm_call","extra":{"turn_id":"turn-2","user_message":"4+4","assistant_response":"\#(finalResponse)","model":"grok-4.5","platform":"cli"}}"#
        )
        XCTAssertFalse(replay.timedOut, replay.stderr)
        XCTAssertEqual(replay.status, 0, replay.stderr)

        let replayCommands = Array(state.commands.dropFirst(replayCommandStart))
        XCTAssertFalse(
            replayCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Replaying one Hermes completion hook must remain deduplicated, saw \(replayCommands)"
        )

        let nextPrompt = runHermesHook(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"pre_llm_call","extra":{"turn_id":"turn-3","user_message":"repeat"}}"#
        )
        XCTAssertFalse(nextPrompt.timedOut, nextPrompt.stderr)
        XCTAssertEqual(nextPrompt.status, 0, nextPrompt.stderr)

        let nextCompletionStart = state.commands.count
        let nextCompletion = runHermesHook(
            "agent-response",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"post_llm_call","extra":{"turn_id":"turn-3","user_message":"repeat","assistant_response":"\#(finalResponse)","model":"grok-4.5","platform":"cli"}}"#
        )
        XCTAssertFalse(nextCompletion.timedOut, nextCompletion.stderr)
        XCTAssertEqual(nextCompletion.status, 0, nextCompletion.stderr)

        let nextCompletionCommands = Array(state.commands.dropFirst(nextCompletionStart))
        XCTAssertEqual(
            nextCompletionCommands.filter {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Hermes Agent|Completed in ")
                    && $0.contains("|\(finalResponse)")
            }.count,
            1,
            "A later Hermes turn with an identical body must notify exactly once, saw \(nextCompletionCommands)"
        )
    }

    func testHermesTUIApprovalWithoutSessionKeyKeepsActiveConversationResumeIdentity() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("hermes-tui-approval-session")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-hermes-tui-approval-\(UUID().uuidString)", isDirectory: true)
        let tuiTempDirectory = root.appendingPathComponent("cmux-hermes-tui.A1B2C3", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "20260808_155500_hermes-session"

        try FileManager.default.createDirectory(at: tuiTempDirectory, withIntermediateDirectories: true)
        try writeHermesStateDatabase(
            homeDirectory: root,
            sessionID: sessionId,
            cwd: root.path,
            startedAt: 100
        )
        let activeSessionURL = tuiTempDirectory
            .appendingPathComponent("hermes-tui-active-session-test.json", isDirectory: false)
        try Data(#"{"session_id":"\#(sessionId)"}"#.utf8).write(to: activeSessionURL)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "TMPDIR": tuiTempDirectory.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_HERMES_AGENT_PID": String(getpid()),
            "CMUX_HERMES_TUI_HOOK_BOOTSTRAP": "1",
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runHermesHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let serverHandled = startAgentHookMockServer(
                listenerFD: listenerFD,
                state: state,
                surfaceId: surfaceId
            )
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "hermes-agent", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let start = runHermesHook(
            "session-start",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"on_session_start"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)

        // Hermes 0.20's TUI gateway does not include extra.session_key on
        // approval hooks. The invocation-private active-session file remains
        // the authoritative conversation identity for these callbacks.
        let approval = runHermesHook(
            "notification",
            input: #"{"cwd":"\#(root.path)","hook_event_name":"pre_approval_request","extra":{"surface":"cli","command":"rm -rf build","description":"recursive delete"}}"#
        )
        XCTAssertFalse(approval.timedOut, approval.stderr)
        XCTAssertEqual(approval.status, 0, approval.stderr)

        let responseCommandStart = state.commands.count
        let response = runHermesHook(
            "approval-response",
            input: #"{"cwd":"\#(root.path)","hook_event_name":"post_approval_response","extra":{"surface":"cli","choice":"approve"}}"#
        )
        XCTAssertFalse(response.timedOut, response.stderr)
        XCTAssertEqual(response.status, 0, response.stderr)

        let storeURL = root.appendingPathComponent(
            "hermes-agent-hook-sessions.json",
            isDirectory: false
        )
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any]
        )
        let sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        XCTAssertEqual(Set(sessions.keys), [sessionId])
        XCTAssertNil(
            sessions[surfaceId],
            "A TUI approval without session_key must never create a surface-UUID Hermes session"
        )

        let responseCommands = Array(state.commands.dropFirst(responseCommandStart))
        let resumeRequests = responseCommands.compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "surface.resume.set" else {
                return nil
            }
            return payload["params"] as? [String: Any]
        }
        let resumeParams = try XCTUnwrap(
            resumeRequests.last,
            "Expected approval response to refresh the real Hermes resume binding; saw \(responseCommands)"
        )
        XCTAssertEqual(resumeParams["checkpoint_id"] as? String, sessionId)
        XCTAssertNotEqual(resumeParams["checkpoint_id"] as? String, surfaceId)
    }

    func testHermesTransientTransportIDCannotReplaceDurableResumeBinding() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("hermes-transient-resume")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-hermes-transient-resume-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let transportId = "96dd0dcc"
        let durableSessionId = "20260807_185008_923dfc"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeHermesStateDatabase(
            homeDirectory: root,
            sessionID: durableSessionId,
            cwd: root.path,
            startedAt: 110
        )
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_HERMES_AGENT_PID": String(getpid()),
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runHermesHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let serverHandled = startAgentHookMockServer(
                listenerFD: listenerFD,
                state: state,
                surfaceId: surfaceId
            )
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "hermes-agent", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let startCommandIndex = state.commands.count
        let start = runHermesHook(
            "session-start",
            input: #"{"session_id":"\#(transportId)","cwd":"\#(root.path)","hook_event_name":"session.create"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)

        let startRequests = Array(state.commands.dropFirst(startCommandIndex)).compactMap(jsonObject)
        XCTAssertFalse(
            startRequests.contains {
                $0["method"] as? String == "surface.resume.set"
                    && (($0["params"] as? [String: Any])?["checkpoint_id"] as? String) == transportId
            },
            "A transient Hermes transport ID must never become the saved resume checkpoint: \(startRequests)"
        )
        let clearRequest = try XCTUnwrap(startRequests.first {
            $0["method"] as? String == "surface.resume.clear"
        })
        let clearParams = try XCTUnwrap(clearRequest["params"] as? [String: Any])
        XCTAssertEqual(
            clearParams["checkpoint_id"] as? String,
            transportId,
            "A missing Hermes database identity may clear only the transient checkpoint it owns"
        )

        let promptCommandIndex = state.commands.count
        let prompt = runHermesHook(
            "prompt-submit",
            input: #"{"session_id":"\#(durableSessionId)","cwd":"\#(root.path)","hook_event_name":"pre_llm_call","extra":{"turn_id":"turn-1"}}"#
        )
        XCTAssertFalse(prompt.timedOut, prompt.stderr)
        XCTAssertEqual(prompt.status, 0, prompt.stderr)

        let promptRequests = Array(state.commands.dropFirst(promptCommandIndex)).compactMap(jsonObject)
        XCTAssertTrue(
            promptRequests.contains {
                $0["method"] as? String == "surface.resume.set"
                    && (($0["params"] as? [String: Any])?["checkpoint_id"] as? String) == durableSessionId
            },
            "The later durable Hermes identity must publish the resume binding: \(promptRequests)"
        )
    }

    // https://github.com/manaflow-ai/cmux/issues/9315
    //
    // Cursor's beforeShellExecution hook runs before Cursor evaluates its own
    // allowlist and exposes no native "approval required" field. The one
    // reliable candidate in the shipped protocol is whether the command is
    // already sandboxed. cmux asks Cursor to show its native approval prompt
    // for an unsandboxed command unless the local Run Everything/allowlist
    // configuration proves that Cursor will auto-approve it, then surfaces
    // that wait through the shared generic-agent notification path. Sandboxed
    // commands remain telemetry.
    func testCursorShellApprovalDistinguishesUnsandboxedAndSandboxedPayloads() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("cursor-shell-approval")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-cursor-shell-approval-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "cursor-session-9315"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let cursorConfigDirectory = root.appendingPathComponent(".cursor", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cursorConfigDirectory,
            withIntermediateDirectories: true
        )
        let cursorConfigURL = cursorConfigDirectory.appendingPathComponent(
            "cli-config.json",
            isDirectory: false
        )
        let allowlistConfig: [String: Any] = [
            "version": 1,
            "approvalMode": "allowlist",
        ]
        try JSONSerialization.data(
            withJSONObject: allowlistConfig,
            options: [.sortedKeys]
        ).write(to: cursorConfigURL, options: .atomic)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CURSOR_CONFIG_DIR": cursorConfigDirectory.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runCursorHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let serverHandled = startAgentHookMockServer(
                listenerFD: listenerFD,
                state: state,
                surfaceId: surfaceId
            )
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "cursor", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        func pendingApprovalKeys() throws -> [String] {
            let data = try Data(contentsOf: root.appendingPathComponent("cursor-hook-sessions.json"))
            let store = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let session = try XCTUnwrap((store["sessions"] as? [String: Any])?[sessionId] as? [String: Any])
            let approvals = session["pendingCursorShellApprovals"] as? [[String: Any]] ?? []
            return try approvals.map { try XCTUnwrap($0["notificationCorrelationKey"] as? String) }
        }

        func clearedKeys(_ commands: [String]) -> [String] {
            let prefix = "clear_notifications --tab=\(workspaceId) --panel=\(surfaceId) --correlation-key="
            return commands.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }

        func isCursorSurfaceClear(_ command: String) -> Bool {
            command.contains("clear_notifications --tab=\(workspaceId) --panel=\(surfaceId)")
        }

        func isTargetedCursorSurfaceClear(_ command: String) -> Bool {
            guard isCursorSurfaceClear(command),
                  let rawKey = command.components(separatedBy: "--correlation-key=").last,
                  let key = rawKey.split(whereSeparator: { $0.isWhitespace }).first else {
                return false
            }
            return UUID(uuidString: String(key)) != nil
        }

        func isBroadCursorSurfaceClear(_ command: String) -> Bool {
            isCursorSurfaceClear(command) && !command.contains("--correlation-key=")
        }

        let start = runCursorHook(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeSubmitPrompt"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")

        let approvalCommand = "rm -rf build-output"
        let approvalCommandStart = state.snapshot().count
        let approval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(approvalCommand)","sandbox":false}"#
        )
        XCTAssertFalse(approval.timedOut, approval.stderr)
        XCTAssertEqual(approval.status, 0, approval.stderr)
        XCTAssertEqual(approval.stdout, #"{"permission":"ask"}"# + "\n")

        let persistedApprovalJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appendingPathComponent("cursor-hook-sessions.json"))
            ) as? [String: Any]
        )
        let persistedSession = try XCTUnwrap(
            (persistedApprovalJSON["sessions"] as? [String: Any])?[sessionId] as? [String: Any]
        )
        let persistedApprovals = try XCTUnwrap(
            persistedSession["pendingCursorShellApprovals"] as? [[String: Any]]
        )
        XCTAssertEqual(persistedApprovals.first?["commandLength"] as? Int, approvalCommand.utf8.count)
        XCTAssertNil(persistedApprovals.first?["command"])

        let approvalCommands = Array(state.snapshot().dropFirst(approvalCommandStart))
        XCTAssertEqual(
            approvalCommands.filter {
                $0.contains(
                    "notify_target_async \(workspaceId) \(surfaceId) Cursor|Permission|Approval needed"
                )
            }.count,
            1,
            "Expected exactly one Cursor approval notification for the owning surface, saw \(approvalCommands)"
        )
        XCTAssertTrue(
            AgentJournalAppendCapture.contains(
                approvalCommands,
                kind: "agent.approval.requested",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "Expected Cursor approval to mark the owning pane Needs input, saw \(approvalCommands)"
        )
        XCTAssertTrue(
            approvalCommands.contains {
                $0.hasPrefix("set_status cursor ")
                    && $0.contains("--icon=bell.fill")
                    && $0.contains("--panel=\(surfaceId)")
            },
            "Expected Cursor approval to publish the notification-ring status, saw \(approvalCommands)"
        )

        let responseCommandStart = state.snapshot().count
        let response = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"\#(approvalCommand)","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(response.timedOut, response.stderr)
        XCTAssertEqual(response.status, 0, response.stderr)
        XCTAssertEqual(response.stdout, "{}\n")

        let responseCommands = Array(state.snapshot().dropFirst(responseCommandStart))
        XCTAssertTrue(
            responseCommands.contains {
                isTargetedCursorSurfaceClear($0)
            },
            "Expected Cursor's paired completion hook to clear the approval notification, saw \(responseCommands)"
        )
        XCTAssertTrue(
            AgentJournalAppendCapture.contains(
                responseCommands,
                kind: "agent.turn.started",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "Expected Cursor's paired completion hook to restore Running, saw \(responseCommands)"
        )

        let secondCommand = "npm run build"
        let secondApproval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(secondCommand)","sandbox":false}"#
        )
        XCTAssertFalse(secondApproval.timedOut, secondApproval.stderr)
        XCTAssertEqual(secondApproval.status, 0, secondApproval.stderr)
        XCTAssertEqual(secondApproval.stdout, #"{"permission":"ask"}"# + "\n")

        let secondApprovalKey = try XCTUnwrap(try pendingApprovalKeys().first)
        XCTAssertEqual(try pendingApprovalKeys(), [secondApprovalKey])

        let thirdCommand = "python -c print('third')"
        let thirdApproval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(thirdCommand)","sandbox":false}"#
        )
        XCTAssertFalse(thirdApproval.timedOut, thirdApproval.stderr)
        XCTAssertEqual(thirdApproval.status, 0, thirdApproval.stderr)
        XCTAssertEqual(thirdApproval.stdout, #"{"permission":"ask"}"# + "\n")

        let thirdApprovalKey = try XCTUnwrap(try pendingApprovalKeys().first { $0 != secondApprovalKey })
        XCTAssertEqual(Set(try pendingApprovalKeys()), [secondApprovalKey, thirdApprovalKey])

        let remainingCompletionStart = state.snapshot().count
        let remainingCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"\#(secondCommand)","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(remainingCompletion.timedOut, remainingCompletion.stderr)
        XCTAssertEqual(remainingCompletion.status, 0, remainingCompletion.stderr)
        XCTAssertEqual(remainingCompletion.stdout, "{}\n")
        let remainingCompletionCommands = Array(state.snapshot().dropFirst(remainingCompletionStart))
        XCTAssertFalse(
            remainingCompletionCommands.contains {
                isBroadCursorSurfaceClear($0)
            },
            "Refreshing a remaining Cursor approval must not clear unrelated surface notifications, saw \(remainingCompletionCommands)"
        )
        XCTAssertEqual(clearedKeys(remainingCompletionCommands), [secondApprovalKey])
        XCTAssertEqual(try pendingApprovalKeys(), [thirdApprovalKey])
        let remainingCandidates = remainingCompletionCommands.compactMap(AgentHookTestNotificationPipeline.candidatePresentation)
        XCTAssertEqual(remainingCandidates.count, 1)
        XCTAssertTrue(remainingCandidates.first?.contains("Cursor|Permission|Approval needed") == true)
        XCTAssertTrue(remainingCandidates.first?.contains(";s=needsInput;k=\(thirdApprovalKey)") == true,
            "The retained request must keep its identity and sound context, saw \(remainingCandidates)")
        XCTAssertFalse(remainingCompletionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "An already admitted remaining request must not ring again")

        let mismatchedCompletionStart = state.snapshot().count
        let mismatchedCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"echo unrelated","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(mismatchedCompletion.timedOut, mismatchedCompletion.stderr)
        XCTAssertEqual(mismatchedCompletion.status, 0, mismatchedCompletion.stderr)
        let mismatchedCompletionCommands = Array(state.snapshot().dropFirst(mismatchedCompletionStart))
        XCTAssertFalse(
            mismatchedCompletionCommands.contains {
                isBroadCursorSurfaceClear($0)
            },
            "An unrelated Cursor shell completion must not clear a pending approval, saw \(mismatchedCompletionCommands)"
        )
        XCTAssertFalse(
            AgentJournalAppendCapture.contains(
                mismatchedCompletionCommands,
                kind: "agent.turn.started",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "An unrelated Cursor shell completion must not restore Running, saw \(mismatchedCompletionCommands)"
        )

        let sandboxedCompletionStart = state.snapshot().count
        let sandboxedCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"\#(thirdCommand)","output":"","duration":1,"sandbox":true}"#
        )
        XCTAssertFalse(sandboxedCompletion.timedOut, sandboxedCompletion.stderr)
        XCTAssertEqual(sandboxedCompletion.status, 0, sandboxedCompletion.stderr)
        let sandboxedCompletionCommands = Array(state.snapshot().dropFirst(sandboxedCompletionStart))
        XCTAssertFalse(
            sandboxedCompletionCommands.contains {
                isBroadCursorSurfaceClear($0)
            },
            "A sandboxed completion must not consume an unsandboxed pending approval, saw \(sandboxedCompletionCommands)"
        )

        let nonShellFailureStart = state.snapshot().count
        let nonShellFailure = runCursorHook(
            "shell-failed",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"postToolUseFailure","tool_name":"Read","tool_input":{"command":"\#(thirdCommand)","file_path":"README.md"},"error_message":"Read failed","failure_type":"error"}"#
        )
        XCTAssertFalse(nonShellFailure.timedOut, nonShellFailure.stderr)
        XCTAssertEqual(nonShellFailure.status, 0, nonShellFailure.stderr)
        let nonShellFailureCommands = Array(state.snapshot().dropFirst(nonShellFailureStart))
        XCTAssertFalse(
            nonShellFailureCommands.contains {
                isTargetedCursorSurfaceClear($0)
            },
            "A non-Shell failure must not resolve a pending Cursor shell approval, saw \(nonShellFailureCommands)"
        )

        let ordinaryShellFailureStart = state.snapshot().count
        let ordinaryShellFailure = runCursorHook(
            "shell-failed",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"postToolUseFailure","tool_name":"Shell","tool_input":{"command":"\#(thirdCommand)","cwd":"\#(root.path)"},"error_message":"Command exited 1","failure_type":"error"}"#
        )
        XCTAssertFalse(ordinaryShellFailure.timedOut, ordinaryShellFailure.stderr)
        XCTAssertEqual(ordinaryShellFailure.status, 0, ordinaryShellFailure.stderr)
        let ordinaryShellFailureCommands = Array(state.snapshot().dropFirst(ordinaryShellFailureStart))
        XCTAssertFalse(
            ordinaryShellFailureCommands.contains {
                isTargetedCursorSurfaceClear($0)
            },
            "An ordinary Shell failure must not consume a pending approval, saw \(ordinaryShellFailureCommands)"
        )

        let failureStart = state.snapshot().count
        let failure = runCursorHook(
            "shell-failed",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"postToolUseFailure","tool_name":"Shell","tool_input":{"command":"\#(thirdCommand)","cwd":"\#(root.path)"},"error_message":"User rejected","failure_type":"permission_denied","is_interrupt":true}"#
        )
        XCTAssertFalse(failure.timedOut, failure.stderr)
        XCTAssertEqual(failure.status, 0, failure.stderr)
        XCTAssertEqual(failure.stdout, "{}\n")
        let failureCommands = Array(state.snapshot().dropFirst(failureStart))
        let failureFeedEvents = failureCommands.compactMap { command -> [String: Any]? in
            guard let request = jsonObject(command),
                  request["method"] as? String == "feed.push",
                  let params = request["params"] as? [String: Any] else {
                return nil
            }
            return params["event"] as? [String: Any]
        }
        XCTAssertTrue(
            failureFeedEvents.contains { ($0["is_error"] as? Bool) == true },
            "Cursor shell failures must mark feed events as errors, saw \(failureFeedEvents)"
        )
        XCTAssertTrue(
            failureCommands.contains {
                isTargetedCursorSurfaceClear($0)
            },
            "Cursor's failure hook must clear a denied approval, saw \(failureCommands)"
        )
        XCTAssertTrue(
            AgentJournalAppendCapture.contains(
                failureCommands,
                kind: "agent.turn.started",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "Cursor's failure hook must restore Running after denial, saw \(failureCommands)"
        )

        let duplicateCommand = "echo duplicate"
        for _ in 0..<2 {
            let duplicateApproval = runCursorHook(
                "shell-exec",
                input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(duplicateCommand)","tool_use_id":"duplicate-id","sandbox":false}"#
            )
            XCTAssertFalse(duplicateApproval.timedOut, duplicateApproval.stderr)
            XCTAssertEqual(duplicateApproval.status, 0, duplicateApproval.stderr)
            XCTAssertEqual(duplicateApproval.stdout, #"{"permission":"ask"}"# + "\n")
        }
        let duplicateCompletionStart = state.snapshot().count
        let duplicateCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"\#(duplicateCommand)","tool_use_id":"duplicate-id","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(duplicateCompletion.timedOut, duplicateCompletion.stderr)
        XCTAssertEqual(duplicateCompletion.status, 0, duplicateCompletion.stderr)
        let duplicateCompletionCommands = Array(state.snapshot().dropFirst(duplicateCompletionStart))
        XCTAssertTrue(
            duplicateCompletionCommands.contains {
                isTargetedCursorSurfaceClear($0)
            },
            "A retried Cursor shell hook must not leave a duplicate approval pending, saw \(duplicateCompletionCommands)"
        )
        XCTAssertFalse(
            duplicateCompletionCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Cursor|Permission|Approval needed")
            },
            "A retried Cursor shell hook must resolve as one approval, saw \(duplicateCompletionCommands)"
        )

        var quotedApprovalKeys: [String] = []
        let quotedSpacingCommands = ["printf 'a  b'", "printf 'a b'"]
        for quotedCommand in quotedSpacingCommands {
            let quotedApproval = runCursorHook(
                "shell-exec",
                input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(quotedCommand)","sandbox":false}"#
            )
            XCTAssertFalse(quotedApproval.timedOut, quotedApproval.stderr)
            XCTAssertEqual(quotedApproval.status, 0, quotedApproval.stderr)
            XCTAssertEqual(quotedApproval.stdout, #"{"permission":"ask"}"# + "\n")
            let newKey = try XCTUnwrap(try pendingApprovalKeys().first { !quotedApprovalKeys.contains($0) })
            quotedApprovalKeys.append(newKey)
        }
        XCTAssertEqual(quotedApprovalKeys.count, 2)
        XCTAssertEqual(Set(try pendingApprovalKeys()), Set(quotedApprovalKeys))
        let firstQuotedCompletionStart = state.snapshot().count
        let firstQuotedCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"printf 'a  b'","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(firstQuotedCompletion.timedOut, firstQuotedCompletion.stderr)
        XCTAssertEqual(firstQuotedCompletion.status, 0, firstQuotedCompletion.stderr)
        let firstQuotedCompletionCommands = Array(state.snapshot().dropFirst(firstQuotedCompletionStart))
        XCTAssertEqual(clearedKeys(firstQuotedCompletionCommands), [quotedApprovalKeys[0]])
        XCTAssertEqual(try pendingApprovalKeys(), [quotedApprovalKeys[1]],
            "Quoted whitespace must remain part of Cursor command identity")
        let quotedCandidates = firstQuotedCompletionCommands.compactMap(AgentHookTestNotificationPipeline.candidatePresentation)
        XCTAssertEqual(quotedCandidates.count, 1)
        XCTAssertTrue(quotedCandidates.first?.contains(";k=\(quotedApprovalKeys[1])") == true)
        XCTAssertFalse(firstQuotedCompletionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "The second quoted command already has an admitted notification")
        let secondQuotedCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"printf 'a b'","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(secondQuotedCompletion.timedOut, secondQuotedCompletion.stderr)
        XCTAssertEqual(secondQuotedCompletion.status, 0, secondQuotedCompletion.stderr)

        let reusedCommand = "echo reused-after-turn"
        let firstReusedApproval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(reusedCommand)","sandbox":false}"#
        )
        XCTAssertFalse(firstReusedApproval.timedOut, firstReusedApproval.stderr)
        XCTAssertEqual(firstReusedApproval.status, 0, firstReusedApproval.stderr)
        let previousTurnStop = runCursorHook(
            "stop",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"stop","reason":"cancelled"}"#
        )
        XCTAssertFalse(previousTurnStop.timedOut, previousTurnStop.stderr)
        XCTAssertEqual(previousTurnStop.status, 0, previousTurnStop.stderr)
        XCTAssertEqual(try pendingApprovalKeys(), [])
        let turnBoundary = runCursorHook(
            "prompt-submit",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeSubmitPrompt"}"#
        )
        XCTAssertFalse(turnBoundary.timedOut, turnBoundary.stderr)
        XCTAssertEqual(turnBoundary.status, 0, turnBoundary.stderr)
        let reusedApproval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(reusedCommand)","sandbox":false}"#
        )
        XCTAssertFalse(reusedApproval.timedOut, reusedApproval.stderr)
        XCTAssertEqual(reusedApproval.status, 0, reusedApproval.stderr)
        let delayedReusedCompletionStart = state.snapshot().count
        let delayedReusedCompletion = runCursorHook(
            "shell-done",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"afterShellExecution","command":"\#(reusedCommand)","output":"","duration":1,"sandbox":false}"#
        )
        XCTAssertFalse(delayedReusedCompletion.timedOut, delayedReusedCompletion.stderr)
        XCTAssertEqual(delayedReusedCompletion.status, 0, delayedReusedCompletion.stderr)
        let delayedReusedCompletionCommands = Array(state.snapshot().dropFirst(delayedReusedCompletionStart))
        XCTAssertFalse(
            delayedReusedCompletionCommands.contains {
                isBroadCursorSurfaceClear($0)
            },
            "A command-only completion after a turn reuse must fail closed, saw \(delayedReusedCompletionCommands)"
        )

        let cancelledCommand = "rm -rf cancelled-output"
        let cancelledApproval = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"\#(cancelledCommand)","sandbox":false}"#
        )
        XCTAssertFalse(cancelledApproval.timedOut, cancelledApproval.stderr)
        XCTAssertEqual(cancelledApproval.status, 0, cancelledApproval.stderr)
        let pendingStopKeys = try pendingApprovalKeys()
        XCTAssertEqual(pendingStopKeys.count, 2)
        let stopStart = state.snapshot().count
        let stop = runCursorHook(
            "stop",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"stop","reason":"cancelled"}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)
        let stopCommands = Array(state.snapshot().dropFirst(stopStart))
        XCTAssertEqual(Set(clearedKeys(stopCommands)), Set(pendingStopKeys),
            "Cursor stop/cancellation must clear both pending request identities, saw \(stopCommands)")
        XCTAssertTrue((try pendingApprovalKeys()).isEmpty && !stopCommands.contains { $0.contains("set_status cursor") && $0.contains("Needs input") })

        let unrestrictedConfig: [String: Any] = [
            "version": 1,
            "approvalMode": "unrestricted",
        ]
        try JSONSerialization.data(
            withJSONObject: unrestrictedConfig,
            options: [.sortedKeys]
        ).write(to: cursorConfigURL, options: .atomic)
        let unrestrictedStart = state.snapshot().count
        let unrestricted = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"rm -rf unrestricted-output","sandbox":false}"#
        )
        XCTAssertFalse(unrestricted.timedOut, unrestricted.stderr)
        XCTAssertEqual(unrestricted.status, 0, unrestricted.stderr)
        XCTAssertEqual(unrestricted.stdout, "{}\n")
        let unrestrictedCommands = Array(state.snapshot().dropFirst(unrestrictedStart))
        XCTAssertFalse(
            unrestrictedCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Run Everything must not be converted into a forced cmux approval, saw \(unrestrictedCommands)"
        )

        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let projectConfigURL = cursorConfigDirectory.appendingPathComponent(
            "cli.json",
            isDirectory: false
        )
        let projectAllowlistConfig: [String: Any] = [
            "approvalMode": "allowlist",
            "permissions": ["allow": ["Shell(git)"]],
        ]
        try JSONSerialization.data(
            withJSONObject: projectAllowlistConfig,
            options: [.sortedKeys]
        ).write(to: projectConfigURL, options: .atomic)
        let projectAllowlistStart = state.snapshot().count
        let projectAllowlisted = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"git status --short","sandbox":false}"#
        )
        XCTAssertFalse(projectAllowlisted.timedOut, projectAllowlisted.stderr)
        XCTAssertEqual(projectAllowlisted.status, 0, projectAllowlisted.stderr)
        XCTAssertEqual(projectAllowlisted.stdout, "{}\n")
        let projectAllowlistCommands = Array(state.snapshot().dropFirst(projectAllowlistStart))
        XCTAssertFalse(
            projectAllowlistCommands.contains { $0.hasPrefix("notify_target_async ") },
            "A project Shell(git) allowlist must suppress the forced approval fallback, saw \(projectAllowlistCommands)"
        )

        let malformedStart = state.snapshot().count
        let malformed = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","sandbox":false}"#
        )
        XCTAssertFalse(malformed.timedOut, malformed.stderr)
        XCTAssertEqual(malformed.status, 0, malformed.stderr)
        XCTAssertEqual(malformed.stdout, "{}\n")
        let malformedCommands = Array(state.snapshot().dropFirst(malformedStart))
        XCTAssertFalse(
            malformedCommands.contains { $0.hasPrefix("notify_target_async ") },
            "An incomplete Cursor shell payload must remain telemetry-only, saw \(malformedCommands)"
        )

        let sandboxedCommandStart = state.snapshot().count
        let sandboxed = runCursorHook(
            "shell-exec",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"beforeShellExecution","command":"rm -rf sandboxed-output","sandbox":true}"#
        )
        XCTAssertFalse(sandboxed.timedOut, sandboxed.stderr)
        XCTAssertEqual(sandboxed.status, 0, sandboxed.stderr)
        XCTAssertEqual(sandboxed.stdout, "{}\n")

        let sandboxedCommands = Array(state.snapshot().dropFirst(sandboxedCommandStart))
        XCTAssertFalse(
            sandboxedCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Sandboxed Cursor shell starts must not generate approval notifications, saw \(sandboxedCommands)"
        )
        XCTAssertFalse(
            AgentJournalAppendCapture.contains(
                sandboxedCommands,
                kind: "agent.approval.requested",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "Sandboxed Cursor shell starts must remain non-actionable, saw \(sandboxedCommands)"
        )
        XCTAssertFalse(
            AgentJournalAppendCapture.contains(
                sandboxedCommands,
                kind: "agent.turn.started",
                agentKey: "cursor",
                sessionId: sessionId
            ),
            "Sandboxed Cursor shell starts must not enter the visible turn lifecycle, saw \(sandboxedCommands)"
        )
    }

    func testCursorHookInstallIsIdempotentAndPreservesUserEntries() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-cursor-hook-install-\(UUID().uuidString)", isDirectory: true)
        let cursorDirectory = root.appendingPathComponent(".cursor", isDirectory: true)
        let hookURL = cursorDirectory.appendingPathComponent("hooks.json", isDirectory: false)
        try FileManager.default.createDirectory(at: cursorDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userBeforeCommand = "/usr/local/bin/user-before-shell-hook"
        let userAfterCommand = "/usr/local/bin/user-after-shell-hook"
        let userCustomCommand = "/usr/local/bin/user-custom-hook"
        let existing: [String: Any] = [
            "version": 1,
            "userSetting": "preserve-me",
            "hooks": [
                "beforeShellExecution": [
                    ["command": userBeforeCommand],
                    ["command": "cmux hooks feed --source cursor --event beforeShellExecution"],
                ],
                "afterShellExecution": [
                    ["command": userAfterCommand],
                ],
                "userCustomEvent": [
                    ["command": userCustomCommand],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys])
            .write(to: hookURL, options: .atomic)

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        for _ in 0..<2 {
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "cursor", "install", "--yes"],
                environment: environment,
                timeout: 5
            )
            XCTAssertFalse(result.timedOut, result.stderr)
            XCTAssertEqual(result.status, 0, result.stderr)
        }

        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any]
        )
        XCTAssertEqual(json["userSetting"] as? String, "preserve-me")
        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let beforeEntries = try XCTUnwrap(hooks["beforeShellExecution"] as? [[String: Any]])
        let beforeCommands = beforeEntries.compactMap { $0["command"] as? String }
        XCTAssertEqual(beforeCommands.filter { $0 == userBeforeCommand }.count, 1)
        XCTAssertEqual(
            beforeCommands.filter { $0.contains("hooks cursor shell-exec") }.count,
            1,
            "Expected one cmux Cursor approval hook after repeated setup, saw \(beforeCommands)"
        )
        XCTAssertFalse(
            beforeCommands.contains { $0.contains("hooks enqueue cursor shell-exec") },
            "Cursor approval must remain on the synchronous hook path, saw \(beforeCommands)"
        )
        XCTAssertFalse(
            beforeCommands.contains { $0.contains("hooks feed --source cursor") },
            "Expected setup to replace the stale Cursor Feed bridge, saw \(beforeCommands)"
        )

        let afterEntries = try XCTUnwrap(hooks["afterShellExecution"] as? [[String: Any]])
        let afterCommands = afterEntries.compactMap { $0["command"] as? String }
        XCTAssertEqual(afterCommands.filter { $0 == userAfterCommand }.count, 1)
        XCTAssertEqual(afterCommands.filter { $0.contains("hooks enqueue cursor shell-done") }.count, 1)

        let failureEntries = try XCTUnwrap(hooks["postToolUseFailure"] as? [[String: Any]])
        let failureCommands = failureEntries.compactMap { $0["command"] as? String }
        XCTAssertEqual(failureCommands.filter { $0.contains("hooks enqueue cursor shell-failed") }.count, 1)
        XCTAssertEqual(failureEntries.first?["matcher"] as? String, "Shell")

        let customEntries = try XCTUnwrap(hooks["userCustomEvent"] as? [[String: Any]])
        XCTAssertEqual(customEntries.compactMap { $0["command"] as? String }, [userCustomCommand])
    }

    func testCodexHookTrustKeysUseTheDefaultCodexHomeVerbatim() throws {
        // Codex canonicalizes an explicit CODEX_HOME for its hook trust keys
        // but uses $HOME/.codex verbatim. Keying by the resolved path leaves
        // every cmux hook untrusted when the home is reached through a symlink.
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-hook-trust-\(UUID().uuidString)", isDirectory: true)
        let realHome = root.appendingPathComponent("real-home", isDirectory: true)
        let linkedHome = root.appendingPathComponent("linked-home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: realHome.appendingPathComponent(".codex", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: linkedHome, withDestinationURL: realHome)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "install", "--yes"],
            environment: [
                "HOME": linkedHome.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 10
        )
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let config = try String(
            contentsOf: realHome.appendingPathComponent(".codex/config.toml"),
            encoding: .utf8
        )
        let codexKeyPrefix = "[hooks.state.\"\(linkedHome.path)/.codex/hooks.json:stop:"
        XCTAssertTrue(config.contains(codexKeyPrefix), config)
        XCTAssertFalse(config.contains(realHome.resolvingSymlinksInPath().path + "/.codex/hooks.json"), config)
    }

    func testHermesAgentSessionEndIsTurnBoundaryButFinalizeTearsDown() throws {
        // Hermes fires the `on_session_end` plugin hook once per conversation turn
        // (end of every run_conversation()), not at the true session boundary, and a
        // separate `on_session_finalize` hook once at genuine teardown. cmux maps the
        // per-turn event to the `session-end` subcommand and the teardown event to the
        // `session-finalize` subcommand. The per-turn hook must route through the
        // non-destructive turn-boundary path (recordPromptStop) and must NOT consume
        // the session or clear the surface resume binding — otherwise the restore
        // record is destroyed after the first turn and nothing survives a
        // quit/relaunch. The finalize hook must perform the destructive cleanup.
        // See https://github.com/manaflow-ai/cmux/issues/5000.
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("hermes-session-end")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-hermes-session-end-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "hermes-session-end-123"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runHermesHook(
            _ subcommand: String,
            input: String,
            barrierFails: Bool = false
        ) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.surfaceListResponse(id: id, surfaceId: surfaceId)
                case "feed.push":
                    return self.v2Response(id: id, ok: true, result: [:])
                case "agent.hook.barrier":
                    return barrierFails
                        ? self.v2Response(
                            id: id,
                            ok: false,
                            error: ["code": "timeout", "message": "queued hook delivery timed out"]
                        )
                        : self.v2Response(id: id, ok: true, result: [:])
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "hermes-agent", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        func storedHermesSessionIfPresent() throws -> [String: Any]? {
            let storeURL = root.appendingPathComponent("hermes-agent-hook-sessions.json", isDirectory: false)
            guard let data = try? Data(contentsOf: storeURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sessions = json["sessions"] as? [String: Any]
            else {
                return nil
            }
            return sessions[sessionId] as? [String: Any]
        }

        let start = runHermesHook(
            "session-start",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"on_session_start"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)

        // Finish a turn so a restorable record exists for the session.
        let stop = runHermesHook(
            "agent-response",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"post_llm_call","extra":{"user_message":"do the thing","assistant_response":"done","model":"gpt-4","platform":"cli"}}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)

        XCTAssertNotNil(
            try storedHermesSessionIfPresent(),
            "Expected a Hermes session record to exist before the per-turn session-end hook fires"
        )

        // The per-turn on_session_end hook. Hermes is a restorable agent, so this is a
        // turn boundary, not a true session teardown.
        let sessionEndCommandStart = state.commands.count
        let sessionEnd = runHermesHook(
            "session-end",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"on_session_end"}"#
        )
        XCTAssertFalse(sessionEnd.timedOut, sessionEnd.stderr)
        XCTAssertEqual(sessionEnd.status, 0, sessionEnd.stderr)
        XCTAssertEqual(sessionEnd.stdout, "{}\n")

        let sessionEndCommands = Array(state.commands.dropFirst(sessionEndCommandStart))
        XCTAssertTrue(
            sessionEndCommands.contains { $0.contains("feed.push") },
            "Expected Hermes session-end to emit feed telemetry, saw \(sessionEndCommands)"
        )
        XCTAssertFalse(
            sessionEndCommands.contains { $0.hasPrefix("clear_agent_pid hermes-agent.") },
            "Hermes on_session_end fires per turn and must not clear saved routing, saw \(sessionEndCommands)"
        )
        XCTAssertFalse(
            sessionEndCommands.contains { $0.contains("surface.resume.clear") },
            "Hermes on_session_end fires per turn and must not clear the surface resume binding, saw \(sessionEndCommands)"
        )
        XCTAssertNotNil(
            try storedHermesSessionIfPresent(),
            "Hermes on_session_end fires per turn and must not consume the restore record, saw it removed from the store"
        )

        // The genuine teardown hook (on_session_finalize) routes to the dedicated
        // session-finalize subcommand and must perform the destructive cleanup the
        // per-turn path suppresses: consume the record, clear the resume binding, and
        // clear the agent PID routing.
        let finalizeCommandStart = state.commands.count
        let finalize = runHermesHook(
            "session-finalize",
            input: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"on_session_finalize"}"#,
            barrierFails: true
        )
        XCTAssertFalse(finalize.timedOut, finalize.stderr)
        XCTAssertEqual(finalize.status, 0, finalize.stderr)
        XCTAssertEqual(finalize.stdout, "{}\n")

        let finalizeCommands = Array(state.commands.dropFirst(finalizeCommandStart))
        XCTAssertTrue(
            finalizeCommands.contains { $0.hasPrefix("clear_agent_pid hermes-agent.") },
            "Hermes on_session_finalize is a true teardown and must clear agent PID routing, saw \(finalizeCommands)"
        )
        XCTAssertTrue(
            finalizeCommands.contains { $0.contains("surface.resume.clear") },
            "Hermes on_session_finalize is a true teardown and must clear the surface resume binding, saw \(finalizeCommands)"
        )
        XCTAssertNil(
            try storedHermesSessionIfPresent(),
            "Hermes on_session_finalize is a true teardown and must consume the restore record"
        )
    }

    func testAntigravityHookInstallUsesNativeHooksJSONShape() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-hook-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "agy", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_BUNDLED_CLI_PATH": root.path,
                "CMUX_SOCKET_PATH": makeSocketPath("agy-install"),
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let hookURL = root
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("hooks.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        XCTAssertNil(json["hooks"])

        let cmuxGroup = try XCTUnwrap(json["cmux"] as? [String: Any])
        let allCommands = cmuxGroup.values
            .compactMap { $0 as? [[String: Any]] }
            .flatMap { entries in
                entries.flatMap { entry -> [String] in
                    var commands: [String] = []
                    if let command = entry["command"] as? String {
                        commands.append(command)
                    }
                    if let hooks = entry["hooks"] as? [[String: Any]] {
                        commands += hooks.compactMap { $0["command"] as? String }
                    }
                    return commands
                }
            }
        XCTAssertFalse(allCommands.isEmpty)
        XCTAssertTrue(
            allCommands.allSatisfy { $0.contains("cmux-antigravity-hook-v2") },
            "Expected Antigravity hooks to use the pinned dispatch path, saw \(allCommands)"
        )
        XCTAssertFalse(
            allCommands.contains { $0.contains("'\(root.path)'") || $0.contains("\"\(root.path)\"") },
            "Directory-valued CMUX_BUNDLED_CLI_PATH must not be embedded as a hook executable, saw \(allCommands)"
        )
        XCTAssertFalse(
            allCommands.contains { $0.contains(#"[ -n "$CMUX_SURFACE_ID" ]"#) },
            "Antigravity hooks must still dispatch when agy does not preserve CMUX_SURFACE_ID, saw \(allCommands)"
        )

        XCTAssertNil(
            cmuxGroup["PreToolUse"],
            "Antigravity rejects PreToolUse hook output, so cmux must not install a tool-gating hook"
        )
        XCTAssertNil(
            cmuxGroup["PostToolUse"],
            "Antigravity tool lifecycle hooks must not be installed when they cannot safely fail neutral"
        )

        let stop = try XCTUnwrap(cmuxGroup["Stop"] as? [[String: Any]])
        let stopCommand = try XCTUnwrap(stop.first {
            ($0["command"] as? String)?.contains("hooks enqueue antigravity stop") == true
                && ($0["timeout"] as? Int) == 10
        }?["command"] as? String)
        XCTAssertTrue(
            stopCommand.contains("cmux_hook_status=$?")
                && stopCommand.contains(#"[ "$cmux_hook_status" -ne 0 ]"#)
                && stopCommand.contains("echo '{}'"),
            "Antigravity queued admission must emit a neutral response when cmux is unavailable, saw \(stopCommand)"
        )
        XCTAssertTrue(
            stopCommand.contains("exit 0"),
            "Antigravity queued admission must fail open after recording the dispatch status, saw \(stopCommand)"
        )
        XCTAssertFalse(
            stopCommand.contains("exit $cmux_hook_status"),
            "Antigravity queued admission must not propagate queue-admission failures to the agent, saw \(stopCommand)"
        )
        XCTAssertNotNil(cmuxGroup["SessionStart"])
        XCTAssertNotNil(cmuxGroup["SessionEnd"])
        XCTAssertNotNil(cmuxGroup["turn-completion"])
        XCTAssertNotNil(cmuxGroup["Notification"])
    }

    /// `agy` preserves the launch environment, so a hook must report to the cmux
    /// build that owns the terminal it runs in. Without this, `cmux hooks setup`
    /// from any other build (nightly, a tagged dev build) silently redirects every
    /// Antigravity session to that build's socket and restore never sees the
    /// session. https://github.com/manaflow-ai/cmux/issues/5473
    func testAntigravityHookInstallPrefersLaunchingTerminalSocket() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-hook-ambient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pinnedSocketPath = root.appendingPathComponent("cmux-pinned.sock").path

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "agy", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_BUNDLED_CLI_PATH": cliPath,
                "CMUX_SOCKET_PATH": pinnedSocketPath,
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let hookURL = root
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("hooks.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        let cmuxGroup = try XCTUnwrap(json["cmux"] as? [String: Any])
        let commands = cmuxGroup.values
            .compactMap { $0 as? [[String: Any]] }
            .flatMap { entries in entries.compactMap { $0["command"] as? String } }
        XCTAssertFalse(commands.isEmpty)

        let ambientInvocation = #""${cmux_hook_ambient_cli:-}" --socket "${cmux_hook_ambient_socket:-}" hooks enqueue antigravity"#
        let pinnedInvocation = "--socket '\(pinnedSocketPath)' hooks enqueue antigravity"
        for command in commands {
            let ambientRange = command.range(of: ambientInvocation)
            let pinnedRange = command.range(of: pinnedInvocation)
            XCTAssertNotNil(
                ambientRange,
                "Antigravity hooks must dispatch through the launching terminal's cmux first, saw \(command)"
            )
            XCTAssertNotNil(
                pinnedRange,
                "Antigravity hooks must keep the pinned install as a fallback, saw \(command)"
            )
            if let ambientRange, let pinnedRange {
                XCTAssertLessThan(
                    ambientRange.lowerBound,
                    pinnedRange.lowerBound,
                    "The terminal's own socket must win over the pinned socket, saw \(command)"
                )
            }
            XCTAssertTrue(
                command.contains(#"[ -S "${cmux_hook_ambient_socket:-}" ]"#),
                "Ambient dispatch must require a live socket so an exited app falls back to the pinned build, saw \(command)"
            )
            XCTAssertTrue(
                command.contains(#"[ -f "${cmux_hook_ambient_cli:-}" ]"#),
                "Ambient dispatch must require a bundled CLI file, not a directory, saw \(command)"
            )
        }
    }

    /// A socket node can outlive the app that owned it. When the ambient
    /// invocation fails, the hook must fall through to the pinned build instead
    /// of dropping the event and the session record with it.
    func testAntigravityHookFallsBackToPinnedBuildWhenAmbientDispatchFails() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-fb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let callLogPath = root.appendingPathComponent("calls.log").path

        func writeFakeCLI(_ name: String, exitCode: Int32) throws -> String {
            let path = root.appendingPathComponent(name).path
            let script = "#!/bin/sh\nprintf '%s %s\\n' '\(name)' \"$*\" >> '\(callLogPath)'\necho '{}'\nexit \(exitCode)\n"
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        let pinnedCLI = try writeFakeCLI("pinned-cmux", exitCode: 0)
        let ambientCLI = try writeFakeCLI("ambient-cmux", exitCode: 7)
        let pinnedSocketPath = root.appendingPathComponent("pinned.sock").path

        let install = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "agy", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_BUNDLED_CLI_PATH": pinnedCLI,
                "CMUX_SOCKET_PATH": pinnedSocketPath,
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )
        XCTAssertFalse(install.timedOut, install.stderr)
        XCTAssertEqual(install.status, 0, install.stderr)

        let hookURL = root
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("hooks.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        let cmuxGroup = try XCTUnwrap(json["cmux"] as? [String: Any])
        let sessionStart = try XCTUnwrap(cmuxGroup["SessionStart"] as? [[String: Any]])
        let command = try XCTUnwrap(sessionStart.first?["command"] as? String)

        // A socket node that was bound once and is no longer served.
        let staleSocketPath = root.appendingPathComponent("stale.sock").path
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(staleSocketPath.utf8CString)
        XCTAssertLessThan(pathBytes.count, MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = UInt8(bitPattern: byte)
            }
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        XCTAssertEqual(bindResult, 0, String(cString: strerror(bindErrno)))
        close(socketFD)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleSocketPath))

        let run = runProcess(
            executablePath: "/bin/sh",
            arguments: ["-c", command],
            environment: [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_BUNDLED_CLI_PATH": ambientCLI,
                "CMUX_SOCKET_PATH": staleSocketPath,
            ],
            timeout: 10
        )
        XCTAssertFalse(run.timedOut, run.stderr)
        XCTAssertEqual(run.status, 0, run.stderr)

        let calls = try String(contentsOfFile: callLogPath, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(calls.count, 2, "expected the ambient attempt and then the pinned fallback, saw \(calls)")
        XCTAssertEqual(
            calls.first,
            "ambient-cmux --socket \(staleSocketPath) hooks enqueue antigravity session-start"
        )
        XCTAssertEqual(
            calls.last,
            "pinned-cmux --socket \(pinnedSocketPath) hooks enqueue antigravity session-start"
        )
    }

    func testKiroHookInstallUsesAgentConfigShapeAndPreservesDenyExit() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-kiro-hook-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "kiro", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "KIRO_HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(
            result.stdout.contains("kiro-cli chat --agent cmux"),
            "Expected Kiro install to print the --agent cmux activation hint, saw: \(result.stdout)"
        )

        let hookURL = root
            .appendingPathComponent("agents", isDirectory: true)
            .appendingPathComponent("cmux.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        XCTAssertEqual(json["name"] as? String, "cmux")
        XCTAssertNil(json["version"], "Kiro agent configs should not receive Cursor's hooks version field")
        XCTAssertEqual(
            json["tools"] as? [String], ["*"],
            "Kiro cmux agent must grant the full tool set so `--agent cmux` can run tools and fire preToolUse hooks"
        )

        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let preToolUse = try XCTUnwrap(hooks["preToolUse"] as? [[String: Any]])
        XCTAssertTrue(
            preToolUse.contains {
                ($0["command"] as? String)?.contains("hooks feed --source kiro --event preToolUse") == true
                    && ($0["timeout_ms"] as? Int) == 120_000
                    && (($0["command"] as? String)?.contains("|| echo '{}'") == false)
                    && (($0["command"] as? String)?.contains("status=$?") == true)
                    && (($0["command"] as? String)?.contains("exit 2") == true)
            },
            "Expected Kiro preToolUse feed hook to preserve cmux's exit status for deny decisions, saw \(preToolUse)"
        )
        XCTAssertNotNil(hooks["agentSpawn"])
        XCTAssertNotNil(hooks["userPromptSubmit"])
        XCTAssertNotNil(hooks["postToolUse"])
        XCTAssertNotNil(hooks["stop"])
    }

    func testKiroFeedDenyUsesPreToolUseExitCodeTwo() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("kiro-feed-deny")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-kiro-feed-deny-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "33333333-3333-3333-3333-333333333333"
        let surfaceId = "44444444-4444-4444-4444-444444444444"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return self.malformedRequestResponse(raw: line)
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "agent.resolve_delivery_target":
                return self.v2Response(id: id, ok: true, result: [
                    "source": "surface",
                    "workspace_id": workspaceId,
                    "surface_id": surfaceId,
                ])
            case "agent.hook.barrier":
                return self.v2Response(id: id, ok: true, result: [:])
            case "feed.push":
                return self.v2Response(
                    id: id,
                    ok: true,
                    result: [
                        "status": "resolved",
                        "decision": [
                            "kind": "permission",
                            "mode": "deny",
                        ],
                    ]
                )
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unexpected_method", "message": method])
            }
        }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "feed", "--source", "kiro", "--event", "preToolUse"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "PWD": root.path,
                "CMUX_SOCKET_PATH": socketPath,
                "CMUX_WORKSPACE_ID": workspaceId,
                "CMUX_SURFACE_ID": surfaceId,
                "CMUX_KIRO_PID": "525252",
                "CMUX_KIRO_NOTIFICATION_LEVEL": "standard",
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            standardInput: #"{"hook_event_name":"preToolUse","session_id":"kiro-session-123","cwd":"\#(root.path)","tool_name":"fs_write","tool_input":{"operations":[{"mode":"Line","path":"\#(root.appendingPathComponent("README.md").path)"}]}}"#,
            timeout: 5
        )
        wait(for: [serverHandled], timeout: 5)

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 2, result.stderr)
        XCTAssertTrue(result.stderr.contains("User denied permission via cmux Feed."), result.stderr)
        XCTAssertTrue(
            waitForConditionBlocking(timeout: 5) {
                state.commands.contains { self.jsonObject($0)?["method"] as? String == "feed.push" }
            },
            state.commands.joined(separator: "\n")
        )

        let feedEvents = state.commands.compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "feed.push",
                  let params = payload["params"] as? [String: Any],
                  let event = params["event"] as? [String: Any] else {
                return nil
            }
            return event
        }
        XCTAssertEqual(feedEvents.count, 1, "Expected one Kiro Feed event, saw \(state.commands)")
        XCTAssertEqual(feedEvents.first?["hook_event_name"] as? String, "PermissionRequest")
        XCTAssertEqual(feedEvents.first?["_source"] as? String, "kiro")
        XCTAssertEqual(feedEvents.first?["_ppid"] as? Int, 525252)
    }

    /// At the default `standard` notification level, Kiro read-only tool
    /// events (`fs_read`) are suppressed (no Feed telemetry) while mutating
    /// tools (`fs_write`) still emit. Guards that suppression keys off the
    /// classified wire name (`PostToolUse`) rather than the raw camelCase hook
    /// event — i.e. the suppression actually triggers for real Kiro events.
    func testKiroStandardLevelSuppressesReadOnlyToolFeedEvents() throws {
        // A suppressed hook returns `{}` without ever opening the cmux socket,
        // so the negative case is settled by the listener's empty accept queue
        // once the hook process has exited — never by waiting out a timeout.
        func runKiroPostToolUseHook(
            forTool tool: String,
            servesSocket: Bool
        ) throws -> (feedPushCount: Int, openedSocket: Bool) {
            let cliPath = try bundledCLIPath()
            let socketPath = makeSocketPath("kiro-suppress")
            let listenerFD = try bindUnixSocket(at: socketPath)
            let state = MockSocketServerState()
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cmux-kiro-suppress-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer {
                Darwin.close(listenerFD)
                unlink(socketPath)
                try? FileManager.default.removeItem(at: root)
            }
            var serverHandled: XCTestExpectation?
            if servesSocket {
                serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                    guard let payload = self.jsonObject(line), let id = payload["id"] as? String else {
                        return self.malformedRequestResponse(raw: line)
                    }
                    return self.v2Response(id: id, ok: true, result: ["status": "acknowledged"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "feed", "--source", "kiro", "--event", "postToolUse"],
                environment: [
                    "HOME": root.path,
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "PWD": root.path,
                    "CMUX_SOCKET_PATH": socketPath,
                    "CMUX_WORKSPACE_ID": "33333333-3333-3333-3333-333333333333",
                    "CMUX_SURFACE_ID": "44444444-4444-4444-4444-444444444444",
                    "CMUX_KIRO_PID": "525252",
                    "CMUX_KIRO_NOTIFICATION_LEVEL": "standard",
                    "CMUX_CLI_SENTRY_DISABLED": "1",
                ],
                standardInput: #"{"hook_event_name":"postToolUse","session_id":"kiro-suppress","cwd":"\#(root.path)","tool_name":"\#(tool)"}"#,
                timeout: 5
            )
            XCTAssertFalse(result.timedOut, "\(tool): \(result.stderr)")
            XCTAssertEqual(result.status, 0, "\(tool): \(result.stderr)")
            XCTAssertEqual(result.stdout, "{}\n", "\(tool) stdout")
            // A non-suppressed event sends one feed.push, so wait on the server
            // recording it. The suppressed run serves no connection at all: the
            // exited hook either left a connection queued on the listener or
            // never dialed it, and poll answers that immediately.
            if let serverHandled {
                wait(for: [serverHandled], timeout: 10)
            }
            var listener = pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0)
            let queuedConnection = Darwin.poll(&listener, 1, 0) > 0
            return (
                state.commands.filter { $0.contains("feed.push") }.count,
                queuedConnection || !state.commands.isEmpty
            )
        }

        let suppressed = try runKiroPostToolUseHook(forTool: "fs_read", servesSocket: false)
        XCTAssertFalse(suppressed.openedSocket,
                       "read-only kiro tool at standard level must be suppressed before it dials cmux")
        XCTAssertEqual(suppressed.feedPushCount, 0,
                       "read-only kiro tool at standard level must be suppressed")
        let reported = try runKiroPostToolUseHook(forTool: "fs_write", servesSocket: true)
        XCTAssertGreaterThan(reported.feedPushCount, 0,
                             "mutating kiro tool at standard level must still emit telemetry")
    }

    func testLowercaseGenericFeedToolsStayTelemetryOutsideKiro() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("generic-lowercase-feed-tool")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-generic-lowercase-feed-tool-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "33333333-3333-3333-3333-333333333333"
        let surfaceId = "44444444-4444-4444-4444-444444444444"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return self.malformedRequestResponse(raw: line)
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            XCTAssertEqual(method, "feed.push")
            return self.v2Response(id: id, ok: true, result: ["status": "acknowledged"])
        }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "feed", "--source", "gemini", "--event", "PreToolUse"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "PWD": root.path,
                "CMUX_SOCKET_PATH": socketPath,
                "CMUX_WORKSPACE_ID": workspaceId,
                "CMUX_SURFACE_ID": surfaceId,
                "CMUX_GEMINI_PID": "626262",
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            standardInput: #"{"hook_event_name":"PreToolUse","session_id":"gemini-session-123","cwd":"\#(root.path)","tool_name":"write","tool_input":{"path":"\#(root.appendingPathComponent("README.md").path)"}}"#,
            timeout: 5
        )
        wait(for: [serverHandled], timeout: 5)

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout, "{}\n")

        let feedPushes = state.commands.compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "feed.push",
                  let params = payload["params"] as? [String: Any] else {
                return nil
            }
            return params
        }
        XCTAssertEqual(feedPushes.count, 1, "Expected one generic Feed event, saw \(state.commands)")
        let event = try XCTUnwrap(feedPushes.first?["event"] as? [String: Any])
        let waitTimeout = try XCTUnwrap(feedPushes.first?["wait_timeout_seconds"] as? NSNumber)
        XCTAssertEqual(event["hook_event_name"] as? String, "PreToolUse")
        XCTAssertEqual(event["_source"] as? String, "gemini")
        XCTAssertEqual(event["tool_name"] as? String, "write")
        XCTAssertEqual(event["_ppid"] as? Int, 626262)
        XCTAssertEqual(waitTimeout.doubleValue, 0)
    }

    func testAntigravityFeedHookMissingSessionIdUsesStableFallback() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("antigravity-feed-stable-session")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-antigravity-feed-stable-session-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "33333333-3333-3333-3333-333333333333"
        let surfaceId = "44444444-4444-4444-4444-444444444444"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_ANTIGRAVITY_PID": "424242",
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runFeedHook(input: String) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return self.malformedRequestResponse(raw: line)
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                XCTAssertEqual(method, "feed.push")
                return self.v2Response(id: id, ok: true, result: ["status": "acknowledged"])
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "feed", "--source", "antigravity", "--event", "PreToolUse"],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let input = #"{"hook_event_name":"PreToolUse","workspacePaths":["\#(root.path)"],"notification":{"transcript_path":"\#(root.appendingPathComponent("transcript-a.jsonl").path)"},"toolCall":{"name":"read_file","args":{"path":"README.md"}}}"#
        let first = runFeedHook(input: input)
        XCTAssertFalse(first.timedOut, first.stderr)
        XCTAssertEqual(first.status, 0, first.stderr)
        XCTAssertEqual(first.stdout, "{}\n")

        let second = runFeedHook(input: input)
        XCTAssertFalse(second.timedOut, second.stderr)
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertEqual(second.stdout, "{}\n")

        let differentTranscriptInput = #"{"hook_event_name":"PreToolUse","workspacePaths":["\#(root.path)"],"notification":{"transcript_path":"\#(root.appendingPathComponent("transcript-b.jsonl").path)"},"toolCall":{"name":"read_file","args":{"path":"README.md"}}}"#
        let third = runFeedHook(input: differentTranscriptInput)
        XCTAssertFalse(third.timedOut, third.stderr)
        XCTAssertEqual(third.status, 0, third.stderr)
        XCTAssertEqual(third.stdout, "{}\n")

        let events = state.commands.compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "feed.push",
                  let params = payload["params"] as? [String: Any],
                  let event = params["event"] as? [String: Any] else {
                return nil
            }
            return event
        }
        let sessionIds = events.compactMap { $0["session_id"] as? String }
        XCTAssertEqual(sessionIds.count, 3, "Expected three feed events, saw \(state.commands)")
        XCTAssertEqual(sessionIds[0], sessionIds[1])
        XCTAssertNotEqual(sessionIds[1], sessionIds[2])
        let workstream = try XCTUnwrap(FeedWorkstreamIdentifier(rawValue: sessionIds[0]))
        XCTAssertEqual(workstream.agentID, "antigravity")
        XCTAssertTrue(workstream.sessionID.hasPrefix("fallback-"),
            "Expected deterministic Antigravity fallback identity in the versioned workstream, saw \(sessionIds[0])")
        XCTAssertEqual(events.compactMap { $0["_ppid"] as? Int }, [424242, 424242, 424242])
    }

    func testGrokNotificationHookUsesPayloadMessageAndStopDoesNotSendGenericNotification() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-notification")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-notification-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "grok-session-123"
        let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "GROK_HOME": grokHome.path,
        ]

        startDetachedAgentHookMockServer(listenerFD: listenerFD, state: state, surfaceId: surfaceId)

        func runGrokHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            return result
        }

        let start = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")
        XCTAssertFalse(
            state.commands.contains { $0.contains("set_status grok") || $0.hasPrefix("notify_target_async ") },
            "Grok SessionStart should only establish routing state, saw \(state.commands)"
        )

        let stopCommandStart = state.commands.count
        let stop = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)
        XCTAssertEqual(stop.stdout, "{}\n")

        let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
        XCTAssertFalse(
            stopCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Grok Stop should not publish a generic completion notification; Notification carries the real message. Saw \(stopCommands)"
        )
        XCTAssertTrue(
            stopCommands.contains { $0.contains("set_status grok Idle") },
            "Expected Grok Stop to keep task-manager status idle, saw \(stopCommands)"
        )

        let notificationCommandStart = state.commands.count
        let notification = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Grok finished updating docs"}"#
        )
        XCTAssertFalse(notification.timedOut, notification.stderr)
        XCTAssertEqual(notification.status, 0, notification.stderr)
        XCTAssertEqual(notification.stdout, "{}\n")

        let notificationCommands = Array(state.commands.dropFirst(notificationCommandStart))
        XCTAssertTrue(
            notificationCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Grok finished updating docs")
            },
            "Expected Grok Notification to forward the payload message, saw \(notificationCommands)"
        )
        XCTAssertTrue(
            notificationCommands.contains { $0.contains("set_status grok Idle") },
            "Expected completion notification to leave Grok idle, saw \(notificationCommands)"
        )

        let storeURL = root.appendingPathComponent("grok-hook-sessions.json", isDirectory: false)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        var sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        var session = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        XCTAssertEqual(session["lastSubtitle"] as? String, "Completed")
        XCTAssertEqual(session["lastBody"] as? String, "Grok finished updating docs")
        XCTAssertEqual(session["lastNotificationStatus"] as? String, "idle")

        let preAssistantInternalCommandStart = state.commands.count
        let preAssistantInternal = runGrokHook(
            "notification",
            input: #"{"sessionId":"grok-before-assistant","cwd":"\#(root.path)","hookEventName":"Notification","message":"SessionNotification { update: HookExecution { event_name: session_start } }"}"#
        )
        XCTAssertFalse(preAssistantInternal.timedOut, preAssistantInternal.stderr)
        XCTAssertEqual(preAssistantInternal.status, 0, preAssistantInternal.stderr)
        XCTAssertEqual(preAssistantInternal.stdout, "{}\n")

        let preAssistantInternalCommands = Array(state.commands.dropFirst(preAssistantInternalCommandStart))
        XCTAssertFalse(
            preAssistantInternalCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Grok internal session notifications should not notify before there is an assistant response, saw \(preAssistantInternalCommands)"
        )

        let preAssistantGenericCommandStart = state.commands.count
        let preAssistantGeneric = runGrokHook(
            "notification",
            input: #"{"sessionId":"grok-generic-before-assistant","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 3.8s."}"#
        )
        XCTAssertFalse(preAssistantGeneric.timedOut, preAssistantGeneric.stderr)
        XCTAssertEqual(preAssistantGeneric.status, 0, preAssistantGeneric.stderr)
        XCTAssertEqual(preAssistantGeneric.stdout, "{}\n")

        let preAssistantGenericCommands = Array(state.commands.dropFirst(preAssistantGenericCommandStart))
        XCTAssertTrue(
            preAssistantGenericCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
            },
            "Grok generic completion notifications should still fire before there is an assistant response, saw \(preAssistantGenericCommands)"
        )
        XCTAssertTrue(
            preAssistantGenericCommands.contains { $0.contains("set_status grok Idle") },
            "Expected generic completion without an assistant response to leave Grok idle, saw \(preAssistantGenericCommands)"
        )
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let preAssistantGenericSession = try XCTUnwrap(sessions["grok-generic-before-assistant"] as? [String: Any])
        XCTAssertEqual(preAssistantGenericSession["lastSubtitle"] as? String, "Completed")
        XCTAssertEqual(preAssistantGenericSession["lastBody"] as? String, "Task completed")
        XCTAssertEqual(preAssistantGenericSession["lastNotificationStatus"] as? String, "idle")

        let assistantMessage = "**42.** That's the answer, according to Deep Thought."
        let nextTurnPrompt = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"next turn"}"#
        )
        XCTAssertFalse(nextTurnPrompt.timedOut, nextTurnPrompt.stderr)
        XCTAssertEqual(nextTurnPrompt.status, 0, nextTurnPrompt.stderr)
        XCTAssertEqual(nextTurnPrompt.stdout, "{}\n")

        try writeGrokAssistantTranscript(
            grokHome: grokHome,
            cwd: root.path,
            sessionId: sessionId,
            text: assistantMessage
        )
        let enrichedStopCommandStart = state.commands.count
        let enrichedStop = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        XCTAssertFalse(enrichedStop.timedOut, enrichedStop.stderr)
        XCTAssertEqual(enrichedStop.status, 0, enrichedStop.stderr)
        XCTAssertEqual(enrichedStop.stdout, "{}\n")

        let enrichedStopCommands = Array(state.commands.dropFirst(enrichedStopCommandStart))
        XCTAssertTrue(
            enrichedStopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed in ")
                    && $0.contains(assistantMessage)
            },
            "Expected Grok Stop fallback to publish the cwd-scoped assistant response when Grok only emits internal Notification events, saw \(enrichedStopCommands)"
        )
        XCTAssertTrue(
            enrichedStopCommands.contains { $0.contains("set_status grok Idle") },
            "Expected enriched Grok Stop to leave Grok idle, saw \(enrichedStopCommands)"
        )

        let oversizedSessionId = "grok-oversized-final"
        let oversizedAssistantMessage = "Oversized Grok assistant response " + String(repeating: "g", count: 300_000)
        let oversizedStart = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(oversizedSessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(oversizedStart.timedOut, oversizedStart.stderr)
        XCTAssertEqual(oversizedStart.status, 0, oversizedStart.stderr)

        let oversizedPrompt = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(oversizedSessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"oversized turn"}"#
        )
        XCTAssertFalse(oversizedPrompt.timedOut, oversizedPrompt.stderr)
        XCTAssertEqual(oversizedPrompt.status, 0, oversizedPrompt.stderr)

        let oversizedSessionURL = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(grokEncodedSessionCWD(root.path), isDirectory: true)
            .appendingPathComponent(oversizedSessionId, isDirectory: true)
        try FileManager.default.createDirectory(at: oversizedSessionURL, withIntermediateDirectories: true)
        let oversizedPayload: [String: Any] = ["type": "assistant", "content": oversizedAssistantMessage]
        let oversizedData = try JSONSerialization.data(withJSONObject: oversizedPayload, options: [.sortedKeys])
        try oversizedData.write(to: oversizedSessionURL.appendingPathComponent("chat_history.jsonl", isDirectory: false))

        let oversizedStopCommandStart = state.commands.count
        let oversizedStop = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(oversizedSessionId)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        XCTAssertFalse(oversizedStop.timedOut, oversizedStop.stderr)
        XCTAssertEqual(oversizedStop.status, 0, oversizedStop.stderr)

        let oversizedStopCommands = Array(state.commands.dropFirst(oversizedStopCommandStart))
        XCTAssertTrue(
            oversizedStopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed in ")
                    && $0.contains("Oversized Grok assistant response")
            },
            "Expected Grok Stop fallback to parse the oversized final chat-history line, saw \(oversizedStopCommands)"
        )

        let multibyteSessionId = "grok-multibyte-boundary"
        let multibyteStart = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(multibyteSessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(multibyteStart.timedOut, multibyteStart.stderr)
        XCTAssertEqual(multibyteStart.status, 0, multibyteStart.stderr)

        let multibytePrompt = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(multibyteSessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"multibyte boundary"}"#
        )
        XCTAssertFalse(multibytePrompt.timedOut, multibytePrompt.stderr)
        XCTAssertEqual(multibytePrompt.status, 0, multibytePrompt.stderr)

        let multibyteSessionURL = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(grokEncodedSessionCWD(root.path), isDirectory: true)
            .appendingPathComponent(multibyteSessionId, isDirectory: true)
        try FileManager.default.createDirectory(at: multibyteSessionURL, withIntermediateDirectories: true)
        let leadingPrefix = #"{"type":"assistant","content":""#
        let leadingContent = String(repeating: "あ", count: 90_000)
        let leadingLine = leadingPrefix + leadingContent + #""}"#
        let leadingPrefixByteCount = Data(leadingPrefix.utf8).count
        let leadingLineByteCount = Data(leadingLine.utf8).count
        var multibyteAssistantMessage = "Grok final after multibyte boundary"
        var multibyteHistoryData: Data?
        for suffixLength in 0..<3 {
            multibyteAssistantMessage = "Grok final after multibyte boundary" + String(repeating: "x", count: suffixLength)
            let finalLine = #"{"type":"assistant","content":"\#(multibyteAssistantMessage)"}"#
            let history = leadingLine + "\n" + finalLine + "\n"
            let data = Data(history.utf8)
            let readStart = data.count - min(data.count, 256 * 1024)
            if readStart > leadingPrefixByteCount,
               readStart < leadingLineByteCount,
               (readStart - leadingPrefixByteCount) % 3 != 0 {
                multibyteHistoryData = data
                break
            }
        }
        let historyData = try XCTUnwrap(multibyteHistoryData)
        try historyData.write(to: multibyteSessionURL.appendingPathComponent("chat_history.jsonl", isDirectory: false))

        let multibyteStopCommandStart = state.commands.count
        let multibyteStop = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(multibyteSessionId)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        XCTAssertFalse(multibyteStop.timedOut, multibyteStop.stderr)
        XCTAssertEqual(multibyteStop.status, 0, multibyteStop.stderr)

        let multibyteStopCommands = Array(state.commands.dropFirst(multibyteStopCommandStart))
        XCTAssertTrue(
            multibyteStopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed in ")
                    && $0.contains(multibyteAssistantMessage)
            },
            "Expected Grok Stop fallback to skip the partial multibyte leading line, saw \(multibyteStopCommands)"
        )

        let genericCompletionCommandStart = state.commands.count
        let genericCompletion = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 3.8s."}"#
        )
        XCTAssertFalse(genericCompletion.timedOut, genericCompletion.stderr)
        XCTAssertEqual(genericCompletion.status, 0, genericCompletion.stderr)
        XCTAssertEqual(genericCompletion.stdout, "{}\n")

        let genericCompletionCommands = Array(state.commands.dropFirst(genericCompletionCommandStart))
        XCTAssertFalse(
            genericCompletionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Grok completion Notification must not double-notify after Stop fallback already published the completion, saw \(genericCompletionCommands)"
        )
        XCTAssertTrue(
            genericCompletionCommands.contains { $0.contains("set_status grok Idle") },
            "Expected enriched completion notification to leave Grok idle, saw \(genericCompletionCommands)"
        )

        let sameCwdMissingSessionId = "grok-session-without-own-history"
        let sameCwdMissingCommandStart = state.commands.count
        let sameCwdMissing = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sameCwdMissingSessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 4.0s."}"#
        )
        XCTAssertFalse(sameCwdMissing.timedOut, sameCwdMissing.stderr)
        XCTAssertEqual(sameCwdMissing.status, 0, sameCwdMissing.stderr)
        XCTAssertEqual(sameCwdMissing.stdout, "{}\n")

        let sameCwdMissingCommands = Array(state.commands.dropFirst(sameCwdMissingCommandStart))
        XCTAssertTrue(
            sameCwdMissingCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
            },
            "Grok completion without a matching session transcript should still fire a generic completion notification, saw \(sameCwdMissingCommands)"
        )
        XCTAssertFalse(
            sameCwdMissingCommands.contains { $0.contains(assistantMessage) },
            "Grok completion notifications must not read another session from the same cwd, saw \(sameCwdMissingCommands)"
        )

        let envResolvedMessage = "This message belongs to the env-resolved session."
        let unrelatedLatestMessage = "This message belongs to a newer unrelated session."
        try writeGrokAssistantTranscript(
            grokHome: grokHome,
            cwd: root.path,
            sessionId: surfaceId,
            text: envResolvedMessage
        )
        try writeGrokAssistantTranscript(
            grokHome: grokHome,
            cwd: root.path,
            sessionId: "latest-unrelated-grok-session",
            text: unrelatedLatestMessage
        )
        let unrelatedLatestHistoryURL = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(grokEncodedSessionCWD(root.path), isDirectory: true)
            .appendingPathComponent("latest-unrelated-grok-session", isDirectory: true)
            .appendingPathComponent("chat_history.jsonl", isDirectory: false)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)],
            ofItemAtPath: unrelatedLatestHistoryURL.path
        )
        let envResolvedCommandStart = state.commands.count
        let envResolved = runGrokHook(
            "notification",
            input: #"{"cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 4.2s."}"#
        )
        XCTAssertFalse(envResolved.timedOut, envResolved.stderr)
        XCTAssertEqual(envResolved.status, 0, envResolved.stderr)
        XCTAssertEqual(envResolved.stdout, "{}\n")

        let envResolvedCommands = Array(state.commands.dropFirst(envResolvedCommandStart))
        XCTAssertTrue(
            envResolvedCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|\(envResolvedMessage)")
            },
            "Grok completion without a payload session id should use the resolved hook session id, saw \(envResolvedCommands)"
        )
        XCTAssertFalse(
            envResolvedCommands.contains { $0.contains(unrelatedLatestMessage) },
            "Grok completion without a payload session id must not fall back to the latest unrelated cwd session, saw \(envResolvedCommands)"
        )

        let hookExecutionCommandStart = state.commands.count
        let hookExecution = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"SessionNotification { update: MemoryFlushCompleted { result: written } }"}"#
        )
        XCTAssertFalse(hookExecution.timedOut, hookExecution.stderr)
        XCTAssertEqual(hookExecution.status, 0, hookExecution.stderr)
        XCTAssertEqual(hookExecution.stdout, "{}\n")

        let hookExecutionCommands = Array(state.commands.dropFirst(hookExecutionCommandStart))
        XCTAssertFalse(
            hookExecutionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Grok internal session notifications must not replay the last assistant response as a fresh notification, saw \(hookExecutionCommands)"
        )

        let otherCwd = root.appendingPathComponent("other-project", isDirectory: true)
        let missingCwd = root.appendingPathComponent("missing-project", isDirectory: true)
        let otherProjectMessage = "This message belongs to a different project."
        try FileManager.default.createDirectory(at: missingCwd, withIntermediateDirectories: true)
        try writeGrokAssistantTranscript(
            grokHome: grokHome,
            cwd: otherCwd.path,
            sessionId: "other-grok-session",
            text: otherProjectMessage
        )
        let scopedMissSessionId = "grok-session-without-project-history"
        let scopedMissCommandStart = state.commands.count
        let scopedMiss = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(scopedMissSessionId)","cwd":"\#(missingCwd.path)","hookEventName":"Notification","message":"Turn complete in 4.0s."}"#
        )
        XCTAssertFalse(scopedMiss.timedOut, scopedMiss.stderr)
        XCTAssertEqual(scopedMiss.status, 0, scopedMiss.stderr)
        XCTAssertEqual(scopedMiss.stdout, "{}\n")

        let scopedMissCommands = Array(state.commands.dropFirst(scopedMissCommandStart))
        XCTAssertTrue(
            scopedMissCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
            },
            "Grok completion without a cwd-scoped transcript should still fire a generic completion notification, saw \(scopedMissCommands)"
        )
        XCTAssertFalse(
            scopedMissCommands.contains { $0.contains(otherProjectMessage) },
            "Grok completion notifications must not read another cwd's latest session, saw \(scopedMissCommands)"
        )
        XCTAssertTrue(
            scopedMissCommands.contains { $0.contains("set_status grok Idle") },
            "Expected scoped completion without transcript to leave Grok idle, saw \(scopedMissCommands)"
        )

        let waitingMessage = "Choose docs section"
        let waitingCommandStart = state.commands.count
        let waiting = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","reason":"idle_prompt","message":"\#(waitingMessage)"}"#
        )
        XCTAssertFalse(waiting.timedOut, waiting.stderr)
        XCTAssertEqual(waiting.status, 0, waiting.stderr)
        XCTAssertEqual(waiting.stdout, "{}\n")

        let waitingCommands = Array(state.commands.dropFirst(waitingCommandStart))
        XCTAssertTrue(
            waitingCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Waiting|\(waitingMessage)")
            },
            "Expected waiting notification to forward the payload message, saw \(waitingCommands)"
        )
        XCTAssertFalse(
            waitingCommands.contains { $0.contains("set_status grok Grok needs input") },
            "A delayed idle reminder after Stop must not revive Grok as needing input, saw \(waitingCommands)"
        )

        let fallbackCommandStart = state.commands.count
        let fallback = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification"}"#
        )
        XCTAssertFalse(fallback.timedOut, fallback.stderr)
        XCTAssertEqual(fallback.status, 0, fallback.stderr)
        XCTAssertEqual(fallback.stdout, "{}\n")

        let fallbackCommands = Array(state.commands.dropFirst(fallbackCommandStart))
        XCTAssertFalse(
            fallbackCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Waiting|\(waitingMessage)")
            },
            "Expected the saved-message fallback to dedupe the notification already delivered for that message, saw \(fallbackCommands)"
        )
        XCTAssertFalse(
            fallbackCommands.contains { $0.contains("set_status grok ") },
            "A stored summary is display-only and must not republish lifecycle state, saw \(fallbackCommands)"
        )

        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        session = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        XCTAssertEqual(session["lastSubtitle"] as? String, "Waiting")
        XCTAssertEqual(session["lastBody"] as? String, waitingMessage)
        XCTAssertEqual(session["agentLifecycle"] as? String, "idle")
        XCTAssertEqual(session["lastNotificationStatus"] as? String, "idle")
        XCTAssertEqual(session["runtimeStatus"] as? String, "idle")

        for neutralMessage in ["Invalid input format", "Question mark rendered"] {
            let neutralCommandStart = state.commands.count
            let neutral = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"\#(neutralMessage)"}"#
            )
            XCTAssertFalse(neutral.timedOut, neutral.stderr)
            XCTAssertEqual(neutral.status, 0, neutral.stderr)
            XCTAssertEqual(neutral.stdout, "{}\n")

            let neutralCommands = Array(state.commands.dropFirst(neutralCommandStart))
            XCTAssertFalse(
                neutralCommands.contains { $0.hasPrefix("notify_target_async ") },
                "Neutral classifier text should not alert as needs-input, saw \(neutralCommands)"
            )
            XCTAssertFalse(
                neutralCommands.contains { $0.contains("set_status grok ") },
                "Neutral classifier text should not replace the saved status, saw \(neutralCommands)"
            )
        }

        let incompleteWaitingMessage = "Task incomplete and undone, waiting for input"
        let incompleteWaitingCommandStart = state.commands.count
        let incompleteWaiting = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","request_id":"incomplete-waiting-request","message":"\#(incompleteWaitingMessage)"}"#
        )
        XCTAssertFalse(incompleteWaiting.timedOut, incompleteWaiting.stderr)
        XCTAssertEqual(incompleteWaiting.status, 0, incompleteWaiting.stderr)
        XCTAssertEqual(incompleteWaiting.stdout, "{}\n")

        let incompleteWaitingCommands = Array(state.commands.dropFirst(incompleteWaitingCommandStart))
        XCTAssertTrue(
            incompleteWaitingCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Waiting|\(incompleteWaitingMessage)")
            },
            "Incomplete/undone waiting text should not be classified as a completion, saw \(incompleteWaitingCommands)"
        )
        XCTAssertFalse(
            incompleteWaitingCommands.contains { $0.contains("Grok|Completed|") },
            "Incomplete/undone waiting text must not emit a completed notification, saw \(incompleteWaitingCommands)"
        )

        let progressMessage = "Working through more changes"
        let progressCommandStart = state.commands.count
        let progress = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"\#(progressMessage)"}"#
        )
        XCTAssertFalse(progress.timedOut, progress.stderr)
        XCTAssertEqual(progress.status, 0, progress.stderr)
        XCTAssertEqual(progress.stdout, "{}\n")

        let progressCommands = Array(state.commands.dropFirst(progressCommandStart))
        XCTAssertFalse(
            progressCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Unclassified Grok notifications are progress/bookkeeping and should not alert, saw \(progressCommands)"
        )
        XCTAssertFalse(
            progressCommands.contains { $0.contains("set_status grok ") },
            "Unclassified Grok notifications should not clear or replace active status, saw \(progressCommands)"
        )

        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        session = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        XCTAssertEqual(session["lastSubtitle"] as? String, "Waiting")
        XCTAssertEqual(session["lastBody"] as? String, incompleteWaitingMessage)
        // Prose waiting notifications remain actionable; only the structured
        // idle_prompt marker is observational.
        XCTAssertEqual(session["lastNotificationStatus"] as? String, "needsInput")

        let neutralFallbackCommandStart = state.commands.count
        let neutralFallback = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification"}"#
        )
        XCTAssertFalse(neutralFallback.timedOut, neutralFallback.stderr)
        XCTAssertEqual(neutralFallback.status, 0, neutralFallback.stderr)
        XCTAssertEqual(neutralFallback.stdout, "{}\n")

        let neutralFallbackCommands = Array(state.commands.dropFirst(neutralFallbackCommandStart))
        XCTAssertFalse(
            neutralFallbackCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Waiting|\(incompleteWaitingMessage)")
            },
            "Expected the saved-message fallback to dedupe the notification already delivered for that message, saw \(neutralFallbackCommands)"
        )
        XCTAssertFalse(
            neutralFallbackCommands.contains { $0.contains("set_status grok ") },
            "A summary fallback must leave the current lifecycle state untouched, saw \(neutralFallbackCommands)"
        )
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        session = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        // Rebuilding a display summary keeps the existing actionable marker.
        XCTAssertEqual(session["runtimeStatus"] as? String, "needsInput")

        let resumedSessionID = "grok-resumed-after-stop"
        let resumedCommandStart = state.commands.count
        _ = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(resumedSessionID)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        _ = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(resumedSessionID)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"first turn"}"#
        )
        _ = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(resumedSessionID)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        _ = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(resumedSessionID)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"second turn"}"#
        )
        let resumedReminder = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(resumedSessionID)","cwd":"\#(root.path)","hookEventName":"Notification","reason":"idle_prompt","message":"Stale waiting reminder"}"#
        )
        XCTAssertFalse(resumedReminder.timedOut, resumedReminder.stderr)
        XCTAssertEqual(resumedReminder.status, 0, resumedReminder.stderr)
        let resumedCommands = Array(state.commands.dropFirst(resumedCommandStart))
        XCTAssertFalse(
            resumedCommands.contains { $0.contains("set_status grok Grok needs input") },
            "A stale idle reminder after a new prompt must not revive Grok, saw \(resumedCommands)"
        )
        XCTAssertTrue(
            AgentJournalAppendCapture.contains(
                resumedCommands,
                kind: "agent.idle.observed",
                agentKey: "grok",
                sessionId: resumedSessionID
            ),
            "A structured idle reminder must remain an observation while the next turn is running, saw \(resumedCommands)"
        )
        XCTAssertFalse(
            AgentJournalAppendCapture.contains(
                resumedCommands,
                kind: "agent.question.requested",
                agentKey: "grok",
                sessionId: resumedSessionID
            ),
            "A structured idle reminder must not journal a question for the active turn, saw \(resumedCommands)"
        )
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let resumedSession = try XCTUnwrap(sessions[resumedSessionID] as? [String: Any])
        XCTAssertEqual(resumedSession["agentLifecycle"] as? String, "running")
        XCTAssertEqual(resumedSession["runtimeStatus"] as? String, "running")

        // A prose waiting request has no provider idle marker and must remain
        // actionable even when it follows a completed Stop.
        let realWaitingSessionID = "grok-real-waiting-after-stop"
        _ = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(realWaitingSessionID)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        _ = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(realWaitingSessionID)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        let realWaitingCommandStart = state.commands.count
        let realWaiting = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(realWaitingSessionID)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Grok is waiting for your input"}"#
        )
        XCTAssertFalse(realWaiting.timedOut, realWaiting.stderr)
        XCTAssertEqual(realWaiting.status, 0, realWaiting.stderr)
        let realWaitingCommands = Array(state.commands.dropFirst(realWaitingCommandStart))
        XCTAssertTrue(
            realWaitingCommands.contains { $0.contains("set_status grok Grok needs input") },
            "A prose waiting request after Stop must remain actionable, saw \(realWaitingCommands)"
        )
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let realWaitingSession = try XCTUnwrap(sessions[realWaitingSessionID] as? [String: Any])
        XCTAssertEqual(realWaitingSession["agentLifecycle"] as? String, "needsInput")
        XCTAssertEqual(realWaitingSession["runtimeStatus"] as? String, "needsInput")

        // A turn-boundary SessionEnd closes only the nested turn. Its running
        // parent must retain both the running runtime projection and an
        // existing notification status.
        let nestedSessionID = "grok-nested-session-end"
        _ = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(nestedSessionID)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        _ = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(nestedSessionID)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"outer turn"}"#
        )
        let nestedPrompt = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(nestedSessionID)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"nested turn"}"#
        )
        XCTAssertFalse(nestedPrompt.timedOut, nestedPrompt.stderr)
        XCTAssertEqual(nestedPrompt.status, 0, nestedPrompt.stderr)
        let nestedPermission = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(nestedSessionID)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Permission required"}"#
        )
        XCTAssertFalse(nestedPermission.timedOut, nestedPermission.stderr)
        XCTAssertEqual(nestedPermission.status, 0, nestedPermission.stderr)
        let nestedSessionEnd = runGrokHook(
            "session-end",
            input: #"{"sessionId":"\#(nestedSessionID)","cwd":"\#(root.path)","hookEventName":"SessionEnd"}"#
        )
        XCTAssertFalse(nestedSessionEnd.timedOut, nestedSessionEnd.stderr)
        XCTAssertEqual(nestedSessionEnd.status, 0, nestedSessionEnd.stderr)
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let nestedSession = try XCTUnwrap(sessions[nestedSessionID] as? [String: Any])
        XCTAssertEqual(nestedSession["agentLifecycle"] as? String, "running")
        XCTAssertEqual(nestedSession["runtimeStatus"] as? String, "running")
        XCTAssertEqual(nestedSession["lastNotificationStatus"] as? String, "needsInput")

        let endedSessionID = "grok-session-end-order"
        _ = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(endedSessionID)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        _ = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(endedSessionID)","cwd":"\#(root.path)","hookEventName":"Stop"}"#
        )
        let endedReminderStart = state.commands.count
        _ = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(endedSessionID)","cwd":"\#(root.path)","hookEventName":"Notification","reason":"idle_prompt","message":"Waiting after stop"}"#
        )
        _ = runGrokHook(
            "session-end",
            input: #"{"sessionId":"\#(endedSessionID)","cwd":"\#(root.path)","hookEventName":"SessionEnd"}"#
        )
        let lateReminder = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(endedSessionID)","cwd":"\#(root.path)","hookEventName":"Notification","reason":"idle_prompt","message":"Late waiting reminder"}"#
        )
        XCTAssertFalse(lateReminder.timedOut, lateReminder.stderr)
        XCTAssertEqual(lateReminder.status, 0, lateReminder.stderr)
        let endedReminderCommands = Array(state.commands.dropFirst(endedReminderStart))
        XCTAssertFalse(
            endedReminderCommands.contains { $0.contains("set_status grok Grok needs input") },
            "Idle reminders before or after SessionEnd must not revive Grok, saw \(endedReminderCommands)"
        )
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let endedSession = try XCTUnwrap(sessions[endedSessionID] as? [String: Any])
        XCTAssertEqual(endedSession["agentLifecycle"] as? String, "idle")
        XCTAssertEqual(endedSession["runtimeStatus"] as? String, "idle")
        XCTAssertNil(endedSession["lastNotificationStatus"])
        XCTAssertEqual(endedSession["hookEventName"] as? String, "SessionEnd")
    }

    func testGrokSessionStartUsesLiveTargetWithoutHookEnvironmentAndDescribesResolutionFailures() throws {
        let cliPath = try bundledCLIPath()
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-live-target-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func environment(socketPath: String, probePath: String? = nil) -> [String: String] {
            var values: [String: String] = [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "PWD": root.path,
                "CMUX_SOCKET_PATH": socketPath,
                "CMUX_AGENT_HOOK_STATE_DIR": root.path,
                "CMUX_CLI_SENTRY_DISABLED": probePath == nil ? "1" : "0",
                "GROK_HOME": root.appendingPathComponent("grok-home", isDirectory: true).path,
            ]
            values["CMUX_CLI_SENTRY_CAPTURE_PROBE_PATH"] = probePath
            return values
        }

        let successSocketPath = makeSocketPath("grok-live-target")
        let successListenerFD = try bindUnixSocket(at: successSocketPath)
        let successState = MockSocketServerState()
        defer {
            Darwin.close(successListenerFD)
            unlink(successSocketPath)
        }
        startDetachedMockServer(listenerFD: successListenerFD, state: successState) { line in
            guard let payload = self.jsonObject(line),
                  let id = payload["id"] as? String,
                  let method = payload["method"] as? String else {
                return "OK"
            }
            switch method {
            case "agent.resolve_delivery_target":
                return self.v2Response(
                    id: id,
                    ok: true,
                    result: [
                        "workspace_id": workspaceId,
                        "surface_id": surfaceId,
                        "source": "pid",
                    ]
                )
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["resume_binding": [:]])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return "OK"
            }
        }

        let liveStart = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "session-start"],
            environment: environment(socketPath: successSocketPath),
            standardInput: #"{"sessionId":"grok-live-session","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
            timeout: 5
        )
        XCTAssertFalse(liveStart.timedOut, liveStart.stderr)
        XCTAssertEqual(liveStart.status, 0, liveStart.stderr)
        XCTAssertEqual(liveStart.stdout, "{}\n")

        let liveRequests = successState.snapshot().compactMap { self.jsonObject($0) }
        XCTAssertTrue(
            liveRequests.contains {
                ($0["method"] as? String) == "agent.resolve_delivery_target"
                    && (((($0["params"] as? [String: Any])?["pid"] as? NSNumber)?.intValue ?? 0) > 0)
            },
            "A sanitized Grok hook must resolve its live process identity, saw \(successState.snapshot())"
        )
        XCTAssertTrue(
            liveRequests.contains { ($0["method"] as? String) == "surface.resume.set" },
            "A resolved Grok SessionStart must persist the live target, saw \(successState.snapshot())"
        )
        let resumeRequest = try XCTUnwrap(
            liveRequests.first { ($0["method"] as? String) == "surface.resume.set" }
        )
        let resumeParams = try XCTUnwrap(resumeRequest["params"] as? [String: Any])
        XCTAssertEqual(resumeParams["workspace_id"] as? String, workspaceId)
        XCTAssertEqual(resumeParams["surface_id"] as? String, surfaceId)
        let storeURL = root.appendingPathComponent("grok-hook-sessions.json", isDirectory: false)
        let storeJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any]
        )
        let sessions = try XCTUnwrap(storeJSON["sessions"] as? [String: Any])
        let liveRecord = try XCTUnwrap(sessions["grok-live-session"] as? [String: Any])
        XCTAssertEqual(liveRecord["workspaceId"] as? String, workspaceId)
        XCTAssertEqual(liveRecord["surfaceId"] as? String, surfaceId)

        let failureSocketPath = makeSocketPath("grok-live-failure")
        let failureListenerFD = try bindUnixSocket(at: failureSocketPath)
        let failureState = MockSocketServerState()
        let probePath = root.appendingPathComponent("target-resolution-error.txt", isDirectory: false).path
        defer {
            Darwin.close(failureListenerFD)
            unlink(failureSocketPath)
        }
        startDetachedMockServer(listenerFD: failureListenerFD, state: failureState) { line in
            guard let payload = self.jsonObject(line),
                  let id = payload["id"] as? String,
                  let method = payload["method"] as? String else {
                return "OK"
            }
            guard method == "agent.resolve_delivery_target" else {
                return "OK"
            }
            return self.v2Response(
                id: id,
                ok: false,
                error: ["code": "not_found", "message": "No live delivery target"]
            )
        }

        let failedStart = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "session-start"],
            environment: environment(
                socketPath: failureSocketPath,
                probePath: probePath
            ),
            standardInput: #"{"sessionId":"grok-failed-session","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
            timeout: 5
        )
        XCTAssertFalse(failedStart.timedOut, failedStart.stderr)
        XCTAssertEqual(failedStart.status, 0, failedStart.stderr)
        XCTAssertEqual(failedStart.stdout, "{}\n")
        let capturedError = try String(contentsOfFile: probePath, encoding: .utf8)
        XCTAssertTrue(
            capturedError.contains("stage=agent-hook-target-resolution")
                && capturedError.contains("Agent hook target resolution failed for grok session-start."),
            "Target-resolution telemetry must describe the failure, saw \(capturedError)"
        )
        XCTAssertFalse(capturedError.contains("(null)"), capturedError)
    }

    func testGrokStopFallbackCompletionsFireForTwoConcurrentThreads() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-two-threads")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-two-threads-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceIds = [
            "22222222-2222-2222-2222-222222222222",
            "33333333-3333-3333-3333-333333333333",
        ]
        let grokHome = root.appendingPathComponent("grok-home", isDirectory: true)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        var agentProcesses: [Process] = []
        defer {
            for process in agentProcesses {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
        }
        for _ in surfaceIds {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["300"]
            try process.run()
            agentProcesses.append(process)
        }

        let baseEnvironment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_AGENT_HOOK_ROUTE_SNAPSHOT": "1",
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "GROK_HOME": grokHome.path,
        ]

        func runGrokHook(_ subcommand: String, input: String, surfaceId: String) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.v2Response(
                        id: id,
                        ok: true,
                        result: [
                            "surfaces": surfaceIds.enumerated().map { index, listedSurfaceId in
                                [
                                    "id": listedSurfaceId,
                                    "ref": "surface:\(index + 1)",
                                    "focused": listedSurfaceId == surfaceId,
                                ] as [String: Any]
                            },
                        ]
                    )
                case "feed.push":
                    return self.v2Response(id: id, ok: true, result: [:])
                case "agent.resolve_delivery_target":
                    return self.v2Response(
                        id: id,
                        ok: true,
                        result: [
                            "source": "surface",
                            "workspace_id": workspaceId,
                            "surface_id": surfaceId,
                        ]
                    )
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            var environment = baseEnvironment
            environment["CMUX_SURFACE_ID"] = surfaceId
            let surfaceIndex = surfaceIds.firstIndex(of: surfaceId)!
            environment["CMUX_GROK_PID"] = String(agentProcesses[surfaceIndex].processIdentifier)
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let threads = (1...2).map { index in
            (
                index: index,
                sessionId: "grok-thread-\(index)",
                surfaceId: surfaceIds[index - 1],
                assistantMessage: "thread \(index) response complete"
            )
        }

        for thread in threads {
            let start = runGrokHook(
                "session-start",
                input: #"{"sessionId":"\#(thread.sessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
                surfaceId: thread.surfaceId
            )
            XCTAssertFalse(start.timedOut, start.stderr)
            XCTAssertEqual(start.status, 0, start.stderr)
            XCTAssertEqual(start.stdout, "{}\n")

            let prompt = runGrokHook(
                "prompt-submit",
                input: #"{"sessionId":"\#(thread.sessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"thread \#(thread.index) prompt"}"#,
                surfaceId: thread.surfaceId
            )
            XCTAssertFalse(prompt.timedOut, prompt.stderr)
            XCTAssertEqual(prompt.status, 0, prompt.stderr)
            XCTAssertEqual(prompt.stdout, "{}\n")

            let internalCommandStart = state.commands.count
            let internalNotification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(thread.sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"SessionNotification { update: HookExecution { event_name: user_prompt_submit } }"}"#,
                surfaceId: thread.surfaceId
            )
            XCTAssertFalse(internalNotification.timedOut, internalNotification.stderr)
            XCTAssertEqual(internalNotification.status, 0, internalNotification.stderr)
            XCTAssertEqual(internalNotification.stdout, "{}\n")

            let internalCommands = Array(state.commands.dropFirst(internalCommandStart))
            XCTAssertFalse(
                internalCommands.contains { $0.hasPrefix("notify_target_async ") },
                "Prompt-submit bookkeeping for Grok thread \(thread.index) must not notify, saw \(internalCommands)"
            )
        }

        for thread in threads {
            try writeGrokAssistantTranscript(
                grokHome: grokHome,
                cwd: root.path,
                sessionId: thread.sessionId,
                text: thread.assistantMessage
            )
        }

        for thread in threads {
            let stopCommandStart = state.commands.count
            let stop = runGrokHook(
                "stop",
                input: #"{"sessionId":"\#(thread.sessionId)","cwd":"\#(root.path)","hookEventName":"Stop"}"#,
                surfaceId: thread.surfaceId
            )
            XCTAssertFalse(stop.timedOut, stop.stderr)
            XCTAssertEqual(stop.status, 0, stop.stderr)
            XCTAssertEqual(stop.stdout, "{}\n")

            let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
            XCTAssertTrue(
                stopCommands.contains {
                    $0.contains("notify_target_async \(workspaceId) \(thread.surfaceId) Grok|Completed in ")
                        && $0.contains(thread.assistantMessage)
                },
                "Expected Grok Stop fallback to notify for thread \(thread.index), saw \(stopCommands)"
            )
            if thread.index == 1 {
                XCTAssertFalse(
                    stopCommands.contains { $0.contains("set_status grok Idle") },
                    "First Grok thread must not reset shared status while thread 2 is still running, saw \(stopCommands)"
                )
            } else {
                XCTAssertTrue(
                    stopCommands.contains { $0.contains("set_status grok Idle") },
                    "Expected final Grok Stop to leave Grok idle, saw \(stopCommands)"
                )
            }
        }

        for thread in threads {
            let notificationCommandStart = state.commands.count
            let notification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(thread.sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"SessionNotification { update: HookExecution { event_name: stop } }"}"#,
                surfaceId: thread.surfaceId
            )
            XCTAssertFalse(notification.timedOut, notification.stderr)
            XCTAssertEqual(notification.status, 0, notification.stderr)
            XCTAssertEqual(notification.stdout, "{}\n")

            let notificationCommands = Array(state.commands.dropFirst(notificationCommandStart))
            XCTAssertFalse(
                notificationCommands.contains { $0.hasPrefix("notify_target_async ") },
                "Internal Grok Notification after Stop fallback must not double-notify thread \(thread.index), saw \(notificationCommands)"
            )
        }
    }

    func testGrokStopNotificationFallsBackWhenTranscriptCwdIsUnavailable() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-stop-without-cwd")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-stop-without-cwd-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "grok-session-without-cwd"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runGrokHook(_ subcommand: String, input: String) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.surfaceListResponse(id: id, surfaceId: surfaceId)
                case "feed.push":
                    return self.v2Response(id: id, ok: true, result: [:])
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let start = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(sessionId)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")

        let stopCommandStart = state.commands.count
        let stop = runGrokHook(
            "stop",
            input: #"{"sessionId":"\#(sessionId)","hookEventName":"Stop"}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)
        XCTAssertEqual(stop.stdout, "{}\n")

        let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
        XCTAssertTrue(
            stopCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
            },
            "Expected Grok Stop without cwd to notify with a generic completion body, saw \(stopCommands)"
        )
        XCTAssertTrue(
            stopCommands.contains { $0.contains("set_status grok Idle") },
            "Expected Grok Stop without cwd to leave Grok idle, saw \(stopCommands)"
        )

        let duplicateCompletionCommandStart = state.commands.count
        let duplicateCompletion = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(sessionId)","hookEventName":"Notification","message":"Turn complete in 1.0s."}"#
        )
        XCTAssertFalse(duplicateCompletion.timedOut, duplicateCompletion.stderr)
        XCTAssertEqual(duplicateCompletion.status, 0, duplicateCompletion.stderr)
        XCTAssertEqual(duplicateCompletion.stdout, "{}\n")

        let duplicateCompletionCommands = Array(state.commands.dropFirst(duplicateCompletionCommandStart))
        XCTAssertFalse(
            duplicateCompletionCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Generic Grok completion after Stop fallback must not double-notify, saw \(duplicateCompletionCommands)"
        )
    }

    func testGrokNotificationStillFiresOnRepeatedPromptWhenFeedTelemetryDoesNotReply() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-repeat")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-repeat-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "grok-session-repeat"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        func runGrokHook(_ subcommand: String, input: String, stallFeedTelemetry: Bool = false) -> ProcessRunResult {
            let serverHandled = startMockServerAllowingNoResponse(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.surfaceListResponse(id: id, surfaceId: surfaceId)
                case "feed.push":
                    return stallFeedTelemetry ? nil : self.v2Response(id: id, ok: true, result: [:])
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let start = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)

        for index in 1...2 {
            let prompt = runGrokHook(
                "prompt-submit",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"prompt \#(index)"}"#
            )
            XCTAssertFalse(prompt.timedOut, prompt.stderr)
            XCTAssertEqual(prompt.status, 0, prompt.stderr)

            let message = "Turn complete in \(index).0s."
            let commandStart = state.commands.count
            let notification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"\#(message)"}"#,
                stallFeedTelemetry: index == 2
            )

            XCTAssertFalse(notification.timedOut, notification.stderr)
            XCTAssertEqual(notification.status, 0, notification.stderr)
            XCTAssertEqual(notification.stdout, "{}\n")

            let notificationCommands = Array(state.commands.dropFirst(commandStart))
            XCTAssertTrue(
                notificationCommands.contains {
                    $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
                },
                "Expected Grok completion notification for prompt \(index), saw \(notificationCommands)"
            )
            XCTAssertTrue(
                notificationCommands.contains { $0.contains("set_status grok Idle") },
                "Expected Grok completion for prompt \(index) to leave Grok idle, saw \(notificationCommands)"
            )
        }
    }

    func testGrokSessionEndDoesNotDropRoutingForLaterChatMessages() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-turns")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-turns-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "grok-session-multiple-turns"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let baseEnvironment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        let initialEnvironment = baseEnvironment.merging([
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
        ], uniquingKeysWith: { _, new in new })

        func runGrokHook(
            _ subcommand: String,
            input: String,
            environment: [String: String] = baseEnvironment
        ) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.surfaceListResponse(id: id, surfaceId: surfaceId)
                case "feed.push":
                    return self.v2Response(id: id, ok: true, result: [:])
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let start = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
            environment: initialEnvironment
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)
        XCTAssertEqual(start.stdout, "{}\n")

        var admittedKeyOffset = 0
        for index in 1...2 {
            // Seed actual attention so continuation must dismiss the request,
            // rather than requiring a blanket clear when there was nothing pending.
            let attention = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","reason":"permission_prompt","request_id":"request-\#(index)","message":"Grok needs permission to continue"}"#
            )
            XCTAssertFalse(attention.timedOut, attention.stderr)
            XCTAssertEqual(attention.status, 0, attention.stderr)

            let admittedKeys = state.admittedNotificationKeysSnapshot()
            let expectedClearKeys = Set(admittedKeys.dropFirst(admittedKeyOffset))
            XCTAssertEqual(expectedClearKeys.count, index,
                "Continuation retires the new request and, on turn two, the previous completion")
            admittedKeyOffset = admittedKeys.count
            let promptCommandStart = state.commands.count
            let prompt = runGrokHook(
                "prompt-submit",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"message \#(index)"}"#
            )
            XCTAssertFalse(prompt.timedOut, prompt.stderr)
            XCTAssertEqual(prompt.status, 0, prompt.stderr)
            XCTAssertEqual(prompt.stdout, "{}\n")

            let promptCommands = Array(state.commands.dropFirst(promptCommandStart))
            XCTAssertTrue(
                promptCommands.contains { $0.contains("set_status grok Running") },
                "Expected Grok prompt \(index) to reuse the saved target without CMUX env, saw \(promptCommands)"
            )
            let clearCommands = promptCommands.filter { $0.hasPrefix("clear_notifications ") }
            let clearPrefix = "clear_notifications --tab=\(workspaceId) --panel=\(surfaceId) --correlation-key="
            XCTAssertEqual(clearCommands.count, expectedClearKeys.count)
            XCTAssertTrue(clearCommands.allSatisfy { $0.hasPrefix(clearPrefix) })
            let clearedKeys = Set(clearCommands.map { String($0.dropFirst(clearPrefix.count)) })
            XCTAssertEqual(clearedKeys, expectedClearKeys,
                "Grok continuation must retire exactly the admitted requests/completion for its own pane")
            XCTAssertFalse(
                promptCommands.contains { $0 == "clear_notifications --tab=\(workspaceId)" },
                "Grok prompt \(index) must not clear sibling surface notifications, saw \(promptCommands)"
            )

            let internalCommandStart = state.commands.count
            let internalNotification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"SessionNotification { update: HookExecution { event_name: user_prompt_submit } }"}"#
            )
            XCTAssertFalse(internalNotification.timedOut, internalNotification.stderr)
            XCTAssertEqual(internalNotification.status, 0, internalNotification.stderr)
            XCTAssertEqual(internalNotification.stdout, "{}\n")

            let internalCommands = Array(state.commands.dropFirst(internalCommandStart))
            XCTAssertFalse(
                internalCommands.contains { $0.hasPrefix("notify_target_async ") },
                "Grok internal prompt bookkeeping for chat message \(index) must not notify, saw \(internalCommands)"
            )

            let bareInternalCommandStart = state.commands.count
            let bareInternalNotification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"HookExecution { event_name: user_prompt_submit }"}"#
            )
            XCTAssertFalse(bareInternalNotification.timedOut, bareInternalNotification.stderr)
            XCTAssertEqual(bareInternalNotification.status, 0, bareInternalNotification.stderr)
            XCTAssertEqual(bareInternalNotification.stdout, "{}\n")

            let bareInternalCommands = Array(state.commands.dropFirst(bareInternalCommandStart))
            XCTAssertFalse(
                bareInternalCommands.contains { $0.hasPrefix("notify_target_async ") },
                "Grok bare hook execution bookkeeping for chat message \(index) must not notify, saw \(bareInternalCommands)"
            )

            let notificationCommandStart = state.commands.count
            let notification = runGrokHook(
                "notification",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in \#(index).0s."}"#
            )
            XCTAssertFalse(notification.timedOut, notification.stderr)
            XCTAssertEqual(notification.status, 0, notification.stderr)
            XCTAssertEqual(notification.stdout, "{}\n")

            let notificationCommands = Array(state.commands.dropFirst(notificationCommandStart))
            XCTAssertTrue(
                notificationCommands.contains {
                    $0.contains("notify_target_async \(workspaceId) \(surfaceId) Grok|Completed|Task completed")
                },
                "Expected Grok completion notification for chat message \(index), saw \(notificationCommands)"
            )
            XCTAssertTrue(
                notificationCommands.contains { $0.contains("set_status grok Idle") },
                "Expected Grok completion for chat message \(index) to leave Grok idle, saw \(notificationCommands)"
            )

            let sessionEndCommandStart = state.commands.count
            let sessionEnd = runGrokHook(
                "session-end",
                input: #"{"sessionId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"SessionEnd"}"#
            )
            XCTAssertFalse(sessionEnd.timedOut, sessionEnd.stderr)
            XCTAssertEqual(sessionEnd.status, 0, sessionEnd.stderr)
            XCTAssertEqual(sessionEnd.stdout, "{}\n")

            let sessionEndCommands = Array(state.commands.dropFirst(sessionEndCommandStart))
            let sessionEndMethods = sessionEndCommands.compactMap { self.jsonObject($0)?["method"] as? String }
            XCTAssertEqual(
                sessionEndMethods,
                ["feed.push"],
                "Grok SessionEnd should only emit feed telemetry from the saved route, saw \(sessionEndCommands)"
            )
            XCTAssertFalse(
                sessionEndCommands.contains { $0.hasPrefix("clear_agent_pid grok.") },
                "Grok SessionEnd is a chat-turn boundary and must not clear the saved route, saw \(sessionEndCommands)"
            )
        }

        let storeURL = root.appendingPathComponent("grok-hook-sessions.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        XCTAssertNotNil(
            sessions[sessionId],
            "Expected Grok route to remain available after multiple chat-message SessionEnd events"
        )
    }

    func testGrokCompletionDoesNotResetStatusWhileSiblingSessionRuns() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-sibling-status")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-sibling-status-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let runningSurfaceId = "22222222-2222-2222-2222-222222222222"
        let completingSurfaceId = "33333333-3333-3333-3333-333333333333"
        let runningSessionId = "grok-session-running"
        let completingSessionId = "grok-session-completing"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let baseEnvironment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        func environment(surfaceId: String) -> [String: String] {
            baseEnvironment.merging([
                "CMUX_WORKSPACE_ID": workspaceId,
                "CMUX_SURFACE_ID": surfaceId,
            ], uniquingKeysWith: { _, new in new })
        }

        func runGrokHook(
            _ subcommand: String,
            input: String,
            environment: [String: String] = baseEnvironment
        ) -> ProcessRunResult {
            let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
                guard let payload = self.jsonObject(line) else {
                    return "OK"
                }
                guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                    return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
                }
                switch method {
                case "surface.list":
                    return self.v2Response(
                        id: id,
                        ok: true,
                        result: [
                            "surfaces": [
                                ["id": runningSurfaceId, "ref": "surface:1", "focused": true],
                                ["id": completingSurfaceId, "ref": "surface:2", "focused": false],
                            ],
                        ]
                    )
                case "feed.push":
                    return self.v2Response(id: id, ok: true, result: [:])
                default:
                    return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
                }
            }
            let result = runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "grok", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
            wait(for: [serverHandled], timeout: 5)
            return result
        }

        let runningStart = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(runningSessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
            environment: environment(surfaceId: runningSurfaceId)
        )
        XCTAssertFalse(runningStart.timedOut, runningStart.stderr)
        XCTAssertEqual(runningStart.status, 0, runningStart.stderr)

        let completingStart = runGrokHook(
            "session-start",
            input: #"{"sessionId":"\#(completingSessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#,
            environment: environment(surfaceId: completingSurfaceId)
        )
        XCTAssertFalse(completingStart.timedOut, completingStart.stderr)
        XCTAssertEqual(completingStart.status, 0, completingStart.stderr)

        // Grok emits a native completion Notification. A bare Stop with cwd
        // but no transcript message deliberately has no completion fallback.
        let runningCompletion = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(runningSessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 1.0s."}"#
        )
        XCTAssertFalse(runningCompletion.timedOut, runningCompletion.stderr)
        XCTAssertEqual(runningCompletion.status, 0, runningCompletion.stderr)

        let expectedClearKeys = Set(state.admittedNotificationKeysSnapshot())
        XCTAssertEqual(expectedClearKeys.count, 1, "The prior running-surface notification must have delivered one completion")
        let promptCommandStart = state.commands.count
        let runningPrompt = runGrokHook(
            "prompt-submit",
            input: #"{"sessionId":"\#(runningSessionId)","cwd":"\#(root.path)","hookEventName":"UserPromptSubmit","prompt":"keep running"}"#
        )
        XCTAssertFalse(runningPrompt.timedOut, runningPrompt.stderr)
        XCTAssertEqual(runningPrompt.status, 0, runningPrompt.stderr)

        let promptCommands = Array(state.commands.dropFirst(promptCommandStart))
        let clearCommands = promptCommands.filter { $0.hasPrefix("clear_notifications ") }
        let clearPrefix = "clear_notifications --tab=\(workspaceId) --panel=\(runningSurfaceId) --correlation-key="
        XCTAssertEqual(clearCommands.count, 1)
        XCTAssertTrue(clearCommands.allSatisfy { $0.hasPrefix(clearPrefix) })
        XCTAssertEqual(Set(clearCommands.map { String($0.dropFirst(clearPrefix.count)) }), expectedClearKeys,
            "Running Grok prompt must clear exactly its prior completion, leaving sibling notifications alone")
        XCTAssertTrue(
            promptCommands.contains { $0.contains("set_status grok Running") },
            "Expected running Grok prompt to mark Grok running, saw \(promptCommands)"
        )

        let completionCommandStart = state.commands.count
        let completingNotification = runGrokHook(
            "notification",
            input: #"{"sessionId":"\#(completingSessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 1.0s."}"#
        )
        XCTAssertFalse(completingNotification.timedOut, completingNotification.stderr)
        XCTAssertEqual(completingNotification.status, 0, completingNotification.stderr)
        XCTAssertEqual(completingNotification.stdout, "{}\n")

        let completionCommands = Array(state.commands.dropFirst(completionCommandStart))
        XCTAssertTrue(
            completionCommands.contains {
                $0.contains("notify_target_async \(workspaceId) \(completingSurfaceId) Grok|Completed|Task completed")
            },
            "Expected completing Grok session to notify its own surface, saw \(completionCommands)"
        )
        XCTAssertFalse(
            completionCommands.contains { $0.contains("set_status grok Idle") },
            "Completing Grok session must not reset the shared Grok status while a sibling session is running, saw \(completionCommands)"
        )
    }

    func testGrokCompletionResetsStatusWhenSnapshotReplaySiblingRunningRecordHasDeadPID() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("grok-stale-sibling-status")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-stale-sibling-status-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let staleSurfaceId = "22222222-2222-2222-2222-222222222222"
        let completingSurfaceId = "33333333-3333-3333-3333-333333333333"
        let staleSessionId = "grok-stale-running"
        let completingSessionId = "grok-session-completing"
        let deadPID = 999_999

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let now = Date().timeIntervalSince1970
        let storeURL = root.appendingPathComponent("grok-hook-sessions.json", isDirectory: false)
        let storePayload: [String: Any] = [
            "version": 1,
            "sessions": [
                staleSessionId: [
                    "sessionId": staleSessionId,
                    "workspaceId": workspaceId,
                    "surfaceId": staleSurfaceId,
                    "cwd": root.path,
                    "pid": deadPID,
                    "runtimeStatus": "running",
                    "startedAt": now,
                    "updatedAt": now,
                ],
            ],
        ]
        let storeData = try JSONSerialization.data(withJSONObject: storePayload, options: [.prettyPrinted, .sortedKeys])
        try storeData.write(to: storeURL)

        let environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": completingSurfaceId,
            "CMUX_AGENT_HOOK_ROUTE_SNAPSHOT": "1",
        ]

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return "OK"
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "agent.resolve_delivery_target":
                return self.v2Response(
                    id: id,
                    ok: true,
                    result: [
                        "source": "surface",
                        "workspace_id": workspaceId,
                        "surface_id": completingSurfaceId,
                    ]
                )
            case "surface.list":
                return self.v2Response(
                    id: id,
                    ok: true,
                    result: [
                        "surfaces": [
                            ["id": staleSurfaceId, "ref": "surface:1", "focused": false],
                            ["id": completingSurfaceId, "ref": "surface:2", "focused": true],
                        ],
                    ]
                )
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: [
                    "code": "unrecognized_method", "message": "Unexpected method: \(method)",
                ])
            }
        }
        let completion = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "notification"],
            environment: environment,
            standardInput: #"{"sessionId":"\#(completingSessionId)","cwd":"\#(root.path)","hookEventName":"Notification","message":"Turn complete in 1.0s."}"#,
            timeout: 5
        )
        wait(for: [serverHandled], timeout: 5)

        XCTAssertFalse(completion.timedOut, completion.stderr)
        XCTAssertEqual(completion.status, 0, completion.stderr)
        XCTAssertEqual(completion.stdout, "{}\n")

        XCTAssertTrue(
            state.commands.contains { $0.contains("set_status grok Idle") },
            "Dead PID running records must not keep the shared Grok status running, saw \(state.commands)"
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let staleSession = try XCTUnwrap(sessions[staleSessionId] as? [String: Any])
        XCTAssertNil(
            staleSession["runtimeStatus"],
            "Dead PID running records should be cleared when they are ignored"
        )
    }

    func writeGrokAssistantTranscript(
        grokHome: URL,
        cwd: String,
        sessionId: String,
        text: String
    ) throws {
        let sessionURL = grokHome
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(grokEncodedSessionCWD(cwd), isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionURL, withIntermediateDirectories: true)
        let payload: [String: Any] = ["type": "assistant", "content": text]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let line = String(decoding: data, as: UTF8.self) + "\n"
        try line.write(
            to: sessionURL.appendingPathComponent("chat_history.jsonl", isDirectory: false),
            atomically: true,
            encoding: .utf8
        )
    }

    func grokEncodedSessionCWD(_ cwd: String) -> String {
        var encoded = ""
        for byte in cwd.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2D
                || byte == 0x2E
                || byte == 0x5F
                || byte == 0x7E
            if isUnreserved {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }

    func testGrokHookInstallRoutesNotificationEventToNotificationSubcommand() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-hook-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyHookURL = root
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("cmux.json", isDirectory: false)
        try FileManager.default.createDirectory(at: legacyHookURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyHookJSON: [String: Any] = [
            "hooks": [
                "PostToolUse": [
                    [
                        "hooks": [
                            [
                                "command": "[ -n \"$CMUX_SURFACE_ID\" ] && [ \"$CMUX_GROK_HOOKS_DISABLED\" != \"1\" ] && command -v cmux >/dev/null 2>&1 && cmux hooks feed --source grok --event PostToolUse || echo '{}'",
                                "timeout": 120,
                                "type": "command",
                            ],
                        ],
                    ],
                ],
                "Stop": [
                    [
                        "hooks": [
                            [
                                "command": "[ -n \"$CMUX_SURFACE_ID\" ] && [ \"$CMUX_GROK_HOOKS_DISABLED\" != \"1\" ] && command -v cmux >/dev/null 2>&1 && cmux hooks grok stop || echo '{}'",
                                "timeout": 5,
                                "type": "command",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: legacyHookJSON, options: [.prettyPrinted, .sortedKeys])
            .write(to: legacyHookURL, options: .atomic)

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_SOCKET_PATH": makeSocketPath("grok-install"),
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let hookURL = root
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("cmux-session.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let notificationGroups = try XCTUnwrap(hooks["Notification"] as? [[String: Any]])
        let notificationCommands = notificationGroups
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }
        let notificationTimeouts = notificationGroups
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["timeout"] as? Int }
        let preToolUseGroups = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        let preToolUseTimeouts = preToolUseGroups
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["timeout"] as? Int }
        let allCommands = hooks.values
            .compactMap { $0 as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }

        XCTAssertTrue(
            notificationCommands.contains { $0.contains("hooks enqueue grok notification") },
            "Expected Grok Notification to use queued admission, saw \(notificationCommands)"
        )
        XCTAssertFalse(
            notificationCommands.contains { $0.contains("hooks grok stop") },
            "Grok Notification should not use the generic stop handler, saw \(notificationCommands)"
        )
        XCTAssertEqual(notificationTimeouts, [5])
        XCTAssertEqual(preToolUseTimeouts, [120])
        XCTAssertFalse(
            allCommands.contains { $0.contains("[ -n \"$CMUX_SURFACE_ID\" ]") },
            "Grok strips CMUX_* from hook subprocesses, so installed commands must not gate on CMUX_SURFACE_ID. Saw \(allCommands)"
        )
        XCTAssertFalse(
            allCommands.contains { $0.contains("$CMUX_") },
            "Grok treats $VAR references as required hook environment, so installed commands must avoid CMUX variable interpolation. Saw \(allCommands)"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: legacyHookURL.path),
            "Expected setup to remove legacy cmux-owned Grok hook file"
        )
    }

    func testGrokHookInstallPinsInstallingCLIAndSocketWithoutCMUXInterpolation() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-hook-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pinnedCLI = root.appendingPathComponent("cmux pinned dev cli", isDirectory: false)
        let captureURL = root.appendingPathComponent("arguments.txt", isDirectory: false)
        try makeCodexHookExecutableShellFile(at: pinnedCLI, lines: [
            "#!/bin/sh",
            "{ printf 'pinned:%s\\n' \"${CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC:-missing}\"; printf '%s\\n' \"$@\"; } > \"$CMUX_TEST_CAPTURE\"",
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pinnedCLI.path)

        let socketPath = makeSocketPath("grok-pin")
        let listenerFD = try bindUnixSocket(at: socketPath)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
        }
        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_BUNDLED_CLI_PATH": pinnedCLI.path,
                "CMUX_SOCKET_PATH": socketPath,
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let hookURL = root
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("cmux-session.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let allCommands = hooks.values
            .compactMap { $0 as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }

        XCTAssertFalse(allCommands.isEmpty)
        XCTAssertTrue(
            allCommands.allSatisfy { $0.contains("cmux-grok-hook-v2") },
            "Expected installed Grok hooks to carry the owned-hook marker, saw \(allCommands)"
        )
        XCTAssertTrue(
            allCommands.allSatisfy { $0.contains("'\(pinnedCLI.path)'") },
            "Expected installed Grok hooks to pin the installing CLI path, saw \(allCommands)"
        )
        XCTAssertTrue(
            allCommands.allSatisfy { $0.contains("--socket '\(socketPath)'") },
            "Expected installed Grok hooks to pin the installing socket path, saw \(allCommands)"
        )
        let notificationCommand = try XCTUnwrap(
            allCommands.first { $0.contains("hooks enqueue grok notification") }
        )
        let ambientCLI = root.appendingPathComponent("cmux ambient '$ cli\n", isDirectory: false)
        try makeCodexHookExecutableShellFile(at: ambientCLI, lines: [
            "#!/bin/sh",
            "{ printf 'ambient:%s\\n' \"${CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC:-missing}\"; printf '%s\\n' \"$@\"; } > \"$CMUX_TEST_CAPTURE\"",
        ])
        let failedAmbientCLI = root.appendingPathComponent("cmux failed ambient", isDirectory: false)
        try makeCodexHookExecutableShellFile(at: failedAmbientCLI, lines: ["#!/bin/sh", "exit 1"])
        let ambientSocketPath = socketPath + "\n"
        let ambientSocketFD = try bindUnixSocket(at: ambientSocketPath)
        defer {
            Darwin.close(ambientSocketFD)
            unlink(ambientSocketPath)
        }
        func capture(_ route: String, socket: String) -> String {
            "\(route):0.5\n--socket\n\(socket)\nhooks\nenqueue\ngrok\nnotification\n"
        }
        let cases: [(name: String, cli: String?, socket: String?, expected: String)] = [
            ("sanitized environment", nil, nil, capture("pinned", socket: socketPath)),
            ("live launching terminal", ambientCLI.path, ambientSocketPath, capture("ambient", socket: ambientSocketPath)),
            ("stale launching socket", ambientCLI.path, ambientSocketPath + ".missing", capture("pinned", socket: socketPath)),
            ("failed launching CLI", failedAmbientCLI.path, ambientSocketPath, capture("pinned", socket: socketPath)),
        ]
        for testCase in cases {
            var environment = [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_TEST_CAPTURE": captureURL.path,
            ]
            environment["CMUX_BUNDLED_CLI_PATH"] = testCase.cli
            environment["CMUX_SOCKET_PATH"] = testCase.socket
            for shellOptions in ["-c", "-ec"] {
                try? FileManager.default.removeItem(at: captureURL)
                let execution = runProcess(
                    executablePath: "/bin/sh",
                    arguments: [shellOptions, notificationCommand],
                    environment: environment,
                    timeout: 2
                )
                XCTAssertFalse(execution.timedOut, "\(testCase.name) \(shellOptions): \(execution.stderr)")
                XCTAssertEqual(execution.status, 0, "\(testCase.name) \(shellOptions): \(execution.stderr)")
                XCTAssertEqual(
                    try String(contentsOf: captureURL, encoding: .utf8),
                    testCase.expected,
                    "\(testCase.name) \(shellOptions)"
                )
            }
        }
    }

    func testGrokHookInstallPreservesUserWrappedLegacyCommands() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-hook-preserve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyHookURL = root
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("cmux.json", isDirectory: false)
        try FileManager.default.createDirectory(at: legacyHookURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let preservedCommand = "bash -lc 'cmux hooks grok notification && ~/bin/after-grok'"
        let legacyHookJSON: [String: Any] = [
            "hooks": [
                "Notification": [
                    [
                        "hooks": [
                            [
                                "command": preservedCommand,
                                "timeout": 10,
                                "type": "command",
                            ],
                            [
                                "command": "[ \"$CMUX_GROK_HOOKS_DISABLED\" != \"1\" ] && command -v cmux >/dev/null 2>&1 && cmux hooks grok notification || echo '{}'",
                                "timeout": 10,
                                "type": "command",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: legacyHookJSON, options: [.prettyPrinted, .sortedKeys])
            .write(to: legacyHookURL, options: .atomic)

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_SOCKET_PATH": makeSocketPath("grok-preserve"),
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacyHookURL)) as? [String: Any])
        let hooks = try XCTUnwrap(legacyJSON["hooks"] as? [String: Any])
        let notificationGroups = try XCTUnwrap(hooks["Notification"] as? [[String: Any]])
        let commands = notificationGroups
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }

        XCTAssertEqual(commands, [preservedCommand])
        XCTAssertFalse(
            commands.contains { $0.hasPrefix("[ \"$CMUX_GROK_HOOKS_DISABLED\"") },
            "Expected setup to remove only exact cmux-owned legacy commands, saw \(commands)"
        )
    }

    func testGrokHookInstallPreservesLegacyFileMetadataWhenPruningOwnedHooks() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-hook-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyHookURL = root
            .appendingPathComponent(".grok", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("cmux.json", isDirectory: false)
        try FileManager.default.createDirectory(at: legacyHookURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let legacyHookJSON: [String: Any] = [
            "version": 1,
            "hooks": [
                "Notification": [
                    [
                        "hooks": [
                            [
                                "command": "[ \"$CMUX_GROK_HOOKS_DISABLED\" != \"1\" ] && command -v cmux >/dev/null 2>&1 && cmux hooks grok notification || echo '{}'",
                                "timeout": 10,
                                "type": "command",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: legacyHookJSON, options: [.prettyPrinted, .sortedKeys])
            .write(to: legacyHookURL, options: .atomic)

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_SOCKET_PATH": makeSocketPath("grok-metadata"),
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacyHookURL)) as? [String: Any])
        XCTAssertEqual(legacyJSON["version"] as? Int, 1)
        XCTAssertNil(legacyJSON["hooks"])
    }

    func testCodexHookInstallPrefersLaunchingAppBundledCLI() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-hook-install-\(UUID().uuidString)", isDirectory: true)
        let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let previousBundledHookCommand = "cmux_cli=\"${CMUX_BUNDLED_CLI_PATH:-}\"; if [ -z \"$cmux_cli\" ] || [ ! -x \"$cmux_cli\" ]; then cmux_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi; [ -n \"$CMUX_SURFACE_ID\" ] && [ \"$CMUX_CODEX_HOOKS_DISABLED\" != \"1\" ] && [ -n \"$cmux_cli\" ] && \"$cmux_cli\" hooks codex prompt-submit || echo '{}'"
        let legacyHookJSON: [String: Any] = [
            "hooks": [
                "UserPromptSubmit": [
                    [
                        "hooks": [
                            [
                                "command": previousBundledHookCommand,
                                "timeout": 5000,
                                "type": "command",
                            ],
                        ],
                    ],
                    [
                        "hooks": [
                            [
                                "command": previousBundledHookCommand,
                                "timeout": 5000,
                                "type": "command",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: legacyHookJSON, options: [.prettyPrinted, .sortedKeys])
            .write(to: codexHome.appendingPathComponent("hooks.json", isDirectory: false), options: .atomic)

        let inheritedEnvironment = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root
                .appendingPathComponent("inherited-app-host", isDirectory: true).path,
            "XDG_CONFIG_HOME": root
                .appendingPathComponent("inherited-app-host/.config", isDirectory: true).path,
            "CMUX_APP_HOST_ISOLATION_REQUIRED": "1",
            "CODEX_HOME": codexHome.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        let environmentResult = runProcess(
            executablePath: "/usr/bin/env",
            arguments: [],
            environment: inheritedEnvironment,
            timeout: 5
        )
        XCTAssertEqual(environmentResult.status, 0, environmentResult.stderr)
        let childEnvironment = Set(environmentResult.stdout.split(separator: "\n").map(String.init))
        XCTAssertTrue(childEnvironment.contains("CFFIXED_USER_HOME=\(root.path)"))
        XCTAssertTrue(childEnvironment.contains("XDG_CONFIG_HOME=\(root.path)/.config"))

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "install", "--yes"],
            environment: inheritedEnvironment,
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let hookURL = codexHome.appendingPathComponent("hooks.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hookURL)) as? [String: Any])
        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let allCommands = hooks.values
            .compactMap { $0 as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }
        let commandBodies = allCommands + allCommands.compactMap { FileManager.default.fileExists(atPath: $0) ? try? String(contentsOf: URL(fileURLWithPath: $0), encoding: .utf8) : nil }
        XCTAssertTrue(
            commandBodies.contains {
                $0.contains("CMUX_BUNDLED_CLI_PATH")
                    && $0.contains("\"$cmux_cli\" --socket \"$CMUX_SOCKET_PATH\" hooks enqueue codex prompt-submit")
            },
            "Codex hooks should route through the launching app's bundled CLI, saw \(commandBodies)"
        )
        XCTAssertFalse(
            commandBodies.contains { $0.contains("command -v cmux >/dev/null 2>&1 && cmux hooks codex") },
            "Codex hooks must not use the reload-global cmux shim directly, saw \(commandBodies)"
        )
        XCTAssertFalse(
            commandBodies.contains { $0 == previousBundledHookCommand },
            "Codex setup should replace bundled-CLI hooks that did not pin CMUX_SOCKET_PATH, saw \(commandBodies)"
        )
        XCTAssertEqual(
            commandBodies.filter { $0.contains("hooks enqueue codex prompt-submit") }.count,
            1,
            "Codex setup should collapse duplicate cmux-owned prompt hooks to one entry, saw \(allCommands)"
        )
    }

    func testGrokHookInstallRejectsFileAtHooksDirectory() throws {
        let cliPath = try bundledCLIPath()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-grok-hook-file-dir-\(UUID().uuidString)", isDirectory: true)
        let grokRoot = root.appendingPathComponent("custom-grok-home", isDirectory: true)
        let hooksPath = grokRoot.appendingPathComponent("hooks", isDirectory: false)
        try FileManager.default.createDirectory(at: grokRoot, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: hooksPath)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "grok", "install", "--yes"],
            environment: [
                "HOME": root.path,
                "GROK_HOME": grokRoot.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "CMUX_SOCKET_PATH": makeSocketPath("grok-file-dir"),
                "CMUX_CLI_SENTRY_DISABLED": "1",
            ],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertNotEqual(result.status, 0, result.stdout)
        XCTAssertTrue(
            result.stderr.contains("cmux could not create the hooks directory: a file exists at \(hooksPath.path). Remove or rename the conflicting file, then run `cmux hooks setup` again."),
            result.stderr
        )
        XCTAssertFalse(
            result.stdout.contains("Required agent configuration is missing."),
            result.stdout
        )
        var isDirectory: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: hooksPath.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)
    }

    func runGenericHookPersistenceScenario(_ scenario: GenericHookPersistenceScenario) throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("hook-\(scenario.agent)")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-\(scenario.agent)-hook-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"

        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        if scenario.existingLaunchArguments != nil || scenario.existingLaunchEnvironment != nil {
            let now = Date().timeIntervalSince1970
            var existingLaunchCommand: [String: Any] = [
                "launcher": scenario.agent,
                "executablePath": scenario.executable,
                "arguments": scenario.existingLaunchArguments ?? [],
                "workingDirectory": workspace.path,
                "source": "environment",
            ]
            if let existingLaunchEnvironment = scenario.existingLaunchEnvironment {
                existingLaunchCommand["environment"] = existingLaunchEnvironment
            }
            if let existingLaunchRejectionReason = scenario.existingLaunchRejectionReason {
                existingLaunchCommand["rejectionReason"] = existingLaunchRejectionReason
            }
            let existingStore: [String: Any] = [
                "version": 1,
                "sessions": [
                    scenario.sessionId: [
                        "sessionId": scenario.sessionId,
                        "workspaceId": workspaceId,
                        "surfaceId": surfaceId,
                        "cwd": workspace.path,
                        "startedAt": now,
                        "updatedAt": now,
                        "launchCommand": existingLaunchCommand,
                    ],
                ],
            ]
            let existingData = try JSONSerialization.data(withJSONObject: existingStore, options: [.sortedKeys])
            try existingData.write(
                to: root.appendingPathComponent("\(scenario.agent)-hook-sessions.json", isDirectory: false),
                options: .atomic
            )
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else {
                return "OK"
            }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "agent.resolve_delivery_target":
                // The rejected-follow-up scenario supplies a deliberately dead PID. Resolve that
                // fixture identity so the hook reaches the persistence path instead of spending its
                // entire timeout probing an unavailable process.
                let params = payload["params"] as? [String: Any] ?? [:]
                if scenario.resolveAnyPID, params["pid"] is NSNumber {
                    return self.v2Response(
                        id: id,
                        ok: true,
                        result: [
                            "workspace_id": workspaceId,
                            "surface_id": surfaceId,
                            "source": "pid",
                        ]
                    )
                }
                if let pid = params["pid"] as? NSNumber, pid.intValue == 999999999 {
                    return self.v2Response(
                        id: id,
                        ok: true,
                        result: [
                            "workspace_id": workspaceId,
                            "surface_id": surfaceId,
                            "source": "pid",
                        ]
                    )
                }
                return self.v2Response(
                    id: id,
                    ok: false,
                    error: ["code": "unrecognized_method", "message": "unexpected resolver probe"]
                )
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        var environment: [String: String] = [
            "HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": workspace.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_AGENT_LAUNCH_KIND": scenario.agent,
            "CMUX_AGENT_LAUNCH_EXECUTABLE": scenario.executable,
            "CMUX_AGENT_LAUNCH_ARGV_B64": base64NULSeparated(scenario.launchArguments),
            "CMUX_AGENT_LAUNCH_CWD": workspace.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        for (key, value) in scenario.extraEnvironment {
            environment[key] = value
        }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", scenario.agent, scenario.subcommand],
            environment: environment,
            standardInput: #"{"session_id":"\#(scenario.sessionId)","cwd":"\#(workspace.path)","hook_event_name":"SessionStart"}"#,
            timeout: 5
        )

        wait(for: [serverHandled], timeout: 5)
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout, "{}\n")

        let storeURL = root.appendingPathComponent("\(scenario.agent)-hook-sessions.json", isDirectory: false)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let sessions = try XCTUnwrap(json["sessions"] as? [String: Any])
        let session = try XCTUnwrap(sessions[scenario.sessionId] as? [String: Any])
        XCTAssertEqual(session["workspaceId"] as? String, workspaceId)
        XCTAssertEqual(session["surfaceId"] as? String, surfaceId)
        XCTAssertEqual(session["cwd"] as? String, workspace.path)

        let launchCommand = try XCTUnwrap(session["launchCommand"] as? [String: Any])
        XCTAssertEqual(launchCommand["launcher"] as? String, scenario.agent)
        // A malformed trusted capture has no independently validated executable path. Keeping
        // that path would make an argv-less rejection look actionable to a later restore.
        if scenario.expectedRejectionReason == "argvDecodeFailed" || !scenario.expectExecutablePath {
            XCTAssertNil(launchCommand["executablePath"])
        } else {
            XCTAssertEqual(launchCommand["executablePath"] as? String, scenario.executable)
        }
        XCTAssertEqual(launchCommand["arguments"] as? [String], scenario.expectedArguments)
        XCTAssertEqual(launchCommand["workingDirectory"] as? String, workspace.path)
        XCTAssertEqual(launchCommand["environment"] as? [String: String], scenario.expectedEnvironment)
        if let expectedSource = scenario.expectedSource {
            XCTAssertEqual(launchCommand["source"] as? String, expectedSource)
        }
        if let expectedRejectionReason = scenario.expectedRejectionReason {
            XCTAssertEqual(launchCommand["rejectionReason"] as? String, expectedRejectionReason)
        }
        if scenario.expectedRejectionReason == "nativeProcessDoesNotDescribeKind" {
            let launchData = try JSONSerialization.data(withJSONObject: launchCommand, options: [])
            let decoded = try JSONDecoder().decode(AgentLaunchCommand.self, from: launchData)
            XCTAssertFalse(
                decoded.isRejectedCapture,
                "a PID-only mismatch must keep the env-only fallback eligible for restore"
            )
        }
        if let existingLaunchArguments = scenario.existingLaunchArguments,
           !existingLaunchArguments.isEmpty {
            XCTAssertNil(
                launchCommand["rejectionReason"],
                "a rejected follow-up must not add a rejection marker to the preserved argv"
            )
            let resumeSetRequests = state.commands.compactMap { command -> [String: Any]? in
                guard let payload = self.jsonObject(command),
                      payload["method"] as? String == "surface.resume.set" else {
                    return nil
                }
                return payload["params"] as? [String: Any]
            }
            let resumeParams = try XCTUnwrap(
                resumeSetRequests.last,
                "a rejected follow-up must retain the existing resume binding"
            )
            XCTAssertTrue(
                (resumeParams["command"] as? String)?.contains("stable-model") == true,
                "the preserved argv must remain the authoritative resume command: \(resumeParams)"
            )
            XCTAssertFalse(
                state.commands.contains { command in
                    self.jsonObject(command)?["method"] as? String == "surface.resume.clear"
                },
                "a rejected follow-up must not clear a richer existing binding: \(state.commands)"
            )
        }
        if scenario.existingLaunchEnvironment != nil {
            XCTAssertEqual(
                launchCommand["rejectionReason"] as? String,
                scenario.existingLaunchRejectionReason,
                "a classified rejection must not replace a safe argv-less fallback"
            )
            XCTAssertFalse(
                state.commands.contains { command in
                    self.jsonObject(command)?["method"] as? String == "surface.resume.clear"
                },
                "a classified rejection must not clear an argv-less fallback binding: \(state.commands)"
            )
        }

        if scenario.agent == "kiro" {
            let resumeSetRequests = state.commands.compactMap { command -> [String: Any]? in
                guard let payload = self.jsonObject(command),
                      payload["method"] as? String == "surface.resume.set" else {
                    return nil
                }
                return payload["params"] as? [String: Any]
            }
            XCTAssertEqual(resumeSetRequests.count, 1, state.commands.joined(separator: "\n"))
            let params = try XCTUnwrap(resumeSetRequests.first)
            XCTAssertEqual(params["kind"] as? String, "kiro")
            XCTAssertEqual(params["checkpoint_id"] as? String, scenario.sessionId)
            XCTAssertEqual(params["auto_resume"] as? Bool, true)
            XCTAssertEqual(
                params["command"] as? String,
                "cd -- '\(workspace.path)' 2>/dev/null || [ ! -d '\(workspace.path)' ] && '\(scenario.executable)' 'chat' '--resume-id' '\(scenario.sessionId)' '--agent' 'cmux' '--trust-tools' 'fs_read,fs_write'"
            )
            XCTAssertEqual(params["environment"] as? [String: String], scenario.expectedEnvironment)
            XCTAssertFalse(
                state.commands.contains { command in
                    self.jsonObject(command)?["method"] as? String == "surface.resume.clear"
                },
                "Kiro should publish a resume binding instead of clearing it: \(state.commands)"
            )
        }

        if scenario.agent == "antigravity" {
            let resumeSetRequests = state.commands.compactMap { command -> [String: Any]? in
                guard let payload = self.jsonObject(command),
                      payload["method"] as? String == "surface.resume.set" else {
                    return nil
                }
                return payload["params"] as? [String: Any]
            }
            XCTAssertEqual(resumeSetRequests.count, 1, state.commands.joined(separator: "\n"))
            let params = try XCTUnwrap(resumeSetRequests.first)
            XCTAssertEqual(params["kind"] as? String, "antigravity")
            XCTAssertEqual(params["checkpoint_id"] as? String, scenario.sessionId)
            XCTAssertEqual(params["auto_resume"] as? Bool, true)
            let resumeCommand = try XCTUnwrap(params["command"] as? String)
            XCTAssertTrue(resumeCommand.contains("/bin/sh -c"), resumeCommand)
            XCTAssertTrue(resumeCommand.contains("CMUX_AGY_WRAPPER_SHIM"), resumeCommand)
            XCTAssertTrue(resumeCommand.contains(scenario.executable), resumeCommand)
            var expectedResumeEnvironment = scenario.expectedEnvironment ?? [:]
            expectedResumeEnvironment["CMUX_CUSTOM_ANTIGRAVITY_PATH"] = scenario.executable
            XCTAssertEqual(params["environment"] as? [String: String], expectedResumeEnvironment)
            XCTAssertFalse(
                state.commands.contains { command in
                    self.jsonObject(command)?["method"] as? String == "surface.resume.clear"
                },
                "Antigravity should publish a resume binding instead of clearing it: \(state.commands)"
            )
        }
    }

    /// G2 (https://github.com/manaflow-ai/cmux/issues/5350): plain `codex` under the subrouter account
    /// manager points CODEX_HOME at ~/.codex-accounts/<account>, not ~/.codex. When the launch argv
    /// can't be captured (no CMUX_AGENT_LAUNCH_ARGV_B64 and an exited PID), the session record used to
    /// drop CODEX_HOME, so the resume/fork binding fell back to a bare `codex resume <id>` against the
    /// default home and failed with "No saved session found". The hook must still carry the captured
    /// CODEX_HOME into the resume binding's environment.
    func testCodexHookPreservesCodexHomeWhenLaunchCommandUnavailable() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("codex-home")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-home-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "codex-home-session"
        let ttyName = "ttys301"
        let codexHomeURL = root.appendingPathComponent("codex-accounts/work", isDirectory: true)
        let codexHome = codexHomeURL.path
        let transcriptURL = codexHomeURL
            .appendingPathComponent("sessions/2026/08/26/rollout-\(sessionId).jsonl", isDirectory: false)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeCodexResumeTranscript(at: transcriptURL, sessionID: sessionId)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        // A reaped, definitely-exited PID forces the no-argv capture path: processArguments() returns
        // nil for a dead process, so the hook can only carry CODEX_HOME via the env-only record.
        let deadHelper = Process()
        deadHelper.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try deadHelper.run()
        deadHelper.waitUntilExit()
        let deadPID = Int(deadHelper.processIdentifier)

        let now = Date().timeIntervalSince1970
        let store: [String: Any] = [
            "version": 1,
            "sessions": [
                sessionId: [
                    "sessionId": sessionId,
                    "workspaceId": workspaceId,
                    "surfaceId": surfaceId,
                    "cwd": root.path,
                    "startedAt": now,
                    "updatedAt": now,
                    "pid": deadPID,
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: store, options: [.prettyPrinted])
            .write(to: root.appendingPathComponent("codex-hook-sessions.json"), options: .atomic)

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "debug.terminals":
                return self.v2Response(
                    id: id, ok: true,
                    result: ["terminals": [["tty": ttyName, "workspace_id": workspaceId, "surface_id": surfaceId]]]
                )
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(
                    id: id, ok: false,
                    error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"]
                )
            }
        }

        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["CMUX_SOCKET_PATH"] = socketPath
        environment["CMUX_WORKSPACE_ID"] = workspaceId
        environment["CMUX_SURFACE_ID"] = surfaceId
        environment["CMUX_CLI_TTY_NAME"] = ttyName
        environment["CMUX_AGENT_HOOK_STATE_DIR"] = root.path
        environment["CMUX_CLI_SENTRY_DISABLED"] = "1"
        environment["CODEX_HOME"] = codexHome
        for key in ["CMUX_AGENT_LAUNCH_KIND", "CMUX_AGENT_LAUNCH_EXECUTABLE", "CMUX_AGENT_LAUNCH_ARGV_B64", "CMUX_AGENT_LAUNCH_CWD"] {
            environment.removeValue(forKey: key)
        }

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "prompt-submit"],
            environment: environment,
            standardInput: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","transcript_path":"\#(transcriptURL.path)","hook_event_name":"UserPromptSubmit","prompt":"continue"}"#,
            timeout: 5
        )

        wait(for: [serverHandled], timeout: 5)
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let resumeRequests = state.snapshot().compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "surface.resume.set" else { return nil }
            return payload["params"] as? [String: Any]
        }
        let params = try XCTUnwrap(resumeRequests.last, "expected a surface.resume.set; saw \(state.snapshot())")
        let boundEnvironment = params["environment"] as? [String: String]
        XCTAssertEqual(
            boundEnvironment?["CODEX_HOME"], codexHome,
            "resume binding must carry the captured CODEX_HOME; params=\(params)"
        )
        let command = try XCTUnwrap(params["command"] as? String)
        XCTAssertTrue(command.contains("'resume' '\(sessionId)'"), command)

        // The env-only record must also be PERSISTED to the hook session store (its arguments are
        // empty, so the store's "only assign launchCommand when arguments is non-empty" gate would
        // otherwise drop it) — a later fork/resume that reads the store rather than re-deriving from a
        // live hook env still needs CODEX_HOME.
        let storeURL = root.appendingPathComponent("codex-hook-sessions.json")
        let storeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let sessions = try XCTUnwrap(storeJSON["sessions"] as? [String: Any])
        let persisted = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        let persistedLaunch = try XCTUnwrap(
            persisted["launchCommand"] as? [String: Any],
            "env-only launchCommand must be persisted for the fork path"
        )
        XCTAssertEqual(
            persistedLaunch["source"] as? String,
            "environment",
            "an unavailable PID must keep the historical env-only fallback source"
        )
        // With no cmux capture, the hook's inferred PID is whatever process ran it (the test host
        // here), so the recorded ground is argvUnavailable or a PID-only mismatch. Either way it
        // must be a diagnostic ground, not a positive capture rejection that would quarantine the
        // env-only fallback.
        let persistedReason = try XCTUnwrap(
            (persistedLaunch["rejectionReason"] as? String).map(AgentLaunchCaptureRejectionReason.init(rawValue:)),
            "an argv-less record must name its ground"
        )
        XCTAssertFalse(
            persistedReason.isPositiveCaptureRejection,
            "an unavailable PID should be distinguishable from a positively rejected capture; got \(persistedReason.rawValue)"
        )
        XCTAssertEqual(
            (persistedLaunch["environment"] as? [String: String])?["CODEX_HOME"], codexHome,
            "persisted launchCommand must carry CODEX_HOME"
        )
    }

    /// G3 (https://github.com/manaflow-ai/cmux/issues/5333): the codex surface jumble. CMUX_SURFACE_ID
    /// can be leaked into the hook env as the operator's FOCUSED pane rather than the agent's own pane.
    /// When the agent process's controlling TTY is bound to a different, accessible surface in the same
    /// workspace, that TTY is ground truth and must override the leaked env surface — otherwise the
    /// session routes to the wrong pane and the no-pid-gate resume binding persists it across reload.
    func testCodexHookOverridesLeakedEnvSurfaceWithProcessTTYBinding() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("codex-surface")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-surface-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let leakedSurfaceId = "22222222-2222-2222-2222-222222222222"   // env CMUX_SURFACE_ID (wrong)
        let ttySurfaceId = "33333333-3333-3333-3333-333333333333"      // the agent's real pane
        let sessionId = "codex-surface-session"
        let ttyName = "ttys302"
        let codexHomeURL = root.appendingPathComponent(".codex", isDirectory: true)
        let transcriptURL = codexHomeURL
            .appendingPathComponent("sessions/2026/08/26/rollout-\(sessionId).jsonl", isDirectory: false)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeCodexResumeTranscript(at: transcriptURL, sessionID: sessionId)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                // Both surfaces are accessible in this workspace, so the env surface is "valid" — the
                // only thing distinguishing the right pane is the TTY binding.
                return self.v2Response(
                    id: id, ok: true,
                    result: ["surfaces": [
                        ["id": leakedSurfaceId, "ref": "surface:1", "focused": true],
                        ["id": ttySurfaceId, "ref": "surface:2", "focused": false],
                    ]]
                )
            case "debug.terminals":
                return self.v2Response(
                    id: id, ok: true,
                    result: ["terminals": [["tty": ttyName, "workspace_id": workspaceId, "surface_id": ttySurfaceId]]]
                )
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(
                    id: id, ok: false,
                    error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"]
                )
            }
        }

        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["CMUX_SOCKET_PATH"] = socketPath
        environment["CMUX_WORKSPACE_ID"] = workspaceId
        environment["CMUX_SURFACE_ID"] = leakedSurfaceId
        environment["CMUX_CLI_TTY_NAME"] = ttyName
        environment["CMUX_AGENT_HOOK_STATE_DIR"] = root.path
        environment["CMUX_CLI_SENTRY_DISABLED"] = "1"
        environment["CODEX_HOME"] = codexHomeURL.path
        environment["CMUX_AGENT_LAUNCH_KIND"] = "codex"
        environment["CMUX_AGENT_LAUNCH_EXECUTABLE"] = "/usr/local/bin/codex"
        environment["CMUX_AGENT_LAUNCH_CWD"] = root.path
        environment["CMUX_AGENT_LAUNCH_ARGV_B64"] = base64NULSeparated(["/usr/local/bin/codex"])

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "prompt-submit"],
            environment: environment,
            standardInput: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","transcript_path":"\#(transcriptURL.path)","hook_event_name":"UserPromptSubmit","prompt":"continue"}"#,
            timeout: 5
        )

        wait(for: [serverHandled], timeout: 5)
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let resumeRequests = state.snapshot().compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "surface.resume.set" else { return nil }
            return payload["params"] as? [String: Any]
        }
        let params = try XCTUnwrap(resumeRequests.last, "expected a surface.resume.set; saw \(state.snapshot())")
        XCTAssertEqual(
            params["surface_id"] as? String, ttySurfaceId,
            "PID/TTY ground truth must override the leaked env CMUX_SURFACE_ID; params=\(params)"
        )
    }

    /// G3 stale-env variant (https://github.com/manaflow-ai/cmux/issues/5333): when the ambient
    /// CMUX_SURFACE_ID is stale/invalid (the surface was closed, or belongs to another workspace) it no
    /// longer resolves to an accessible surface. That must NOT abort hook routing — the agent's own
    /// TTY-bound pane is valid, so the hook recovers and still publishes the resume binding there
    /// instead of no-op'ing (which would silently lose the session across reload).
    func testCodexHookRecoversFromStaleEnvSurfaceViaProcessTTYBinding() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("codex-stale")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-stale-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let staleSurfaceId = "22222222-2222-2222-2222-222222222222"   // env CMUX_SURFACE_ID, no longer exists
        let ttySurfaceId = "33333333-3333-3333-3333-333333333333"      // the agent's real, live pane
        let sessionId = "codex-stale-session"
        let ttyName = "ttys303"
        let codexHomeURL = root.appendingPathComponent(".codex", isDirectory: true)
        let transcriptURL = codexHomeURL
            .appendingPathComponent("sessions/2026/08/26/rollout-\(sessionId).jsonl", isDirectory: false)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeCodexResumeTranscript(at: transcriptURL, sessionID: sessionId)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                // The stale env surface is NOT listed — only the live TTY pane is accessible.
                return self.surfaceListResponse(id: id, surfaceId: ttySurfaceId)
            case "debug.terminals":
                return self.v2Response(
                    id: id, ok: true,
                    result: ["terminals": [["tty": ttyName, "workspace_id": workspaceId, "surface_id": ttySurfaceId]]]
                )
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(
                    id: id, ok: false,
                    error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"]
                )
            }
        }

        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["CMUX_SOCKET_PATH"] = socketPath
        environment["CMUX_WORKSPACE_ID"] = workspaceId
        environment["CMUX_SURFACE_ID"] = staleSurfaceId
        environment["CMUX_CLI_TTY_NAME"] = ttyName
        environment["CMUX_AGENT_HOOK_STATE_DIR"] = root.path
        environment["CMUX_CLI_SENTRY_DISABLED"] = "1"
        environment["CODEX_HOME"] = codexHomeURL.path
        environment["CMUX_AGENT_LAUNCH_KIND"] = "codex"
        environment["CMUX_AGENT_LAUNCH_EXECUTABLE"] = "/usr/local/bin/codex"
        environment["CMUX_AGENT_LAUNCH_CWD"] = root.path
        environment["CMUX_AGENT_LAUNCH_ARGV_B64"] = base64NULSeparated(["/usr/local/bin/codex"])

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "prompt-submit"],
            environment: environment,
            standardInput: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","transcript_path":"\#(transcriptURL.path)","hook_event_name":"UserPromptSubmit","prompt":"continue"}"#,
            timeout: 5
        )

        wait(for: [serverHandled], timeout: 5)
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let resumeRequests = state.snapshot().compactMap { command -> [String: Any]? in
            guard let payload = self.jsonObject(command),
                  payload["method"] as? String == "surface.resume.set" else { return nil }
            return payload["params"] as? [String: Any]
        }
        let params = try XCTUnwrap(
            resumeRequests.last,
            "stale ambient surface must not drop the hook; expected a surface.resume.set, saw \(state.snapshot())"
        )
        XCTAssertEqual(
            params["surface_id"] as? String, ttySurfaceId,
            "a stale ambient CMUX_SURFACE_ID must fall through to the TTY pane; params=\(params)"
        )
    }

    /// `codex exec` (and `review`, `login`, …) are non-restorable: AgentLaunchSanitizer rejects their
    /// argv so they never get a resume/fork binding. The CODEX_HOME env-only fallback must NOT bypass
    /// that — a captured-but-rejected argv keeps returning nil even when CODEX_HOME is present, so no
    /// env-only record is persisted for the one-shot command.
    func testCodexHookDoesNotPersistEnvOnlyRecordForNonRestorableExec() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("codex-exec")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-codex-exec-\(UUID().uuidString)", isDirectory: true)
        let workspaceId = "11111111-1111-1111-1111-111111111111"
        let surfaceId = "22222222-2222-2222-2222-222222222222"
        let sessionId = "codex-exec-session"
        let ttyName = "ttys304"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        let serverHandled = startMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "debug.terminals":
                return self.v2Response(
                    id: id, ok: true,
                    result: ["terminals": [["tty": ttyName, "workspace_id": workspaceId, "surface_id": surfaceId]]]
                )
            case "surface.resume.set", "surface.resume.clear":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(
                    id: id, ok: false,
                    error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"]
                )
            }
        }

        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["CMUX_SOCKET_PATH"] = socketPath
        environment["CMUX_WORKSPACE_ID"] = workspaceId
        environment["CMUX_SURFACE_ID"] = surfaceId
        environment["CMUX_CLI_TTY_NAME"] = ttyName
        environment["CMUX_AGENT_HOOK_STATE_DIR"] = root.path
        environment["CMUX_CLI_SENTRY_DISABLED"] = "1"
        environment["CODEX_HOME"] = root.appendingPathComponent("codex-accounts/work", isDirectory: true).path
        environment["CMUX_AGENT_LAUNCH_KIND"] = "codex"
        environment["CMUX_AGENT_LAUNCH_EXECUTABLE"] = "/usr/local/bin/codex"
        environment["CMUX_AGENT_LAUNCH_CWD"] = root.path
        // A captured but NON-RESTORABLE codex invocation: the sanitizer rejects `exec`.
        environment["CMUX_AGENT_LAUNCH_ARGV_B64"] = base64NULSeparated(["/usr/local/bin/codex", "exec", "do a one-shot task"])

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "codex", "prompt-submit"],
            environment: environment,
            standardInput: #"{"session_id":"\#(sessionId)","cwd":"\#(root.path)","hook_event_name":"UserPromptSubmit","prompt":"continue"}"#,
            timeout: 5
        )

        wait(for: [serverHandled], timeout: 5)
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        // Persist the rejection marker so reload cannot treat it as a plain default Codex hook.
        // Unwrapped rather than pattern-matched: a store the hook never wrote is a failure of
        // this test's subject, not a reason to skip its assertions.
        let data = try Data(contentsOf: root.appendingPathComponent("codex-hook-sessions.json"))
        let storeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sessions = try XCTUnwrap(storeJSON["sessions"] as? [String: Any])
        let persisted = try XCTUnwrap(sessions[sessionId] as? [String: Any])
        let launchCommand = try XCTUnwrap(persisted["launchCommand"] as? [String: Any])
        XCTAssertEqual(launchCommand["source"] as? String, "rejected")
        XCTAssertEqual(
            launchCommand["rejectionReason"] as? String,
            "sanitizerRejectedArgv",
            "a rejected capture must record the ground it was rejected on; launchCommand=\(launchCommand)"
        )
        let env = launchCommand["environment"] as? [String: String]
        XCTAssertNil(
            env?["CODEX_HOME"],
            "non-restorable codex exec must not persist an env-only CODEX_HOME record; launchCommand=\(persisted["launchCommand"] ?? "nil")"
        )
    }

    private func writeCodexResumeTranscript(at url: URL, sessionID: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let contents = #"""
        {"type":"session_meta","payload":{"id":"\#(sessionID)","source":"cli","originator":"codex-tui"}}
        {"type":"event_msg","payload":{"type":"task_complete"}}
        """#
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeHermesStateDatabase(
        homeDirectory: URL,
        sessionID: String,
        cwd: String,
        startedAt: Double
    ) throws {
        let hermesHome = homeDirectory.appendingPathComponent(".hermes", isDirectory: true)
        try FileManager.default.createDirectory(at: hermesHome, withIntermediateDirectories: true)
        let databaseURL = hermesHome.appendingPathComponent("state.db", isDirectory: false)
        var database: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK, let database else {
            throw NSError(
                domain: "CLIGenericHookPersistenceTests.SQLite",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unable to open Hermes state database"]
            )
        }
        defer { sqlite3_close(database) }

        let schema = """
        CREATE TABLE sessions (
          id TEXT PRIMARY KEY,
          source TEXT NOT NULL,
          model TEXT,
          started_at REAL NOT NULL,
          ended_at REAL,
          title TEXT,
          cwd TEXT
        );
        """
        guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else {
            throw NSError(
                domain: "CLIGenericHookPersistenceTests.SQLite",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create Hermes sessions table"]
            )
        }

        var statement: OpaquePointer?
        let sql = "INSERT INTO sessions (id, source, model, started_at, title, cwd) VALUES (?, 'tui', 'test-model', ?, 'Durable', ?)"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            sqlite3_finalize(statement)
            throw NSError(
                domain: "CLIGenericHookPersistenceTests.SQLite",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Unable to prepare Hermes session insert"]
            )
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, sessionID, -1, transient) == SQLITE_OK,
              sqlite3_bind_double(statement, 2, startedAt) == SQLITE_OK,
              sqlite3_bind_text(statement, 3, cwd, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw NSError(
                domain: "CLIGenericHookPersistenceTests.SQLite",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Unable to insert Hermes session"]
            )
        }
    }

    func testAntigravityPreInvocationDoesNotInflatePromptDepthOrSuppressResumeBinding() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("agy-preinv")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agy-preinv-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let workspaceId = UUID().uuidString
        let surfaceId = UUID().uuidString
        let sessionId = "agy-parent-\(UUID().uuidString.prefix(8))"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        startDetachedMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "CMUX_AGENT_LAUNCH_KIND": "antigravity",
            "CMUX_AGENT_LAUNCH_EXECUTABLE": "/usr/local/bin/agy",
            "CMUX_AGENT_LAUNCH_CWD": root.path,
            "CMUX_AGENT_LAUNCH_ARGV_B64": base64NULSeparated(["/usr/local/bin/agy"]),
        ]

        func runAntigravityHook(_ subcommand: String, input: String) -> ProcessRunResult {
            runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "antigravity", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
        }

        let start = runAntigravityHook(
            "session-start",
            input: #"{"conversationId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
        )
        XCTAssertFalse(start.timedOut, start.stderr)
        XCTAssertEqual(start.status, 0, start.stderr)

        // Multiple PreInvocation hooks fire within a single Antigravity turn without a turn_id.
        for invocation in 1...3 {
            let cmdStart = state.commands.count
            let preInv = runAntigravityHook(
                "prompt-submit",
                input: #"{"conversationId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"PreInvocation","invocationNum":\#(invocation)}"#
            )
            XCTAssertFalse(preInv.timedOut, preInv.stderr)
            XCTAssertEqual(preInv.status, 0, preInv.stderr)

            let resumeSets = Array(state.commands.dropFirst(cmdStart)).compactMap { line -> [String: Any]? in
                guard let payload = self.jsonObject(line),
                      payload["method"] as? String == "surface.resume.set",
                      let params = payload["params"] as? [String: Any] else { return nil }
                return params
            }
            XCTAssertEqual(
                resumeSets.last?["checkpoint_id"] as? String,
                sessionId,
                "PreInvocation #\(invocation) must not be misclassified as nested and must keep publishing parent resume binding"
            )
        }

        let storeURL = root.appendingPathComponent("antigravity-hook-sessions.json", isDirectory: false)
        let midJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let midSessions = try XCTUnwrap(midJSON["sessions"] as? [String: Any])
        let midRecord = try XCTUnwrap(midSessions[sessionId] as? [String: Any])
        XCTAssertEqual(
            midRecord["activePromptDepth"] as? Int,
            1,
            "Repeated Antigravity PreInvocation calls in one turn must not inflate activePromptDepth"
        )

        let stopCommandStart = state.commands.count
        let stop = runAntigravityHook(
            "stop",
            input: #"{"conversationId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"Stop","fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}"#
        )
        XCTAssertFalse(stop.timedOut, stop.stderr)
        XCTAssertEqual(stop.status, 0, stop.stderr)

        let stopCommands = Array(state.commands.dropFirst(stopCommandStart))
        XCTAssertTrue(
            stopCommands.contains { $0.contains("set_status antigravity Idle") },
            "Antigravity Stop after multi-invocation turn must settle to Idle, saw \(stopCommands)"
        )
        XCTAssertTrue(
            stopCommands.contains { $0.hasPrefix("notify_target_async ") },
            "Antigravity Stop after multi-invocation turn must notify instead of being suppressed as nested, saw \(stopCommands)"
        )

        let endJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let endSessions = try XCTUnwrap(endJSON["sessions"] as? [String: Any])
        let endRecord = try XCTUnwrap(endSessions[sessionId] as? [String: Any])
        XCTAssertEqual(endRecord["agentLifecycle"] as? String, "idle")
        XCTAssertEqual(endRecord["turnSettled"] as? Bool, true)
        XCTAssertNil(endRecord["activePromptDepth"])

        // A turn-ID-bearing Stop must also reset prompt depth cleanly even if an older store
        // carried stacked turn IDs / inflated depth.
        var mutatedSessions = endSessions
        var inflatedRecord = endRecord
        inflatedRecord["activePromptDepth"] = 2
        inflatedRecord["activePromptTurnId"] = "turn-1"
        inflatedRecord["activePromptTurnIds"] = ["turn-1"]
        inflatedRecord["agentLifecycle"] = "running"
        inflatedRecord["turnSettled"] = false
        mutatedSessions[sessionId] = inflatedRecord
        var mutatedJSON = endJSON
        mutatedJSON["sessions"] = mutatedSessions
        try JSONSerialization.data(withJSONObject: mutatedJSON, options: [.sortedKeys]).write(to: storeURL)

        let turnStopCommandStart = state.commands.count
        let turnStop = runAntigravityHook(
            "stop",
            input: #"{"conversationId":"\#(sessionId)","turn_id":"turn-1","cwd":"\#(root.path)","hookEventName":"Stop","fullyIdle":true}"#
        )
        XCTAssertFalse(turnStop.timedOut, turnStop.stderr)
        XCTAssertEqual(turnStop.status, 0, turnStop.stderr)
        XCTAssertTrue(
            Array(state.commands.dropFirst(turnStopCommandStart)).contains { $0.contains("set_status antigravity Idle") },
            "Antigravity Stop with turn_id must reset stacked depth and settle to Idle"
        )
        let afterTurnStopJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let afterTurnStopSessions = try XCTUnwrap(afterTurnStopJSON["sessions"] as? [String: Any])
        let afterTurnStopRecord = try XCTUnwrap(afterTurnStopSessions[sessionId] as? [String: Any])
        XCTAssertEqual(afterTurnStopRecord["agentLifecycle"] as? String, "idle")
        XCTAssertEqual(afterTurnStopRecord["turnSettled"] as? Bool, true)
        XCTAssertNil(afterTurnStopRecord["activePromptDepth"])
        XCTAssertNil(afterTurnStopRecord["activePromptTurnIds"])
    }

    func testAntigravityInProcessSubagentDoesNotHijackParentResumeBinding() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("agy-subagent")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agy-subagent-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let workspaceId = UUID().uuidString
        let surfaceId = UUID().uuidString
        let parentId = "agy-parent-\(UUID().uuidString.prefix(8))"
        let subagentNoTranscriptId = "agy-sub-notx-\(UUID().uuidString.prefix(8))"
        let subagentTranscriptId = "agy-sub-tx-\(UUID().uuidString.prefix(8))"
        let nextTopLevelId = "agy-next-\(UUID().uuidString.prefix(8))"
        let livePID = String(ProcessInfo.processInfo.processIdentifier)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        // Write a subagent-shaped transcript (step 0 SYSTEM_MESSAGE) for the second subagent.
        let subTxDir = root
            .appendingPathComponent("brain/\(subagentTranscriptId)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: subTxDir, withIntermediateDirectories: true)
        let subTranscriptURL = subTxDir.appendingPathComponent("transcript.jsonl")
        let subFullTranscriptURL = subTxDir.appendingPathComponent("transcript_full.jsonl")
        let longPromptPadding = String(repeating: "x", count: 5_000)
        try (#"{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"The following is a <SYSTEM_MESSAGE>"}"# + "\n")
            .write(to: subTranscriptURL, atomically: true, encoding: .utf8)
        try (#"{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"The following is a <SYSTEM_MESSAGE> \#(longPromptPadding)"}"# + "\n")
            .write(to: subFullTranscriptURL, atomically: true, encoding: .utf8)

        startDetachedMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_ANTIGRAVITY_PID": livePID,
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "CMUX_AGENT_LAUNCH_KIND": "antigravity",
            "CMUX_AGENT_LAUNCH_EXECUTABLE": "/usr/local/bin/agy",
            "CMUX_AGENT_LAUNCH_CWD": root.path,
            "CMUX_AGENT_LAUNCH_ARGV_B64": base64NULSeparated(["/usr/local/bin/agy"]),
        ]

        func runAntigravityHook(_ subcommand: String, input: String) -> ProcessRunResult {
            runProcess(
                executablePath: cliPath,
                arguments: ["hooks", "antigravity", subcommand],
                environment: environment,
                standardInput: input,
                timeout: 5
            )
        }

        func resumeCheckpointIDs(since index: Int) -> [String] {
            Array(state.commands.dropFirst(index)).compactMap { line in
                guard let payload = self.jsonObject(line),
                      payload["method"] as? String == "surface.resume.set",
                      let params = payload["params"] as? [String: Any],
                      let cid = params["checkpoint_id"] as? String else { return nil }
                return cid
            }
        }

        // 1. Parent starts and enters a running turn.
        XCTAssertEqual(
            runAntigravityHook(
                "session-start",
                input: #"{"conversationId":"\#(parentId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
            ).status,
            0
        )
        XCTAssertEqual(
            runAntigravityHook(
                "prompt-submit",
                input: #"{"conversationId":"\#(parentId)","cwd":"\#(root.path)","hookEventName":"PreInvocation","invocationNum":1}"#
            ).status,
            0
        )
        XCTAssertEqual(resumeCheckpointIDs(since: 0).last, parentId)

        // 2. In-process subagent (same PID + surface, no transcript yet) fires SessionStart, PreInvocation, Stop.
        let subStartIndex = state.commands.count
        XCTAssertEqual(
            runAntigravityHook(
                "session-start",
                input: #"{"conversationId":"\#(subagentNoTranscriptId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
            ).status,
            0
        )
        XCTAssertEqual(
            runAntigravityHook(
                "prompt-submit",
                input: #"{"conversationId":"\#(subagentNoTranscriptId)","cwd":"\#(root.path)","hookEventName":"PreInvocation","invocationNum":1}"#
            ).status,
            0
        )
        XCTAssertEqual(
            runAntigravityHook(
                "stop",
                input: #"{"conversationId":"\#(subagentNoTranscriptId)","cwd":"\#(root.path)","hookEventName":"Stop","fullyIdle":true}"#
            ).status,
            0
        )

        XCTAssertTrue(
            resumeCheckpointIDs(since: subStartIndex).isEmpty,
            "In-process Antigravity subagent must not overwrite parent surface.resume.set, saw \(resumeCheckpointIDs(since: subStartIndex))"
        )
        let subCommands = Array(state.commands.dropFirst(subStartIndex))
        XCTAssertFalse(
            subCommands.contains { $0.contains("set_status antigravity Idle") },
            "In-process Antigravity subagent Stop must not flip pane status to Idle, saw \(subCommands)"
        )
        XCTAssertFalse(
            subCommands.contains { $0.hasPrefix("notify_target_async ") },
            "In-process Antigravity subagent Stop must not fire turn-complete notification, saw \(subCommands)"
        )

        let storeURL = root.appendingPathComponent("antigravity-hook-sessions.json", isDirectory: false)
        let storeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let sessions = try XCTUnwrap(storeJSON["sessions"] as? [String: Any])
        let subRecord = try XCTUnwrap(sessions[subagentNoTranscriptId] as? [String: Any])
        XCTAssertEqual(
            subRecord["isRestorable"] as? Bool,
            false,
            "Subagent record must be marked non-restorable so RestorableAgentSessionIndex never picks it over parent"
        )
        XCTAssertEqual(subRecord["isSubagent"] as? Bool, true)

        // 2b. Parent finishes foreground work while background subagent work is still active (fullyIdle: false).
        // A late-arriving in-process subagent (no transcript yet) must still be caught and not hijack resume binding.
        XCTAssertEqual(
            runAntigravityHook(
                "stop",
                input: #"{"conversationId":"\#(parentId)","cwd":"\#(root.path)","hookEventName":"Stop","fullyIdle":false}"#
            ).status,
            0
        )
        let bgSubagentId = "agy-bg-sub-\(UUID().uuidString.prefix(8))"
        let bgSubIndex = state.commands.count
        XCTAssertEqual(
            runAntigravityHook(
                "session-start",
                input: #"{"conversationId":"\#(bgSubagentId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
            ).status,
            0
        )
        XCTAssertTrue(
            resumeCheckpointIDs(since: bgSubIndex).isEmpty,
            "Subagent arriving while parent has active background work (fullyIdle:false) must not hijack resume binding"
        )

        // 3. Parent finishes cleanly -> Idle.
        let parentStopIndex = state.commands.count
        XCTAssertEqual(
            runAntigravityHook(
                "stop",
                input: #"{"conversationId":"\#(parentId)","cwd":"\#(root.path)","hookEventName":"Stop","fullyIdle":true}"#
            ).status,
            0
        )
        XCTAssertTrue(
            Array(state.commands.dropFirst(parentStopIndex)).contains { $0.contains("set_status antigravity Idle") },
            "Parent Stop after subagent finishes must mark pane Idle"
        )

        // 4. Transcript-identified subagent (even if parent already idle, and even if previously
        // persisted with sticky isRestorable: true) must not hijack resume binding and must flip to non-restorable.
        var preTxStore = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        var preTxSessions = try XCTUnwrap(preTxStore["sessions"] as? [String: Any])
        preTxSessions[subagentTranscriptId] = [
            "sessionId": subagentTranscriptId,
            "workspaceId": workspaceId,
            "surfaceId": surfaceId,
            "cwd": root.path,
            "isRestorable": true,
            "startedAt": Date().timeIntervalSince1970 - 10,
            "updatedAt": Date().timeIntervalSince1970 - 5,
        ]
        preTxStore["sessions"] = preTxSessions
        try JSONSerialization.data(withJSONObject: preTxStore, options: [.sortedKeys]).write(to: storeURL)

        let txSubIndex = state.commands.count
        XCTAssertEqual(
            runAntigravityHook(
                "session-start",
                input: #"{"conversationId":"\#(subagentTranscriptId)","cwd":"\#(root.path)","transcriptPath":"\#(subFullTranscriptURL.path)","hookEventName":"SessionStart"}"#
            ).status,
            0
        )
        XCTAssertTrue(
            resumeCheckpointIDs(since: txSubIndex).isEmpty,
            "Antigravity subagent with SYSTEM_MESSAGE step-0 transcript must not overwrite resume binding"
        )
        let postTxStore = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let postTxSessions = try XCTUnwrap(postTxStore["sessions"] as? [String: Any])
        let postTxRecord = try XCTUnwrap(postTxSessions[subagentTranscriptId] as? [String: Any])
        XCTAssertEqual(postTxRecord["isSubagent"] as? Bool, true)
        XCTAssertEqual(
            postTxRecord["isRestorable"] as? Bool,
            false,
            "Classifying a previously restorable record as a subagent must clear sticky isRestorable"
        )

        // 5. After parent is Idle, a real new top-level conversation (/new) on the same PID DOES take over resume binding.
        let newTopLevelIndex = state.commands.count
        XCTAssertEqual(
            runAntigravityHook(
                "session-start",
                input: #"{"conversationId":"\#(nextTopLevelId)","cwd":"\#(root.path)","hookEventName":"SessionStart"}"#
            ).status,
            0
        )
        XCTAssertEqual(
            resumeCheckpointIDs(since: newTopLevelIndex).last,
            nextTopLevelId,
            "A new top-level Antigravity conversation started after parent is Idle must update surface.resume.set"
        )
    }

    func testAntigravityResumedConversationUpdatesStaleMappedPID() throws {
        let cliPath = try bundledCLIPath()
        let socketPath = makeSocketPath("agy-pid")
        let listenerFD = try bindUnixSocket(at: socketPath)
        let state = MockSocketServerState()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agy-pid-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let workspaceId = UUID().uuidString
        let surfaceId = UUID().uuidString
        let sessionId = "agy-resumed-\(UUID().uuidString.prefix(8))"
        let livePID = Int(ProcessInfo.processInfo.processIdentifier)
        let stalePID = 999_999

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }

        // Seed store with a stale PID from an earlier run of the same conversation.
        let storeURL = root.appendingPathComponent("antigravity-hook-sessions.json", isDirectory: false)
        let now = Date().timeIntervalSince1970
        let seeded: [String: Any] = [
            "sessions": [
                sessionId: [
                    "sessionId": sessionId,
                    "workspaceId": workspaceId,
                    "surfaceId": surfaceId,
                    "cwd": root.path,
                    "pid": stalePID,
                    "agentLifecycle": "idle",
                    "runtimeStatus": "idle",
                    "startedAt": now - 3600,
                    "updatedAt": now - 60,
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: seeded, options: [.sortedKeys]).write(to: storeURL)

        startDetachedMockServer(listenerFD: listenerFD, state: state) { line in
            guard let payload = self.jsonObject(line) else { return "OK" }
            guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
                return self.malformedRequestResponse(id: payload["id"] as? String, raw: line)
            }
            switch method {
            case "surface.list":
                return self.surfaceListResponse(id: id, surfaceId: surfaceId)
            case "surface.resume.set":
                return self.v2Response(id: id, ok: true, result: ["ok": true])
            case "feed.push":
                return self.v2Response(id: id, ok: true, result: [:])
            default:
                return self.v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
            }
        }

        let environment: [String: String] = [
            "HOME": root.path,
            "CFFIXED_USER_HOME": root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": root.path,
            "CMUX_SOCKET_PATH": socketPath,
            "CMUX_WORKSPACE_ID": workspaceId,
            "CMUX_SURFACE_ID": surfaceId,
            "CMUX_ANTIGRAVITY_PID": String(livePID),
            "CMUX_AGENT_HOOK_STATE_DIR": root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]

        let result = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "antigravity", "prompt-submit"],
            environment: environment,
            standardInput: #"{"conversationId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"PreInvocation","invocationNum":1}"#,
            timeout: 5
        )
        XCTAssertFalse(result.timedOut, result.stderr)
        XCTAssertEqual(result.status, 0, result.stderr)

        let updatedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let updatedSessions = try XCTUnwrap(updatedJSON["sessions"] as? [String: Any])
        let updatedRecord = try XCTUnwrap(updatedSessions[sessionId] as? [String: Any])
        XCTAssertEqual(
            updatedRecord["pid"] as? Int,
            livePID,
            "Resumed Antigravity session must update stale mapped PID to live inferred PID"
        )

        // When CMUX_ANTIGRAVITY_PID is absent and mappedPID is a live process (> 1), keep mappedPID
        // instead of overwriting it with a generic ancestor PID.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            if sleeper.isRunning {
                sleeper.terminate()
                sleeper.waitUntilExit()
            }
        }
        let keptLivePID = Int(sleeper.processIdentifier)
        XCTAssertGreaterThan(keptLivePID, 1)
        XCTAssertNotEqual(keptLivePID, livePID)
        let liveSeeded: [String: Any] = [
            "sessions": [
                sessionId: [
                    "sessionId": sessionId,
                    "workspaceId": workspaceId,
                    "surfaceId": surfaceId,
                    "cwd": root.path,
                    "pid": keptLivePID,
                    "agentLifecycle": "idle",
                    "runtimeStatus": "idle",
                    "startedAt": now - 60,
                    "updatedAt": now - 10,
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: liveSeeded, options: [.sortedKeys]).write(to: storeURL)

        var envWithoutExplicitPID = environment
        envWithoutExplicitPID.removeValue(forKey: "CMUX_ANTIGRAVITY_PID")
        let genericResult = runProcess(
            executablePath: cliPath,
            arguments: ["hooks", "antigravity", "prompt-submit"],
            environment: envWithoutExplicitPID,
            standardInput: #"{"conversationId":"\#(sessionId)","cwd":"\#(root.path)","hookEventName":"PreInvocation","invocationNum":1}"#,
            timeout: 5
        )
        XCTAssertFalse(genericResult.timedOut, genericResult.stderr)
        XCTAssertEqual(genericResult.status, 0, genericResult.stderr)

        let keptJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: Any])
        let keptSessions = try XCTUnwrap(keptJSON["sessions"] as? [String: Any])
        let keptRecord = try XCTUnwrap(keptSessions[sessionId] as? [String: Any])
        XCTAssertEqual(
            keptRecord["pid"] as? Int,
            keptLivePID,
            "Without CMUX_ANTIGRAVITY_PID, a live mappedPID must not be replaced by a generic ancestor PID"
        )
    }
}

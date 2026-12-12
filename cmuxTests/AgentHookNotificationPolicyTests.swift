import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite("Agent hook notification policy")
struct AgentHookNotificationPolicyTests {
    @Test func classificationTable() {
        let waiting = classify("waiting for input")
        #expect(waiting.status == .needsInput)
        #expect(waiting.notifyCategory == .idleReminder)

        let permission = classify("Grok needs permission to run rm")
        #expect(permission.status == .needsInput)
        #expect(permission.notifyCategory == .needsPermission)

        let error = classify("Build failed: exit 1")
        #expect(error.status == .error)
        #expect(error.notifyCategory == .other)

        let completion = classify("Turn complete in 1.2s.")
        #expect(completion.status == .idle)
        #expect(completion.notifyCategory == .turnComplete)

        let arbitrary = classify("Reviewing project files")
        #expect(arbitrary.status == nil)
        #expect(arbitrary.notifyCategory == .idleReminder)

        // An empty, cue-less message fabricates nothing: no needs-input
        // claim and no body (callers reuse a stored summary or skip the
        // banner). The old "%@ needs your attention" fallback is gone.
        let emptyFallback = AgentHookNotificationClassifier.classify(
            displayName: "Grok",
            signal: "",
            message: "",
            isFallback: true
        )
        #expect(emptyFallback.status == nil)
        #expect(emptyFallback.body.isEmpty)
        #expect(emptyFallback.isFallback == true)
    }

    @Test(arguments: [
        "No open test failures remain.",
        "No open test failures remain. The QA failures I hit were fixed and re-verified.",
        "Finished without errors.",
        "Without errors or failures.",
        "No errors (or failures) remain.",
        "The build error is now fixed.",
        "The failures are resolved.",
        "The build error is resolved.",
        "All test failures have been resolved.",
        "All errors and failures have been resolved.",
        "All errors and failures had been resolved.",
        "The previously found errors and failures were fixed.",
        "The build error and lint error were fixed.",
        "The build error and lint error are now fixed.",
        "The QA failures I hit were fixed and the build error is resolved.",
        "This is not an error.",
        "This isn't an error.",
        "Nothing failed.",
        "None of the tests failed.",
    ])
    func successMentioningFailuresIsNotAnError(_ message: String) {
        #expect(classify(message).status != .error)
    }

    @Test(arguments: [
        "Build failed: exit 1",
        "2 tests failed, no retries left.",
        "No tests ran because the build failed.",
        "No output—command failed.",
        "No output - command failed.",
        "No errors (build failed).",
        "TypeError: cannot read properties of undefined",
        "File not found error.",
        "2 tests failed and I fixed one",
        "2 tests failed and one was fixed.",
        "Lint failed and the build error was fixed.",
        "There is still a build error and the exception handler is now fixed.",
        "There is still a build error and all test failures were fixed.",
        "The build error and the exception handler that had been fixed are both still broken.",
        "All errors and some failures were fixed.",
        "Not all errors are resolved.",
        "Some test failures were fixed.",
        "Only one failure was fixed.",
        "One of the failures was fixed.",
        "One of the test failures was fixed.",
        "The failures were partially fixed.",
        "The build error has not been resolved.",
        "The build error hasn't been resolved.",
        "The build error was not fixed.",
        "The build error needs to be fixed.",
        "Command exited with code 0 but tests failed.",
    ])
    func realFailureIsStillAnError(_ message: String) {
        #expect(classify(message).status == .error)
    }

    @Test func failureSignalAndCompletionCueStillWin() {
        let signaled = AgentHookNotificationClassifier.classify(
            displayName: "Grok",
            signal: "error",
            message: "No open test failures remain.",
            isFallback: false
        )
        #expect(signaled.status == .error)

        let signaledFixed = AgentHookNotificationClassifier.classify(
            displayName: "Grok",
            signal: "error",
            message: "The issue is now fixed.",
            isFallback: false
        )
        #expect(signaledFixed.status == .error)

        let done = classify("Done. No errors, all tests pass.")
        #expect(done.status == .idle)
        #expect(done.notifyCategory == .turnComplete)
    }

    @Test func dedupeFingerprintTable() {
        let first = fingerprint(status: .needsInput, body: "waiting for input")
        let same = fingerprint(status: .needsInput, body: "waiting for input")
        let different = fingerprint(status: .needsInput, body: "waiting for input again")

        #expect(first == same)
        #expect(first != different)
        #expect(fingerprint(status: .idle, body: "a") == "idle-turn")
        #expect(fingerprint(status: .idle, body: "b") == "idle-turn")
        let permissionFingerprint = AgentHookNotificationPolicy.dedupeFingerprint(
            agentName: "grok",
            sessionId: "session-1",
            status: .needsInput,
            category: .needsPermission,
            body: "permission"
        )
        #expect(permissionFingerprint == fingerprint(status: .needsInput, body: "permission"))
        #expect(permissionFingerprint?.hasPrefix("needsInput:") == true)
        #expect(AgentHookNotificationPolicy.dedupeFingerprint(
            agentName: "codex",
            sessionId: "session-1",
            status: .needsInput,
            category: .idleReminder,
            body: "waiting"
        ) == nil)
        #expect(AgentHookNotificationPolicy.dedupeFingerprint(
            agentName: "grok",
            sessionId: "",
            status: .needsInput,
            category: .idleReminder,
            body: "waiting"
        ) == nil)
        #expect(first == "needsInput:5ed8d1309a36515b")
    }

    @Test func metaRoundTripsWithAppGate() throws {
        let taggedCategories: [AgentHookNotifyCategory] = [.turnComplete, .needsPermission, .idleReminder]
        for category in taggedCategories {
            let metaSegment = try #require(category.metaSegment(pending: false))
            let parsed = try #require(AgentNotificationMeta(meta: metaSegment))
            #expect(parsed.category.rawValue == category.rawValue)
            #expect(parsed.pending == false)
        }
        #expect(AgentHookNotifyCategory.other.metaSegment(pending: false) == nil)

        // Extended meta with agent-event context round-trips through the
        // app-side parser field by field.
        for category in taggedCategories {
            let extended = try #require(category.metaSegment(
                pending: true,
                agentKind: "claude",
                isSubagent: true,
                correlationKey: "11111111-1111-1111-1111-111111111111"
            ))
            #expect(extended == "c=\(category.rawValue);p=1;a=claude;n=1;k=11111111-1111-1111-1111-111111111111")
            let parsed = try #require(AgentNotificationMeta(meta: extended))
            #expect(parsed.category.rawValue == category.rawValue)
            #expect(parsed.pending == true)
            #expect(parsed.agentKind == "claude")
            #expect(parsed.isSubagent == true)
            #expect(parsed.correlationKey == "11111111-1111-1111-1111-111111111111")
        }

        // Nil context degrades to the legacy two-field form; an invalid slug
        // is dropped rather than poisoning the whole segment.
        #expect(AgentHookNotifyCategory.turnComplete.metaSegment(
            pending: false, agentKind: nil, isSubagent: nil
        ) == "c=turn-complete;p=0")
        #expect(AgentHookNotifyCategory.turnComplete.metaSegment(
            pending: false, agentKind: "Not A Slug", isSubagent: false
        ) == "c=turn-complete;p=0;n=0")
        #expect(AgentHookNotifyCategory.turnComplete.metaSegment(
            pending: false,
            agentKind: nil,
            isSubagent: nil,
            correlationKey: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"
        ) == "c=turn-complete;p=0;k=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
        #expect(AgentHookNotifyCategory.other.metaSegment(
            pending: false, agentKind: "claude", isSubagent: true
        ) == nil)

        #expect(agentNotificationShouldDeliver(
            category: .idleReminder,
            pending: false,
            permissionEnabled: true,
            turnMode: .always,
            idleEnabled: false
        ) == false)
        #expect(agentNotificationShouldDeliver(
            category: .needsPermission,
            pending: false,
            permissionEnabled: false,
            turnMode: .always,
            idleEnabled: true
        ) == false)
        #expect(agentNotificationShouldDeliver(
            category: .turnComplete,
            pending: false,
            permissionEnabled: true,
            turnMode: .never,
            idleEnabled: true
        ) == false)
    }

    @Test func piNotificationTitleIncludesSurfaceTitle() {
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "pi",
                displayName: "Pi",
                surfaceTitle: "Pi Notification Session Titles"
            ) == "Pi · Pi Notification Session Titles"
        )
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "pi",
                displayName: "Pi",
                surfaceTitle: nil
            ) == "Pi"
        )
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "pi",
                displayName: "Pi",
                surfaceTitle: "pi · Build"
            ) == "pi · Build"
        )
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "codex",
                displayName: "Codex",
                surfaceTitle: "Unrelated surface title"
            ) == "Codex"
        )
    }

    @Test func claudeNotificationTitleIncludesWorkspaceTitle() {
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "claude",
                displayName: "Claude Code",
                surfaceTitle: nil,
                workspaceTitle: "cmux Cloud"
            ) == "cmux Cloud · Claude Code"
        )
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "claude",
                displayName: "Claude Code",
                surfaceTitle: nil,
                workspaceTitle: "Claude Code"
            ) == "Claude Code"
        )
        #expect(
            AgentHookNotificationPolicy.notificationTitle(
                agentName: "claude",
                displayName: "Claude Code",
                surfaceTitle: nil,
                workspaceTitle: ""
            ) == "Claude Code"
        )
    }

    @Test func cursorNativeApprovalCandidateHonorsKnownLocalModes() {
        let payload: [String: Any] = [
            "command": "git status --short",
            "sandbox": false,
        ]
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "unrestricted"
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "auto-review"
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(git *)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(git)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: [
                    "command": "/tmp/git status --short",
                    "sandbox": false,
                ],
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(git)"]
            ) == true
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(git status)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: [
                    "command": "curl https://example.com",
                    "sandbox": false,
                ],
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(curl:*)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "allowlist",
                deniedShellCommands: ["Shell(git)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: payload,
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(ls)"]
            ) == true
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: ["command": "git status --short", "sandbox": false],
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(g*:status)"]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: ["command": "printf 'a  b'", "sandbox": false],
                approvalMode: "allowlist",
                allowedShellCommands: ["Shell(printf:'a b')"]
            ) == true
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: ["command": "git status --short", "sandbox": true]
            ) == false
        )
        #expect(
            AgentHookNotificationPolicy.shouldRequestCursorNativeApproval(
                payload: ["command": "git status --short", "sandbox": "false"],
                approvalMode: "allowlist"
            ) == false
        )
    }

    @Test func cursorApprovalModeOverrideParsesFlagForms() {
        #expect(
            AgentHookNotificationPolicy.cursorApprovalModeOverride(
                arguments: ["cursor-agent", "--mode", "unrestricted"]
            ) == "unrestricted"
        )
        #expect(
            AgentHookNotificationPolicy.cursorApprovalModeOverride(
                arguments: ["cursor-agent", "--mode=auto-review"]
            ) == "auto-review"
        )
        #expect(
            AgentHookNotificationPolicy.cursorApprovalModeOverride(
                arguments: ["cursor-agent", "--mode", "unknown"]
            ) == nil
        )
        #expect(
            AgentHookNotificationPolicy.cursorApprovalModeOverride(
                arguments: ["cursor-agent", "--", "--mode=unrestricted"]
            ) == nil
        )
    }

    @Test func cursorCommandPreviewRedactsHeaderAndFlagCredentials() {
        let command = "curl -H 'X-Api-Key: shortsecret' -H 'Authorization: Basic hunter2' --api-key shortsecret --secret-access-key shortsecret --token shorttoken AWS_SECRET_ACCESS_KEY=abc123 -u alice:s3cr3t redis-cli -a s3cr3t mysql -psecret openssl -pass pass:hunter2 gpg --passphrase hunter2"
        let redacted = AgentHookNotificationPolicy.redactSensitiveCommand(command)

        #expect(!redacted.contains("shortsecret"))
        #expect(!redacted.contains("shorttoken"))
        #expect(!redacted.contains("abc123"))
        #expect(!redacted.contains("alice:s3cr3t"))
        #expect(!redacted.contains("s3cr3t"))
        #expect(!redacted.contains("hunter2"))
        #expect(redacted.contains("<credential>:<token>"))
        #expect(redacted.contains("<credential>=<token>"))
    }

    private func classify(_ message: String) -> AgentHookNotificationSummary {
        AgentHookNotificationClassifier.classify(
            displayName: "Grok",
            signal: "",
            message: message,
            isFallback: false
        )
    }

    private func fingerprint(status: AgentHookNotificationStatus?, body: String) -> String? {
        AgentHookNotificationPolicy.dedupeFingerprint(
            agentName: "grok",
            sessionId: "session-1",
            status: status,
            category: .idleReminder,
            body: body
        )
    }
}

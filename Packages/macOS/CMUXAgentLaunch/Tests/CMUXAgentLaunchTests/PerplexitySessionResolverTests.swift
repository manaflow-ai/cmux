import CMUXAgentLaunch
import Foundation
import Testing

@Suite("PerplexitySessionResolver")
struct PerplexitySessionResolverTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-perplexity-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSessionFile(
        root: URL,
        envDir: String,
        pid: Int,
        json: String
    ) throws {
        let sessionsDir = root
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent(envDir, isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let file = sessionsDir.appendingPathComponent("\(pid).json", isDirectory: false)
        try Data(json.utf8).write(to: file)
    }

    @Test("Resolves live session file from default home directory")
    func resolvesDefaultSessionFile() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let surfaceID = UUID(uuidString: "AD0EF96F-A9FF-4F86-B9EC-195CDEE7C513")!
        let stateRoot = home.appendingPathComponent(".perplexity/computer", isDirectory: true)
        try writeSessionFile(
            root: stateRoot,
            envDir: "prod",
            pid: 10517,
            json: """
            {"sessionId":"ce08937c-2a73-4ead-b781-4f99aafa4963","cwd":"/Users/test/repo","environment":"prod","pane":"cmux:AD0EF96F-A9FF-4F86-B9EC-195CDEE7C513","status":"idle","title":"Wrapped Titles","updatedAt":1798039438607}
            """
        )

        let record = PerplexitySessionResolver().resolve(
            pid: 10517,
            arguments: ["/usr/local/bin/perplexity"],
            environment: [:],
            expectedSurfaceID: surfaceID,
            homeDirectory: home.path
        )
        #expect(record == PerplexitySessionRecord(
            sessionId: "ce08937c-2a73-4ead-b781-4f99aafa4963",
            cwd: "/Users/test/repo",
            environment: "prod",
            pane: "cmux:AD0EF96F-A9FF-4F86-B9EC-195CDEE7C513",
            title: "Wrapped Titles",
            updatedAt: 1798039438607
        ))
    }

    @Test("Rejects session file belonging to a different cmux surface")
    func rejectsMismatchedCmuxPane() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let stateRoot = home.appendingPathComponent(".perplexity/computer", isDirectory: true)
        try writeSessionFile(
            root: stateRoot,
            envDir: "prod",
            pid: 42,
            json: """
            {"sessionId":"ce08937c-2a73-4ead-b781-4f99aafa4963","cwd":"/tmp","environment":"prod","pane":"cmux:11111111-1111-1111-1111-111111111111","updatedAt":10}
            """
        )

        let record = PerplexitySessionResolver().resolve(
            pid: 42,
            arguments: ["perplexity"],
            environment: [:],
            expectedSurfaceID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            homeDirectory: home.path
        )
        #expect(record == nil)
    }

    @Test("Honors PPLX_PROFILE_DIR and PPLX_HOME overrides")
    func honorsProfileOverrides() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }

        let customProfile = temp.appendingPathComponent("custom-profile", isDirectory: true)
        let profileState = customProfile.appendingPathComponent("computer", isDirectory: true)
        try writeSessionFile(
            root: profileState,
            envDir: "staging",
            pid: 99,
            json: """
            {"sessionId":"sid-staging","cwd":"/repo","environment":"staging","updatedAt":100}
            """
        )

        let fromProfile = PerplexitySessionResolver().resolve(
            pid: 99,
            arguments: ["perplexity", "--environment", "staging", "computer"],
            environment: ["PPLX_PROFILE_DIR": customProfile.path],
            homeDirectory: "/nonexistent"
        )
        #expect(fromProfile?.sessionId == "sid-staging")
        #expect(fromProfile?.environment == "staging")

        let customHome = temp.appendingPathComponent("alt-home", isDirectory: true)
        let homeLegacyState = customHome.appendingPathComponent(".perplexity/code", isDirectory: true)
        try writeSessionFile(
            root: homeLegacyState,
            envDir: "prod",
            pid: 100,
            json: """
            {"sessionId":"sid-legacy","cwd":"/repo","environment":"prod","updatedAt":200}
            """
        )
        let fromHome = PerplexitySessionResolver().resolve(
            pid: 100,
            arguments: ["perplexity"],
            environment: ["PPLX_HOME": customHome.path],
            homeDirectory: "/nonexistent"
        )
        #expect(fromHome?.sessionId == "sid-legacy")
    }

    @Test("Prefers current symlink for versioned CLI installs")
    func resolvesStableExecutablePath() throws {
        let temp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let versionBinary = temp.appendingPathComponent("cli/versions/2026.12.23/perplexity")
        let currentBinary = temp.appendingPathComponent("cli/current/perplexity")
        try FileManager.default.createDirectory(at: versionBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: currentBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: versionBinary)
        try Data("#!/bin/sh\n".utf8).write(to: currentBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: currentBinary.path)

        #expect(PerplexitySessionResolver.stableExecutablePath(for: versionBinary.path) == currentBinary.path)
        #expect(PerplexitySessionResolver.stableExecutablePath(for: "/opt/homebrew/bin/perplexity") == "/opt/homebrew/bin/perplexity")
    }

    @Test("Rejects missing sessionId, relative cwd, and malformed tokens")
    func rejectsInvalidRecords() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let stateRoot = home.appendingPathComponent(".perplexity/computer", isDirectory: true)
        try writeSessionFile(root: stateRoot, envDir: "prod", pid: 1, json: #"{"cwd":"/tmp","environment":"prod"}"#)
        try writeSessionFile(root: stateRoot, envDir: "prod", pid: 2, json: #"{"sessionId":"--bad","cwd":"/tmp","environment":"prod"}"#)
        try writeSessionFile(root: stateRoot, envDir: "prod", pid: 3, json: #"{"sessionId":"ok","cwd":"relative/path","environment":"prod"}"#)

        let resolver = PerplexitySessionResolver()
        for pid in 1...3 {
            #expect(resolver.resolve(pid: pid, arguments: ["perplexity"], environment: [:], homeDirectory: home.path) == nil)
        }
    }

    @Test("Sanitizes interactive launch arguments and rejects non-interactive invocations")
    func sanitizesAndValidatesInvocations() {
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "--environment", "prod", "computer", "--resume", "old-id", "--model", "sonar", "-p", "hello", "--attach", "a.png", "--worktree=wt"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == ["perplexity", "computer", "--environment", "prod", "--model", "sonar"]
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "computer", "--resume", "--effort", "high", "--plain"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == ["perplexity", "computer", "--effort", "high", "--plain"]
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "computer", "exec", "hello"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == nil
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "--daemon", "device"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == nil
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "computer", "--json"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == nil
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["perplexity", "login"],
                launcher: "",
                fallbackKind: "perplexity"
            ) == nil
        )
    }

    @Test("Builds canonical resume argv and uses cwdInFile namespacing")
    func buildsResumeArgvAndCwdPolicy() {
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "perplexity",
                sessionId: "ce08937c-2a73-4ead-b781-4f99aafa4963",
                executablePath: "/opt/homebrew/bin/perplexity",
                arguments: ["perplexity", "--environment", "staging", "computer", "--resume", "old-id", "--model", "sonar"]
            ) == ["/opt/homebrew/bin/perplexity", "computer", "--environment", "staging", "--model", "sonar", "--resume", "ce08937c-2a73-4ead-b781-4f99aafa4963"]
        )
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "perplexity",
                sessionId: "SID",
                executablePath: nil,
                arguments: ["perplexity"]
            ) == ["perplexity", "computer", "--resume", "SID"]
        )
        #expect(AgentResumeWorkingDirectory().cwdNamespacing(forKind: "perplexity") == .cwdInFile)
        #expect(AgentLaunchCaptureTrust.nativeProcessDescribesKind(
            processName: "perplexity",
            arguments: ["/usr/local/bin/perplexity"],
            kind: "perplexity"
        ))
    }

    @Test("Scopes PPLX environment variables strictly to perplexity launches")
    func scopesEnvironmentKeys() {
        let env = [
            "PPLX_ENV": "staging",
            "PPLX_HOME": "/custom/home",
            "PPLX_PROFILE_DIR": "relative/ignored",
            "ANTHROPIC_API_KEY": "secret",
        ]
        let forPerplexity = AgentLaunchEnvironmentPolicy().selectedEnvironment(from: env, kind: "perplexity")
        #expect(forPerplexity["PPLX_ENV"] == "staging")
        #expect(forPerplexity["PPLX_HOME"] == "/custom/home")
        #expect(forPerplexity["PPLX_PROFILE_DIR"] == nil)
        #expect(forPerplexity["ANTHROPIC_API_KEY"] == nil)

        let forClaude = AgentLaunchEnvironmentPolicy().selectedEnvironment(from: env, kind: "claude")
        #expect(forClaude["PPLX_ENV"] == nil)
        #expect(forClaude["PPLX_HOME"] == nil)
    }
}

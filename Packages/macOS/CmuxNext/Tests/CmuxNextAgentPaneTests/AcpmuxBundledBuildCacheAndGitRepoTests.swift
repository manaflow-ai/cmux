import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextAgentPane

private nonisolated final class BuildProbeGate: Sendable {
    private struct State: Sendable {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let openNow: Bool = state.withLock { state in
                if state.opened { return true }
                state.waiters.append(continuation)
                return false
            }
            if openNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.opened = true
            let pending = state.waiters
            state.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }
}

private final class ProbeCounter: Sendable {
    private let count = Mutex(0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

@Suite(.timeLimit(.minutes(1)))
nonisolated struct AcpmuxBundledBuildCacheAndGitRepoTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func bundledBuildCacheReusesProbeAcrossVersionHandoffAndUpdatePolicy() async throws {
        let dir = try Self.makeTempDir("acpmux-build-cache")
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = dir.appendingPathComponent("runs")
        let binary = dir.appendingPathComponent("acpmux")
        let script = """
        #!/bin/sh
        echo run >> '\(counter.path)'
        echo 'acpmux 0.1.0 (abc123def 2026-10-20)'
        """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let env = AcpmuxEnvironment(
            executable: binary,
            home: dir,
            socketPath: dir.appendingPathComponent("a.sock").path,
            daemonArguments: [],
            childEnvironment: [:]
        )

        #expect(await DaemonUpdatePolicy.bundledBuild(of: binary, within: .seconds(10)) == "abc123def")
        #expect(await DaemonUpdatePolicy.bundledBuild(of: binary, within: .seconds(10)) == "abc123def")
        #expect(await AcpmuxVersionHandoff.bundledBuild(env) == "abc123def")
        #expect(await AcpmuxVersionHandoff.bundledBuild(env) == "abc123def")

        let runs = try String(contentsOf: counter, encoding: .utf8).split(whereSeparator: \.isNewline)
        #expect(runs.count == 1)
    }

    @Test func bundledBuildCacheCoalescesConcurrentProbesAndInvalidatesOnReplacement() async throws {
        let dir = try Self.makeTempDir("acpmux-cache-unit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("acpmux")
        try Data("v1".utf8).write(to: binary)

        let cache = AcpmuxBundledBuildCache()
        let probes = ProbeCounter()
        let entered = BuildProbeGate()
        let release = BuildProbeGate()

        let tasks = (0..<4).map { _ in
            Task {
                await cache.resolve(binary) {
                    probes.increment()
                    entered.open()
                    await release.wait()
                    return "build001"
                }
            }
        }
        await entered.wait()
        release.open()
        for task in tasks {
            #expect(await task.value == "build001")
        }
        #expect(probes.value == 1)

        // Replacing the binary atomically creates a new inode/size and invalidates the cache.
        try Data("v2-longer-payload".utf8).write(to: binary, options: .atomic)
        let updated = await cache.resolve(binary) {
            probes.increment()
            return "build002"
        }
        #expect(updated == "build002")
        #expect(probes.value == 2)
    }

    @Test func bundledBuildCacheNeverCachesTransientNilFailure() async throws {
        let dir = try Self.makeTempDir("acpmux-cache-nil")
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("acpmux")
        try Data("v1".utf8).write(to: binary)

        let cache = AcpmuxBundledBuildCache()
        let attempts = Mutex(0)
        let first = await cache.resolve(binary) {
            attempts.withLock { $0 += 1 }
            return nil
        }
        #expect(first == nil)
        let second = await cache.resolve(binary) {
            attempts.withLock { $0 += 1 }
            return "recovered9"
        }
        #expect(second == "recovered9")
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func gitHubRepositoryResolvesLocallyForStandardWorktreeBareAndNonRepo() async throws {
        let dir = try Self.makeTempDir("gh-repo-local")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cleanHome = dir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanHome, withIntermediateDirectories: true)
        let cleanEnv = ["HOME": cleanHome.path]

        // 1. Non-repository folder resolves directly to nil with zero git spawn.
        let plain = dir.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(AgentPaneGitHubRepository.resolveLocally(at: plain.path, environment: cleanEnv) == .resolved(nil))
        #expect(await AgentPaneGitHubRepository.read(at: plain.path) == nil)

        // 2. Standard checkout + nested subdirectory.
        let repo = dir.appendingPathComponent("repo", isDirectory: true)
        let nested = repo.appendingPathComponent("a/b", isDirectory: true)
        let dotGit = repo.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))
        try Data("[remote \"origin\"]\n\turl = git@github.com:manaflow-ai/cmux.git\n".utf8)
            .write(to: dotGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: nested.path, environment: cleanEnv) == .resolved("manaflow-ai/cmux"))
        #expect(await AgentPaneGitHubRepository.read(at: nested.path) == "manaflow-ai/cmux")

        // 3. Linked worktree via `.git` file + `commondir`.
        let wtMeta = dotGit.appendingPathComponent("worktrees/lane", isDirectory: true)
        try FileManager.default.createDirectory(at: wtMeta, withIntermediateDirectories: true)
        try Data("ref: refs/heads/lane\n".utf8).write(to: wtMeta.appendingPathComponent("HEAD"))
        try Data("../..\n".utf8).write(to: wtMeta.appendingPathComponent("commondir"))
        let wtDir = dir.appendingPathComponent("wt", isDirectory: true)
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        try Data("gitdir: \(wtMeta.path)\n".utf8).write(to: wtDir.appendingPathComponent(".git"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: wtDir.path, environment: cleanEnv) == .resolved("manaflow-ai/cmux"))

        // 4. Bare repository.
        let bare = dir.appendingPathComponent("cmux.git", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: bare.appendingPathComponent("HEAD"))
        try Data("[core]\n\tbare = true\n[remote \"origin\"]\n\turl = https://github.com/manaflow-ai/cmux.git\n".utf8)
            .write(to: bare.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: bare.path, environment: cleanEnv) == .resolved("manaflow-ai/cmux"))

        // 5. Non-GitHub remote resolves to nil when global config has no insteadOf.
        let gitlab = dir.appendingPathComponent("gitlab", isDirectory: true)
        let gitlabGit = gitlab.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitlabGit, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: gitlabGit.appendingPathComponent("HEAD"))
        try Data("[remote \"origin\"]\n\turl = https://gitlab.com/org/proj.git\n".utf8)
            .write(to: gitlabGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: gitlab.path, environment: cleanEnv) == .resolved(nil))

        // 6. Section header edge cases: case-sensitive subsection, trailing comment, inline text after `]`.
        try Data("[REMOTE \"origin\"] # trailing comment\n\turl = git@github.com:manaflow-ai/cmux.git\n".utf8)
            .write(to: dotGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: cleanEnv) == .resolved("manaflow-ai/cmux"))

        try Data("[remote \"Origin\"]\n\turl = git@github.com:manaflow-ai/cmux.git\n".utf8)
            .write(to: dotGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: cleanEnv) == .resolved(nil))

        try Data("[remote \"origin\"] url = git@github.com:manaflow-ai/cmux.git\n".utf8)
            .write(to: dotGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: cleanEnv) == .fallbackToGit)

        // 7. Global insteadOf / include forces fallback even when repo origin looks like GitHub.
        try Data("[remote \"origin\"]\n\turl = git@github.com:manaflow-ai/cmux.git\n".utf8)
            .write(to: dotGit.appendingPathComponent("config"))
        let rewriteHome = dir.appendingPathComponent("rewrite-home", isDirectory: true)
        try FileManager.default.createDirectory(at: rewriteHome, withIntermediateDirectories: true)
        try Data("[url \"https://mirror.example/\"]\n\tinsteadOf = git@github.com:\n".utf8)
            .write(to: rewriteHome.appendingPathComponent(".gitconfig"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: ["HOME": rewriteHome.path]) == .fallbackToGit)

        // 8. Local include directives and git env overrides (including GIT_COMMON_DIR and GIT_CONFIG_COUNT) fall back to git.
        try Data("[include]\n\tpath = extra.gitconfig\n".utf8).write(to: dotGit.appendingPathComponent("config"))
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: cleanEnv) == .fallbackToGit)
        #expect(AgentPaneGitHubRepository.resolveLocally(at: plain.path, environment: ["GIT_DIR": dotGit.path]) == .fallbackToGit)
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: ["HOME": cleanHome.path, "GIT_COMMON_DIR": dotGit.path]) == .fallbackToGit)
        #expect(AgentPaneGitHubRepository.resolveLocally(at: repo.path, environment: ["HOME": cleanHome.path, "GIT_CONFIG_COUNT": "1"]) == .fallbackToGit)
    }
}

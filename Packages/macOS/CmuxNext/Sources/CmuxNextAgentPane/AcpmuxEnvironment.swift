public import CmuxNextCompat
public import Foundation

/// Where this app's acpmux daemon lives and how to start it.
///
/// Same rule as `cmux acp` (cmux-tui `acp::build_home`), so the pane and
/// the CLI in its terminals reach one daemon: `ACPMUX_HOME` wins (except one naming
/// `~/.acpmux` or another build's home for a build with a home of its own, as every
/// agent shell exports it: ``inheritsAnotherBuildsHome(_:ownHome:root:)``, cmux#29050), else the
/// build's own home (``BuildIdentity/acpmuxHome(userHome:)``, per-build
/// isolation cx-is1kf): NIGHTLY keeps `~/.acpmux`, shared with a standalone
/// `acpmux`; every other build has `~/.acpmux/builds/<key>`, so no build
/// starts, stops or hands off another build's daemon. A daemon in a home of
/// its own listens on an ephemeral port, never the shared daemon's 47811.
/// `ACPMUX_SOCKET` counts only with an explicit `ACPMUX_HOME`: inherited
/// alone (an app launched from another cmux's terminal), it is another
/// daemon's socket.
public nonisolated struct AcpmuxEnvironment: Sendable, Equatable {
    /// How long the app waits for the daemon's answer to one request. A loaded daemon answers
    /// late, not never (#28083); a 2 s bound turned its late answers into failures.
    public static let answerDeadline: Duration = .seconds(30)

    public var executable: URL
    public var home: URL
    public var socketPath: String
    /// Extra `acpmux daemon run` arguments.
    public var daemonArguments: [String]
    /// Variables the daemon and the status client must agree on.
    public var childEnvironment: [String: String]
    /// Whether the daemon this app spawns gets ``offerToolsKey`` `1` rather than `0`: its local sessions then get
    /// the cmux-sessions MCP server (`offer_session`), whatever the harness. On while suggested tasks
    /// are on (``AgentPaneSuggestedTasks``); ``AcpmuxHost`` reads it at each daemon start, so a running
    /// daemon keeps the value it started with.
    public var offersSessionTools = false
    /// Whether the daemon this app spawns keeps the agent message runaway guard on (acpmux
    /// `hub/agent_pairs.rs`); off, it gets ``agentPairGuardKey`` `0`. The Debug Settings toggle
    /// `agent.pairGuard`, read at each daemon start like ``offersSessionTools``.
    public var agentPairGuard = true
    /// The guard's cap and its window in seconds (`agent.pairCap`, `agent.pairWindow`); `0` turns
    /// the cap off. Passed as ``agentPairCapKey`` and ``agentPairWindowKey`` while the guard is on.
    public var agentPairCap = 20
    public var agentPairWindowSeconds = 600
    /// Whether an unsigned development daemon needs its person key on an
    /// inherited descriptor. Signed builds enroll only after checking the peer.
    public var passesPersonKeyAtSpawn = true
    /// The daemon is another app's, reached through `CMUX_NEXT_ACPMUX_ATTACH`
    /// (AcpmuxEnvironment+Attach.swift): this app never starts, hands off or ends it.
    public var isAttached = false
    /// This build's own home while attached (``logPath``); nil otherwise.
    public var ownHome: URL?

    /// The retired cmux-cua socket variables: the spawn environment drops them when inherited, so
    /// no old credential reaches acpmux (Computer Use's endpoint comes from the cmux-tui daemon).
    public static let computerUseKeys = ["CMUX_NEXT_CUA_SOCKET", "CMUX_NEXT_CUA_SOCKET_AUTH_TOKEN"]
    public static let computerUseHostKey = "CMUX_NEXT_CUA_SOCKET_HOST_AUTH_TOKEN"
    /// acpmux `agent_tools::OFFER_TOOLS_ENV`: `1` gives sessions `offer_session`.
    public static let offerToolsKey = "ACPMUX_OFFER_TOOLS"
    /// acpmux `hub::agent_pairs::GUARD_ENV`: `0` turns the agent message runaway guard off.
    public static let agentPairGuardKey = "ACPMUX_AGENT_PAIR_GUARD"
    /// acpmux `config::chief_builtins::CHIEF_MUX_HOME_ENV`: the Chief home whose built-in presets
    /// this daemon fills, in the daemon's own environment (NIGHTLY's app daemon runs its Chief).
    public static let chiefMuxHomeKey = "ACPMUX_CHIEF_MUX_HOME"
    /// acpmux `hub::agent_pairs::MAX_MESSAGES_ENV` and `WINDOW_ENV`.
    public static let agentPairCapKey = "ACPMUX_AGENT_PAIR_MAX_MESSAGES"
    public static let agentPairWindowKey = "ACPMUX_AGENT_PAIR_WINDOW_SECS"

    /// The build-session kill switch (cx-9ettq): with either set, acpmux
    /// starts no agent and the Chief host does not start. A GUI test job sets
    /// one on the app; `childEnvironment` passes it to every acpmux daemon,
    /// router and Chief host the app starts.
    public static let agentLaunchKeys = ["ACPMUX_AGENT_LAUNCH", "CMUX_AGENTS_DISABLED"]

    /// Passed to every acpmux daemon the app starts when the app's launch set them: `CMUX_TRACE_FILE`, the
    /// daemon's Chrome trace of each user action (perf_trace.rs, cmux#55505).
    public static let traceKeys = ["CMUX_TRACE_FILE"]

    /// Passed to every acpmux daemon the app starts when the app's launch set them: `ACPMUX_CI_ANTHROPIC_CHECK_BASE`,
    /// the runner's own model stub that `claude_token.add` asks about a Claude token instead of Anthropic (key_check.rs;
    /// acpmux honours only a loopback URL, so a pasted token never leaves the machine). The Cloud chat proof's
    /// `--model-stub` sets it on the app's launch; without this the daemon never saw it, asked Anthropic about the
    /// made-up login, and the connect failed (run 46611213861 staging: "Anthropic refused this Claude token").
    public static let ciCheckKeys = ["ACPMUX_CI_ANTHROPIC_CHECK_BASE"]

    /// Whether `environment` turns agent launches off (`ACPMUX_AGENT_LAUNCH=deny`
    /// or `CMUX_AGENTS_DISABLED=1`, the same test as acpmux's launch_policy.rs).
    public static func agentLaunchDisabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let launch = environment["ACPMUX_AGENT_LAUNCH"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let disabled = environment["CMUX_AGENTS_DISABLED"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return launch == "deny" || disabled == "1"
    }

    /// Where this app writes why it could not reach the daemon: its own home's `daemon.log`, so an
    /// attached daemon's log (another app's home) gets no line from this app.
    public var logPath: String { (ownHome ?? home).appending(path: "daemon.log", directoryHint: .notDirectory).path }

    /// Whether `ACPMUX_HOME` (`custom`) names another build's home while this build has a home of
    /// its own (`ownHome` is not `root`): the shared root (NIGHTLY's `~/.acpmux`), another
    /// `<root>/builds/<key>`, or a Chief home's acpmux (`~/.cmux/chief/<home>/acpmux`, NIGHTLY's
    /// included; a Chief host passes its own home with no build, so it never comes here). Every
    /// agent shell under acpmux exports its daemon's home, so a tagged
    /// DEV app launched from one inherits it; honoring it made that app hand NIGHTLY's daemon off
    /// to its own and every new NIGHTLY chat waited on the re-adoption (cmux#29050). Reading
    /// another build's chats is ``attachKey``'s job, which never hands off. Any other home (a
    /// test's, one a person names) still wins.
    static func inheritsAnotherBuildsHome(_ custom: String, ownHome: URL, root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let ownPath = ownHome.standardizedFileURL.path
        guard ownPath != rootPath else { return false }
        let path = URL(fileURLWithPath: custom, isDirectory: true).standardizedFileURL.path
        if path == ownPath { return false }
        let builds = rootPath + "/builds"
        let chiefHomes = BuildIdentity.chiefHomesRoot(userHome: root.deletingLastPathComponent()).standardizedFileURL.path
        return path == rootPath || path == builds || path.hasPrefix(builds + "/")
            || path == chiefHomes || path.hasPrefix(chiefHomes + "/")
    }

    /// `~/.acpmux` of `userHome`: NIGHTLY's home, and the root of every build home.
    static func sharedRoot(userHome: URL) -> URL {
        userHome.appendingPathComponent(".acpmux", isDirectory: true)
    }

    /// `CMUX_NEXT_ACPMUX_ROOT`, the directory that stands for `~/.acpmux` in a
    /// Debug compile (live per-build tests); nil in Release.
    static func testRoot(_ environment: [String: String]) -> URL? {
        #if DEBUG
        guard let root = environment["CMUX_NEXT_ACPMUX_ROOT"], !root.isEmpty else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        #else
        return nil
        #endif
    }

    /// Mirrors acpmux `config::socket_path()`: `<home>/acpmux.sock`, or
    /// `/tmp/acpmux-<uid>/<fnv1a64(home)>.sock` (a private 0700 directory)
    /// when that is too long for `sun_path` (96 bytes or more).
    /// The longest Unix socket path every host binds (cmux-agent-pane-policy
    /// `MAX_SOCKET_PATH_BYTES`): macOS's `sun_path` less its NUL.
    static let maxSocketPathBytes = 103

    /// The acpmux daemon socket every host and client resolves (cmux-agent-pane-policy
    /// `environment::socket_path`, tests/cases/environment.json): `configured`
    /// (`ACPMUX_SOCKET`) when set, except an absolute path past the Unix socket limit (a long
    /// TMPDIR), which maps to the short alias acpmux binds; else ``defaultSocketPath(home:uid:)``.
    /// The socket of the acpmux daemon whose `ACPMUX_HOME` is `home`, for this user (no `ACPMUX_SOCKET`):
    /// how Home reaches a Chief's own acpmux (``defaultSocketPath(home:uid:)``).
    public static func socketPath(home: URL) -> String {
        defaultSocketPath(home: home, uid: getuid())
    }

    /// The app's own acpmux home of `userHome` (`~/.acpmux`), the daemon a Chief on the app's acpmux uses.
    public static func appHome(userHome: URL) -> URL { sharedRoot(userHome: userHome) }

    static func socketPath(configured: String?, home: URL, uid: UInt32) -> String {
        guard let configured else { return defaultSocketPath(home: home, uid: uid) }
        if configured.hasPrefix("/"), configured.utf8.count > maxSocketPathBytes {
            return shortAlias(configured, uid: uid)
        }
        return configured
    }

    /// `/tmp/acpmux-<uid>/<fnv1a64(key)>.sock`.
    static func shortAlias(_ key: String, uid: UInt32) -> String {
        "/tmp/acpmux-\(uid)/\(String(format: "%016llx", fnv1a64(key))).sock"
    }

    static func defaultSocketPath(home: URL, uid: UInt32) -> String {
        let preferred = home.appending(path: "acpmux.sock", directoryHint: .notDirectory).path
        if preferred.utf8.count < 96 { return preferred }
        return shortAlias(home.path, uid: uid)
    }

    static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

extension AcpmuxEnvironment {
    /// Whether this is attached to the daemon of `home` (a Chief home's acpmux at quit).
    public func isAttached(to home: URL) -> Bool {
        func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        return isAttached && canonical(self.home) == canonical(home)
    }

    /// `_acpmux/tag`: sets and removes tags of one session (a chat's mute, cx-sg1qz).
    public nonisolated func tag(session: String, set: [String: String], remove: [String]) async throws {
        try await AcpmuxStatusClient.tag(socketPath: socketPath, sessionId: session, set: set, remove: remove)
    }

    /// `_acpmux/rename {sessionId, newName}`: the session's name, the one `cmux agent ls` and
    /// `HOST/NAME` read (Rename Agent Session…; the CLI's `cmux agent session rename`).
    public nonisolated func rename(session: String, newName: String) async throws {
        _ = try await AcpmuxStatusClient.call(socketPath: socketPath, method: "_acpmux/rename",
                                              params: ["sessionId": session, "newName": newName],
                                              deadline: AcpmuxEnvironment.answerDeadline)
    }
}

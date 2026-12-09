import ArgumentParser
import Foundation

struct OpenCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("pane"), completion: paneCompletion) var paneID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "open", helpNames: [])
}

struct DiffCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("source"), completion: .list(["unstaged", "staged", "branch", "last-turn"])) var source: String?
    // The four source selectors are also spelled as bare flags. The legacy
    // parser rejects two different sources itself, so they stay independent
    // declarations here rather than a mutually exclusive group that would
    // fail before `run()` delegates.
    @Flag(name: .customLong("unstaged")) var unstaged = false
    @Flag(name: .customLong("staged")) var staged = false
    @Flag(name: .customLong("branch")) var branch = false
    @Flag(name: .customLong("last-turn")) var lastTurn = false
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Option(name: [.customLong("session"), .customLong("agent-session")]) var sessionID: String?
    @Option(name: [.customLong("cwd"), .customLong("repo"), .customLong("path")], completion: .directory) var cwd: String?
    @Option(name: [.customLong("base"), .customLong("branch-base")]) var base: String?
    @Option(name: .customLong("focus")) var focus: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Option(name: .customLong("title")) var title: String?
    @Option(name: .customLong("layout"), completion: .list(["split", "unified"])) var layout: String?
    @Option(name: .customLong("font-size")) var fontSize: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "diff", helpNames: [])
}

struct MarkdownCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("focus")) var focus: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "markdown", helpNames: [])
}

struct MemoryCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("all")) var all = false
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("groups")) var groups: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "memory", helpNames: [])
}

struct TopCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("all")) var all = false
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("processes")) var processes = false
    @Option(name: .customLong("sort"), completion: .list(["cpu", "mem", "proc"])) var sort: String?
    @Flag(name: .customLong("flat")) var flat = false
    @Option(name: .customLong("format"), completion: .list(["tree", "tsv"])) var format: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "top", helpNames: [])
}

struct TreeCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("all")) var all = false
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "tree", helpNames: [])
}

/// `CurrentTopLevelCommand`, not `CurrentCommand`: `CLI/CMUXCLI+Current.swift`
/// already owns that name for the legacy invocation's parsed options.
struct CurrentTopLevelCommand: SharedLegacyFacadeCommand {
    // `--limit` stays `String?`: the legacy parser owns its 1...200 range check.
    @Option(name: .customLong("limit")) var limit: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "current", helpNames: [])
}

struct IdentifyCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("no-caller")) var noCaller = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "identify", helpNames: [])
}

struct TriggerFlashCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "trigger-flash", helpNames: [])
}

struct RestoreCommand: SharedLegacyFacadeCommand {
    @Option(
        name: .customLong("surface"),
        defaultAsFlag: continuationCurrentSurfaceSentinel,
        parsing: .next,
        completion: surfaceCompletion
    ) var surfaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    static let configuration = CommandConfiguration(
        commandName: "restore",
        abstract: String(
            localized: "cli.help.restore",
            defaultValue: "restore [--surface <id|ref>] <kind> <checkpoint-id> | restore --surface [id|ref]"
        ),
        helpNames: []
    )
}

/// Shares `restore`'s legacy dispatch arm and selector shape; the verb picks
/// between resuming the saved session and forking it.
struct ForkCommand: SharedLegacyFacadeCommand {
    @Option(
        name: .customLong("surface"),
        defaultAsFlag: continuationCurrentSurfaceSentinel,
        parsing: .next,
        completion: surfaceCompletion
    ) var surfaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    static let configuration = CommandConfiguration(
        commandName: "fork",
        abstract: String(
            localized: "cli.help.fork",
            defaultValue: "fork [--surface <id|ref>] <kind> <checkpoint-id> | fork --surface [id|ref]"
        ),
        helpNames: []
    )
}

struct RestoreSessionCommand: SharedLegacyFacadeCommand {
    // `--from` takes a channel (stable, nightly, rc, staging, debug:<tag>) or a
    // path, so it stays free-form rather than offering one kind of candidate.
    @Option(name: .customLong("from")) var from: String?
    @Option(name: .customLong("export"), completion: .file()) var export: String?
    @Flag(name: .customLong("force")) var force = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "restore-session", helpNames: [])
}

/// Dispatched before the legacy parser's command switch. Only the documented
/// `list` verb is offered; the runner also accepts `debug` and `help`.
struct SessionsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("agent")) var agent: String?
    @Option(name: .customLong("session")) var session: String?
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspace: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surface: String?
    @Option(name: .customLong("cwd")) var cwd: String?
    @Option(name: .customLong("state-dir"), completion: .directory) var stateDir: String?
    @Option(name: .customLong("codex-home"), completion: .directory) var codexHome: String?
    @Option(name: .customLong("limit")) var limit: String?
    @Flag(name: .customLong("all")) var all = false
    @Argument(parsing: .allUnrecognized, completion: .list(["list"])) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "sessions", helpNames: [])
}

/// Dispatched before the legacy parser's command switch.
struct SessionCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    static let configuration = CommandConfiguration(
        commandName: "session",
        subcommands: [
            SessionRestoreCommand.self,
            SessionMoveCommand.self,
        ],
        helpNames: []
    )
}

struct SessionRestoreCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("list")) var list = false
    @Option(name: .customLong("session")) var session: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "restore", helpNames: [])
}

struct SessionMoveCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("to")) var to: String?
    @Option(name: .customLong("from")) var from: String?
    @Option(name: .customLong("name")) var name: String?
    @Flag(name: .customLong("no-code")) var noCode = false
    @Option(name: .customLong("port")) var port: String?
    @Option(name: .customLong("identity"), completion: .file()) var identity: String?
    @Option(name: .customLong("ssh-option")) var sshOption: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "move", helpNames: [])
}

/// Dispatched before the legacy parser's command switch.
struct ImportCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @Flag(name: .customLong("yes")) var yes = false
    @Option(name: .customLong("path"), completion: .file()) var path: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "import", helpNames: [])
}

/// Dispatched before the legacy parser's command switch.
struct ReviewCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    static let configuration = CommandConfiguration(
        commandName: "review",
        subcommands: [
            ReviewListCommand.self,
            ReviewShowCommand.self,
            ReviewFindingsCommand.self,
        ],
        helpNames: []
    )
}

struct ReviewListCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("repo"), completion: .directory) var repo: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "list", helpNames: [])
}

struct ReviewShowCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("repo"), completion: .directory) var repo: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "show", helpNames: [])
}

struct ReviewFindingsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("repo"), completion: .directory) var repo: String?
    @Flag(name: .customLong("all")) var all = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "findings", helpNames: [])
}

struct RecoverCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("query")) var query: String?
    @Option(name: .customLong("session")) var session: String?
    @Option(name: .customLong("limit")) var limit: String?
    @Flag(name: .customLong("focus")) var focus = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "recover", helpNames: [])
}

struct ShotCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("format"), completion: .list(["png", "jpg"])) var format: String?
    @Flag(name: .customLong("jpg")) var jpg = false
    @Option(name: .customLong("scale")) var scale: String?
    @Option(name: .customLong("max-width")) var maxWidth: String?
    @Option(name: .customLong("quality")) var quality: String?
    @Option(name: .customLong("region")) var region: String?
    @Option(name: .customLong("out"), completion: .file()) var out: String?
    @Option(name: .customLong("label")) var label: String?
    @Option(name: .customLong("caption")) var caption: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var window: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "shot", helpNames: [], aliases: ["screenshot"])
}

struct RecordCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    // `start` is the default: a bare `cmux record --gif` starts a recording.
    static let configuration = CommandConfiguration(
        commandName: "record",
        subcommands: [
            RecordStartCommand.self,
            RecordStopCommand.self,
            RecordStatusCommand.self,
            RecordNoteCommand.self,
            RecordListCommand.self,
        ],
        defaultSubcommand: RecordStartCommand.self,
        helpNames: []
    )
}

struct RecordStartCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("format"), completion: .list(["mp4", "gif"])) var format: String?
    @Flag(name: .customLong("gif")) var gif = false
    @Option(name: .customLong("fps")) var fps: String?
    @Option(name: .customLong("max-seconds")) var maxSeconds: String?
    @Option(name: .customLong("scale")) var scale: String?
    @Option(name: .customLong("max-width")) var maxWidth: String?
    @Option(name: .customLong("region")) var region: String?
    @Option(name: .customLong("out"), completion: .file()) var out: String?
    @Option(name: .customLong("label")) var label: String?
    @Flag(name: .customLong("no-captions")) var noCaptions = false
    @Option(name: .customLong("window"), completion: windowCompletion) var window: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "start", helpNames: [])
}

struct RecordStopCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id")) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "stop", helpNames: [])
}

struct RecordStatusCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id")) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "status", helpNames: [])
}

struct RecordNoteCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id")) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "note", helpNames: [])
}

struct RecordListCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "list", helpNames: [])
}

struct RPCCommand: SharedLegacyFacadeCommand {
    @Argument var method: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "rpc", helpNames: [])
}

struct SimulatorCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    static let configuration = CommandConfiguration(
        commandName: "simulator",
        abstract: String(
            localized: "cli.help.simulator",
            defaultValue: "simulator <subcommand> [args] [--surface <id|ref|index>]"
        ),
        helpNames: []
    )
}

struct IOSCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    static let configuration = CommandConfiguration(
        commandName: "ios",
        abstract: String(
            localized: "cli.help.ios",
            defaultValue: "ios <subcommand> [args] [--surface <id|ref|index>]"
        ),
        helpNames: []
    )
}

struct AndroidCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []

    static let configuration = CommandConfiguration(
        commandName: "android",
        abstract: String(
            localized: "cli.help.android",
            defaultValue: "android <subcommand> [args] [--surface <id|ref|index>]"
        ),
        helpNames: []
    )
}

struct MobileCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "mobile", helpNames: [])
}

struct SSHCommand: SharedLegacyFacadeCommand {
    @Argument var destination: String?
    @Option(name: .customLong("transport"), completion: .list(["ssh", "mosh"])) var transport: String?
    @Option(name: .customLong("name")) var name: String?
    @Option(name: .customLong("command")) var command: String?
    @Option(name: .customLong("port")) var port: String?
    @Option(name: .customLong("identity"), completion: .file()) var identity: String?
    @Flag(name: [.customShort("A"), .customLong("forward-agent")]) var forwardAgent = false
    @Flag(name: [.customShort("a"), .customLong("no-forward-agent")]) var noForwardAgent = false
    @Option(name: .customLong("ssh-option")) var sshOption: [String] = []
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Argument(parsing: .captureForPassthrough) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh", helpNames: [])
}

struct MoshCommand: SharedLegacyFacadeCommand {
    @Argument var destination: String?
    @Option(name: .customLong("name")) var name: String?
    @Option(name: .customLong("command")) var command: String?
    @Option(name: .customLong("port")) var port: String?
    @Option(name: .customLong("identity"), completion: .file()) var identity: String?
    @Flag(name: [.customShort("A"), .customLong("forward-agent")]) var forwardAgent = false
    @Flag(name: [.customShort("a"), .customLong("no-forward-agent")]) var noForwardAgent = false
    @Option(name: .customLong("ssh-option")) var sshOption: [String] = []
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Argument(parsing: .captureForPassthrough) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "mosh", helpNames: [])
}

struct MoshTmuxCommand: SharedLegacyFacadeCommand {
    @Argument var destination: String?
    @Option(name: .customLong("session")) var session: String?
    @Option(name: .customLong("name")) var name: String?
    @Option(name: .customLong("command")) var command: String?
    @Option(name: .customLong("port")) var port: String?
    @Option(name: .customLong("identity"), completion: .file()) var identity: String?
    @Flag(name: [.customShort("A"), .customLong("forward-agent")]) var forwardAgent = false
    @Flag(name: [.customShort("a"), .customLong("no-forward-agent")]) var noForwardAgent = false
    @Option(name: .customLong("ssh-option")) var sshOption: [String] = []
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "mosh-tmux", helpNames: [])
}

struct SSHTmuxCommand: SharedLegacyFacadeCommand {
    @Argument var destination: String?
    @Option(name: .customLong("port")) var port: String?
    @Option(name: .customLong("identity"), completion: .file()) var identity: String?
    @Option(name: .customLong("socket-name")) var socketName: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Flag(name: .customLong("new-window")) var newWindow = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-tmux", helpNames: [])
}

struct LocalTmuxCommand: SharedLegacyFacadeCommand {
    // See VMCommand's comment: no catch-all argument alongside `subcommands`, and
    // `defaultSubcommand` absorbs anything that doesn't name a declared one. The
    // legacy parser has no default action -- bare `cmux local-tmux` throws its
    // usage -- but the facade only decides what ArgumentParser *accepts*: `run()`
    // delegates to `CMUXCLI.run()`, which re-parses argv and produces the legacy
    // result either way. Without a default, ArgumentParser rejects an unknown verb
    // with "Unexpected argument" before the legacy parser can report its own
    // "Unknown local-tmux subcommand" error. `list` matches the read-only default
    // that `vm`, `auth`, and `remotes` already use.
    static let configuration = CommandConfiguration(
        commandName: "local-tmux",
        subcommands: [
            LocalTmuxStartCommand.self,
            LocalTmuxAttachCommand.self,
            LocalTmuxListCommand.self,
            LocalTmuxStatusCommand.self,
            LocalTmuxDetachCommand.self,
            LocalTmuxCloseCommand.self,
            LocalTmuxCleanupCommand.self,
        ],
        defaultSubcommand: LocalTmuxListCommand.self,
        helpNames: []
    )
}

/// `tmux` is NOT an alias of `local-tmux`: the legacy dispatch accepts it only for
/// the `attach` action and throws `cli.localTmux.error.tmuxAliasAttachOnly` for
/// every other verb (see CLI/cmux.swift). Declaring it as a `local-tmux` alias
/// would offer completions for `tmux start`, `tmux list`, and the rest, all of
/// which the legacy parser rejects. A separate command declaring only `attach`
/// keeps completion honest and still puts `tmux` in the derived command names.
///
/// No `defaultSubcommand` either: it would hoist `attach`'s own options onto
/// bare `cmux tmux`, so completion would offer `cmux tmux --name ...` while
/// `LocalTmuxInvocation.parse` still requires an action token first and rejects
/// every such line. Bare `cmux tmux` parses as this command and delegates, which
/// is what produces the legacy usage error.
///
/// The unrecognized-argument sink is what lets both of those hold at once.
/// Without it ArgumentParser rejects `cmux tmux start` on its own, with
/// "unexpected arguments" and EX_USAGE, so the legacy attach-only diagnostic
/// and its exit code of 1 never run. Collecting the verb instead delegates it,
/// exactly as every other legacy-backed command does. It also swallows
/// `attach` before the subcommand above can match, which changes nothing at
/// runtime -- both paths call the same legacy runner on the same raw argv --
/// and nothing in completion, which is generated from the declared tree.
struct TmuxAliasCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(
        commandName: "tmux",
        subcommands: [LocalTmuxAttachCommand.self],
        helpNames: []
    )
}

struct LocalTmuxStartCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("cwd"), completion: .directory) var cwd: String?
    @Option(name: .customLong("command")) var command: String?
    @Flag(name: [.customLong("detached"), .customLong("no-attach")]) var detached = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "start", helpNames: [], aliases: ["create"])
}

struct LocalTmuxAttachCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("pane"), completion: paneCompletion) var paneID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Option(name: .customLong("focus")) var focus: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Flag(name: .customLong("headless")) var headless = false
    @Flag(name: .customLong("new-client")) var newClient = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "attach", helpNames: [], aliases: ["open"])
}

struct LocalTmuxListCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("json")) var json = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "list", helpNames: [], aliases: ["ls"])
}

struct LocalTmuxStatusCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Flag(name: .customLong("json")) var json = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "status", helpNames: [], aliases: ["info"])
}

struct LocalTmuxDetachCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Option(name: .customLong("client")) var client: String?
    @Flag(name: .customLong("all")) var all = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "detach", helpNames: [])
}

struct LocalTmuxCloseCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "close", helpNames: [], aliases: ["kill", "delete"])
}

struct LocalTmuxCleanupCommand: SharedLegacyFacadeCommand {
    // `prune` is the mutating spelling of `cleanup`, which otherwise dry-runs
    // unless `--prune` is passed. Same routing, so it is declared as an alias.
    @Flag(name: .customLong("prune")) var prune = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "cleanup", helpNames: [], aliases: ["prune"])
}

/// Mirrors `local-tmux` (see its comment for why `list` is the default), minus
/// `detach` and `cleanup`, which `LocalZellijInvocation` does not accept.
struct LocalZellijCommand: SharedLegacyFacadeCommand {
    static let configuration = CommandConfiguration(
        commandName: "local-zellij",
        subcommands: [
            LocalZellijStartCommand.self,
            LocalZellijAttachCommand.self,
            LocalZellijListCommand.self,
            LocalZellijStatusCommand.self,
            LocalZellijCloseCommand.self,
        ],
        defaultSubcommand: LocalZellijListCommand.self,
        helpNames: []
    )
}

struct LocalZellijStartCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("cwd"), completion: .directory) var cwd: String?
    @Option(name: .customLong("command")) var command: String?
    @Flag(name: [.customLong("detached"), .customLong("no-attach")]) var detached = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "start", helpNames: [], aliases: ["create"])
}

struct LocalZellijAttachCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("pane"), completion: paneCompletion) var paneID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Option(name: .customLong("focus")) var focus: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Flag(name: .customLong("headless")) var headless = false
    @Flag(name: .customLong("new-client")) var newClient = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "attach", helpNames: [], aliases: ["open"])
}

struct LocalZellijListCommand: SharedLegacyFacadeCommand {
    @Flag(name: .customLong("json")) var json = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "list", helpNames: [], aliases: ["ls"])
}

struct LocalZellijStatusCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Flag(name: .customLong("json")) var json = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "status", helpNames: [], aliases: ["info"])
}

struct LocalZellijCloseCommand: SharedLegacyFacadeCommand {
    @Option(name: [.customLong("name"), .customLong("session")]) var name: String?
    @Option(name: .customLong("id")) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "close", helpNames: [], aliases: ["kill", "delete"])
}

struct SSHSessionListCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Flag(name: .customLong("all-workspaces")) var allWorkspaces = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-session-list", helpNames: [])
}

struct SSHSessionAttachCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("session-id")) var sessionID: String?
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("pane"), completion: paneCompletion) var paneID: String?
    @Option(name: .customLong("surface"), completion: surfaceCompletion) var surfaceID: String?
    @Option(name: .customLong("split"), completion: .list(["left", "right", "up", "down"])) var split: String?
    @Option(name: .customLong("focus")) var focus: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-session-attach", helpNames: [])
}

struct SSHSessionCleanupCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Flag(name: .customLong("all-workspaces")) var allWorkspaces = false
    @Option(name: .customLong("session-id")) var sessionID: String?
    @Flag(name: .customLong("all")) var all = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-session-cleanup", helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
struct SSHSessionEndCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-session-end", shouldDisplay: false, helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
struct SSHPTYAttachCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "ssh-pty-attach", shouldDisplay: false, helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
struct VMPtyAttachCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id"), completion: vmCompletion) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "vm-pty-attach", shouldDisplay: false, helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
struct VMPtyConnectCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id"), completion: vmCompletion) var id: String?
    @Option(name: .customLong("config"), completion: .file()) var config: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "vm-pty-connect", shouldDisplay: false, helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
/// Runs inside the pane that `cmux vm tui` opens.
struct VMTuiConnectCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("config"), completion: .file()) var config: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "vm-tui-connect", shouldDisplay: false, helpNames: [])
}

/// Internal plumbing entry point, not part of the documented usage() surface.
/// Spawned detached by `vm-tui-connect` to approve the enrollment invitation.
struct VMTuiApproveCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id"), completion: vmCompletion) var id: String?
    @Option(name: .customLong("invitation-id")) var invitationID: String?
    @Option(name: .customLong("invite-file"), completion: .file()) var inviteFile: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "vm-tui-approve", shouldDisplay: false, helpNames: [])
}

/// Hidden compatibility alias for workspaces created before the split helper was nested under `cmux vm`.
struct VMSSHAttachTopLevelCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("id"), completion: vmCompletion) var id: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "vm-ssh-attach", shouldDisplay: false, helpNames: [])
}

struct TodoCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "todo", helpNames: [])
}

/// `cmux chief ...`: the legacy runner owns every verb (some run without the
/// app socket), so the facade declares the family as a passthrough.
struct ChiefCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "chief", helpNames: [])
}

struct CommentsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("repo"), completion: .directory) var repo: String?
    @Flag(name: .customLong("all")) var all = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "comments", helpNames: [])
}

struct SidebarCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "sidebar", helpNames: [])
}

struct PullRequestCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "pr", helpNames: [])
}

struct LeftSidebarCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "left-sidebar", helpNames: [])
}

struct RightSidebarCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Flag(name: .customLong("no-focus")) var noFocus = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "right-sidebar", helpNames: [])
}

struct SetAppFocusCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "set-app-focus", helpNames: [])
}

struct SimulateAppActiveCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "simulate-app-active", helpNames: [])
}

struct SimulateSidebarDragCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Option(name: .customLong("from")) var from: String?
    @Option(name: .customLong("to")) var to: String?
    @Option(name: .customLong("duration-ms")) var durationMS: String?
    @Option(name: .customLong("steps")) var steps: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "simulate-sidebar-drag", helpNames: [])
}

struct ProjectCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "project", helpNames: [])
}

struct WindowNamespaceCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "window", helpNames: [])
}

struct CanvasCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Option(name: .customLong("window"), completion: windowCompletion) var windowID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "canvas", helpNames: [])
}

struct LayoutCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("workspace"), completion: workspaceCompletion) var workspaceID: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "layout", helpNames: [])
}

struct GlaedaCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    // No `defaultSubcommand`: a bare `cmux glaeda` throws its usage.
    static let configuration = CommandConfiguration(
        commandName: "glaeda",
        subcommands: [
            GlaedaRequestCommand.self,
            GlaedaObserveCommand.self,
        ],
        helpNames: []
    )
}

struct GlaedaRequestCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "request", helpNames: [])
}

struct GlaedaObserveCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "observe", helpNames: [])
}

struct AutomationCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    static let configuration = CommandConfiguration(
        commandName: "automation",
        subcommands: [
            AutomationListCommand.self,
            AutomationShowCommand.self,
            AutomationTestCommand.self,
            AutomationEnableCommand.self,
            AutomationDisableCommand.self,
            AutomationLogsCommand.self,
            AutomationReloadCommand.self,
        ],
        defaultSubcommand: AutomationListCommand.self,
        helpNames: []
    )
}

struct AutomationListCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "list", helpNames: [])
}

struct AutomationShowCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "show", helpNames: [])
}

struct AutomationTestCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("event")) var event: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "test", helpNames: [])
}

struct AutomationEnableCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "enable", helpNames: [])
}

struct AutomationDisableCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "disable", helpNames: [])
}

struct AutomationLogsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("limit")) var limit: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "logs", helpNames: [])
}

struct AutomationReloadCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "reload", helpNames: [])
}

struct VPNCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    static let configuration = CommandConfiguration(
        commandName: "vpn",
        subcommands: [
            VPNUpCommand.self,
            VPNDownCommand.self,
            VPNStatusCommand.self,
            VPNRevokeCommand.self,
        ],
        defaultSubcommand: VPNStatusCommand.self,
        helpNames: []
    )
}

struct VPNUpCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "up", helpNames: [], aliases: ["on"])
}

struct VPNDownCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "down", helpNames: [], aliases: ["off"])
}

struct VPNStatusCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "status", helpNames: [])
}

struct VPNRevokeCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "revoke", helpNames: [])
}

struct BillingCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    // No `defaultSubcommand`: a bare `cmux billing` throws its usage.
    static let configuration = CommandConfiguration(
        commandName: "billing",
        subcommands: [BillingCheckoutCommand.self],
        helpNames: []
    )
}

struct BillingCheckoutCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("plan"), completion: .list(["go", "pro", "max"])) var plan: String?
    @Flag(name: .customLong("no-open")) var noOpen = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "checkout", helpNames: [])
}

/// Dispatched before the legacy parser's command switch; its argv (including
/// `run -c '<command>'`) must reach `runSudoCommand` untouched.
struct SudoCommand: SharedLegacyFacadeCommand {
    @Argument(parsing: .captureForPassthrough) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "sudo", helpNames: [])
}

struct VaultCommand: SharedLegacyFacadeCommand {
    // See AuthCommand's comment: no catch-all argument alongside `subcommands`.
    static let configuration = CommandConfiguration(
        commandName: "vault",
        subcommands: [
            VaultSessionsCommand.self,
            VaultSearchCommand.self,
            VaultCheckpointsCommand.self,
            VaultCheckpointCommand.self,
            VaultForkCommand.self,
        ],
        defaultSubcommand: VaultSessionsCommand.self,
        helpNames: []
    )
}

struct VaultSessionsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("agent")) var agent: String?
    @Option(name: .customLong("folder"), completion: .directory) var folder: String?
    @Option(name: .customLong("limit")) var limit: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "sessions", helpNames: [], aliases: ["ls"])
}

struct VaultSearchCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("limit")) var limit: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "search", helpNames: [])
}

struct VaultCheckpointsCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("agent")) var agent: String?
    @Option(name: .customLong("session")) var session: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "checkpoints", helpNames: [])
}

struct VaultCheckpointCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("agent")) var agent: String?
    @Option(name: .customLong("session")) var session: String?
    @Option(name: .customLong("name")) var name: String?
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "checkpoint", helpNames: [])
}

struct VaultForkCommand: SharedLegacyFacadeCommand {
    @Option(name: .customLong("agent")) var agent: String?
    @Option(name: .customLong("session")) var session: String?
    @Option(name: .customLong("checkpoint")) var checkpoint: String?
    @Option(name: .customLong("turn")) var turn: String?
    @Flag(name: .customLong("open")) var open = false
    @Argument(parsing: .allUnrecognized) var arguments: [String] = []
    static let configuration = CommandConfiguration(commandName: "fork", helpNames: [])
}

//! `local_server` strings of the CLI catalog (English and Japanese).

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct LocalServerMessages {
    pub shorthand_help: &'static str,
    pub shorthand_invalid: &'static str,
    pub startup_lifecycle_usage: &'static str,
    pub root_remote_usage: &'static str,
    pub root_server_usage: &'static str,
    pub root_server_scope: &'static str,
    pub root_acp_scope: &'static str,
    pub cmux_root_help: &'static str,
    pub scope_not_in_cmux: &'static str,
    pub mutation_key_note: &'static str,
    pub session_stop_help: &'static str,
    pub help: &'static str,
    pub start_help: &'static str,
    /// The heading over the remote options `cmux daemon start --help` lists.
    pub start_remote_options_heading: &'static str,
    pub ensure_help: &'static str,
    pub status_help: &'static str,
    pub stats_help: &'static str,
    pub stats_unsupported: &'static str,
    pub stop_help: &'static str,
    /// `cmux daemon restart --help`.
    pub restart_help: &'static str,
    pub reload_config_help: &'static str,
    pub running: &'static str,
    /// `daemon status`: the bundled screen-detection plugin runs (`{path}`).
    pub screen_detection_installed: &'static str,
    /// `daemon status`: no plugin at any of `{paths}`.
    pub screen_detection_not_installed: &'static str,
    pub screen_detection_off: &'static str,
    /// `{id}`: the configured `agents.plugin`.
    pub screen_detection_replaced: &'static str,
    pub screen_detection_unreadable: &'static str,
    pub screen_detection_unsupported: &'static str,
    pub screen_detection_unknown: &'static str,
    pub started: &'static str,
    pub stopped: &'static str,
    pub not_running: &'static str,
    pub owner_spawn_failed: &'static str,
    pub owner_not_ready: &'static str,
    pub owner_restore_timeout: &'static str,
    pub owner_busy: &'static str,
    pub owner_restoring: &'static str,
    pub replaced: &'static str,
    /// `server restart` stopped the owner and started this binary's.
    pub restarted: &'static str,
    /// A restart whose new owner did not run every kept terminal again in
    /// time: `{count}` terminals, `{terminals}` their ids.
    pub restart_terminals_not_running: &'static str,
    /// A restart whose new owner did not list its terminals.
    pub restart_terminals_unknown: &'static str,
    pub replace_refused: &'static str,
    pub registry_compacted: &'static str,
    pub registry_compact_owner_running: &'static str,
    pub registry_compact_no_registry: &'static str,
    pub registry_compact_failed: &'static str,
    pub registry_compact_needs_session: &'static str,
    pub registry_premigrate_needs_session: &'static str,
    pub registry_premigrate_max_seconds_invalid: &'static str,
    pub registry_premigrate_failed: &'static str,
    pub reloaded: &'static str,
    pub connect_failed: &'static str,
    pub starting: &'static str,
    pub identity_failed: &'static str,
    /// `identify` timed out: the session is busy, not another build.
    pub identity_timeout: &'static str,
    /// The owner answers, but its workspace registry lock has had one holder
    /// for minutes (a deadlock): `server status` reports it not running.
    pub wedged: &'static str,
    pub communication_failed: &'static str,
    pub invalid_response: &'static str,
    pub reload_rejected: &'static str,
    pub reload_owner_stopped: &'static str,
    pub stop_rejected: &'static str,
    pub wrong_owner: &'static str,
    pub different_session: &'static str,
    pub different_state: &'static str,
    pub invalid_identity: &'static str,
    pub install_key_invalid: &'static str,
    pub unsupported_protocol: &'static str,
    pub force_unsupported: &'static str,
    pub end_terminals_unsupported: &'static str,
    pub if_idle_unsupported: &'static str,
    pub stopped_terminals_ended: &'static str,
    pub session_conflict: &'static str,
    pub machine_not_supported: &'static str,
    pub invalid_session: &'static str,
    pub session_name_required: &'static str,
    pub invalid_action_syntax: &'static str,
    pub start_options_after_action: &'static str,
    pub start_rejects_output_mode: &'static str,
    pub unknown_scope: &'static str,
    pub unknown_server_action: &'static str,
    pub suggestion: &'static str,
    pub unexpected_after_stop: &'static str,
    pub stop_timeout: &'static str,
    /// `--restore-wait-seconds` is not a whole number of seconds in range.
    pub stop_restore_wait_invalid: &'static str,
    pub restart_end_terminals: &'static str,
    /// Progress while `server stop` waits for an owner that holds its
    /// connections unanswered (it restores its session): `{waited}`, `{limit}`.
    pub stop_waiting_restoring: &'static str,
    /// Progress while `server stop` waits for an owner that restored but
    /// reports `lifecycle_ready: false`: `{waited}`, `{limit}`.
    pub stop_waiting_starting: &'static str,
    /// `server stop` gave up on an owner still restoring: `{seconds}`, `{command}`.
    pub stop_gave_up_restoring: &'static str,
    /// `server stop` gave up on an owner still finishing its startup:
    /// `{seconds}`, `{command}`.
    pub stop_gave_up_starting: &'static str,
    pub all_sessions_agent_refused: &'static str,
}

impl LocalServerMessages {
    pub(crate) fn owner_spawn_failed(&self) -> String {
        self.owner_spawn_failed.to_string()
    }

    /// The progress line of a stop that waits `waited` of `limit` seconds
    /// for a restoring owner (`starting`: it restored and finishes startup).
    pub(crate) fn stop_waiting(&self, starting: bool, waited: u64, limit: u64) -> String {
        let text = if starting { self.stop_waiting_starting } else { self.stop_waiting_restoring };
        text.replace("{waited}", &waited.to_string()).replace("{limit}", &limit.to_string())
    }

    /// Why a stop gave up after `seconds` on a restoring owner, and the
    /// `command` that retries with a longer wait.
    pub(crate) fn stop_gave_up(&self, starting: bool, seconds: u64, command: &str) -> String {
        let text = if starting { self.stop_gave_up_starting } else { self.stop_gave_up_restoring };
        text.replace("{seconds}", &seconds.to_string()).replace("{command}", command)
    }

    /// The message of a failed ensure, shared by `server ensure` and attach.
    pub(crate) fn ensure_failed(&self, error: &crate::local_owner::EnsureError) -> String {
        use crate::local_owner::EnsureError;
        match error {
            EnsureError::Spawn(_) => self.owner_spawn_failed(),
            EnsureError::NotReady => self.owner_not_ready.to_string(),
            EnsureError::RestoreTimeout => self.owner_restore_timeout.to_string(),
            EnsureError::Busy => self.owner_busy.to_string(),
            EnsureError::WrongOwner => self.wrong_owner.to_string(),
            EnsureError::DifferentSession => self.different_session.to_string(),
            EnsureError::DifferentState => self.different_state.to_string(),
            EnsureError::InvalidIdentity => self.invalid_identity.to_string(),
            EnsureError::UnsupportedProtocol => self.unsupported_protocol.to_string(),
        }
    }

    pub(crate) fn unknown_scope(&self, scope: &str, suggestion: Option<&str>) -> String {
        self.with_suggestion(self.unknown_scope.replace("{scope}", scope), suggestion)
    }

    /// `scope` is the lifecycle scope's word on this surface: `daemon` on
    /// `cmux` (where `server` is the machine server), `server` on `cmux-tui`.
    pub(crate) fn unknown_server_action(
        &self,
        scope: &str,
        action: &str,
        suggestion: Option<&str>,
    ) -> String {
        self.with_suggestion(
            self.unknown_server_action.replace("{scope}", scope).replace("{action}", action),
            suggestion,
        )
    }

    pub(super) fn with_suggestion(&self, message: String, suggestion: Option<&str>) -> String {
        match suggestion {
            Some(candidate) => {
                format!("{message} {}", self.suggestion.replace("{candidate}", candidate))
            }
            None => message,
        }
    }
}

pub(super) fn english() -> LocalServerMessages {
    cmux_embed::packed_struct!(LocalServerMessages {
        shorthand_help: "USAGE\n  cmux help shorthands\n\nShorthands use the same public resource operations and output modes.\n-t/--target accepts a cmux selector, not tmux session:window.pane syntax.\nNo target means current in the selected session. Lists stay within that session.\nsplitw defaults to down; -h is right and -v is down. Use --help for help.\nselectp accepts one of -L/-R/-U/-D. neww accepts -n NAME.\nrenamew accepts one new name. capturep always prints (-p is optional).\nsend-keys accepts key names (Enter, C-c, M-x); -l joins literal UTF-8 text.\nIt does not mix arbitrary text and key names. Use terminal write for text.\nResource paths may omit current: pane split, term read, ws rename --name NAME.\nExplicit selector paths win; name: forces names that match command words.\nNo new-session alias: use cmux --session NAME or daemon ensure --session NAME.\n",
        shorthand_invalid: "invalid or unsupported shorthand argument {value}; use cmux help shorthands",
        // retry-prompt-ok: describes the reload-config command
        startup_lifecycle_usage: "  cmux daemon <ACTION>     Start, inspect, stop, or reload one local session\n  cmux remote connect <ROUTE>  Attach through an authenticated remote route\n  cmux remote ssh <HOST>       Bootstrap and attach over direct SSH\n  cmux remote forward <ROUTE>  Forward a workspace TCP service locally\n  cmux remote rpc <ROUTE>     Run workspace coding-agent RPC requests\n  cmux remote enroll <ACTION> Enroll, approve, list, or revoke devices\n  cmux remote known-daemons   List client-pinned daemon identities and routes\n  cmux remote stop            Stop a replaceable SSH sidecar explicitly",
        root_remote_usage: "  cmux remote <connect|ssh|exec|cp|forward|dial-tcp|rpc|enroll|known-daemons|stop> [OPTIONS]",
        root_server_usage: "  cmux daemon <start|ensure|status|stats|stop|restart|reload-config> [OPTIONS]",
        root_server_scope: "  daemon        Manage one named local durable session owner",
        root_acp_scope: "  acp           Session engine CLI (`cmux agent --help` for session commands)",
        cmux_root_help: "cmux - terminal multiplexer and cmux app control\n\nSTART HERE\n  cmux login                    Sign in to cmux (`cmux whoami` says who, `cmux logout`)\n  cmux chat \"fix the tests\"     Start an agent chat here; --on cloud|vm:NAME|DEVICE runs it elsewhere\n  cmux chats                    Every chat on this device: list, open\n  cmux customize \"night theme\"  Change cmux by asking: it previews live; then apply or discard\n  cmux vm ls                    Your Cloud VMs; `cmux vm --help` makes, pauses and deletes them\n  cmux device list              Your paired devices: list, invite, add, remove\n  cmux setup list               Set up harnesses, machines and accounts, from an agent\n  cmux docs guide               How cmux fits together, and how to use it (offline)\n\nCOMMON TASKS (in a cmux terminal, `current` is its own pane and workspace)\n  cmux identify                                 Where you run: session, workspace, pane, tab, terminal ids\n  cmux skill show                               The agent guide: targeting, waits, reads, cleanup\n  cmux pane current neighbor right              The pane on your right (pane - if none)\n  cmux tab list --pane <pane>                   Its tabs; CONTENT ID is each terminal\n  cmux terminal <terminal> screen read          Read a terminal's screen\n  cmux pane current split --right               A new terminal on your right\n  cmux terminal <terminal> send --text <command> --wait none   Run a command in it (types it, presses Enter)\n  cmux terminal <terminal> screen wait --pattern <regex>   Wait for its output\n  cmux workspace current rename <name>          Rename this workspace (not a folder)\n  The person's focus stays where it is: pass --focus only when they ask to go there.\n  An agent chat with the cmux tools (cmux_exec) uses them instead of this CLI.\n\nUSAGE\n  cmux                          Open the TUI (attach to or start the session)\n  cmux attach [START OPTIONS]\n  cmux [GLOBAL OPTIONS] <scope> <action>\n\nGLOBAL OPTIONS\n  --socket <path>           Connect to an exact local session socket\n  --session <name>          Route through a named local session\n  --machine <id>            Route through a machine (before the scope); after an app\n                            action's words, that action's own argument\n  --all-sessions            Run a list on every local session (records gain `session`)\n  <session>:<id>            An id on another local session (`build:ws_…`) routes there\n  --app-socket <path>       Connect to an exact app control socket\n  --idempotency-key <key>   Retry a failed change with the key it printed\n  --json                    Print one JSON result\n  --jsonl                   Print one JSON value per result or event\n  --quiet                   Suppress successful output\n  -h, --help                Show command help\n\nYOU AND YOUR CHATS\n  login         Sign in to cmux; `cmux logout` signs out, `cmux whoami` says who\n  chat          Start an agent chat here, or elsewhere with --on; `cmux chat --help`\n  chats         Every chat on this device, from every harness: list, open\n  move          Move agent chats to another machine; `cmux move --help` (also teleport, evacuate)\n  teleport      The same verb as `cmux move`\n  evacuate      `cmux move` for every idle chat on this machine, to `auto` by default\n  board         Preview: this Mac's sessions by folder and branch, as JSON (Labs)\n  vm            Your Cloud VMs: make, list, pause, resume, delete (`cmux cloud` is its old name)\n  env           Your Cloud environments: repo, setup, variables, secrets, files\n  device        This person's devices: list, invite, add, remove, audit, show, doctor\n  setup         Set up cmux from an agent (trust, harnesses, machines); `cmux setup list`\n  settings      Read and change cmux.json settings\n  customize     Change cmux by asking: preview live, apply, discard, roll back; `cmux customize --help`\n  open          Open files, folders and URLs in cmux\n  video         Watch a video (.mp4, .mov, .webm), or two side by side, in a cmux tab; `cmux video --help`\n  usage         Your own efficiency insights (cache waste by cause), computed here; `cmux usage insights --json`\n  notify        Post or clear a notification (the macOS `cmux notify` flags)\n  history       List, search and edit history, also with the app closed\n  bookmark      List and search browser bookmarks\n  accounts      List the app's AI provider accounts\n  billing       Start, read and manage a paid plan; `cmux billing --help`\n  chief         Talk to your Chief, live with Home; `cmux chief --help`\n  feedback      Send feedback to the cmux team: open Send Feedback, or send with --email and --body\n  welcome       Show the cmux logo and default keyboard shortcuts\n\nAGENT AND SCRIPT CONTROL\n  machine       Old name of `device`; also the machine catalog (`cmux machine --help`)\n  identify      Where this command runs (in a cmux-tui pane: its session, workspace, pane, tab)\n  skill         The agent guide for this CLI, built from it: `cmux skill show`\n  session       This session: snapshot (the whole topology as JSON), show, stop, journal\n  client        The clients attached to this session: list, show, detach\n  workspace     Create and organize workspaces\n  screen        Create and organize screens\n  pane          Split, focus, and organize panes\n  tab           Create and organize terminal or browser tabs\n  terminal      Read, write, and attach to terminals\n  browser       Navigate browsers and drive app browser pages\n  notification  List and create notifications\n  attention     Mark a tab as needing the person, or clear the mark\n  agent         Manage agent sessions, search prompts and replies, and report terminal agent state\n  agents        Agent chats as JSON: start (harness, model), read, send, interrupt; dialogs\n  agent-config  Claude Code's and Codex's own setup: skills, hooks, settings, mcp (Labs)\n  room          Organize workspaces into rooms\n  space         List and organize spaces\n  closed        List and reopen closed tabs, screens, workspaces\n  git           Read a repository's status and changes; capture checkpoints\n  project       A project's own actions from .cmux/actions.json: `cmux project actions`\n  status        Show loading indicators for scripts and agents\n  acp           Session engine CLI (`cmux agent --help` for session commands)\n                its verbs run as plain cmux too: `cmux last|wait|info|bg|who-else|new|ensure …`\n  harness       Bring your own harness: list, add, doctor, reload (`cmux acp harness`)\n  mcp           Serve cmux tools to MCP clients (off by default); `cmux mcp --help`\n  avatar        Set or read a chat participant's picture\n  auth          Print a short-lived cmux access token for the platform API; `cmux auth --help`\n  token         API tokens (cmux_pat_) for scripts and CI: create, list, revoke; `cmux token --help`\n  window        List the app's windows\n  keybinding    List and resolve keyboard shortcuts\n  errors        Read and clear the app's error journal\n  events        Stream app events as JSON lines\n  app           ping, identify, capabilities, and app actions\n  action        List, describe, and run app actions\n  docs          Search the command catalog without connecting to a session\n  completion    Shell completion for every scope, verb and option: `cmux completion zsh|bash|fish`\n  script        Run JavaScript against cmux in a sandboxed script session\n  run           Run a TypeScript cmux script, or one task on a throwaway Cloud VM\n  daemon        Start, inspect, and stop the local session owner\n  server        Run this machine as a cmux server; `cmux server --help`\n  remote        Authenticated remote operations: connect, ssh, forward, enroll\n  host          This machine's supervisor and remote hosting; `cmux host --help`\n  link          This machine's overlay link to paired machines\n  github        GitHub credentials and gh for agents\n  workflow      Start, inspect, pause and resume daemon workflows; `cmux workflow --help`\n  remote-host   cmux Remote: the macOS grants for Computer Use and Screen Sharing\n  computer-use  cmux Computer Use: status, tools, call, screenshot, approvals, machines, mcp\n\nApp actions marked for the CLI also run by their CLI name (`cmux action list`\nshows them). An action waits until its work is done; --no-wait returns when\nthe app accepts it.\n\nRun `cmux <scope> --help` for scope-specific paths, `cmux help start` for\nstart options, `cmux help shorthands` for tmux-style shorthands and\n`cmux help keys` for the TUI's key bindings.\n",
        scope_not_in_cmux: "\"{scope}\" is not part of cmux; run `cmux --help` for its scopes",
        // retry-prompt-ok: the change may have applied; only its key makes a repeat safe
        mutation_key_note: "idempotency key: {key}\nThe change may still apply. To retry it safely, run the same command with --idempotency-key {key}.",
        session_stop_help: "  cmux session <name>|current stop",
        help: "USAGE\n  cmux daemon start [START OPTIONS]\n  cmux daemon ensure [--session <name>] [--socket <path>] [--terminal-reap-grace-seconds <n>]\n  cmux daemon status [--session <name>] [--socket <path>]\n  cmux daemon stats [--session <name>] [--socket <path>]\n  cmux daemon stop [--session <name>] [--socket <path>] [--force] [--end-terminals] [--if-idle]\n  cmux daemon restart [--session <name>] [--socket <path>] [--force]\n  cmux daemon reload-config [--session <name>] [--socket <path>]\n\n`daemon` (`cmux-tui server`) always targets the local durable mux owner for one named session.\nUse `cmux remote --help` for authenticated remote-daemon lifecycle.\n",
        start_help: "USAGE\n  cmux daemon start [START OPTIONS]\n\nStart the local durable mux owner for one named session in the foreground.\n",
        start_remote_options_heading: "REMOTE OPTIONS (the explicit remote flags `cmux remote --help` names)",
        ensure_help: "USAGE\n  cmux daemon ensure [--session <name>] [--socket <path>] [--terminal-reap-grace-seconds <n>]\n\nStart a detached local session owner when none is running, wait until it\naccepts clients, and report it. Ensuring a running session succeeds.\n--terminal-reap-grace-seconds starts the owner with that reap grace (30 s\nwithout it): the owner ends a terminal that has had no tab for that long.\nA running owner keeps its own.\n",
        status_help: "USAGE\n  cmux daemon status [--session <name>] [--socket <path>]\n",
        stats_help: "USAGE\n  cmux daemon stats [--session <name>] [--socket <path>]\n\nReport where the daemon spends its time: registry lock waits and holders,\njournal writer batch sizes and commit latency, and connection admission.\nUse --json for the exact `server-stats` object.\n",
        stats_unsupported: "this server does not support server-stats: it is an older build than this CLI. `cmux daemon status` still works; do not stop the server for stats, that ends its terminals.",
        stop_help: "USAGE\n  cmux daemon stop [--session <name>] [--socket <path>] [--force] [--end-terminals]\n    [--if-idle] [--restore-wait-seconds <n>]\n\nStopping an absent server succeeds. Durable session topology is preserved.\n--if-idle stops the server only while no other client is connected and no\nterminal is starting, being reattached or running; otherwise it keeps\nrunning, the command says what uses it and exits 1. A client that connects at\nthe same moment is refused. An older server that cannot tell keeps running,\nand the command exits 4.\n--end-terminals ends every terminal and removes its tabs first (test teardown),\nthen removes the session's terminal and resume state (the launch snapshot and\nthe terminal-host records). The Chief store, conversations, git checkpoints,\ndiff comments and session settings stay.\nA server that is still restoring its session is stopped when the restore ends;\nthe stop waits up to --restore-wait-seconds (default 120, at most 3600) and\nshows its progress on stderr.\n",
        restart_help: "USAGE\n  cmux daemon restart [--session <name>] [--socket <path>] [--force]\n    [--restore-wait-seconds <n>]\n\nReplaces the session's local server with this cmux binary and keeps every\nterminal: the server stops as an update hands it off, and the server this\nbinary starts adopts its terminals. Run it from a new build to apply a daemon\nedit to a running session. With no server running, it starts one.\n",
        reload_config_help: "USAGE\n  cmux daemon reload-config [--session <name>] [--socket <path>]\n",
        running: "local server is running",
        screen_detection_installed: "screen detection: installed ({path})",
        screen_detection_not_installed: "screen detection: not installed (looked in {paths}); a dismissed agent dialog clears only when the agent reports its own status or its next hook runs",
        screen_detection_off: "screen detection: off (agents.screen_detection is false)",
        screen_detection_replaced: "screen detection: replaced by agents.plugin {id}",
        screen_detection_unreadable: "screen detection: off (the agents settings in the config file could not be read)",
        screen_detection_unsupported: "screen detection: not supported on this platform",
        screen_detection_unknown: "screen detection: unknown (the server did not report its executable path)",
        started: "local server started",
        stopped: "local server stopped; durable session topology was preserved",
        not_running: "local server is not running; nothing needed to be stopped",
        owner_spawn_failed: "cannot start the detached session owner; the client log under the session state directory names the cause",
        owner_not_ready: "the detached session owner did not become ready; the client log under the session state directory names the cause",
        owner_restore_timeout: "the session owner is running but its restore made no progress for 2 minutes; the client log under the session state directory shows where it stopped",
        owner_busy: "the session owner is running but refused every connection at its connection limit; restart cmux-tui to free its connections",
        owner_restoring: "cmux: the session owner is restoring its terminals; waiting for it (up to 2 minutes)",
        replaced: "the unresponsive session owner was stopped and a new local server started",
        restarted: "the local server was replaced by this build; every terminal was kept",
        restart_terminals_not_running: "the local server was replaced by this build, but {count} kept terminals are not running again yet: {terminals}; `cmux terminal list` shows them",
        restart_terminals_unknown: "the local server was replaced by this build, but it did not list its terminals, so whether every kept terminal runs again is not known; `cmux terminal list` shows them",
        replace_refused: "cannot replace the unresponsive session owner; the client log under the session state directory names the cause",
        registry_compacted: "the session registry was compacted",
        registry_compact_owner_running: "the session is running; its registry compacts only while it is stopped (cmux-tui server stop)",
        registry_compact_no_registry: "the session has no saved registry to compact",
        registry_compact_failed: "cannot compact the session registry; it was left unchanged",
        registry_compact_needs_session: "server compact-registry needs --session <name> (the stopped session to compact)",
        registry_premigrate_needs_session: "server premigrate-registry needs --session <name>",
        registry_premigrate_max_seconds_invalid: "--max-seconds must be a whole number from 1 to 86400",
        registry_premigrate_failed: "cannot premigrate the session registry; the next start migrates it",
        reloaded: "local server configuration reloaded",
        connect_failed: "cannot connect to the local server: no session answered on its socket; `cmux daemon ensure` starts the named session",
        starting: "the local server is still starting (restoring its session); it takes lifecycle commands once its restore ends",
        identity_failed: "cannot verify the local server identity; use the cmux build that started the session",
        identity_timeout: "the local server did not answer within 10 s: it is running but busy (this is not a build mismatch); `cmux daemon stats` shows where it spends its time",
        wedged: "the local server is stuck: its workspace registry has been locked for minutes; `server ensure` replaces it, and terminals keep running",
        communication_failed: "communication with the local server failed: it closed the connection before it answered; `cmux daemon status` says whether it still runs",
        invalid_response: "the local server returned an invalid lifecycle response; use the cmux build that started the session",
        reload_rejected: "the local server rejected the configuration reload; its diagnostics name the setting to fix",
        reload_owner_stopped: "the local server stopped before it applied the configuration reload; it reads the configuration when the session starts again",
        // retry-prompt-ok: --force disconnects active clients, the person must choose it
        stop_rejected: "the local server rejected the stop request; retry with --force only when active clients can disconnect",
        wrong_owner: "the selected socket is not owned by a cmux local server",
        different_session: "the selected socket belongs to a different session",
        different_state: "the session's running owner serves another state directory (it was deleted or replaced); stop that owner with `cmux daemon stop`",
        invalid_identity: "the local server returned an incomplete lifecycle identity",
        install_key_invalid: "--install-key-stdin needs one install key line on standard input",
        unsupported_protocol: "the selected session uses an incompatible cmux-tui protocol; restart it with this cmux build",
        force_unsupported: "this local server cannot accept a safely fenced forced stop: it is another build than this CLI. Restart it with this CLI:",
        end_terminals_unsupported: "this local server cannot end its terminals on stop: it is another build than this CLI. Restart it with this CLI, then stop it again:",
        if_idle_unsupported: "this local server cannot tell whether it is idle (it is an older build than this CLI), so it keeps running. Stop it without --if-idle, or restart it with this CLI and stop it again:",
        stopped_terminals_ended: "local server stopped; every terminal was ended",
        session_conflict: "the session name conflicts with --session",
        machine_not_supported: "--machine cannot target a local server; use the machine resource commands",
        invalid_session: "the session name is invalid; use one path component without separators or control characters",
        session_name_required: "session stop requires an exact session name or current",
        invalid_action_syntax: "unknown or incomplete server action; use --help",
        start_options_after_action: "server start options must appear after `server start`",
        start_rejects_output_mode: "server start does not support output modes",
        unknown_scope: "unknown resource scope \"{scope}\".",
        unknown_server_action: "unknown {scope} action \"{action}\"; run `cmux {scope} --help` for its actions.",
        suggestion: "Did you mean `{candidate}`?",
        unexpected_after_stop: "local server sent unexpected data after accepting shutdown",
        stop_timeout: "timed out waiting for the local server to stop",
        stop_restore_wait_invalid: "--restore-wait-seconds must be a whole number of seconds from 1 to 3600",
        restart_end_terminals: "restart keeps every terminal; to end them, use `cmux daemon stop --end-terminals`",
        stop_waiting_restoring: "cmux: the local server is restoring its session; the stop waits for the restore to end ({waited} s of up to {limit} s)",
        stop_waiting_starting: "cmux: the local server restored its session and is finishing its startup; the stop waits for it ({waited} s of up to {limit} s)",
        stop_gave_up_restoring: "the local server did not stop: after {seconds} s it is still restoring its session (registry and terminal hosts) or too busy to answer. Its client log under the session state directory shows what the restore waits for. To wait longer, run: {command}",
        stop_gave_up_starting: "the local server did not stop: it restored its session, but after {seconds} s it is still finishing its startup. To wait longer, run: {command}",
        all_sessions_agent_refused: "--all-sessions is refused for an agent caller ({marker} is set); drop --all-sessions to list this session",
    })
}

pub(super) fn japanese() -> LocalServerMessages {
    cmux_embed::packed_struct!(LocalServerMessages {
        shorthand_help: "使用方法\n  cmux help shorthands\n\n短縮形は同じ公開リソース操作と出力形式を使います。\n-t/--target は cmux セレクターです。tmux の session:window.pane 形式ではありません。\n対象の省略は選択したセッションの current です。一覧もそのセッション内です。\nsplitw の既定は下、-h は右、-v は下です。ヘルプは --help を使います。\nselectp は -L/-R/-U/-D の一つ、neww は -n NAME を受け付けます。\nrenamew は新しい名前一つ、capturep は常に出力します（-p は省略可）。\nsend-keys は Enter、C-c、M-x などのキー名、-l は UTF-8 文字列を連結します。\n文字列とキー名の混在には対応しません。文字列には terminal write を使います。\nリソースの current は省略可能です: pane split、term read、ws rename --name NAME。\n明示的なセレクターパスを優先します。コマンドと同名なら name: を使います。\nnew-session はありません。cmux --session NAME または daemon ensure --session NAME を使います。\n",
        shorthand_invalid: "短縮形の引数 {value} は無効または未対応です。cmux help shorthands を参照してください",
        // retry-prompt-ok: describes the reload-config command
        startup_lifecycle_usage: "  cmux daemon <操作>       一つのローカルセッションを起動、確認、停止、再読み込み\n  cmux remote connect <ルート>  認証済みリモートルート経由で接続\n  cmux remote ssh <ホスト>       直接 SSH で導入して接続\n  cmux remote forward <ルート>  ワークスペースの TCP サービスをローカル転送\n  cmux remote rpc <ルート>       ワークスペースのコーディングエージェント RPC を実行\n  cmux remote enroll <操作>      デバイスを登録、承認、一覧、失効\n  cmux remote known-daemons      クライアントに固定したデーモン ID とルートを一覧表示\n  cmux remote stop               置換可能な SSH サイドカーを明示的に停止",
        root_remote_usage: "  cmux remote <connect|ssh|exec|cp|forward|dial-tcp|rpc|enroll|known-daemons|stop> [オプション]",
        root_server_usage: "  cmux daemon <start|ensure|status|stats|stop|restart|reload-config> [オプション]",
        root_server_scope: "  daemon        一つの名前付きローカル永続セッション所有者を管理",
        root_acp_scope: "  acp           セッションエンジンの CLI (セッションの操作は `cmux agent --help`)",
        cmux_root_help: "cmux - ターミナルマルチプレクサと cmux アプリの操作\n\nはじめに\n  cmux login                    cmux にサインイン (`cmux whoami` で確認、`cmux logout`)\n  cmux chat \"テストを直して\"    ここでエージェントのチャットを開始。--on cloud|vm:名前|デバイス で別の場所で実行\n  cmux chats                    このデバイスのすべてのチャット: 一覧と再オープン\n  cmux customize \"夜のテーマ\"   話しかけて cmux を変える。ライブでプレビューし、適用か破棄を選ぶ\n  cmux vm ls                    あなたの Cloud VM。作成、一時停止、削除は `cmux vm --help`\n  cmux device list              ペアリングしたデバイス: 一覧、招待、追加、削除\n  cmux setup list               エージェントからハーネス、マシン、アカウントをセットアップ\n  cmux docs guide               cmux の全体の仕組みと使い方（オフライン）\n\nよく使う操作 (cmux のターミナル内では `current` はそのペインとワークスペース)\n  cmux identify                                 実行場所: セッション、ワークスペース、ペイン、タブ、ターミナルの ID\n  cmux skill show                               エージェントガイド: 対象の指定、待機、読み取り、後片付け\n  cmux pane current neighbor right              右隣のペイン (ない場合は pane -)\n  cmux tab list --pane <ペイン>                 そのタブ一覧。CONTENT ID が各ターミナル\n  cmux terminal <ターミナル> screen read        ターミナルの画面を読む\n  cmux pane current split --right               右に新しいターミナルを開く\n  cmux terminal <ターミナル> send --text <コマンド> --wait none   コマンドを実行 (入力して Enter を押す)\n  cmux terminal <ターミナル> screen wait --pattern <正規表現>   出力を待つ\n  cmux workspace current rename <名前>          このワークスペースの名前を変える (フォルダではない)\n  本人のフォーカスは動かさない。--focus は本人がそこへ移ると言ったときだけ付ける。\n  cmux のツール (cmux_exec) を持つエージェントのチャットは、この CLI の代わりにそれを使う。\n\n使い方\n  cmux                          TUI を開く (セッションに接続、なければ開始)\n  cmux attach [開始オプション]\n  cmux [グローバルオプション] <スコープ> <アクション>\n\nグローバルオプション\n  --socket <パス>           指定したローカルセッションソケットに接続\n  --session <名前>          名前付きローカルセッションを経由\n  --machine <ID>            マシンを経由 (スコープの前)。アプリのアクション名の後では、\n                            そのアクション自身の引数\n  --all-sessions            一覧をすべてのローカルセッションで実行 (各レコードに `session` を追加)\n  <セッション>:<ID>         別のローカルセッションの ID (`build:ws_…`) はそのセッションへ送る\n  --app-socket <パス>       指定したアプリ制御ソケットに接続\n  --idempotency-key <キー>  失敗した変更を、表示されたキーで再試行\n  --json                    JSON の結果を一つ出力\n  --jsonl                   結果またはイベントごとに JSON 値を一つ出力\n  --quiet                   成功時の出力を省略\n  -h, --help                コマンドのヘルプを表示\n\nあなたとチャット\n  login         cmux にサインイン。`cmux logout` でサインアウト、`cmux whoami` で確認\n  chat          ここで、または --on で別の場所でエージェントのチャットを開始。`cmux chat --help`\n  chats         このデバイスの全ハーネスのチャット: 一覧と再オープン\n  move          エージェントのチャットを別のマシンへ移動。`cmux move --help` (teleport、evacuate も同じ動詞)\n  teleport      `cmux move` と同じ動詞\n  evacuate      このマシンの待機中のチャットをすべて `cmux move` (既定の移動先は auto)\n  board         プレビュー: この Mac のセッションをフォルダとブランチ別に JSON で表示 (Labs)\n  vm            あなたの Cloud VM: 作成、一覧、一時停止、再開、削除 (`cmux cloud` は旧名)\n  env           Cloud 環境: リポジトリ、セットアップ、変数、シークレット、ファイル\n  device        この人のデバイス: 一覧、招待、追加、削除、監査、表示、診断\n  setup         エージェントから cmux をセットアップ (信頼、ハーネス、マシン)。`cmux setup list`\n  settings      cmux.json の設定の読み取りと変更\n  customize     話しかけて cmux を変える: ライブでプレビュー、適用、破棄、ロールバック。`cmux customize --help`\n  open          ファイル、フォルダ、URL を cmux で開く\n  video         動画 (.mp4、.mov、.webm) を cmux のタブで再生。2 本を並べて比較も。`cmux video --help`\n  usage         自分の利用効率の分析 (原因別のキャッシュ書き込みの無駄)。この端末で計算。`cmux usage insights --json`\n  notify        通知の送信と消去 (macOS 版 `cmux notify` と同じフラグ)\n  history       履歴の一覧、検索、編集 (アプリを閉じていても使える)\n  bookmark      ブラウザのブックマークの一覧と検索\n  accounts      アプリの AI プロバイダアカウントの一覧\n  billing       有料プランの開始・確認・管理。`cmux billing --help`\n  chief         Chief と話す (Home とリアルタイムで同期)。`cmux chief --help`\n  feedback      cmux チームへフィードバックを送る: 「フィードバックを送信」を開く、または --email と --body で送信\n  welcome       cmux のロゴと既定のキーボードショートカットを表示\n\nエージェントとスクリプトの操作\n  machine       `device` の旧名。マシンカタログも (`cmux machine --help`)\n  identify      このコマンドの実行場所 (cmux-tui のペインではそのセッション、ワークスペース、ペイン、タブ)\n  skill         この CLI から生成するエージェントガイド: `cmux skill show`\n  session       このセッション: snapshot (全体構成の JSON)、show、stop、ジャーナル\n  client        このセッションに接続中のクライアント: 一覧、表示、切断\n  workspace     ワークスペースの作成と整理\n  screen        スクリーンの作成と整理\n  pane          ペインの分割、フォーカス、整理\n  tab           ターミナルタブやブラウザタブの作成と整理\n  terminal      ターミナルの読み取り、書き込み、接続\n  browser       ブラウザの移動とアプリのブラウザページの操作\n  notification  通知の一覧と作成\n  attention     タブに本人の対応が必要と印を付ける、またはその印を消す\n  agent         エージェントセッションの管理、プロンプトと返信の検索、ターミナルのエージェント状態の報告\n  agents        エージェントのチャットを JSON で操作 (ハーネスとモデルを指定して開始、読み取り、送信、中断、ダイアログ)\n  agent-config  Claude Code と Codex 自身の設定: skills、hooks、settings、mcp (Labs)\n  room          ワークスペースをルームに整理\n  space         スペースの一覧と整理\n  closed        閉じたタブ、スクリーン、ワークスペースの一覧と再オープン\n  git           リポジトリの状態と変更を読み、チェックポイントを保存\n  project       プロジェクト自身のアクション (.cmux/actions.json): `cmux project actions`\n  status        スクリプトやエージェントの処理中表示を出す\n  acp           セッションエンジンの CLI (セッションの操作は `cmux agent --help`)\n  harness       独自のハーネス: 一覧、追加、診断、再読み込み (`cmux acp harness`)\n  mcp           MCP クライアントに cmux のツールを提供 (既定でオフ)。`cmux mcp --help`\n  avatar        チャット参加者の画像の設定と取得\n  auth          プラットフォーム API 用の短時間有効な cmux アクセストークンを表示。`cmux auth --help`\n  token         スクリプトや CI 用の API トークン (cmux_pat_): 作成、一覧、取り消し。`cmux token --help`\n  window        アプリのウィンドウ一覧\n  keybinding    キーボードショートカットの一覧と解決\n  errors        アプリのエラージャーナルの読み取りと消去\n  events        アプリのイベントを JSON 行で表示\n  app           ping、identify、capabilities とアプリのアクション\n  action        アプリのアクションの一覧、説明、実行\n  docs          セッションに接続せずにコマンドカタログを検索\n  completion    すべてのスコープ、動詞、オプションのシェル補完: `cmux completion zsh|bash|fish`\n  script        サンドボックスのスクリプトセッションで JavaScript を実行\n  run           TypeScript の cmux スクリプト、または使い捨て Cloud VM でのタスクを実行\n  daemon        ローカルセッション所有者の開始、確認、停止\n  server        このマシンを cmux サーバーとして動かす。`cmux server --help`\n  remote        認証付きのリモート操作: connect、ssh、forward、enroll\n  host          このマシンのスーパーバイザとリモートホスティング。`cmux host --help`\n  link          ペアリングしたマシンとのオーバーレイリンク\n  github        エージェント向けの GitHub 認証情報と gh\n  workflow      デーモンのワークフローの開始、確認、一時停止、再開。`cmux workflow --help`\n  remote-host   cmux Remote: Computer Use と画面共有のための macOS の許可\n  computer-use  cmux Computer Use: 状態、ツール、呼び出し、スクリーンショット、承認、マシン、MCP\n\nCLI 向けのアプリのアクションは CLI 名でも実行できます (`cmux action list` で表示)。\nアクションは処理の完了を待ちます。--no-wait を付けると、アプリが受け付けた時点で戻ります。\n\nスコープごとの使い方は `cmux <スコープ> --help`、開始オプションは `cmux help start`、\ntmux 風の短縮形は `cmux help shorthands`、TUI のキー割り当ては `cmux help keys` で表示します。\n",
        scope_not_in_cmux: "\"{scope}\" は cmux のスコープではありません。`cmux --help` でスコープを確認してください",
        // retry-prompt-ok: the change may have applied; only its key makes a repeat safe
        mutation_key_note: "冪等キー: {key}\n変更はまだ適用される可能性があります。安全に再試行するには、同じコマンドに --idempotency-key {key} を付けて実行してください。",
        session_stop_help: "  cmux session <名前>|current stop",
        help: "使用方法\n  cmux daemon start [起動オプション]\n  cmux daemon ensure [--session <名前>] [--socket <パス>] [--terminal-reap-grace-seconds <秒>]\n  cmux daemon status [--session <名前>] [--socket <パス>]\n  cmux daemon stats [--session <名前>] [--socket <パス>]\n  cmux daemon stop [--session <名前>] [--socket <パス>] [--force] [--end-terminals] [--if-idle]\n  cmux daemon restart [--session <名前>] [--socket <パス>] [--force]\n  cmux daemon reload-config [--session <名前>] [--socket <パス>]\n\n`daemon`（`cmux-tui server`）は常に一つの名前付きセッションのローカル永続 mux 所有者を対象にします。\n認証済みリモートデーモンの操作は `cmux remote --help` を参照してください。\n",
        start_help: "使用方法\n  cmux daemon start [起動オプション]\n\n一つの名前付きセッションのローカル永続 mux 所有者をフォアグラウンドで起動します。\n",
        start_remote_options_heading: "リモートオプション (`cmux remote --help` が指す明示的なリモートフラグ)",
        ensure_help: "使用方法\n  cmux daemon ensure [--session <名前>] [--socket <パス>] [--terminal-reap-grace-seconds <秒>]\n\nローカルセッション所有者が実行されていない場合はデタッチ状態で起動し、\nクライアントを受け付けるまで待って結果を報告します。実行中の場合も成功します。\n--terminal-reap-grace-seconds は起動する所有者にその猶予を渡します（省略時は\n30 秒）。所有者はその間タブのないターミナルを終了します。\n実行中の所有者は自身の設定を保ちます。\n",
        status_help: "使用方法\n  cmux daemon status [--session <名前>] [--socket <パス>]\n",
        stats_help: "使用方法\n  cmux daemon stats [--session <名前>] [--socket <パス>]\n\nデーモンの時間の使われ方を報告します: レジストリロックの待機と保持元、\nジャーナルライターのバッチサイズとコミット遅延、接続の受け入れ状況。\n正確な `server-stats` オブジェクトは --json で取得できます。\n",
        stats_unsupported: "このサーバーは server-stats に対応していません。この CLI より古いビルドです。`cmux daemon status` は使えます。統計のためにサーバーを停止しないでください (ターミナルが終了します)。",
        stop_help: "使用方法\n  cmux daemon stop [--session <名前>] [--socket <パス>] [--force] [--end-terminals]\n    [--if-idle] [--restore-wait-seconds <秒数>]\n\nサーバーが存在しない場合も成功します。永続セッションの構成は保持されます。\n--if-idle は、ほかのクライアントが接続しておらず、起動中、再接続中、または実行中のターミナルもないときだけサーバーを停止します。\nそれ以外のときは動作を続け、何が使用しているかを表示して終了コード 1 で終了します。同時に接続するクライアントは拒否されます。\n判定できない古いサーバーは動作を続け、終了コード 4 で終了します。\n--end-terminals は先にすべてのターミナルを終了し、そのタブを削除します (テストの後始末用)。\nその後、セッションのターミナルと再開の状態 (起動スナップショットとターミナルホストの記録) を削除します。\nChief のストア、会話、git チェックポイント、差分コメント、セッション設定は残ります。\nセッションを復元中のサーバーは、復元の完了後に停止します。停止は最大 --restore-wait-seconds 秒\n(既定 120、最大 3600) 待ち、その進行状況を標準エラー出力に表示します。\n",
        restart_help: "使用方法\n  cmux daemon restart [--session <名前>] [--socket <パス>] [--force]\n    [--restore-wait-seconds <秒数>]\n\nセッションのローカルサーバーをこの cmux バイナリに置き換え、すべてのターミナルを保持します。\nサーバーはアップデート時と同じ引き継ぎで停止し、このバイナリが起動するサーバーがターミナルを引き継ぎます。\n新しいビルドから実行すると、実行中のセッションにデーモンの変更を反映できます。サーバーが動いていなければ起動します。\n",
        reload_config_help: "使用方法\n  cmux daemon reload-config [--session <名前>] [--socket <パス>]\n",
        running: "ローカルサーバーは実行中です",
        screen_detection_installed: "画面検出: インストール済み ({path})",
        screen_detection_not_installed: "画面検出: 未インストール (確認した場所: {paths})。閉じたエージェントのダイアログは、エージェント自身の状態報告か次のフックでのみ解除されます",
        screen_detection_off: "画面検出: 無効 (agents.screen_detection が false です)",
        screen_detection_replaced: "画面検出: agents.plugin {id} に置き換えられています",
        screen_detection_unreadable: "画面検出: 無効 (設定ファイルの agents 設定を読み込めませんでした)",
        screen_detection_unsupported: "画面検出: このプラットフォームには対応していません",
        screen_detection_unknown: "画面検出: 不明 (サーバーが実行ファイルのパスを報告しませんでした)",
        started: "ローカルサーバーを起動しました",
        stopped: "ローカルサーバーを停止しました。永続セッションの構成は保持されています",
        not_running: "ローカルサーバーは実行されていません。停止は不要でした",
        owner_spawn_failed: "デタッチされたセッション所有者を起動できません。原因はセッション状態ディレクトリのクライアントログに記録されています",
        owner_not_ready: "デタッチされたセッション所有者が準備完了になりませんでした。原因はセッション状態ディレクトリのクライアントログに記録されています",
        owner_restore_timeout: "セッション所有者は起動していますが、復元が 2 分間進みませんでした。止まった箇所はセッション状態ディレクトリのクライアントログで確認できます",
        owner_busy: "セッション所有者は起動していますが、接続数の上限に達しているためすべての接続を拒否しました。cmux-tui を再起動すると接続が解放されます",
        owner_restoring: "cmux: セッション所有者がターミナルを復元しています。完了を待っています (最大 2 分)",
        replaced: "応答しないセッション所有者を停止し、新しいローカルサーバーを起動しました",
        restarted: "ローカルサーバーをこのビルドに置き換えました。すべてのターミナルを保持しました",
        restart_terminals_not_running: "ローカルサーバーをこのビルドに置き換えましたが、保持した {count} 個のターミナルがまだ再開していません: {terminals}。`cmux terminal list` で確認できます",
        restart_terminals_unknown: "ローカルサーバーをこのビルドに置き換えましたが、ターミナル一覧を返さなかったため、保持したターミナルがすべて再開したかは不明です。`cmux terminal list` で確認できます",
        replace_refused: "応答しないセッション所有者を置き換えられません。原因はセッション状態ディレクトリのクライアントログに記録されています",
        registry_compacted: "セッションレジストリを圧縮しました",
        registry_compact_owner_running: "セッションが実行中です。レジストリは停止中にのみ圧縮できます (cmux-tui server stop)",
        registry_compact_no_registry: "圧縮する保存済みレジストリがセッションにありません",
        registry_compact_failed: "セッションレジストリを圧縮できません。レジストリは変更されていません",
        registry_compact_needs_session: "server compact-registry には --session <名前> (圧縮する停止済みセッション) が必要です",
        registry_premigrate_needs_session: "server premigrate-registry には --session <名前> が必要です",
        registry_premigrate_max_seconds_invalid: "--max-seconds には 1 から 86400 までの整数を指定してください",
        registry_premigrate_failed: "セッションレジストリを事前移行できません。次回の起動時に移行されます",
        reloaded: "ローカルサーバーの設定を再読み込みしました",
        connect_failed: "ローカルサーバーに接続できません。ソケットで応答するセッションがありません。`cmux daemon ensure` で名前付きセッションを開始できます",
        starting: "ローカルサーバーは起動中です (セッションを復元しています)。復元が終わるとライフサイクルコマンドを受け付けます",
        identity_failed: "ローカルサーバーの識別情報を確認できません。セッションを起動した cmux ビルドを使用してください",
        identity_timeout: "ローカルサーバーが 10 秒以内に応答しませんでした。実行中ですが混雑しています (ビルドの不一致ではありません)。`cmux daemon stats` で処理時間の内訳を確認できます",
        wedged: "ローカルサーバーが停止しています。ワークスペースレジストリが数分間ロックされたままです。`server ensure` で置き換えられ、ターミナルは動作し続けます",
        communication_failed: "ローカルサーバーとの通信に失敗しました。応答前に接続が閉じられました。`cmux daemon status` で実行中かどうかを確認できます",
        invalid_response: "ローカルサーバーが無効なライフサイクル応答を返しました。セッションを起動した cmux ビルドを使用してください",
        reload_rejected: "ローカルサーバーが設定の再読み込みを拒否しました。修正が必要な設定は診断情報に示されています",
        reload_owner_stopped: "ローカルサーバーが設定の再読み込みを適用する前に停止しました。セッションを再び起動すると設定が読み込まれます",
        // retry-prompt-ok: --force disconnects active clients, the person must choose it
        stop_rejected: "ローカルサーバーが停止要求を拒否しました。アクティブなクライアントを切断できる場合のみ --force で再試行してください",
        wrong_owner: "選択したソケットは cmux ローカルサーバーに所有されていません",
        different_session: "選択したソケットは別のセッションに属しています",
        different_state: "このセッションの実行中のオーナーは別の状態ディレクトリを使用しています (削除または置き換えられました)。`cmux daemon stop` でそのオーナーを停止してください",
        invalid_identity: "ローカルサーバーが完全なライフサイクル識別情報を返しませんでした",
        install_key_invalid: "--install-key-stdin には標準入力でインストールキーを1行渡す必要があります",
        unsupported_protocol: "選択したセッションは互換性のない cmux-tui プロトコルを使用しています。この cmux ビルドで再起動してください",
        force_unsupported: "このローカルサーバーは安全にフェンスされた強制停止に対応していません。この CLI とは別のビルドです。この CLI で再起動してください:",
        end_terminals_unsupported: "このローカルサーバーは停止時にターミナルを終了できません。この CLI とは別のビルドです。この CLI で再起動してから、もう一度停止してください:",
        if_idle_unsupported: "このローカルサーバーは使用中かどうかを判定できません (この CLI より古いビルドです)。そのため動作を続けます。--if-idle なしで停止するか、この CLI で再起動してから、もう一度停止してください:",
        stopped_terminals_ended: "ローカルサーバーを停止し、すべてのターミナルを終了しました",
        session_conflict: "セッション名が --session と競合しています",
        machine_not_supported: "--machine でローカルサーバーを対象にすることはできません。machine リソースコマンドを使用してください",
        invalid_session: "セッション名が無効です。区切り文字や制御文字を含まない 1 つのパス要素を指定してください",
        session_name_required: "session stop には正確なセッション名または current が必要です",
        invalid_action_syntax: "サーバー操作が不明または不完全です。--help を使用してください",
        start_options_after_action: "server start のオプションは `server start` の後に指定してください",
        start_rejects_output_mode: "server start では出力モードを使用できません",
        unknown_scope: "不明なリソーススコープ \"{scope}\"。",
        unknown_server_action: "不明な {scope} 操作 \"{action}\"。`cmux {scope} --help` で操作を確認してください。",
        suggestion: "`{candidate}` のことですか？",
        unexpected_after_stop: "停止を受理した後にローカルサーバーが予期しないデータを送信しました",
        stop_timeout: "ローカルサーバーの停止待機がタイムアウトしました",
        stop_restore_wait_invalid: "--restore-wait-seconds には 1 から 3600 までの整数の秒数を指定してください",
        restart_end_terminals: "restart はすべてのターミナルを保持します。終了するには `cmux daemon stop --end-terminals` を使ってください",
        stop_waiting_restoring: "cmux: ローカルサーバーがセッションを復元しています。停止は復元の完了を待っています ({waited} 秒 / 最大 {limit} 秒)",
        stop_waiting_starting: "cmux: ローカルサーバーはセッションを復元し、起動を完了しています。停止はその完了を待っています ({waited} 秒 / 最大 {limit} 秒)",
        stop_gave_up_restoring: "ローカルサーバーは停止していません: {seconds} 秒後もセッション (レジストリとターミナルホスト) を復元中か、応答できないほど混雑しています。復元が何を待っているかは、セッション状態ディレクトリのクライアントログで確認できます。さらに待つには次を実行してください: {command}",
        stop_gave_up_starting: "ローカルサーバーは停止していません: セッションは復元しましたが、{seconds} 秒後も起動を完了していません。さらに待つには次を実行してください: {command}",
        all_sessions_agent_refused: "エージェントからの呼び出しでは --all-sessions を使えません ({marker} が設定されています)。このセッションを一覧するには --all-sessions を外してください",
    })
}

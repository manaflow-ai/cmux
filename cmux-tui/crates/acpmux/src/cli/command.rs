//! The `acpmux` argument grammar. `entry` parses it; `run` executes it.

use clap::{Args, Parser, Subcommand};
use std::path::PathBuf;

pub use crate::cli::command_daemon::DaemonCmd;
pub use crate::cli::command_harness::{CodexRuntimeCmd, HarnessCmd, SecretCmd};
pub use crate::cli::command_host::{PeerCmd, TicketCmd};
pub use crate::cli::command_new::NewArgs;
pub use crate::cli::command_session::{
    AutoSettleMode, InboxArgs, InboxCmd, LastMessageArgs, ListenCmd, SendNotice, SendRelay,
    SendThread, SessionCmd, SessionInboxOpts, SessionInboxTarget,
};
pub use crate::cli::task::BriefsCmd;

#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct AppOpenArgs {
    /// The existing acpmux session to open in cmux.
    pub session: String,
    /// App-owned flags such as --target, --host, --focus or --group.
    #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
    pub options: Vec<String>,
}

/// `session place-set`: a chat's place.
#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct PlaceSessionArgs {
    /// The chats to place (ids or names).
    #[arg(required = true)]
    pub sessions: Vec<String>,
    /// auto stays, cloud is new, machine moves.
    #[arg(long, value_parser = ["auto", "cloud", "machine"], required_unless_present_any = ["undo", "status"])]
    pub mode: Option<String>,
    /// With `--mode machine`: the machine.
    #[arg(long, value_name = "MACHINE")]
    pub machine: Option<String>,
    /// Folder there (`session move --cwd`).
    #[arg(long, value_name = "PATH")]
    pub cwd: Option<String>,
    /// The reason the chat's move line gives (default: you chose it).
    #[arg(long)]
    pub why: Option<String>,
    /// Move despite leftovers (localhost server, outside files, ssh tunnel).
    #[arg(long, short = 'y')]
    pub yes: bool,
    /// Undo the last move (ask its machine).
    #[arg(long, conflicts_with_all = ["mode", "status"])]
    pub undo: bool,
    /// Say where each chat is pinned and where a move stands; change nothing.
    #[arg(long, conflicts_with = "mode")]
    pub status: bool,
}

/// One rebalance pass (`crate::rebalance`).
#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct RebalanceArgs {
    /// Say what would move and where, and change nothing.
    #[arg(long)]
    pub dry_run: bool,
    /// Move even while the registry's lane_overflow.rebalance.enabled is off.
    #[arg(long, conflicts_with = "dry_run")]
    pub force: bool,
    /// The most sessions this pass moves (the registry's max_moves, else 4).
    #[arg(long, value_name = "N")]
    pub max_moves: Option<usize>,
    /// Max wait for a new turn to end.
    #[arg(long, value_name = "SECS", default_value_t = 60)]
    pub timeout: u64,
    /// Undo a receipt (rebalance.jsonl id).
    #[arg(long, value_name = "RECEIPT", conflicts_with_all = ["dry_run", "force", "max_moves"])]
    pub undo: Option<String>,
    /// Rebalance a peer host from here via `session info` and `session move HOST/ID`.
    #[arg(long, value_name = "HOST", conflicts_with = "undo")]
    pub machine: Option<String>,
}

/// `session move` (`move-sessions`) args.
#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct MoveSessionsArgs {
    /// Chats (ids/names; HOST/CHAT remote, with --machine local to fetch).
    #[arg(required_unless_present = "all_idle")]
    pub sessions: Vec<String>,
    /// Target or `auto` (`machine pick`, unreserved, one per checkout).
    #[arg(
        long = "machine",
        alias = "host",
        value_name = "MACHINE",
        required_unless_present = "abort"
    )]
    pub host: Option<String>,
    /// Every open chat here that is between turns.
    #[arg(long, conflicts_with = "sessions")]
    pub all_idle: bool,
    /// Stop the turn now, even mid tool; else it moves along after the tool call ends.
    #[arg(long, conflicts_with = "after_turn")]
    pub interrupt: bool,
    /// Move after the turn ends; prompts sent meanwhile move too.
    #[arg(long)]
    pub after_turn: bool,
    /// --after-turn wait bound in secs; past it, fail naming chat and step.
    #[arg(long, value_name = "SECS", default_value_t = 600)]
    pub timeout: u64,
    /// Leave uncommitted changes here.
    #[arg(long)]
    pub leave_dirty: bool,
    /// Carry uncommitted, unignored changes there; likely secrets (`.env`, keys) stay.
    #[arg(long, conflicts_with = "leave_dirty")]
    pub carry_changes: bool,
    /// Use this folder there as is (no worktree or push), e.g. outside home.
    #[arg(long, value_name = "PATH")]
    pub cwd: Option<String>,
    /// Say where each chat would go and change nothing.
    #[arg(long)]
    pub dry_run: bool,
    /// Source machine, via ssh from here so unlinked ones trade; `--machine local` fetches.
    #[arg(long, value_name = "MACHINE")]
    pub from: Option<String>,
    /// Allow copies over two hours (else skipped by `auto` or refused); the chat runs
    /// while copying.
    #[arg(long)]
    pub slow_ok: bool,
    /// End a dead-client move now, not after the 5-min lease: uncopied returns here, taken
    /// commits there, undecided stays frozen with a reason.
    #[arg(long, conflicts_with_all = ["all_idle", "dry_run", "slow_ok"])]
    pub abort: bool,
    /// --abort: reclaim an undecided move (`move undecided`, ~10 min after client loss);
    /// if the target took it, it's a second copy.
    #[arg(long, requires = "abort")]
    pub take_back: bool,
    /// Rebuild chats there from this machine's copy (recent records, name) when theirs is
    /// dead; MACHINE/CHAT or --from. The old chat is left.
    #[arg(long, conflicts_with_all = ["all_idle", "interrupt", "after_turn", "carry_changes", "leave_dirty"])]
    pub from_snapshot: bool,
    /// Land the chats on the machine's harness HARNESS instead of the one named like theirs
    /// here: one that runs the same agent (a `claude-sr2` chat onto a machine that has only
    /// `claude`). The machine refuses a harness for another agent, or one it does not have.
    #[arg(long = "as", value_name = "HARNESS", conflicts_with = "from_snapshot")]
    pub as_harness: Option<String>,
    /// Lend env NAME as the chat's secret.
    #[arg(long, value_name = "NAME", conflicts_with = "from_snapshot")]
    pub send_env: Vec<String>,
}

#[derive(Parser)]
#[command(name = "acpmux", version = crate::hub::version_line(), about = "tmux for coding-agent harnesses: Claude Code, Codex, OpenCode, pi, Gemini", long_about = None, after_help = "Agents: `acpmux guide` (also --guide, --skill) prints the full guide for driving acpmux from a script or another agent.")]
pub struct Cli {
    /// Print raw JSON instead of text.
    #[arg(long, global = true)]
    pub json: bool,
    /// Blank read-tool payloads in event output, keeping the message shape.
    #[arg(long, global = true)]
    pub suppress_reads: bool,
    #[command(subcommand)]
    pub command: Option<Command>,
}

/// Whether the engine accepts this root command name or alias.
pub fn owns_word(word: &str) -> bool {
    use clap::CommandFactory as _;
    Cli::command().find_subcommand(word).is_some() || matches!(word, "stop" | "--skill" | "--guide")
}

#[cfg(test)]
mod agent_front_door_tests {
    use super::owns_word;

    #[test]
    fn engine_root_aliases_share_the_command_grammar() {
        for word in ["ls", "list-sessions", "grep", "prompt", "session", "pending", "bg", "notices"]
        {
            assert!(owns_word(word), "missing engine word {word}");
        }
        assert!(!owns_word("not-a-command"));
    }
}

/// Extra root spellings beyond clap's names.
pub(super) mod aliases {
    macro_rules! root_aliases {
        ($($command:ident => [$($alias:literal),+]),+ $(,)?) => {
            $(pub(in crate::cli) const $command: &[&str] = &[$($alias),+];)+

            pub(in crate::cli) const GROUPS: &[&[&str]] = &[$($command),+];
        };
    }

    root_aliases! {
        RESOLVE => ["find"],
        WHO_ELSE => ["whoelse", "overlap"],
        LEDGER => ["cost", "spend"],
        NEW => ["new-session", "run", "exec"],
        WAIT => ["wait-for"],
        SKILL => ["guide"],
        PRESET => ["presets"],
        LAST => ["reply"],
        SEND => ["prompt", "send-keys"],
        INBOX => ["team-inbox"],
        LS => ["list", "list-sessions"],
        ATTACH => ["a"],
        MACHINE => ["host", "hosts", "peer"],
        PROCESS => ["ps"],
        WORKTREE => ["wt"],
        SESSION => ["s"],
        DAEMON => ["d"],
        KILL => ["kill-session"],
        RENAME => ["rename-session"],
        SHUTDOWN => ["kill-server"],
        SEARCH => ["grep"],
        TAIL => ["events", "log", "logs"],
    }
}

#[derive(Subcommand)]
#[allow(clippy::large_enum_variant)] // parsed once per process and matched at once; boxing buys nothing
pub enum Command {
    /// Race models; a reviewer picks.
    #[command(subcommand)]
    Race(crate::cli::race::RaceCmd),
    /// Fork per harness (CoW), keep one.
    #[command(subcommand)]
    ForkRun(crate::cli::fork_run::ForkRunCmd),
    /// Agent `gh` via the lending Mac's broker (`cli/gh_shim.rs`).
    #[command(hide = true, disable_help_flag = true)]
    Gh {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Shared-poller PR wait: 0 green/merged, 1 red/closed, 3 timeout, 4 head off --sha
    /// (`cli/pr_wait.rs`).
    #[command(name = "pr-wait")]
    PrWait(crate::cli::pr_wait::PrWaitArgs),
    /// Shared-cache repos/... read: fresh, else conditional (304 free), else stale
    /// (`cli/gh_read.rs`).
    #[command(name = "gh-read")]
    GhRead(crate::cli::gh_read::GhReadArgs),
    /// Daemon-run `gh ARGS` write with this shell's GH_TOKEN; metered, merges first
    /// (`cli/gh_write.rs`).
    #[command(name = "gh-write")]
    GhWrite(crate::cli::gh_write::GhWriteArgs),
    /// Run an accepted forum `run` ask (here, or cmux-ci if heavy): JSON `{exit, tail,
    /// artifacts}`; refused exits 7 (`run_ask.rs`).
    #[command(name = "run-ask")]
    RunAsk {
        /// The ask's JSON as the forum serves it, from a file, or - for stdin.
        file: String,
    },
    /// Dispatch a brief to a harness (`--machine auto`: least loaded).
    Dispatch(DispatchArgs),
    /// Start and inspect background tasks owned by this agent session.
    #[command(subcommand)]
    Bg(crate::cli::bg::BgCmd),
    /// Read the current session's inbox notices and message threads.
    Notices {
        /// A session name or id when run by the person; defaults to this agent session.
        session: Option<String>,
        /// Read one thread, marking it read when --mark-read is given.
        #[arg(long)]
        thread: Option<String>,
        #[arg(long, requires = "thread")]
        mark_read: bool,
    },
    /// Open a session through the cmux app's existing workspace action.
    Open(AppOpenArgs),
    /// Open a session as a tab through the cmux app's existing tab action.
    #[command(name = "open-tab")]
    OpenTab(AppOpenArgs),
    /// Task briefs: list, steer and report work tracked by the daemon.
    #[command(subcommand)]
    Briefs(BriefsCmd),
    /// Give, finish or list a chat's tasks.
    #[command(subcommand)]
    Task(crate::cli::task::TaskCmd),
    /// Find a session by agent link (cmux.com/deeplink/agent?..., cmux://agent/...), id or
    /// name, here or on peers; prints it.
    #[command(aliases = aliases::RESOLVE)]
    Resolve {
        /// Link, id, `HOST/NAME`, name, bead or `@`.
        query: String,
    },
    /// Sessions (here, peers) sharing these files, worktree, branch or topic; no files:
    /// this session's recent edits.
    #[command(name = "who-else", aliases = aliases::WHO_ELSE)]
    WhoElse(crate::cli::who_else::WhoElseArgs),
    /// Netcat-like agent channels: `listen SERVICE`, `open [HOST] SERVICE`.
    #[command(subcommand)]
    Channel(crate::cli::channel::ChannelCommand),
    /// Costs: totals; by repo, PR, day, person, workspace, vendor, model, account.
    #[command(aliases = aliases::LEDGER)]
    Ledger(crate::cli::ledger::LedgerArgs),
    /// Harness-magic scorecard by feature: leo-units per PR, steering, firstModelMs,
    /// cache hits, harnessMagic counters.
    Scorecard(crate::cli::scorecard::ScorecardArgs),
    /// Manage a session's `bd` beads.
    #[command(subcommand)]
    Bead(crate::cli::beads::BeadCmd),
    /// Create a session, maybe prompt (`run`: --quiet). Task flags (--worktree, --group...)
    /// start it in one step; reruns send nothing.
    #[command(aliases = aliases::NEW)]
    New(Box<NewArgs>),
    /// Wait for a turn end or permission (first, or --all). Exit 0 ended, 2 permission, 3 timeout.
    #[command(aliases = aliases::WAIT)]
    Wait {
        /// Session names or ids. Every running session on every host when omitted.
        sessions: Vec<String>,
        /// Exit 3 after this; default 1h like `pr-wait`, so no agent sleeps forever.
        #[arg(long, default_value_t = crate::cli::orchestrate::WAIT_BOUND_S)]
        timeout: u64,
        /// Wait for every named session, not just the first to resolve.
        #[arg(long)]
        all: bool,
        #[arg(long, hide = true)]
        any: bool,
        /// Also print each finished session's last reply.
        #[arg(long, short)]
        print: bool,
        /// States to await; default ready,permission.
        #[arg(long = "until", value_delimiter = ',')]
        until: Vec<String>,
        /// Resolve when the transcript contains this text.
        #[arg(long = "match", conflicts_with = "regex")]
        match_text: Option<String>,
        /// Resolve when a transcript line matches this regular expression.
        #[arg(long)]
        regex: Option<String>,
        /// Send a terminal notification (OSC 9/99) when it resolves.
        #[arg(long)]
        notify: bool,
    },
    /// Get a session by name, or create it: idempotent for scripts.
    Ensure {
        name: String,
        /// HARNESS[/MODEL], e.g. `claude/opus`.
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        /// A preset from `acpmux preset`: harness plus model, effort, policy, env.
        #[arg(long, short)]
        preset: Option<String>,
        /// Create on this machine when missing (`--host` still works).
        #[arg(long = "machine", alias = "host", value_name = "MACHINE")]
        host: Option<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        /// Label the session when it is created (repeatable `key=value`).
        #[arg(long = "tag", value_name = "K=V")]
        tags: Vec<String>,
        /// Copy SESSION's harness settings.
        #[arg(long, value_name = "SESSION", conflicts_with_all = ["model", "preset", "effort"])]
        harness_from: Option<String>,
        /// With --json: also the catalogs it omits.
        #[arg(long)]
        full: bool,
    },
    /// Hand off to another harness via a reviewed first message.
    Continue(crate::cli::handoff::ContinueArgs),
    /// Retry the failed last turn now.
    Retry(crate::cli::retry::RetryArgs),
    /// Per turn: preview, status, tools, tokens, wall time; START delivery, QUEUED (`b` busy,
    /// `c` compacting), MODEL to first output.
    History {
        session: String,
        #[arg(long, short = 'n', default_value_t = 20)]
        limit: usize,
    },
    /// Search all sessions here and peers.
    #[command(aliases = aliases::SEARCH)]
    Search {
        /// Words to find together in one prompt or reply, in any case or order.
        #[arg(required = true)]
        query: Vec<String>,
        /// At most this many matching messages, newest first.
        #[arg(long, short = 'n', default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=200))]
        limit: u32,
    },
    /// Run one prompt on several harnesses, one after another, and compare.
    Compare {
        /// HARNESS[/MODEL] per run: -m claude -m codex/gpt-5.5 …
        #[arg(long = "model", short = 'm', visible_alias = "harness", required = true)]
        harnesses: Vec<String>,
        /// The prompt.
        prompt: Vec<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long)]
        timeout: Option<u64>,
    },
    /// Agent guide (`guide`, `--guide`, `--skill`).
    #[command(aliases = aliases::SKILL)]
    Skill,
    /// Sub-agent fork job: JSON stdin, frames out (`placement/sub_fork_run.rs`).
    #[command(name = "sub-fork-job", hide = true)]
    SubForkJob,
    /// Run-elsewhere runner over the hub carrier (`cli/run_elsewhere_carrier.rs`).
    #[command(name = "run-elsewhere-carrier", hide = true)]
    RunElsewhereCarrier(crate::cli::run_elsewhere_carrier::RunElsewhereCarrierArgs),
    /// Heavy command on a Cloud fork (RFD 0144 piece 3, `placement/run_vm.rs`), output and
    /// changes back; else local.
    #[command(name = "run-vm", hide = true)]
    RunVm {
        /// Shimmed program (`placement/exec_router.rs`); `--` gives its args.
        #[arg(long, value_name = "PROGRAM")]
        shim: Option<String>,
        /// The shell command (or, with `--shim`, the program's arguments), after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    /// Heavy-command routing log (`placement/exec_router.rs`); not `exec` (`new`).
    #[command(name = "exec-router", subcommand)]
    Exec(ExecCmd),
    /// Cached finished `gh run view` logs (`sharedCache`, `ci_log_cache.rs`); Bash hook.
    #[command(name = "ci-log-cache", hide = true)]
    CiLogCache {
        /// The `gh` command, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// Pre-run check if tree unchanged, else run it (`spec_exec.rs`).
    #[command(name = "spec-serve", hide = true)]
    SpecServe {
        /// The check's command line, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// One Cloud trigger op from stdin JSON.
    #[command(name = "trigger-chat", hide = true)]
    TriggerChat {
        /// Exact wire protocol required by the guest bridge.
        #[arg(long, default_value = "trigger-chat-v1")]
        protocol: String,
        /// Read the guest principal envelope from this file descriptor (fd 0 only).
        #[arg(long = "principal-fd", default_value_t = 0)]
        principal_fd: i32,
    },
    /// Served capability ids (`--json`: object); no daemon, for the web agent pane.
    Capabilities,
    /// Model routes and provider-login presence here; names only, no values, no daemon.
    #[command(name = "machine-auth")]
    MachineAuth,
    /// Show/set presets (`preset NAME k=v...`); `key=` clears a key; `--clear` removes.
    #[command(aliases = aliases::PRESET)]
    Preset {
        name: Option<String>,
        /// key=value: harness, model, env.KEY, ...
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    /// Show/set harness defaults per family or alias, e.g. `defaults claude model=claude-opus-5
    /// prefer=claude-cr,claude`. Other names are aliases (`-u deepseek`). `key=` clears one key;
    /// `--clear` the entry.
    Defaults {
        family: Option<String>,
        /// key=value pairs: model, effort, policy, prefer (comma list), env.KEY
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    LastMessage(LastMessageArgs),
    /// Print the last reply of a session (plain text).
    #[command(aliases = aliases::LAST)]
    Last {
        session: String,
        /// How many replies, newest last.
        #[arg(long, short = 'n', default_value_t = 1)]
        count: usize,
    },
    /// Pending permissions and how to answer, plus messages a chat's Claude Code holds
    /// (`heldMessages`; memory only, gone after restart).
    Pending,
    /// Send a prompt and stream the reply until the turn ends.
    #[command(
        aliases = aliases::SEND,
        after_help = "A send that returns once handed off (--no-wait, an agent's send) prints one stable first line, `sent STATE id=ID to=TARGET`, where STATE is queued (in the outbox or behind the target's turn), held (in an idle receiver's inbox, read with its next turn), delivered or steered (into its running turn); the lines after it are for people. --json prints {\"ok\":true,\"state\":STATE,\"id\":ID,...}. Scripts and retry loops check the exit code, never the text.\n\nExit codes: 0 sent (every STATE above, or the reply of a send that waits), 1 any other failure, 2 usage, 3 timeout (the prompt may have been accepted: resend with --prompt-id), 4 no such session, 5 a permission refused (--on-permission fail), 7 the target refused the message at once and nothing was delivered.\n\nA name several live sessions share is refused with the exact command for each.\n\nFrom an agent session, message other sessions with the `send` tool of the `acpmux` MCP server instead of this command in a shell: one call batches several (`messages: [{to, text}, {to, file}]`) or a tag, with one result row each, and the chat draws it as message cards."
    )]
    Send {
        /// Name, `HOST/NAME`, id or prefix; must match one live session here or on peers.
        #[arg(required_unless_present_any = ["status", "tag"])]
        session: Option<String>,
        /// Prompt text. Reads stdin when omitted or "-".
        prompt: Vec<String>,
        /// `--no-wait` send to every live session with this tag (`key[=value]`) on every host,
        /// skipping yours; exit 1 if any fail, 4 if none.
        #[arg(long, value_name = "TAG", conflicts_with_all = ["status", "prompt_id", "timeout", "quiet"])]
        tag: Option<String>,
        /// With --tag: print the sessions it would go to and send nothing.
        #[arg(long, requires = "tag")]
        dry_run: bool,
        /// Steer the running turn if supported; default for agent and --no-wait sends, a person's
        /// waiting send queues. Waiting prints that turn's reply.
        #[arg(long, conflicts_with = "no_steer")]
        steer: bool,
        /// Queue behind the running turn, even an agent's send or one with --no-wait.
        #[arg(long)]
        no_steer: bool,
        /// Return a delivery id at once; the daemon delivers, retrying while a peer is down
        /// (`acpmux send --status ID`). Default for agent and --class sends.
        #[arg(long, conflicts_with = "wait")]
        no_wait: bool,
        /// Stream the reply, even for an agent's or --class send. --quiet, --timeout wait too.
        #[arg(long)]
        wait: bool,
        /// A send's delivery state (queued, held, failed...); no ID: all, newest first.
        #[arg(long, value_name = "ID", num_args = 0..=1, default_missing_value = "", conflicts_with_all = ["session", "no_wait", "wait"])]
        status: Option<String>,
        /// Do not stream; print only the final assistant text.
        #[arg(long, short)]
        quiet: bool,
        /// Cancel the turn cooperatively after this many seconds and exit 3.
        #[arg(long)]
        timeout: Option<u64>,
        /// Permission: wait, deny or fail (exit 5).
        #[arg(long, default_value = "wait")]
        on_permission: String,
        /// Idle secs before prompt_stalled (exit 1); 0 waits for the peer.
        #[arg(long, default_value_t = 0)]
        stall: u64,
        /// Resend a `daemon_closed` id; a repeat gets the first outcome.
        #[arg(long)]
        prompt_id: Option<String>,
        /// Send as this agent: agents' messages to a busy session batch into one turn after
        /// the person's. Named by acpmux, else `ACPMUX_FROM`; not a reply address. A Claude
        /// Code chat outside acpmux also starts `acpmux register` (macOS).
        #[arg(long, value_name = "NAME")]
        from: Option<String>,
        /// Verify a named sender with this host's token at PATH (`~/.acpmux/sender-token`);
        /// or ACPMUX_SENDER_TOKEN. Never argv; a wrong one sends unverified.
        #[arg(long, value_name = "PATH")]
        sender_token_file: Option<PathBuf>,
        /// Replace your queued (unstarted) prompt under KEY; prints how many.
        #[arg(long, value_name = "KEY")]
        supersede: Option<String>,
        /// block/blocker (you can't go on), question (default for an agent's waiting send),
        /// result/action (else default) or fyi. From the receiver's starter: a prompt; else its
        /// inbox: blockers, questions wake it, actions only from the starter, FYIs never. A
        /// waiting send that would not wake it fails (exit 1, send.not_woken), undelivered.
        #[arg(long, value_name = "CLASS", value_parser = ["block", "question", "result", "fyi", "blocker", "action"])]
        class: Option<String>,
        #[command(flatten)]
        inbox: SendThread,
        #[command(flatten)]
        relay: SendRelay,
        /// Attach FILE (repeatable, any size): an image as one, else a link to an owner-only
        /// copy on the session's machine.
        #[arg(long, value_name = "FILE")]
        attach: Vec<PathBuf>,
        #[command(flatten)]
        notice: Box<SendNotice>,
        /// Join the receiver's batch, not wake it: a cold-cache chat takes its window as one turn
        /// (`hub/cold_wake.rs`). For non-chat producers (bridges, CI); needs a sender; refused
        /// for block, question, fire notice.
        #[arg(long, conflicts_with_all = ["wait", "quiet", "timeout", "tag"])]
        gather: bool,
        /// Deliver within this (90s, 5m, 1h); tightens the inbox default (results 15m, FYIs 60m;
        /// blocks and questions wake at once).
        #[arg(long, value_name = "DURATION", value_parser = crate::prompt_class::parse_within)]
        within: Option<u64>,
    },
    /// Team durable inbox; needs `meshRelay`.
    #[command(aliases = aliases::INBOX)]
    Inbox(InboxArgs),
    /// Read a teammate agent's mail under its grant (`meshRelay`).
    Listen {
        #[command(subcommand)]
        command: ListenCmd,
    },
    /// Append a report to `reports:<person>`, waking no agent; sender: attached session or `--from`.
    Deliver {
        #[arg(long, value_name = "TARGET")]
        target: String,
        /// Report text. Reads stdin when omitted or "-".
        prompt: Vec<String>,
        /// Stable id for retries; generated when omitted.
        #[arg(long)]
        id: Option<String>,
        /// Audience metadata (`leo`, `coordinator`, or `silent`).
        #[arg(long, default_value = "leo")]
        audience: String,
    },
    /// Sessions on every host: live named lanes; `--json` alone: all, full.
    #[command(aliases = aliases::LS, after_help = crate::cli::ls_table::HELP)]
    Ls(crate::cli::run::LsArgs),
    /// Hide chats from lists (`ls --archived`); idempotent.
    Archive {
        /// Session names or ids (`host/name` for a peer's).
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    /// Unarchive chats; others left as is.
    Unarchive {
        /// Session names or ids (`host/name` for a peer's).
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    /// Unarchive, undelete and re-fetch an offloaded chat's log from cloud history in one step.
    Restore {
        /// The chat's id or name.
        session: String,
    },
    /// Open the TUI on a session, or on the session list.
    #[command(aliases = aliases::ATTACH)]
    Attach {
        session: Option<String>,
        /// Plain text stream instead of the TUI.
        #[arg(long)]
        plain: bool,
    },
    /// Resume a Claude Code/Codex chat here: once idle, its agent stops and this runs
    /// `claude --resume ID`/`codex resume ID`. Never cuts a turn.
    ResumeHere {
        session: String,
        /// Print only (--json `{argv, cwd, env}`).
        #[arg(long)]
        print: bool,
    },
    /// ACP agent on stdio for editors (Zed: `cmux acp stdio -m claude`); flags set new-session defaults.
    Stdio {
        /// HARNESS[/MODEL] for new sessions (`claude`, `codex/gpt-5.5`).
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        /// A preset from `acpmux preset`.
        #[arg(long, short)]
        preset: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        /// Policy: ask, approve-*, deny-all, review.
        #[arg(long)]
        policy: Option<String>,
    },
    /// Any CLI as a harness: one run per prompt, stdin to stdout. Profile args:
    /// `["cli-agent", "--", PROG]`.
    CliAgent {
        /// Only the last text block (Chief's new messages).
        #[arg(long)]
        last_block: bool,
        /// Pass the prompt as the last argument instead of on stdin.
        #[arg(long)]
        prompt_arg: bool,
        /// Drop output up to the frame that echoes the prompt (unii).
        #[arg(long)]
        after_echo: bool,
        /// Put the session folder's AGENTS.md before the prompt.
        #[arg(long)]
        instructions: bool,
        /// Give it a pty as stdout and ctty; stdin stays the prompt.
        #[arg(long)]
        tty: bool,
        /// Print-only program (test/echo): advertise `asksBeforeTools` so a policy like `ask`
        /// applies; trusted only from own config. Never for one that acts.
        #[arg(long)]
        prints_only: bool,
        /// The program and its arguments, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// ACP agent on a UniiChat server (streaming, stop, images) with `unii login`'s token,
    /// or its own `login`. Profile: `args = ["uniichat-agent"]`.
    UniichatAgent {
        /// `login`: sign in (email or @github) and store the token.
        #[arg(value_parser = ["login"])]
        action: Option<String>,
        /// The server; default `$UNII_URL`, else https://uniichat.com.
        #[arg(long)]
        url: Option<String>,
        /// Where `unii` keeps its sign-ins; default `$UNII_HOME`, else ~/.unii.
        #[arg(long)]
        home: Option<std::path::PathBuf>,
        /// Send all text blocks, not just the last (UniiChat has memory).
        #[arg(long)]
        whole_prompt: bool,
    },
    /// Print the dashboard URL and open it in the browser.
    Web {
        /// Open the shipped NEXT agent pane instead of the dashboard.
        #[arg(long)]
        app: bool,
        /// Only print the URL.
        #[arg(long)]
        no_open: bool,
        /// Print the token in the URL (`--json`, browser: always).
        #[arg(long)]
        show_token: bool,
        /// New token now: old link, `ws://` peers, open dashboards break.
        #[arg(long)]
        rotate_token: bool,
        /// Serve the agent pane on HTTPS via `tailscale serve`; prints the link; implies `--app`.
        #[arg(long)]
        tailnet: bool,
    },
    /// Session machines: add, ls, setup, doctor...; old `host`, `hosts`, `peer` work.
    #[command(subcommand, name = "machine", aliases = aliases::MACHINE)]
    Host(PeerCmd),
    /// Harness profiles (`harnesses/<id>.toml`): list, add, doctor, reload.
    #[command(subcommand)]
    Harness(HarnessCmd),
    /// Forum rules: announce one, list the current ones, ack one.
    #[command(subcommand)]
    Forum(crate::cli::forum::ForumCmd),
    /// Shared memory mount (~/.cmux/memory): sync, put, get, ls, link...
    #[command(subcommand)]
    Memory(crate::cli::memory::MemoryCmd),
    /// Bridge Claude/Codex/ChatGPT Desktop and sessions.
    #[command(subcommand)]
    Bridge(crate::cli::bridge::BridgeCmd),
    /// Wake a session when others end/block.
    #[command(subcommand)]
    Watch(crate::cli::watch::WatchCmd),
    /// Wake a Cloud chat on a GitHub event or signed webhook.
    #[command(subcommand)]
    Trigger(crate::cli::trigger::TriggerCmd),
    /// Link cmux tools into Claude/Codex apps.
    #[command(subcommand)]
    Desktop(crate::cli::desktop::DesktopCmd),
    /// Every local chat; also `cmux chats`.
    #[command(subcommand)]
    Chats(crate::cli::chats::ChatsCmd),
    /// Read-only branch board (Labs preview).
    Board,
    /// Bare: every process acpmux started here, with owner, session, age, state (in-use,
    /// idle, orphaned, unknown) and why. Subcommands for agents' background processes:
    /// list, show (--follow), kill, background (Ctrl-B).
    #[command(aliases = aliases::PROCESS)]
    Process(crate::cli::process::ProcessArgs),
    /// End proven orphans (dead hosts' processes, unheld locks). Dry run unless --apply; refuses
    /// live-referenced; logs to `process-kills.jsonl`.
    Gc {
        /// End them (default: dry run).
        #[arg(long)]
        apply: bool,
    },
    /// Git worktrees agents left: list, clean (archive, remove), restore, archives.
    #[command(subcommand, aliases = aliases::WORKTREE)]
    Worktree(crate::cli::worktree::WorktreeCmd),
    /// Disk budget: status, clean, why, tick (timer), install-timer. Also `cmux care`.
    #[command(subcommand)]
    Care(crate::cli::care::CareCmd),
    /// Parallel-range download (16 default) where one stream is slow (Cloud VM IPv4 from
    /// GitHub); checks length and --sha256 first.
    Fetch(crate::cli::fetch::FetchArgs),
    /// Wait on CI with quota-free conditional reads (`cli/ci_wait.rs`).
    #[command(subcommand)]
    Ci(crate::cli::ci_wait::CiCmd),
    /// Sidebar groups: ls, move, tidy (dry run unless --apply).
    #[command(subcommand)]
    Group(crate::cli::group::GroupCmd),
    /// Agent accounts: sign in/out, switch default, remove, list, providers.
    #[command(subcommand)]
    Account(crate::cli::account::AccountCmd),
    /// One session's ops: info, cancel, stop, fork, tail, queue...
    #[command(subcommand, aliases = aliases::SESSION)]
    Session(SessionCmd),
    /// This machine as a hand of a Cloud Chief: pair, run, status.
    #[command(subcommand)]
    Hand(crate::hand::HandCmd),
    /// App-free share host: status/on/off/link.
    #[command(subcommand)]
    ShareHost(crate::share_host::cli::ShareHostCmd),
    /// The daemon: run, status, start, restart, stop...
    #[command(subcommand, aliases = aliases::DAEMON)]
    Daemon(DaemonCmd),
    /// Per-session Computer Use MCP (agent_tools.rs; internal).
    #[command(hide = true)]
    ComputerUseMcp,
    /// request_secret/run_with_secret MCP (agent_tools.rs; internal).
    #[command(hide = true)]
    SecretMcp,
    /// offer_session MCP (agent_tools.rs; internal).
    #[command(hide = true)]
    OfferMcp,
    /// Sub-session tools (start_session...) MCP (agent_tools.rs; internal).
    #[command(hide = true)]
    SubsessionMcp,
    /// Forum tools MCP: announce, rules, ack (agent_tools.rs; internal).
    #[command(hide = true)]
    ForumMcp,
    /// Cloud-only this_folder/list_repos/add_repo MCP.
    #[command(hide = true)]
    RepoMcp,
    /// Hosted MCP: the person's connectors and remote MCPs (agent_tools.rs; internal).
    #[command(hide = true)]
    HostedMcp,
    /// GitHub's MCP via the team connection, Cloud (agent_tools.rs; internal).
    #[command(hide = true)]
    GithubMcp,
    /// Session messaging MCP: send, ls, last, info (agent_tools.rs; internal).
    #[command(hide = true)]
    AcpmuxMcp,
    /// Tool-less MCP inbox relay (`claude_inbox_relay.rs`): messages from the Claude Code
    /// session's own child aren't held.
    #[command(hide = true)]
    InboxRelay,
    /// acpmux's agent tool servers in one MCP process per chat (`cmux mcp serve`, tools_mcp.rs).
    #[command(hide = true)]
    ToolsMcp,
    // Aliases agents guess (Leo, 2026-11-21: "your thing should also be acceptable
    // input"); they name `session tail`.
    #[command(hide = true, aliases = aliases::TAIL)]
    Tail {
        session: String,
        #[arg(long, short = 'n', visible_alias = "tail", default_value_t = 50)]
        last: u64,
        #[arg(long, short)]
        follow: bool,
        #[arg(long)]
        since: Option<String>,
    },
    #[command(hide = true)]
    TagCmd {
        session: String,
        assignments: Vec<String>,
        #[arg(long)]
        remove: Vec<String>,
        #[arg(long)]
        ttl: Option<u64>,
    },
    #[command(hide = true)]
    UnsettleCmd { session: String },
    #[command(hide = true)]
    SessionSearch(crate::cli::session_search::SearchArgs),
    #[command(hide = true)]
    RulesCmd {
        session: String,
        rules: Option<String>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    LimitsCmd {
        session: String,
        #[arg(long)]
        max: Option<u32>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    TurnCapCmd {
        session: String,
        #[arg(long)]
        minutes: Option<u64>,
        #[arg(long)]
        off: bool,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true, subcommand)]
    QueueCmd(crate::cli::session_queue::QueueCmd),
    #[command(hide = true)]
    SessionInboxCmd(SessionInboxTarget),
    #[command(hide = true)]
    Schema,
    #[command(hide = true)]
    Models {
        #[arg(long)]
        refresh: bool,
    },
    /// Cloud: warm an agent in the first home chat's reserved folder (`hub/pool/reserved.rs`).
    #[command(name = "warm-home", hide = true)]
    WarmHome {
        /// Answer once the agent is ready, not when it starts.
        #[arg(long)]
        wait: bool,
        /// Extra `HARNESS[:MODEL]` personal spare to warm (repeatable, max 4).
        #[arg(long = "shape", value_name = "HARNESS[:MODEL]")]
        shapes: Vec<String>,
    },
    /// This person's harness/models of the last week (newest first, max 4) as `--shape`
    /// values, for Cloud spares.
    #[command(name = "spare-shapes", hide = true)]
    SpareShapes,
    #[command(hide = true)]
    Info {
        session: String,
        #[arg(long, value_name = "FIELD[,FIELD…]")]
        fields: Option<String>,
    },
    #[command(hide = true)]
    Cancel { session: String },
    #[command(hide = true, aliases = aliases::KILL)]
    Kill {
        session: String,
        #[arg(long)]
        purge: bool,
        /// With `--purge`: delete now, with no grace to restore it.
        #[arg(long, requires = "purge")]
        now: bool,
        /// Set from `session stop --if-idle`; the hidden spelling takes no condition.
        #[arg(skip)]
        condition: StopIf,
        #[command(flatten)]
        close: CloseArgs,
    },
    /// `session undelete`.
    #[command(hide = true)]
    Undelete { session: String },
    /// `session deleted`.
    #[command(hide = true)]
    Deleted,
    #[command(hide = true)]
    RestartAgent { session: String },
    #[command(hide = true)]
    RouteDeath {
        session: Option<String>,
        facts: Option<PathBuf>,
        #[arg(long)]
        show_facts: bool,
    },
    #[command(hide = true)]
    PauseAgent { session: String },
    #[command(hide = true)]
    WakeAgent { session: String },
    #[command(hide = true)]
    PlaceSession(PlaceSessionArgs),
    // Flatten-only for `session hold`/`release`: no #[arg], as clap debug refused `held`.
    #[command(skip)]
    SessionHold {
        session: Option<String>,
        held: bool,
        fleet: bool,
        allow: Vec<String>,
        set_allow: Option<Vec<String>>,
        reason: Option<String>,
        status: bool,
        hold_for: Option<String>,
        thaw_order: Option<Vec<String>>,
    },
    #[command(hide = true)]
    ResumeQueue {
        session: String,
        #[arg(long)]
        open: bool,
    },
    #[command(hide = true)]
    InboxDigest {
        session: String,
        #[arg(long)]
        dry_run: bool,
    },
    #[command(hide = true, aliases = aliases::RENAME)]
    Rename {
        session: String,
        new_name: String,
        /// Rename the spoken handle.
        #[arg(long)]
        handle: bool,
        /// With --handle: set the icon too (as `acpmux icon`).
        #[arg(long, requires = "handle")]
        icon: Option<String>,
    },
    /// A session's icon everywhere: emoji, SF Symbol (`sf:NAME`), agent mark, .svg/.png/.ico
    /// or URL (image or favicon). `none` clears; no ICON prints; `@` is this shell's own.
    #[command(
        after_help = "Examples:\n  acpmux icon @ 🥭\n  acpmux icon @ sf:leaf.fill\n  acpmux icon @ ./mark.svg\n  acpmux icon @ https://github.com\n  acpmux rename @ Mango --handle --icon 🥭\n  acpmux icon @ none"
    )]
    Icon { session: String, icon: Option<String> },
    /// Frame the chat's page into its running turn's strip (cmuxterm-hq RFD 0152); none
    /// without a turn. `--built SOURCE` (rust/swift/chromium/web): show the swapped `cmux live`
    /// build. `--tree PATH`: also chats whose turn worked there (outside a chat, only they).
    #[command(
        hide = true,
        after_help = "Examples:\n  acpmux frame @ --built rust\n  acpmux frame @ --built swift --tree ~/src/cmux"
    )]
    Frame {
        #[arg(default_value = "@")]
        session: String,
        #[arg(long, value_name = "SOURCE")]
        built: String,
        #[arg(long, value_name = "PATH")]
        tree: Option<std::path::PathBuf>,
    },
    /// Make a session the successor of dead or moved ones: their messages reach it, here and
    /// via the mesh hub, with their aliases.
    #[command(
        after_help = "Examples:\n  acpmux succeed old-host/old-lane\n  acpmux succeed --session lane-b lane-a"
    )]
    Succeed {
        /// The session that takes over (default: the one this shell runs in).
        #[arg(long, default_value = "@")]
        session: String,
        /// `HOST/NAME`, or a NAME on this machine.
        #[arg(required = true)]
        names: Vec<String>,
    },
    /// `goal:SLUG`, `area:NAME`, `topic:NAME` addresses; the last claimant gets them.
    Role {
        #[command(subcommand)]
        cmd: RoleCmd,
    },
    /// Name this shell's session for peers: a Claude Code chat acpmux did not start (desktop
    /// Code tab, terminal `claude`). From its Bash tool this delivers a one-time code; finish
    /// with `acpmux register NAME --code CODE` (macOS checks Claude Code's signature). Codex
    /// desktop can't; use acpmux. Then `acpmux send NAME` reaches it via the outbox (retried
    /// while down, `send --status`) and its sends go as NAME. Re-run after a restart (new
    /// token). A new session registers after its first turn; its own `acpmux send` starts
    /// step one as claude-desktop-<first 8 of its session id>.
    #[command(
        after_help = "Examples:\n  # From the desktop chat's Bash tool\n  acpmux register desktop-zoe\n  # Then, as the message it receives says\n  acpmux register desktop-zoe --code CODE\n  # From another machine\n  acpmux send --no-wait cosmic-gray/desktop-zoe 'Merged #812'\n  # In a Claude Code SessionStart and Stop hook: reachable again after a restart\n  acpmux register --renew"
    )]
    Register {
        /// The name, e.g. desktop-zoe.
        #[arg(required_unless_present = "renew")]
        name: Option<String>,
        /// Step two: the code `register NAME` delivered to this session's inbox.
        #[arg(long, conflicts_with = "renew")]
        code: Option<String>,
        /// SessionStart/Stop hook: give a registered chat's new token after `--resume`. Silent,
        /// never fails; no-op if never registered.
        #[arg(long)]
        renew: bool,
        /// Whether the chat is reachable (registered or bridged): answer only, no code, no
        /// daemon, never fails.
        #[arg(long, hide = true, conflicts_with_all = ["code", "renew"], requires = "name")]
        auto: bool,
    },
    #[command(hide = true)]
    DetachParent { session: String },
    #[command(hide = true)]
    Fork {
        session: String,
        #[arg(long, short)]
        name: Option<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        /// Fork past the disk floor; max_lanes warns.
        #[arg(long)]
        force_admit: bool,
        /// Fork onto harness (family/profile), seeded with the chat.
        #[arg(long)]
        harness: Option<String>,
        /// Fork's model (MODEL or HARNESS/MODEL); unlisted models fail.
        #[arg(long, short)]
        model: Option<String>,
    },
    #[command(hide = true)]
    Set { session: String, assignment: String },
    #[command(hide = true)]
    Allow {
        session: String,
        option: Option<String>,
        #[arg(long)]
        standing_grant: bool,
    },
    #[command(hide = true)]
    Deny { session: String },
    #[command(hide = true)]
    Answer {
        session: String,
        #[arg(long = "answer", value_name = "QUESTION=CHOICE")]
        answer: Vec<String>,
    },
    #[command(hide = true)]
    Place {
        session: String,
        #[arg(long)]
        on: String,
        #[arg(long)]
        reason: Option<String>,
    },
    #[command(hide = true)]
    Export {
        session: String,
        #[arg(long)]
        dest: Option<PathBuf>,
    },
    #[command(hide = true)]
    Import {
        path: PathBuf,
        #[arg(long, short)]
        name: Option<String>,
    },
    /// Flat `session move` (`move-sessions`); shared struct, no drift.
    #[command(hide = true)]
    MoveSessions(MoveSessionsArgs),
    /// `session rebalance`'s flat form.
    #[command(hide = true)]
    Rebalance(RebalanceArgs),
    #[command(hide = true)]
    Transfer {
        session: String,
        #[arg(long)]
        to: PathBuf,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(long, short)]
        name: Option<String>,
        #[arg(long)]
        interrupt: bool,
        #[arg(long)]
        after_turn: bool,
    },
    #[command(hide = true)]
    Harnesses,
    #[command(hide = true)]
    Reload,
    #[command(hide = true)]
    Retention(RetentionArgs),
    #[command(hide = true)]
    HistoryDelete(HistoryDeleteArgs),
    #[command(hide = true)]
    HistoryOffload(HistoryOffloadArgs),
    #[command(hide = true)]
    Lifecycle(LifecycleArgs),
    #[command(hide = true)]
    TranscriptOffload(TranscriptOffloadArgs),
    #[command(hide = true)]
    Status {
        #[arg(long)]
        show_token: bool,
    },
    /// `daemon start`: status, starting a daemon first when none runs.
    #[command(hide = true)]
    DaemonStart {
        #[arg(long)]
        person_key_fd: Option<i32>,
        #[arg(long)]
        show_token: bool,
    },
    /// Daemon gets the person key (VM setup).
    #[command(hide = true)]
    DaemonEnroll { person_key_fd: i32 },
    #[command(hide = true)]
    DaemonRestart,
    #[command(hide = true)]
    DaemonExpectRelaunch { within: u64, reason: String },
    /// `daemon stats`: the busiest callers or methods over a recent window.
    #[command(hide = true)]
    DaemonStats {
        #[arg(long, value_enum, default_value_t)]
        by: crate::cli::daemon_stats::By,
        #[arg(long, value_enum, default_value_t)]
        sort: crate::cli::daemon_stats::Sort,
        #[arg(long, default_value = "60s")]
        since: String,
        #[arg(long, default_value_t = 20)]
        top: usize,
    },
    /// `daemon heap-dump`: the running daemon's sampled heap profile.
    #[command(hide = true)]
    DaemonHeapDump {
        #[arg(long)]
        start: Option<usize>,
        #[arg(long)]
        stop: bool,
        #[arg(long, default_value_t = 15)]
        top: usize,
    },
    /// `daemon felt`: the felt-latency histograms (the net graph).
    #[command(hide = true)]
    DaemonFelt,
    /// `daemon watchdog-hold`: hold the daemon's systemd watchdog for a pause.
    #[command(hide = true)]
    DaemonWatchdogHold,
    /// `daemon placement`: one tailnet placement update.
    #[command(hide = true)]
    DaemonPlacement { message: String },
    /// `daemon prune`: clear dead daemons' records (a dry run unless `apply`).
    #[command(hide = true)]
    DaemonPrune {
        #[arg(long)]
        apply: bool,
    },
    #[command(hide = true)]
    DaemonService {
        #[command(subcommand)]
        action: crate::cli::daemon_service::ServiceAction,
    },
    /// App sign-out: clear peer tails without starting an agent or daemon.
    #[command(hide = true, name = "__clear-peer-snapshots")]
    ClearPeerSnapshots,
    #[command(hide = true, aliases = aliases::SHUTDOWN)]
    Shutdown {
        /// Accepted for callers of older builds; hosted agents keep running anyway.
        #[arg(long, hide = true, conflicts_with = "end_agents")]
        keep_agents: bool,
        /// Signal service restart to clients while stopping for an external updater.
        #[arg(long, conflicts_with = "end_agents")]
        restart: bool,
        /// End every agent process too, hosted agents and their hosts included.
        #[arg(long)]
        end_agents: bool,
    },
    #[command(hide = true)]
    Config {
        #[arg(long)]
        show_token: bool,
        /// Host-wide KEY=VALUE: `permissions.default` (yolo|standard|ask|default),
        /// `permissions.codex`, `session.memory_mb`, `session.swap_mb`, `session.tasks_max`,
        /// `session.sessions_tasks_max`, `session.cpu_class`, `remote_daemon`, `lane_gh_broker`,
        /// lane-only `lane_gh_carrier=OWNER[,OWNER...]` (off). Unstartable values are refused,
        /// config.json kept; `transport.wireguard=true` needs `transport.wireguardStatic`.
        #[arg(long, value_name = "KEY=VALUE")]
        set: Option<String>,
    },
    #[command(hide = true)]
    DaemonRun {
        /// Also serve WebSocket clients, e.g. 127.0.0.1:47811
        #[arg(long)]
        listen: Option<String>,
        /// Bearer token WebSocket clients must present.
        #[arg(long)]
        token: Option<String>,
        /// Allow a non-loopback --listen/websocket.listen; plain ws:// sends its token in clear.
        #[arg(long)]
        insecure_network_listen: bool,
        /// Keep everything in memory. Nothing survives restart.
        #[arg(long)]
        memory: bool,
        /// Log level filter, e.g. debug or acpmux=trace
        #[arg(long, default_value = "info")]
        log: String,
        /// On bind, write {"ready":true,"pid","socket","listen","webUrl"} to this fd.
        #[arg(long)]
        ready_fd: Option<i32>,
        /// fd with the 64-hex person key, then closed; app to unsigned daemon (`hub/person.rs`).
        #[arg(long)]
        person_key_fd: Option<i32>,
        /// Extra loopback dev origin (`http://127.0.0.1:<port>`/localhost); Debug app only, unsaved.
        #[arg(long = "allow-dev-origin")]
        allow_dev_origin: Vec<String>,
        /// Honors `--allow-dev-origin` (debug builds always do).
        #[arg(long)]
        dev: bool,
        /// Supervised owner (systemd): asks this socket's lock holder to hand over (agents kept
        /// to adopt); lock refusal exits 1, not 75, so the unit retries.
        #[arg(long)]
        take_over: bool,
        /// A restart's exec in place (`daemon/handoff.rs`): the inherited daemon lock.
        #[arg(long, hide = true)]
        handoff_lock_fd: Option<i32>,
        /// A restart's exec in place: the inherited unix socket listener.
        #[arg(long, hide = true)]
        handoff_unix_fd: Option<i32>,
        /// A restart's exec in place: the inherited WebSocket listener.
        #[arg(long, hide = true)]
        handoff_ws_fd: Option<i32>,
        /// A restart's exec in place: how many restarts this process came through.
        #[arg(long, hide = true)]
        handoff_count: Option<u32>,
    },
    /// `daemon handoff-check`: the build and the restart handoff this binary takes.
    #[command(hide = true)]
    DaemonHandoffCheck,
}

#[derive(Args)]
pub struct DispatchArgs {
    /// Local Markdown/text brief file (use `-` for stdin).
    pub brief: PathBuf,
    /// Machine, `auto` (least loaded) or `local`.
    #[arg(long = "machine", aliases = ["host", "target"], value_name = "MACHINE", default_value = "auto")]
    pub host: String,
    #[arg(long)]
    pub title: Option<String>,
    #[arg(long)]
    pub to: Option<String>,
    #[arg(long)]
    pub stop_condition: Option<String>,
    /// HARNESS[/MODEL] or profile; any ACP harness is accepted.
    #[arg(long, short, visible_alias = "harness")]
    pub model: Option<String>,
    #[arg(long)]
    pub preset: Option<String>,
    #[arg(long)]
    pub policy: Option<String>,
    #[arg(long)]
    pub cwd: Option<PathBuf>,
}

#[derive(Subcommand)]
pub enum RoleCmd {
    /// Claim ADDRESS: every other session here gives it up.
    #[command(after_help = "Examples:\n  acpmux role claim goal:ci-linux-on-pool")]
    Claim {
        address: String,
        /// The session that claims it (default: the one this shell runs in).
        #[arg(long, default_value = "@")]
        session: String,
    },
    /// Give ADDRESS up.
    Release {
        address: String,
        #[arg(long, default_value = "@")]
        session: String,
    },
    /// Every role and successor entry the sessions here hold.
    Ls,
}

#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct TranscriptOffloadArgs {
    /// Show what would move; change nothing. Needs no daemon or cloud.
    #[arg(long, conflicts_with = "restore_all")]
    pub dry_run: bool,
    /// Days unchanged; overrides setting.
    #[arg(long)]
    pub older_than_days: Option<u32>,
    /// Bring back every transcript a pass removed (undo).
    #[arg(long)]
    pub restore_all: bool,
}

#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct RetentionArgs {
    /// Only report the chats and bytes a pass would compact; change nothing.
    #[arg(long)]
    pub dry_run: bool,
    /// Archive old log segments here.
    #[arg(long)]
    pub archive: Option<PathBuf>,
    /// Chats closed for longer than this many days, instead of the setting.
    #[arg(long)]
    pub older_than_days: Option<u32>,
    /// One chat only (name or id).
    #[arg(long)]
    pub only: Option<String>,
    /// Drop unread records (replays, thinking ticks, hooks, Codex resume threads) of unused
    /// chats; each log must read back the same rows.
    #[arg(long)]
    pub unread_only: bool,
}

#[derive(Args, Clone, Debug)]
pub struct HistoryDeleteArgs {
    /// Only list the chats a pass would delete, with their size; delete nothing.
    #[arg(long)]
    pub dry_run: bool,
    /// Chats unchanged for longer than this many days, instead of the setting.
    #[arg(long)]
    pub older_than_days: Option<u32>,
    /// Back up to `<dir>/<chat id>/`; failed copy keeps it.
    #[arg(long)]
    pub export: Option<PathBuf>,
    /// List restorable deleted chats and purge times.
    #[arg(long, conflicts_with_all = ["dry_run", "older_than_days", "export", "restore"])]
    pub deleted: bool,
    /// Restore a deleted chat (id or name).
    #[arg(long, value_name = "CHAT", conflicts_with_all = ["dry_run", "older_than_days", "export"])]
    pub restore: Option<String>,
}

#[derive(Args, Clone, Debug)]
pub struct LifecycleArgs {
    /// Only list the chats a pass would take, and why the rest stay.
    #[arg(long)]
    pub dry_run: bool,
}

#[derive(Args, Clone, Debug)]
pub struct HistoryOffloadArgs {
    /// Only list the chats a pass would offload.
    #[arg(long)]
    pub dry_run: bool,
    /// Days unchanged; overrides setting (14).
    #[arg(long)]
    pub older_than_days: Option<u32>,
}

/// Stop condition (`hub/stop_if_idle.rs`); no `--mesh`.
#[derive(Args, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StopIf {
    /// Idle only (no turn, even admitted, queue, permission, agent request, subagent,
    /// process), checked under the turn lock. Else exit 6 `busy`, `busyWith`, revision.
    #[arg(long, conflicts_with = "mesh")]
    pub if_idle: bool,
    /// And only at revision REV (`lastSeq` in `ls`/`info --json`); else exit 6 `revision_moved`.
    #[arg(long, value_name = "REV", requires = "if_idle")]
    pub expect_revision: Option<u64>,
}

/// Recorded close reason (`close_why.rs`).
#[derive(Args, Clone, Debug, Default, PartialEq, Eq)]
pub struct CloseArgs {
    /// `done`/`dropped`; unset on a tagged lane records `unfinished`.
    #[arg(long, value_parser = ["done", "dropped"])]
    pub outcome: Option<String>,
    /// Why it is closed, in a few words; kept with the close.
    #[arg(long, value_name = "TEXT")]
    pub reason: Option<String>,
}

/// Map the grouped spellings onto the flat handlers.
pub fn flatten(c: Command) -> Command {
    match c {
        Command::Session(sc) => match sc {
            SessionCmd::Info { session, fields } => Command::Info { session, fields },
            SessionCmd::Cancel { session } => Command::Cancel { session },
            SessionCmd::Stop { session, purge, now, mesh, condition, close } if !mesh.mesh => {
                Command::Kill { session, purge, now, condition, close }
            }
            SessionCmd::Undelete { session } => Command::Undelete { session },
            SessionCmd::Deleted => Command::Deleted,
            SessionCmd::Restart { session } => Command::RestartAgent { session },
            SessionCmd::Route { session, facts, show_facts } => {
                Command::RouteDeath { session, facts, show_facts }
            }
            SessionCmd::Pause { session } => Command::PauseAgent { session },
            SessionCmd::Wake { session } => Command::WakeAgent { session },
            SessionCmd::PlaceSet(args) => Command::PlaceSession(args),
            SessionCmd::Hold {
                session,
                fleet,
                allow,
                set_allow,
                reason,
                status,
                hold_for,
                thaw_order,
            } => Command::SessionHold {
                session,
                held: true,
                fleet,
                allow,
                set_allow,
                reason,
                status,
                hold_for,
                thaw_order,
            },
            SessionCmd::Release { session, fleet } => Command::SessionHold {
                session,
                held: false,
                fleet,
                allow: Vec::new(),
                set_allow: Some(Vec::new()),
                reason: None,
                status: false,
                hold_for: None,
                thaw_order: None,
            },
            SessionCmd::Icon { session, icon } => Command::Icon { session, icon },
            SessionCmd::Rename { session, new_name, handle, icon } => {
                Command::Rename { session, new_name, handle, icon }
            }
            SessionCmd::Detach { session } => Command::DetachParent { session },
            SessionCmd::Resume { session, open, mesh } if !mesh.mesh => {
                Command::ResumeQueue { session, open }
            }
            SessionCmd::Inbox { session, opts } if opts.digest || opts.dry_run => {
                Command::InboxDigest { session, dry_run: opts.dry_run || !opts.digest }
            }
            control @ (SessionCmd::Start(_)
            | SessionCmd::Receipt { .. }
            | SessionCmd::Stop { .. }
            | SessionCmd::Resume { .. }) => Command::Session(control),
            SessionCmd::Fork { session, name, cwd, force_admit, harness, model } => {
                Command::Fork { session, name, cwd, force_admit, harness, model }
            }
            SessionCmd::Set { session, assignment, team_address } => Command::Set {
                session,
                assignment: assignment
                    .or_else(|| team_address.map(|address| format!("team-address={address}")))
                    .unwrap_or_default(),
            },
            SessionCmd::Allow { session, option, standing_grant } => {
                Command::Allow { session, option, standing_grant }
            }
            SessionCmd::Deny { session } => Command::Deny { session },
            SessionCmd::Answer { session, answer } => Command::Answer { session, answer },
            SessionCmd::Place { session, on, reason } => Command::Place { session, on, reason },
            SessionCmd::Export { session, dest } => Command::Export { session, dest },
            SessionCmd::Import { path, name } => Command::Import { path, name },
            SessionCmd::Transfer { session, to, cwd, name, interrupt, after_turn } => {
                Command::Transfer { session, to, cwd, name, interrupt, after_turn }
            }
            SessionCmd::Move(args) => Command::MoveSessions(args),
            SessionCmd::Rebalance(args) => Command::Rebalance(args),
            SessionCmd::LastMessage(a) => Command::LastMessage(a),
            SessionCmd::Tail { session, last, follow, since } => {
                Command::Tail { session, last, follow, since }
            }
            SessionCmd::Tag { session, assignments, remove, ttl } => {
                Command::TagCmd { session, assignments, remove, ttl }
            }
            // Tags `hub/auto_settle.rs` reads.
            SessionCmd::Settle { session } => Command::TagCmd {
                session,
                assignments: vec![
                    format!("archived={}", crate::store::now_ms()),
                    format!(
                        "{}={}",
                        crate::hub::auto_settle::SETTLED_TAG,
                        crate::hub::auto_settle::Reason::Manual.as_str()
                    ),
                ],
                remove: vec!["unsettled".into()],
                ttl: None,
            },
            SessionCmd::Unsettle { session } => Command::UnsettleCmd { session },
            SessionCmd::AutoSettle { session, mode } => match mode {
                AutoSettleMode::Never => Command::TagCmd {
                    session,
                    assignments: vec!["autoSettle=never".into()],
                    remove: vec![],
                    ttl: None,
                },
                AutoSettleMode::Follow => Command::TagCmd {
                    session,
                    assignments: vec![],
                    remove: vec!["autoSettle".into()],
                    ttl: None,
                },
            },
            SessionCmd::Limits { session, max, clear } => {
                Command::LimitsCmd { session, max, clear }
            }
            SessionCmd::TurnCap { session, minutes, off, clear } => {
                Command::TurnCapCmd { session, minutes, off, clear }
            }
            SessionCmd::Inbox { session, opts } => Command::SessionInboxCmd(SessionInboxTarget {
                session,
                search: opts.search,
                before: opts.before,
                subscribe: opts.subscribe,
                unsubscribe: opts.unsubscribe,
                subscriptions: opts.subscriptions,
                thread: opts.thread,
                unread: opts.mark_read,
            }),
            SessionCmd::Rules { session, rules, clear } => {
                Command::RulesCmd { session, rules, clear }
            }
            SessionCmd::History { session, limit } => Command::History { session, limit },
            SessionCmd::Search(args) => Command::SessionSearch(args),
            SessionCmd::Queue(q) => Command::QueueCmd(q),
        },
        Command::Daemon(dc) => match dc {
            DaemonCmd::Run {
                listen,
                token,
                insecure_network_listen,
                memory,
                log,
                ready_fd,
                person_key_fd,
                allow_dev_origin,
                dev,
                take_over,
                handoff_lock_fd,
                handoff_unix_fd,
                handoff_ws_fd,
                handoff_count,
            } => Command::DaemonRun {
                listen,
                token,
                insecure_network_listen,
                memory,
                log,
                ready_fd,
                person_key_fd,
                allow_dev_origin,
                dev,
                take_over,
                handoff_lock_fd,
                handoff_unix_fd,
                handoff_ws_fd,
                handoff_count,
            },
            DaemonCmd::HandoffCheck => Command::DaemonHandoffCheck,
            DaemonCmd::Status { show_token } => Command::Status { show_token },
            DaemonCmd::Start { person_key_fd, show_token } => {
                Command::DaemonStart { person_key_fd, show_token }
            }
            DaemonCmd::Enroll { person_key_fd } => Command::DaemonEnroll { person_key_fd },
            DaemonCmd::Shutdown { keep_agents, end_agents, restart } => {
                Command::Shutdown { keep_agents, end_agents, restart }
            }
            DaemonCmd::Restart => Command::DaemonRestart,
            DaemonCmd::ExpectRelaunch { within, reason } => {
                Command::DaemonExpectRelaunch { within, reason }
            }
            DaemonCmd::Stats { by, sort, since, top } => {
                Command::DaemonStats { by, sort, since, top }
            }
            DaemonCmd::HeapDump { start, stop, top } => {
                Command::DaemonHeapDump { start, stop, top }
            }
            DaemonCmd::Felt => Command::DaemonFelt,
            DaemonCmd::WatchdogHold => Command::DaemonWatchdogHold,
            DaemonCmd::Placement { message } => Command::DaemonPlacement { message },
            DaemonCmd::Prune { apply } => Command::DaemonPrune { apply },
            DaemonCmd::Service { action } => Command::DaemonService { action },
            DaemonCmd::Config { show_token, set } => Command::Config { show_token, set },
            DaemonCmd::Harnesses => Command::Harnesses,
            DaemonCmd::Reload => Command::Reload,
            DaemonCmd::Retention(args) => Command::Retention(args),
            DaemonCmd::HistoryDelete(args) => Command::HistoryDelete(args),
            DaemonCmd::HistoryOffload(args) => Command::HistoryOffload(args),
            DaemonCmd::Lifecycle(args) => Command::Lifecycle(args),
            DaemonCmd::TranscriptOffload(args) => Command::TranscriptOffload(args),
            DaemonCmd::Schema => Command::Schema,
            DaemonCmd::Models { refresh } => Command::Models { refresh },
        },
        Command::Host(pc) => Command::Host(pc),
        other => other,
    }
}

#[cfg(test)]
#[path = "command_help_contract_tests.rs"]
mod help_contract_tests;

#[cfg(test)]
#[path = "intent_tests.rs"]
mod intent_tests;

#[cfg(test)]
#[path = "command_parse_tests.rs"]
mod parse_tests;

/// `acpmux exec-router ...`.
#[derive(Debug, clap::Subcommand)]
pub enum ExecCmd {
    /// Routing log: where, source, program, time, exit, bytes, why-local.
    Trace {
        /// How many of the newest decisions.
        #[arg(long, default_value_t = 20)]
        last: usize,
    },
    /// `placement/exec_conformance.rs`: run a corpus (cargo, writes, exits, output order, file
    /// ops) in fresh fixture copies with CMUX_EXEC_ROUTE=local and routed; compare exit, output,
    /// tree. Exits 1 unless all routed and identical. Needs a Cloud session with run VMs.
    Conformance {
        /// Only these cases (repeatable); default every case.
        #[arg(long = "case", value_name = "NAME")]
        cases: Vec<String>,
        /// Work dir, on the fork-copied disk (default under `$ACPMUX_HOME`).
        #[arg(long, value_name = "DIR")]
        dir: Option<std::path::PathBuf>,
        /// Keep the work copies after a passing run too.
        #[arg(long)]
        keep: bool,
    },
}

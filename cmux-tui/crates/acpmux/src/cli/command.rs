//! The `acpmux` argument grammar. `entry` parses it; `run` executes it.

use clap::{Args, Parser, Subcommand};
use std::path::PathBuf;

pub use crate::cli::command_daemon::DaemonCmd;
use crate::cli::command_daemon::DaemonRunArgs;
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

/// `session place-set`: where an existing chat runs, from the place menu's choices.
#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct PlaceSessionArgs {
    /// The chats to place (ids or names).
    #[arg(required = true)]
    pub sessions: Vec<String>,
    /// Auto (nothing moves now), cloud (a fresh cloud machine) or machine (move there, stay).
    #[arg(long, value_parser = ["auto", "cloud", "machine"], required_unless_present_any = ["undo", "status"])]
    pub mode: Option<String>,
    /// With `--mode machine`: the machine.
    #[arg(long, value_name = "MACHINE")]
    pub machine: Option<String>,
    /// With `--mode machine`: run the chat in this folder there (as `session move --cwd`).
    #[arg(long, value_name = "PATH")]
    pub cwd: Option<String>,
    /// The reason the chat's move line gives (default: you chose it).
    #[arg(long)]
    pub why: Option<String>,
    /// Go on although the move leaves something behind (a localhost server, files outside the
    /// repo, an ssh tunnel); without it the move lists them and does nothing.
    #[arg(long, short = 'y')]
    pub yes: bool,
    /// Move back to where the chat's last move came from. Ask the machine the chat is on now.
    #[arg(long, conflicts_with_all = ["mode", "status"])]
    pub undo: bool,
    /// Say where each chat is pinned and where a move stands; change nothing.
    #[arg(long, conflicts_with = "mode")]
    pub status: bool,
}

/// `session rebalance`: one pass of the lane rebalancer on this host (`crate::rebalance`).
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
    /// The longest each move waits for a turn that started meanwhile to end, in seconds.
    #[arg(long, value_name = "SECS", default_value_t = 60)]
    pub timeout: u64,
    /// Move a receipt's session back where it came from (the id a pass printed, in
    /// rebalance.jsonl).
    #[arg(long, value_name = "RECEIPT", conflicts_with_all = ["dry_run", "force", "max_moves"])]
    pub undo: Option<String>,
    /// Run the pass for a peer host from this hub: its sessions read with `session info`, each
    /// moved with `session move HOST/ID` (the registry switch is read for that host).
    #[arg(long, value_name = "HOST", conflicts_with = "undo")]
    pub machine: Option<String>,
}

/// `session move` (and its flat spelling `move-sessions`): which chats move, and where.
#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct MoveSessionsArgs {
    /// The chats to move (ids or names; omit inside a chat to move it, or pass --all-idle).
    /// Use HOST/CHAT for a chat on another hub machine, with --machine local to bring it here.
    pub sessions: Vec<String>,
    /// The machine to move them to, or `auto`: `machine pick`'s choice among your machines
    /// (never a reserved one), one machine per checkout. `--host` and `--to` work too.
    #[arg(
        long = "machine",
        aliases = ["host", "to"],
        value_name = "MACHINE",
        required_unless_present = "abort"
    )]
    pub host: Option<String>,
    /// Every open chat here that is between turns.
    #[arg(long, conflicts_with = "sessions")]
    pub all_idle: bool,
    /// Stop a running turn at once, even mid tool call. Without it a running turn moves with
    /// the chat: the move waits for its tool call in flight to end, and the turn goes on there.
    #[arg(long, conflicts_with = "after_turn")]
    pub interrupt: bool,
    /// Let a running turn end on its own, then move: nothing is stopped or refused while it
    /// runs, and prompts sent meanwhile move with the chat.
    #[arg(long)]
    pub after_turn: bool,
    /// With --after-turn: the longest the move waits for a running turn to end, in seconds;
    /// past it the move gives up (non-zero), naming the chat and the step.
    #[arg(long, value_name = "SECS", default_value_t = 600)]
    pub timeout: u64,
    /// Move a chat whose checkout has uncommitted changes; they stay on this machine.
    #[arg(long)]
    pub leave_dirty: bool,
    /// Carry a chat's uncommitted changes with it (the default for SSH checkout moves): tracked edits, deletions and untracked files
    /// that are not ignored arrive uncommitted in its worktree there. Likely secrets (`.env`,
    /// keys) stay on this machine.
    #[arg(long, conflicts_with = "leave_dirty")]
    pub carry_changes: bool,
    /// Run the moved chats in this folder on the machine, as it is there: no worktree is made
    /// and no branch pushed. For a folder outside this machine's home.
    #[arg(long, value_name = "PATH")]
    pub cwd: Option<String>,
    /// Say where each chat would go and change nothing.
    #[arg(long)]
    pub dry_run: bool,
    /// The machine the chats are on, when not this one: this machine drives the move over
    /// ssh to it and to the target, so two machines that cannot reach each other trade
    /// chats. With it, `--machine local` brings them here.
    #[arg(long, value_name = "MACHINE")]
    pub from: Option<String>,
    /// Copy however long the link takes: the chat keeps running while its history is copied,
    /// and only the last few records move frozen. Without it a machine whose copy is estimated
    /// at more than two hours is passed over (`auto`) or refused.
    #[arg(long)]
    pub slow_ok: bool,
    /// End a move of the named chats whose client is gone (a `move` that died or lost its
    /// daemon), now instead of after the five-minute lease: one not copied whole is given back
    /// here, one whose target took it is committed there. One whose target cannot say stays
    /// frozen, and this says why.
    #[arg(long, conflicts_with_all = ["all_idle", "dry_run", "slow_ok"])]
    pub abort: bool,
    /// With --abort: give the chat back here even though its move's target cannot say whether
    /// it took it, once the chat was offered back (`session info` shows `move undecided`, about
    /// ten minutes after the move's client went away). If the target did take it and comes back,
    /// it holds a second copy.
    #[arg(long, requires = "abort")]
    pub take_back: bool,
    /// Start the chats on the machine from this machine's copy of them, for a machine that does
    /// not answer: their transcript (the newest records kept here) and name, in a new chat
    /// there. Name each as MACHINE/CHAT, or pass --from MACHINE. The chat on the dead machine is
    /// left as it is.
    #[arg(long, conflicts_with_all = ["all_idle", "interrupt", "after_turn", "carry_changes", "leave_dirty"])]
    pub from_snapshot: bool,
    /// Land the chats on the machine's harness HARNESS instead of the one named like theirs
    /// here: one that runs the same agent (a `claude-sr2` chat onto a machine that has only
    /// `claude`). The machine refuses a harness for another agent, or one it does not have.
    #[arg(long = "as", value_name = "HARNESS", conflicts_with = "from_snapshot")]
    pub as_harness: Option<String>,
    /// Offer this shell's NAME to a machine that lacks it, as the chat's secret there.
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
///
/// Checks the fast static set of hot verbs and root aliases first (zero allocation), then falls
/// back to a process-cached set extracted once from `Cli::command()` so newly added subcommands
/// are recognized automatically without rebuilding clap's grammar tree on every call.
pub fn owns_word(word: &str) -> bool {
    if matches!(
        word,
        "stop"
            | "--skill"
            | "--guide"
            | "ls"
            | "send"
            | "status"
            | "info"
            | "last"
            | "last-message"
            | "pending"
            | "session"
            | "daemon"
            | "new"
            | "wait"
            | "cancel"
            | "kill"
            | "rename"
            | "bg"
            | "notices"
            | "models"
            | "preset"
            | "who"
            | "who-else"
            | "resolve"
            | "search"
            | "history"
            | "care"
            | "worktree"
            | "harness"
            | "host"
            | "forum"
            | "task"
            | "channel"
            | "ledger"
            | "capabilities"
            | "gh"
            | "gh-read"
            | "gh-write"
            | "pr-wait"
            | "ci"
    ) || aliases::GROUPS.iter().any(|group| group.contains(&word))
    {
        return true;
    }
    static ENGINE_WORDS: std::sync::LazyLock<std::collections::HashSet<String>> =
        std::sync::LazyLock::new(|| {
            use clap::CommandFactory as _;
            let cmd = Cli::command();
            let mut words = std::collections::HashSet::new();
            for sub in cmd.get_subcommands() {
                words.insert(sub.get_name().to_owned());
                for alias in sub.get_all_aliases() {
                    words.insert(alias.to_owned());
                }
            }
            words
        });
    ENGINE_WORDS.contains(word)
}

#[cfg(all(test, acpmux_tests_cli))]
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

/// Clap derives the canonical-name lookup; these are the additional root spellings it accepts.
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

include!("command_tail.rs");

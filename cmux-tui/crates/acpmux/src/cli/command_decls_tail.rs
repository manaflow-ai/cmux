
#[derive(Args)]
pub struct DispatchArgs {
    /// Local Markdown/text brief file (use `-` for stdin).
    pub brief: PathBuf,
    /// Machine name, `auto` for the least-loaded pick, or `local` (`--host` and `--target` still work).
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
    /// List the transcripts and bytes that would be copied and removed locally; upload nothing,
    /// change nothing. Runs here, with no daemon and no cloud needed.
    #[arg(long, conflicts_with = "restore_all")]
    pub dry_run: bool,
    /// Transcripts unchanged for longer than this many days, instead of the setting.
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
    /// Keep every old log segment under this folder (`<folder>/<chat id>/<pass>/events/`).
    #[arg(long)]
    pub archive: Option<PathBuf>,
    /// Chats closed for longer than this many days, instead of the setting.
    #[arg(long)]
    pub older_than_days: Option<u32>,
    /// One chat only (name or id).
    #[arg(long)]
    pub only: Option<String>,
    /// Drop only the records no reader takes back (a resume's replayed history, thinking ticks,
    /// hook callbacks; a Codex resume answer's thread), from any chat nothing uses now, open or
    /// closed. Each log must read back the same chat rows before it is replaced; with --archive
    /// the old segments stay there.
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
    /// Copy each chat's folder to `<folder>/<chat id>/` before it is deleted; a chat whose copy
    /// fails is kept.
    #[arg(long)]
    pub export: Option<PathBuf>,
    /// List Recently deleted: the deleted chats that can still be restored, and when each is
    /// purged.
    #[arg(long, conflicts_with_all = ["dry_run", "older_than_days", "export", "restore"])]
    pub deleted: bool,
    /// Restore a deleted chat (by id or name) before it is purged: back in the lists as it was.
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
    /// Chats unchanged for longer than this many days, instead of the setting (default 14).
    #[arg(long)]
    pub older_than_days: Option<u32>,
}

/// `session stop`'s condition (`hub/stop_if_idle.rs`). Not with `--mesh`: the mesh hub's stop
/// cannot carry it.
#[derive(Args, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StopIf {
    /// Stop only when the session is idle: no turn (one admitted but not started yet included),
    /// queued prompt, pending permission, agent request, background subagent or process. Checked
    /// under the lock that admits turns, so none starts between the check and the stop. Refused:
    /// exit 6, error `busy`, with `busyWith` and the session's revision.
    #[arg(long, conflicts_with = "mesh")]
    pub if_idle: bool,
    /// With --if-idle: stop only while the session's revision (its `lastSeq` in `acpmux ls
    /// --json` or `session info --json`) is still REV. Refused: exit 6, error `revision_moved`.
    #[arg(long, value_name = "REV", requires = "if_idle")]
    pub expect_revision: Option<u64>,
}

/// Why `session stop` closes the session (`close_why.rs`): recorded, never a condition.
#[derive(Args, Clone, Debug, Default, PartialEq, Eq)]
pub struct CloseArgs {
    /// How the session's work ended: `done` or `dropped`. Left out on a lane with work (a
    /// `lane.reportsTo` or `goal` tag), the close is recorded `unfinished`.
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
            SessionCmd::Stop { session, purge, now, all_hosts, mesh, condition, close }
                if !mesh.mesh =>
            {
                Command::Kill { session, purge, now, all_hosts, condition, close }
            }
            SessionCmd::Undelete { session } => Command::Undelete { session },
            SessionCmd::Deleted => Command::Deleted,
            SessionCmd::Restart { session, cwd } => Command::RestartAgent { session, cwd },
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
            SessionCmd::Place { session, on, reason, wait } => {
                Command::Place { session, on, reason, wait }
            }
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
            // The tags `hub/auto_settle.rs` reads: archived with a reason, and the override.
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
                ack: None,
                why: None,
            }),
            SessionCmd::Rules { session, rules, clear } => {
                Command::RulesCmd { session, rules, clear }
            }
            SessionCmd::History { session, limit } => Command::History { session, limit },
            SessionCmd::Search(args) => Command::SessionSearch(args),
            SessionCmd::Queue(q) => Command::QueueCmd(q),
        },
        Command::Daemon(dc) => match dc {
            DaemonCmd::Run(args) => Command::DaemonRun { args },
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

#[cfg(all(test, acpmux_tests_cli))]
#[path = "command_help_contract_tests.rs"]
mod help_contract_tests;

#[cfg(all(test, acpmux_tests_cli))]
#[path = "intent_tests.rs"]
mod intent_tests;

#[cfg(all(test, acpmux_tests_cli))]
#[path = "command_parse_tests.rs"]
mod parse_tests;

/// `acpmux exec-router ...`.
#[derive(Debug, clap::Subcommand)]
pub enum ExecCmd {
    /// Each routing decision, newest last: where it ran (fork or here), what sent it (hook,
    /// shim), the program, wall time, exit, bytes back, and the cause when it ran here.
    Trace {
        /// How many of the newest decisions.
        #[arg(long, default_value_t = 20)]
        last: usize,
    },
    /// The identical-result rule (`placement/exec_conformance.rs`): run a fixed corpus of
    /// commands (a tiny cargo build and test, file writes, a failing exit, stdout and stderr
    /// order, creates, deletes, renames and a symlink, ...) in fresh copies of a fixture
    /// checkout, once with CMUX_EXEC_ROUTE=local and once routed, and compare exit code, output
    /// and the resulting file tree. One row per case, then `identical N/M`; exits 1 unless every
    /// case was routed and none differed beyond its documented divergence. Run it in a Cloud
    /// machine session with run VMs on: elsewhere the routed side runs here and proves nothing.
    Conformance {
        /// Only these cases (repeatable); default every case.
        #[arg(long = "case", value_name = "NAME")]
        cases: Vec<String>,
        /// Where the work copies go (default `$ACPMUX_HOME/exec-conformance/run-*`, removed
        /// after a passing run). Must be on the disk a fork copies.
        #[arg(long, value_name = "DIR")]
        dir: Option<std::path::PathBuf>,
        /// Keep the work copies after a passing run too.
        #[arg(long)]
        keep: bool,
    },
}

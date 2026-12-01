//! Owns the session record type and its small state accessors.

use super::*;

#[path = "meta_cell.rs"]
mod meta_cell;
pub(super) use meta_cell::MetaCell;

/// The steers of a session's running turn that Send now can hurry (`Session::steer_now`).
#[derive(Default)]
pub(super) struct SteerNow {
    /// Sent, unanswered (read at step end); author (`author.rs`), `None` = owner.
    pub(super) waiting: std::collections::HashMap<String, Option<String>>,
    /// Queued prompts sent now: their steer stops the agent's current step.
    pub(super) step: std::collections::HashSet<String>,
    /// Per prompt id: the turn a late-read steer starts (`carried_turn.rs`).
    pub(super) sent: std::collections::HashMap<String, super::carried_turn::SteerSent>,
    /// Latest carries' turns by carry number (`carried_turn.rs`).
    pub(super) carries: std::collections::VecDeque<(u64, String)>,
    /// (from, to) carried turns, so an old Stop stops the new one (`cancel.rs`).
    pub(super) successors: std::collections::VecDeque<(String, String)>,
}

#[derive(Debug, Clone)]
pub(super) struct PreparedTurn {
    pub(super) prompt_id: String,
    pub(super) turn_id: String,
    pub(super) queued: bool,
    pub(super) abandoned: bool,
    pub(super) attempt_id: String,
    pub(super) generation: u64,
    pub(super) connection_id: String,
}

/// Drop releases only this attempt; after ready, the caller abandons. Snapshot unbounded.
struct PreparationWait<'a> {
    session: &'a Session,
    prompt: &'a str,
    generation: u64,
    attempt: &'a str,
    connection: &'a str,
    ready: bool,
}

impl Drop for PreparationWait<'_> {
    fn drop(&mut self) {
        if !self.ready {
            self.session.abandon_prepared(
                self.prompt,
                self.generation,
                self.attempt,
                self.connection,
            );
        }
    }
}

pub struct Session {
    pub id: String,
    pub(super) meta: MetaCell,
    pub(super) child: Mutex<Option<Arc<ChildAgent>>>,
    /// So concurrent starts spawn one agent.
    pub(super) spawn_lock: Arc<Mutex<()>>,
    pub(super) fork_lock: Mutex<()>,
    /// Serializes close/purge with transfer retirement before an ID can be reused.
    pub(super) close_lock: Mutex<()>,
    /// Shared by off-turn harness requests; exclusive for the idle pass's list-and-end.
    pub(super) harness_use: Arc<tokio::sync::RwLock<()>>,
    /// Last stay-up log (`idle_census.rs`).
    pub(super) idle_refusal_logged: AtomicU64,
    pub(super) seq: AtomicU64,
    /// Keeps log and fan-out sequences in order.
    pub(super) append_lock: crate::worker_lock::Mutex<()>,
    /// Per-chat time/tokens, lazily seeded.
    pub(super) time_breakdown: StdMutex<super::time_breakdown::State>,
    /// The running turn's timing, for its `turn_result`'s receipt (`history_timing.rs`).
    pub(super) turn_clock: StdMutex<super::history_timing::TurnClock>,
    /// The one writer of its metadata (`meta_save.rs`): versioned changes, committed to
    /// `session.json` in version order (fuzz row g finding g2).
    pub(super) meta_writer: super::meta_save::MetaWriter,
    /// Lazy from journal; message accept/recovery only. Key: id + target for sender copies.
    pub(super) message_ids: StdMutex<Option<std::collections::HashSet<String>>>,
    /// Pending tool snapshots (`store/deferred.rs`); `append_lock` only.
    pub(super) log_deferral: StdMutex<crate::store::Deferral>,
    /// Folded on append once seeded.
    pub(super) reply_slot: StdMutex<super::reply_slot::ReplySlot>,
    /// Its `_acpmux/history` fold through the last record a read folded (`history_fold.rs`).
    pub(super) history_fold: StdMutex<Option<super::history_fold::HistoryFold>>,
    pub(super) loading: AtomicBool,
    /// Generations replaying history (`session/load` or Claude fork prime): until
    /// [`crate::agent::Inbound::ReplayDone`], their messages are history, not the newest reply
    /// (`ReplayHold`, `lifecycle.rs`). A start abandoned past the start budget leaves one here,
    /// a few bytes, so its queued output stays out.
    pub(super) replaying: StdMutex<Vec<u64>>,
    /// Tail past `lastSeq` counted (`Hub::catch_up`), set under `append_lock`; false after a
    /// deferred start until append/replay/load. `Hub::scan_events` reads it lockless.
    pub(super) caught_up: AtomicBool,
    /// Log read after a deferred start (`log_load.rs`), once, under this lock; `log_loaded`
    /// mirrors it lockless.
    pub(super) log_load: StdMutex<bool>,
    pub(super) log_loaded: AtomicBool,
    /// Cold-archived, unread at startup (`load_logs`); stays unread.
    pub(super) log_skipped: AtomicBool,
    /// Once per object: an import may reuse the id with a new journal.
    pub(super) auto_resume_restored: AtomicBool,
    /// Privacy-protected folder: restored work starts no agent till the person engages
    /// (`protected_hold.rs`).
    pub(super) protected_hold: AtomicBool,
    /// Per instance, so an old retry can't consume an import replacement's mark.
    pub(super) auto_resume: OnFirstUse<auto_resume::Pending>,
    /// The account's rate limit holds every turn until its reset (`rate_hold.rs`).
    pub(super) rate_hold: rate_hold::RateHold,
    /// Words for the next turn (`rate_hold.rs` `rate_hold_due`).
    pub(super) rate_note: StdMutex<Option<String>>,
    pub(super) turn_lock: Mutex<()>,
    /// During `_acpmux/release_to_watch`: refuse prompts (`watch.releasing`).
    pub(super) releasing: AtomicBool,
    /// Set from taking `turn_lock` (before `start_turn` sets `turn`) until `ClaimedTurn`
    /// drops, so a new prompt queues at once (`queue_slot`), not waiting (fuzz g1).
    pub(super) turn_claimed: AtomicBool,
    /// Wait check + `queued` slot in one step (`queue_slot`): no two prompts both see a free chat.
    /// Leaf lock.
    pub(super) admit: StdMutex<()>,
    /// Orders setup until `queue_slot`: a slow upload can't let a later prompt cut in.
    pub(crate) prompt_admission: std::sync::Arc<tokio::sync::Mutex<()>>,
    /// Journal restore active (`journal_restore.rs`, set under `admit`): prompts wait for
    /// `restore_done`, logging nothing mid-restore.
    pub(super) restoring: AtomicBool,
    pub(super) restore_done: tokio::sync::Notify,
    /// Stalled restore's hold id (`journal_restore.rs`): a lapse ends only that hold;
    /// `restoring` stays set. Leaf, under `admit`.
    pub(super) restore_lease: StdMutex<Option<u64>>,
    /// Recovery deferred by `load_session_log_for_restore` till restore end, refusal or lapse.
    pub(super) recovery_pending: AtomicBool,
    /// Records appended during a restore (`restore_writer.rs`). Under `append_lock`.
    pub(super) parked: StdMutex<Option<Vec<super::restore_writer::Parked>>>,
    /// Refused parked records, written first at next append (`restore_writer.rs`); `append_lock`.
    pub(super) unparked: StdMutex<Vec<super::restore_writer::Parked>>,
    /// Drained, unflushed records; disk kept-list keeps them until a flush works, or a crash
    /// loses them (#37284, F1). `append_lock`.
    pub(super) unflushed: StdMutex<Vec<super::restore_writer::Parked>>,
    /// Old kept list read back (`Hub::take_back_kept`) or none; before that, no catch-up or log
    /// read (#37284, F2). `append_lock`.
    pub(super) kept_read: AtomicBool,
    /// Old held tool bodies read back (`Hub::take_back_held`) or none; gates catch-up. `append_lock`.
    pub(super) held_read: AtomicBool,
    /// The restore try whose thread writes this chat meanwhile (0: none).
    pub(super) restore_token: AtomicU64,
    /// Orders prompt handoff and session cancel: a compacting Stop's cancel reaches the child
    /// before the next prompt.
    pub(super) input_handoff: std::sync::Arc<Mutex<()>>,
    /// Test pause before `on_sent` (`agent_prompt_hook`): fires `arrived`, waits `release`.
    #[cfg(test)]
    pub(super) sent_seam:
        StdMutex<Option<(tokio::sync::oneshot::Sender<()>, std::sync::mpsc::Receiver<()>)>>,
    pub(super) turn: StdMutex<Option<TurnInfo>>,
    /// When the person left it and the recap made meanwhile (`away_recap.rs`).
    pub(super) away: StdMutex<super::away_recap::Away>,
    /// The person's corrections and the prompt coach's offer (`prompt_coach.rs`).
    pub(super) coach: OnFirstUse<StdMutex<crate::prompt_coach::Coach>>,
    /// `finish_turn`'s open turn; `settle_ends` settles it after grace.
    pub(super) ending: StdMutex<Option<TurnInfo>>,
    /// `detach_child` ending its agent: shutdown waits rather than count it kept.
    pub(super) detaching: AtomicBool,
    pub(super) queued: AtomicU64,
    pub(super) queue: StdMutex<Vec<QueuedPrompt>>,
    /// Cloud capture: pending serializes prepares; done replays a retried prepare's turn id.
    pub(super) prepared: StdMutex<std::collections::VecDeque<PreparedTurn>>,
    pub(super) prepared_done: StdMutex<std::collections::VecDeque<PreparedTurn>>,
    pub(super) cloud_generation: AtomicU64,
    /// Team notices; never queue a turn.
    pub(super) team_information: OnFirstUse<StdMutex<Option<super::team_information::State>>>,
    /// Queue head may have moved; queued prompts wait on it (`queue.rs`).
    pub(super) queue_moved: Notify,
    /// Transfer id while moving out (`transfer_out.rs`); frozen until commit or abort.
    pub(super) moving: StdMutex<Option<String>>,
    /// Ownership fencing epoch, bumped per move; stale writers from a prior owner are refused.
    pub(super) ownership_epoch: AtomicU64,
    /// False if transfer history is unreadable; ownership fails closed.
    pub(super) ownership_epoch_valid: AtomicBool,
    /// Latest transfer event (seq, blocked) from the log; None until read.
    pub(super) transfer_authority: StdMutex<Option<(u64, bool)>>,
    /// `restore_queues`' `(promptId, turnId)` pending.
    pub(super) restored: StdMutex<Vec<(String, String)>>,
    /// Waiting inbox digests by prompt id (`take_joined`, `inbox_digest.rs`).
    pub(super) inbox_digests: StdMutex<HashMap<String, Arc<super::digest::DigestTurn>>>,
    /// Queue bytes held by waiting digests, charged to `queueMaxBytes` (`queue_admission.rs`).
    /// Updated with the move under `queue`, so new prompts count them once
    /// (`DigestTurn::charge`/`release`).
    pub(super) digest_bytes: AtomicU64,
    pub(super) stream: OnFirstUse<StdMutex<StreamState>>,
    pub(super) permissions: OnFirstUse<StdMutex<permission_groups::PermissionState>>,
    /// Bumped under `permissions` on cancel; earlier requests answer `cancelled`.
    pub(super) permission_epoch: AtomicU64,
    /// ms the session began `Waiting` (0: not); lane `input` since (cx-v9k2f), sticky.
    pub(super) input_since: AtomicU64,
    /// Why it waits (`Hub::write_status`); None if not.
    pub(super) wait_reason: StdMutex<Option<crate::store::WaitReason>>,
    /// ms since its work outlived its turn; 0: none (`work_below.rs`).
    pub(super) work_below_since: StdMutex<u64>,
    /// Its agent's /loop timers `(due, recurring)` (`agent_timer.rs`). Apart from the goal:
    /// `goal_set` replaces it and a reboot outlives the agent. Memory only.
    pub(super) loop_timers: StdMutex<Option<Vec<(Option<u64>, bool)>>>,
    /// (n, since ms) of asking sub-sessions (`asks_below.rs`).
    pub(super) asks_below: StdMutex<(u32, u64)>,
    /// Unread once work ends (manaflow-ai/cmux#25563, `work_below.rs`).
    pub(super) unread_after_work: AtomicBool,
    /// Permission asks not yet grouped (`AskInFlight`); a group hides until `asks_landed`.
    pub(super) asks_in_flight: std::sync::atomic::AtomicUsize,
    pub(super) asks_landed: Notify,
    pub(super) rehydrate: AtomicBool,
    /// Starting a `Cut::MoveAtBoundary` continuation; Claude may self-resume
    /// (`claude_stdio/resume_cut.rs`). Set by `turns.rs` under the turn lock.
    pub(super) resume_cut_ask: AtomicBool,
    /// New Claude process resumed the cut: `turns.rs` sends a carried prompt, writing nothing.
    pub(super) resumed_cut: AtomicBool,
    /// Custom rehydrate note, e.g. a cross-harness fork (`fork.rs` `Retarget`). Taken with `rehydrate`.
    pub(super) rehydrate_note: StdMutex<Option<String>>,
    /// Context emptied: retell forum rules (`hub/forum.rs`).
    pub(super) forum_retell: AtomicBool,
    /// Posts already retold in a multi-prompt retell (`hub/forum.rs`).
    pub(super) forum_retold: std::sync::Mutex<std::collections::HashSet<String>>,
    /// Posts the running prompt tells, for urgent key retirement.
    pub(super) forum_telling: std::sync::Mutex<Vec<String>>,
    /// cmux tools at launch: 0 not yet, 1 with, 2 without (`hub/tools.rs`); not a reload.
    pub(super) launched_with_tools: std::sync::atomic::AtomicU8,
    /// Codex's answer for the person's `cmux` entry, this start only: set by `record_spawn_inputs`,
    /// read by `acp_params`.
    pub(super) codex_answer: std::sync::Mutex<crate::agent_tools::CodexAnswer>,
    /// The pool claim's asked-for answer (`pool_claim`): taken by the first start of that same
    /// launch (`record_spawn_inputs`).
    pub(super) codex_answer_asked: std::sync::Mutex<Option<crate::agent_tools::AskedFor>>,
    /// Running agent's full profile env (`Hub::ensure_child`), used by the shell probe
    /// (`permissions.rs`); None before a start.
    pub(super) launch_env: StdMutex<Option<std::collections::BTreeMap<String, String>>>,
    /// Owner's Cloud credential (`agent_credentials.rs`), memory only; None: machine route.
    pub(super) credential: StdMutex<Option<crate::agent_credentials::AgentCredential>>,
    /// Wakes `owner_credential_ready` when `credential` is set.
    pub(super) credential_set: Notify,
    /// Restart on new route at turn end (`route_switch.rs`).
    pub(super) route_switch: AtomicBool,
    /// Profile changed: restart at turn end (`profile_respawn.rs`); lists say
    /// `respawn pending: profile changed` until then.
    pub(super) profile_respawn: AtomicBool,
    /// Restart when quiet (`idle.rs` `quiet_respawn`): stale host binary (`stale_host_respawn.rs`)
    /// or profile changed during background work (`profile_respawn.rs`). Ended as idle agents are,
    /// after a short quiet. Cleared with `profile_respawn`.
    pub(super) respawn_when_quiet: AtomicBool,
    /// Retry waits for the new env: required for credential, route, proxy; not stale binary or profile.
    pub(super) respawn_required: AtomicBool,
    /// Lazy ([`Session::inbound_channel`]): never-started chats hold none (goals/infinite-items-flat).
    pub(super) inbound: std::sync::OnceLock<InboundChannel>,
    /// Closed: inbound loop returns `inbound_rx` and ends; reopen restarts it (`permissions.rs`).
    pub(super) closed: tokio::sync::watch::Sender<bool>,
    pub(super) steering: AtomicBool,
    /// Ctrl-B moves work: from last harness kind (`backgrounds_work`) or adopted host, not config.
    pub(super) backgrounds_work: AtomicBool,
    /// A person started/wrote it (`NewRequest::person`): start has no deadline (`person_start`).
    /// Never by agents or lanes.
    pub(super) person: AtomicBool,
    /// Start waits on the harness, not a clock (`NewRequest::wait_start`, the Chief) until it
    /// idles (`StartWatch`). Unlike `person`, proves nothing, opens nothing.
    pub(super) wait_start: AtomicBool,
    /// Steers by prompt id (`steer_end.rs`), for Send now (`queue_edit.rs`).
    pub(super) steer_now: OnFirstUse<StdMutex<SteerNow>>,
    /// Turn-ending steer's answer and turn id (`steer_end.rs`).
    pub(super) steer_end: tokio::sync::watch::Sender<Option<(String, Value)>>,
    /// Fresh Claude fork: parent id for `--resume <id> --fork-session`.
    pub(super) fork_from: StdMutex<Option<String>>,
    /// OpenCode fork: parent forked at first start (`fork_own_process.rs`).
    pub(super) agent_fork: StdMutex<Option<super::fork_own_process::AgentFork>>,
    /// Last model/effort acpmux set; repeats aren't picks (`start_defaults.rs`).
    pub(super) applied: OnFirstUse<StdMutex<Applied>>,
    /// The resolved first-start effort, set before publishing a newly created session. Memory
    /// only: restored and adopted chats must never borrow a current start default.
    pub(super) pending_start_effort: std::sync::OnceLock<String>,
    /// Set once the session is purged, so late events do not recreate its
    /// files while the directory is being removed. Shared with the audit writer, which drops an
    /// entry of this copy that reaches it after the purge, even once a new chat took the id.
    pub(super) purged: Arc<AtomicBool>,
    /// v1 last seq the store took, per the book tee (`book_tee.rs`); only its hook raises it.
    pub(super) book_hint: Arc<AtomicU64>,
    /// v1 seq at load; first book open checks `holds` (`v1_source.rs`).
    pub(super) found_at_start: u64,
    /// Book source opened (`V1Log::opened`).
    pub(super) book_opened: Arc<AtomicBool>,
    /// Replaced by the returning chat (`transfer_in.rs`): purge keeps uploads and says `replaced`.
    pub(super) replaced: AtomicBool,
    /// Set by a delete (`kill` with purge) before it counts its stop, kept after: `ensure_child`
    /// starts nothing, or a racing start outlives the chat (`tests/session_delete_disk.rs`).
    /// Cleared if the delete fails.
    pub(super) purging: AtomicBool,
    /// Closed (`kill`) until restart: host may hold its record; not running (`follow_policy`).
    pub(super) closing: AtomicBool,
    /// Stop (`kill`) count; a stop after `Hub::child_for_since` read it ends that start.
    pub(super) stops: AtomicU64,
    /// Turn Stops: a prompt sized across one isn't written (`turns.rs`).
    pub(super) cancels: AtomicU64,
    /// Stop of turn or chat ends a `start_retry.rs` wait at once.
    pub(super) start_retry_wake: Notify,
    /// Retry wait pending; row reads `starting`.
    pub(super) start_retry_waits: AtomicBool,
    /// Stops at retry start (else `NO_RETRY`); a new Stop ends it.
    pub(super) start_retry_cancels: AtomicU64,
    /// Turn whose forced cancel was published; once per turn.
    pub(super) cancel_forced_turn: StdMutex<Option<String>>,
    /// Unhanded turn prompt and whether a Stop fenced it (`cancel.rs`): fenced ones are never
    /// written, so no `session/cancel` goes out to end the next turn.
    pub(super) unwritten_prompt: StdMutex<Option<(String, bool)>>,
    /// Agent message gathering in an idle chat: turn id, window end (`AGENT_GATHER_MS`).
    pub(super) gathering: StdMutex<Option<(String, tokio::time::Instant)>>,
    /// Open cold batch (`cold_wake.rs`).
    pub(super) cold_batch: StdMutex<Option<super::cold_wake::Batch>>,
    /// Starting turn takes a cold batch; its notice leads (`take_joined`).
    pub(super) cold_batch_turn: AtomicBool,
    /// Person prompt hold and end (`person_hold.rs`).
    pub(super) person_hold: StdMutex<Option<super::person_hold::Hold>>,
    /// Turn whose forced `turn_result` is written; unlike `cancel_forced_turn`, one appender.
    pub(super) cancel_forced_result_turn: StdMutex<Option<String>>,
    /// Turn a Stop is stopping (`cancel.rs`); row reads `stopping` till it ends.
    pub(super) stopping: StdMutex<Option<String>>,
    /// Turn killed past Stop (`cancel.rs`); its failing prompt is the forced cancel.
    pub(super) stop_restart: StdMutex<Option<String>>,
    /// Stop-killed agent gen; leftovers ignored (`permissions.rs`). 0: none.
    pub(super) stopped_agent: AtomicU64,
    /// Respawn on the same conversation as the Stop-killed turn ends (`turns.rs`); `cancels`+1, 0: none.
    pub(super) stop_respawn: AtomicU64,
    /// How many taps `Hub::session_tap` made for it; each tap knows its number.
    pub(super) taps: AtomicU64,
    /// Last `claude.*` tap; a sandboxed start needs one (`remote_start_bound.rs`).
    pub(super) raw_line_tap: AtomicU64,
    /// Taps up to this are a Stop-killed agent's: no sign of work (`cancel.rs`).
    pub(super) muted_taps: AtomicU64,
    /// Stop hold number (`Hub::stop_hold_number`), 0: none; holds agents' messages
    /// (`cancel.rs` `hold_agent_messages`).
    pub(super) stop_hold: AtomicU64,
    /// `stop_hold` at turn start: only such a turn ends the hold (`turns/finish.rs`).
    pub(super) turn_hold: AtomicU64,
    /// Claude Code turn compacting; here as hosts hold the translator.
    pub(super) compacting: AtomicBool,
    /// A compacting Stop fences untagged compaction metadata; hosted updates may beat the
    /// cancel, so drop their boundary/summary.
    pub(super) compaction_metadata_fenced: AtomicBool,
    /// Live `Hub::write_status` calls; retention skips the chat (`retention.rs`).
    pub(super) status_writes: AtomicU64,
    /// Status changes; a step that may set it compares before/after (`hosts.rs`).
    pub(super) status_changes: AtomicU64,
    /// Bumps on every status, permission and turn change; waits gate on it.
    pub(super) state_seq: AtomicU64,
    /// Its row changes (`list_guard::Events::send_row`); only its cached closed row rebuilds.
    pub(super) summary_gen: AtomicU64,
    /// Metadata hash other rows read: a change stales cached rows (`meta_save.rs`).
    pub(super) parent_print: AtomicU64,
    /// Clients attached right now (TUI, web, CLI streams).
    pub(super) attached: std::sync::atomic::AtomicUsize,
    /// Of those, the ones that do not show the chat (`hub/seen.rs`).
    pub(super) hidden: std::sync::atomic::AtomicUsize,
    /// Showing clients not attending (idle, unfocused; `_acpmux/view` `attending`):
    /// keep the chat shown, read state skips them.
    pub(super) idle: std::sync::atomic::AtomicUsize,
    /// Seq after last turn end; earlier leavers missed it (`Hub::left_off`).
    pub(super) turn_ended_seq: AtomicU64,
    /// Stderr tail, quoted if the agent dies mute ("Not logged in").
    pub(super) stderr_tail: StdMutex<std::collections::VecDeque<String>>,
    /// Quit-reason stderr line (`exit_reason::ExitLine`).
    pub(super) exit_line: StdMutex<super::exit_reason::ExitLine>,
    /// Stderr streams (`SessionStderr`): a multi-line control skips `stderr_tail`.
    /// Unpersisted: after a restart, its continuation reads as text.
    pub(super) stderr_stream: StdMutex<SessionStderr>,
    /// Pending prompt ids, bounded done outcomes; retries await the original.
    pub(super) prompts: StdMutex<std::collections::VecDeque<(String, PromptOutcome)>>,
    /// (prompt id, message id, sender) per recent acceptance, at most [`KEPT_MESSAGES`]: a duplicate
    /// send names the same message (`message_events.rs` `name_message`, `turns.rs`).
    pub(super) kept_messages: StdMutex<std::collections::VecDeque<(String, String, String)>>,
    /// First-run acceptance (queue place, turn, inbox receipt) per recent prompt id, at most
    /// `turns::KEPT_ACCEPTS`; resends reuse it (`turns.rs`), else an inbox redelivery got
    /// a turnless duplicate and timed out (2026-11-25).
    pub(super) accepted_prompts:
        StdMutex<std::collections::VecDeque<(String, usize, serde_json::Value)>>,
    /// Pending acceptances evicted from the ring, so a burst loses no live receipt;
    /// dropped once settled (`turns.rs`).
    pub(super) pending_acceptances:
        StdMutex<std::collections::HashMap<String, (usize, serde_json::Value)>>,
    /// Bumped as a first run is accepted, for a resend waiting on it.
    pub(super) accepted_seq: tokio::sync::watch::Sender<u64>,
    /// Failed appends; a host entry acks only once stored.
    pub(super) append_errors: AtomicU64,
    /// Seq of last non-messaging tool call or file write (`agent_pairs.rs`); 0: none.
    pub(super) last_progress: AtomicU64,
    /// Model-at-work signs heard (`tap.rs` `from_the_model`); a turn with none is silent
    /// (`silent_turn.rs`).
    pub(super) heard: AtomicU64,
    /// `heard` at prompt write; while equal (unanswered) codex-acp takes a steer as a
    /// cancelling prompt (`inbox_admit.rs`).
    pub(super) prompt_heard: AtomicU64,
    /// A stop-condition chat's open goal left idle (`goal_watch.rs`).
    pub(super) goal_watch: StdMutex<super::goal_watch::GoalWatch>,
    /// `Hub::clock_now` ns of the turn's last model sign or prompt send; adopted turns' may be
    /// negative. Silent `stalledTurnEndMs` after: ends.
    pub(super) heard_at: std::sync::atomic::AtomicI64,
    /// Held stalled turn's recheck time, 0 none (`stalled_turn.rs`).
    pub(super) stalled_recheck: AtomicU64,
    /// Open tool calls; quiet in one stalls later (`stalled_turn.rs`).
    pub(super) open_tools: StdMutex<std::collections::HashSet<String>>,
    /// Tool calls with no logged end (`hub/tap.rs`): a replayed end stays
    /// (`unread_records.rs`, `restart_resume.rs`); unlike [`Self::open_tools`], kept across agents.
    pub(super) unclosed_tools: StdMutex<std::collections::HashSet<String>>,
    /// Recent tool attempts, to spot repeat failures.
    pub(super) loop_detector: OnFirstUse<StdMutex<super::loop_detector::LoopDetector>>,
    /// Turn's finished commands, bounded, for checking reply claims.
    pub(super) claim_runs: StdMutex<super::claim_check::ClaimRuns>,
    /// Turn's prefetched files, reads since.
    pub(super) prefetch: StdMutex<Option<super::prefetch::PrefetchTurn>>,
    /// Sandbox-refused commands, bounded; a success clears (`harness_sandbox.rs`).
    pub(super) harness_sandbox_calls: StdMutex<std::collections::VecDeque<String>>,
    /// Turn with its prompt written (stall count runs); unsent ones never stall.
    pub(super) stalled_counted: StdMutex<Option<String>>,
    /// Bumps on model signs and new/held counts; stale stalled ends abort.
    pub(super) stalled_gen: AtomicU64,
    /// Turn with a forced retry end (`turn_retry.rs`); later retries add none.
    pub(super) sign_in_refused_turn: StdMutex<Option<String>>,
    /// Prompt until Claude Code starts it.
    pub(super) queued_prompt: StdMutex<super::queued_turn::QueuedPrompt>,
    /// Unix ms last model sign, 0 none; quiet since, no tool open: stalled (`views.rs`).
    pub(super) last_model_at: AtomicU64,
    /// `turn_silent` turn, model unheard since.
    pub(super) silent_turn: StdMutex<Option<String>>,
    /// Cap timer; next turn aborts it.
    pub(super) turn_cap_timer: StdMutex<Option<tokio::task::AbortHandle>>,
    /// Tool call left in flight at last turn end (RFD 0179 idea 18), for `exit_record.rs`.
    pub(super) last_wchan: StdMutex<Option<crate::protocol::session::Wchan>>,
    /// Agents' messages, threaded (`inbox.rs`); read via [`Session::inbox`], restored lazily
    /// (`restore_point.rs`).
    pub(super) inbox_state: OnFirstUse<StdMutex<super::inbox::Inbox>>,
    /// Inbox restored from the log.
    pub(super) inbox_loaded: AtomicBool,
    /// Held while the inbox is restored, so it is read once.
    pub(super) inbox_load: StdMutex<()>,
    /// Hub that restores the inbox, once it has a self-weak; else the log load does.
    pub(super) hub_ref: std::sync::OnceLock<std::sync::Weak<Hub>>,
    /// Last record/attach time; idle exit counts from it (`idle.rs`).
    pub(super) last_active: AtomicU64,
    /// Last failed idle eviction time, 0 none; retried an idle period later (`evict.rs`).
    pub(super) evict_tried_at: AtomicU64,
    /// Hibernation time (`idle.rs`), 0 none; the next start is a logged wake (cause, time).
    pub(super) hibernated_at: AtomicU64,
    /// Turn gaps `adaptive-v1` sets idle from.
    pub(super) idle_rhythm: StdMutex<super::residency::Rhythm>,
    /// Next wake's cause (`idle.rs`): `typing`, `prompt` or a request.
    pub(super) wake_cause: StdMutex<Option<&'static str>>,
    /// Next start's audience (`host_level.rs` `for_a_person`): 0 unknown (creator decides),
    /// 1 person, 2 none: no Claude Code next-prompt suggestions.
    pub(super) start_for: std::sync::atomic::AtomicU8,
    /// Start refused as the harness can't keep the policy; latched till inputs change.
    pub(super) policy_refusal: super::policy_mode::RefusalLatch,
    /// Repeat start-up exit errors fail starts for a doubling, bounded window.
    pub(super) launch_backoff: super::launch_backoff::LaunchBackoff,
    /// Agent's open requests (file read, terminal, permission) block idle exit.
    pub(super) agent_requests: std::sync::atomic::AtomicUsize,
    /// Web control ended: the mode left the asking table (`web_control.rs`).
    pub(super) web_control_ended: AtomicBool,
    /// The remote floor's per-session marks (`remote_floor.rs`).
    pub(super) floor: remote_floor::FloorState,
    /// The subagents the agent reported, for attributing their updates.
    pub(super) subagents: OnFirstUse<StdMutex<crate::subagents::SubagentTree>>,
    /// `session/fork` calls: their updates aren't ours.
    pub(super) fork_replay: super::fork_replay::ForkReplay,
    /// Held others' messages, oldest first, in memory only.
    pub(super) held_messages: StdMutex<std::collections::VecDeque<Value>>,
    /// Claude Code in a turn (`system/init` to `result`), even a self-started one `turn`
    /// omits (`subagent_retry.rs`).
    pub(super) harness_turn: AtomicBool,
    /// No token or tool result yet in the person's turn; attended, it keeps the CPU.
    pub(super) awaiting_reply: AtomicBool,
    /// `system/init` sections logged whole.
    pub(super) logged_init: StdMutex<crate::claude_stdio::LoggedInit>,
    /// The state update sections its log last kept (`update_repeats.rs`).
    pub(super) update_repeats: StdMutex<super::update_repeats::UpdateRepeats>,
    /// Turns the person didn't start.
    pub(super) background_turns: OnFirstUse<StdMutex<super::background_turn::BackgroundTurns>>,
    /// The commands its harness runs in the background (`processes.rs`).
    pub(super) processes: OnFirstUse<StdMutex<processes::ProcessTable>>,
    /// Running `gh pr create` calls and URLs printed so far.
    pub(super) pr_creates: StdMutex<super::pull_requests::Creates>,
    /// Running `gh pr merge`/`close` calls, what each settles.
    pub(super) pr_closes:
        StdMutex<std::collections::HashMap<String, super::pull_requests::Closing>>,
    /// Files its tool calls just edited, for the who-else notice (`touched.rs`).
    pub(super) touch_queue: StdMutex<Vec<(String, String)>>,
    /// The sessions it was told share its files, once each (`touched.rs`).
    pub(super) overlaps_told: StdMutex<std::collections::HashSet<String>>,
    /// Live `start_session` calls' inputs.
    pub(super) start_calls: StdMutex<std::collections::HashMap<String, Value>>,
    /// The places typing into it, and who sent its prompts (`composers.rs`).
    pub(super) composers: StdMutex<super::composers::Composers>,
}

/// A chat's inbound channel ([`Session::inbound`]).
pub(super) struct InboundChannel {
    pub(super) tx: mpsc::Sender<Inbound>,
    pub(super) rx: Mutex<Option<mpsc::Receiver<Inbound>>>,
}

/// How many items a chat's inbound channel holds before its producers wait.
const INBOUND_CAPACITY: usize = 1024;

/// Running-turn state made at first use; an idle chat holds one pointer: at 1,000 chats
/// `Session`'s inline size was most of `make_session`'s heap (goals/infinite-items-flat).
pub(super) struct OnFirstUse<T>(std::sync::OnceLock<Box<T>>);

impl<T> Default for OnFirstUse<T> {
    fn default() -> Self {
        Self(std::sync::OnceLock::new())
    }
}

impl<T: Default> std::ops::Deref for OnFirstUse<T> {
    type Target = T;
    fn deref(&self) -> &T {
        self.0.get_or_init(|| Box::new(T::default()))
    }
}

thread_local! {
    /// Chats restoring here, by address.
    static RESTORING: std::cell::RefCell<Vec<usize>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// Inside `session`'s own inbox restore: a nested `Session::inbox` self-deadlocked on
/// `inbox_load`, wedging start (cmux#64241, `archive_aged_inbox`). Leo, 2026-11-28:
/// "anyways it mostly just doesnt load". Such a read takes the partial inbox; debug builds fail it.
fn restoring_here(session: &Session) -> bool {
    let key = session as *const Session as usize;
    let here = RESTORING.with(|r| r.borrow().contains(&key));
    if here {
        tracing::error!(session = %session.id, "the inbox was read from inside its own restore");
        debug_assert!(
            false,
            "Session::inbox re-entered from its own restore_inbox ({})",
            session.id
        );
    }
    here
}

/// Guard for [`restoring_here`].
struct RestoringHere(usize);

impl RestoringHere {
    fn enter(session: &Session) -> Self {
        let key = session as *const Session as usize;
        RESTORING.with(|r| r.borrow_mut().push(key));
        Self(key)
    }
}

impl Drop for RestoringHere {
    fn drop(&mut self) {
        RESTORING.with(|r| {
            let mut r = r.borrow_mut();
            if let Some(at) = r.iter().rposition(|k| *k == self.0) {
                r.remove(at);
            }
        });
    }
}

impl Session {
    /// Agent tree root pid (`_acpmux/session_resources`): host's or own child's. `Some(None)`:
    /// none runs; `None`: slot held past `wait`.
    pub(crate) async fn agent_root_pid(&self, wait: std::time::Duration) -> Option<Option<u32>> {
        let slot = tokio::time::timeout(wait, self.child.lock()).await.ok()?;
        let child = (*slot).clone();
        drop(slot);
        Some(child.and_then(|c| c.host_record().map(|r| r.host_pid).or(c.pid)))
    }

    /// The chat's inbound channel, made now when this is its first use.
    pub(super) fn inbound_channel(&self) -> &InboundChannel {
        self.inbound.get_or_init(|| {
            let (tx, rx) = mpsc::channel(INBOUND_CAPACITY);
            InboundChannel { tx, rx: Mutex::new(Some(rx)) }
        })
    }

    /// The chat's own sender ([`Session::inbound_channel`]).
    pub(super) fn inbound_tx(&self) -> &mpsc::Sender<Inbound> {
        &self.inbound_channel().tx
    }

    /// The receiver, while no inbound loop holds it ([`Session::inbound_channel`]).
    pub(super) fn inbound_rx(&self) -> &Mutex<Option<mpsc::Receiver<Inbound>>> {
        &self.inbound_channel().rx
    }

    /// The inbox, restored here once if the log is read but the inbox isn't yet (`log_load.rs`
    /// warms it too). Unread logs leave only newer messages: `turn_coming` never reads logs.
    pub(super) fn inbox(&self) -> std::sync::MutexGuard<'_, super::inbox::Inbox> {
        if !self.inbox_loaded.load(Ordering::Acquire)
            && self.log_loaded.load(Ordering::SeqCst)
            && !restoring_here(self)
        {
            let _loading = self.inbox_load.lock().unwrap_or_else(|e| e.into_inner());
            if !self.inbox_loaded.load(Ordering::Acquire) {
                // No hub to read it with: its log load restored it (`Hub::load_session_log`).
                if let Some(hub) = self.hub_ref.get().and_then(std::sync::Weak::upgrade) {
                    let _restoring = RestoringHere::enter(self);
                    hub.restore_inbox(self);
                    self.inbox_loaded.store(true, Ordering::Release);
                }
            }
        }
        self.inbox_state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The fencing epoch currently held by this session owner.
    pub(crate) fn ownership_epoch(&self) -> u64 {
        self.ownership_epoch.load(Ordering::SeqCst)
    }

    pub(super) fn ownership_epoch_is_valid(&self) -> bool {
        self.ownership_epoch_valid.load(Ordering::SeqCst)
    }

    pub(super) fn invalidate_ownership_epoch(&self) {
        self.ownership_epoch_valid.store(false, Ordering::SeqCst);
    }

    /// Move ownership to a new incarnation; 0 is legacy, each move (retries too) grows it.
    pub(super) fn bump_ownership_epoch(&self) -> u64 {
        self.ownership_epoch.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// Restore a logged epoch, never backwards.
    pub(super) fn restore_ownership_epoch(&self, epoch: u64) {
        self.ownership_epoch.fetch_max(epoch, Ordering::SeqCst);
    }
    /// The person wrote here: the next start waits on its harness, and a policy-refused start retries.
    pub(crate) fn person_wrote(&self) {
        self.person.store(true, Ordering::SeqCst);
        self.policy_refusal.clear();
        self.launch_backoff.clear();
    }

    /// Untagged compaction lines (no turn id) stay out of the log until the session is replaced.
    pub(super) fn fence_compaction_metadata(&self) {
        self.compaction_metadata_fenced.store(true, Ordering::SeqCst);
    }

    /// Terminal compaction metadata is untagged; message-derived usage stays valid.
    pub(super) fn fences_compaction_update(&self, update: &Value) -> bool {
        if !self.compaction_metadata_fenced.load(Ordering::SeqCst) {
            return false;
        }
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("compaction") => update.get("state").and_then(Value::as_str) != Some("running"),
            Some("compaction_summary") => true,
            Some("usage_update") => {
                update.pointer("/_meta/acpmux/compactionDerived") == Some(&Value::Bool(true))
            }
            _ => false,
        }
    }

    /// Ends `agent`'s replay hold.
    pub(super) fn end_replay(&self, agent: u64) {
        self.replaying.lock().unwrap_or_else(|e| e.into_inner()).retain(|g| *g != agent);
    }

    /// Sets `input_since`, the lane's wait-on-person start (cx-v9k2f).
    pub(super) fn mark_waiting(&self, waiting: bool) {
        self.input_since.store(if waiting { now_ms() } else { 0 }, Ordering::SeqCst);
    }

    pub fn meta(&self) -> SessionMeta {
        self.meta.lock().unwrap().clone()
    }
    /// Its metadata as it is now, shared instead of copied (`meta_cell.rs`): what a row reads.
    pub(crate) fn meta_shared(&self) -> Arc<SessionMeta> {
        self.meta.shared()
    }
    /// Edits the metadata in place, as a test outside the crate sets up a saved state (an
    /// integration test sees no `pub(super)` field). No row change is told.
    #[doc(hidden)]
    pub fn edit_meta_for_test(&self, edit: impl FnOnce(&mut SessionMeta)) {
        edit(&mut self.meta.lock().unwrap_or_else(|e| e.into_inner()));
    }
    /// Sets a capacity fallback (`hub/auto_resume/capacity_failover.rs`) for outside tests.
    #[doc(hidden)]
    pub fn leave_on_capacity_fallback_for_tests(&self, fallback: crate::store::CapacityFallback) {
        self.meta.lock().unwrap_or_else(|e| e.into_inner()).capacity_fallback = Some(fallback);
    }
    /// No copy; `read` must take no other lock nor reenter the session.
    pub(crate) fn read_meta<T>(&self, read: impl FnOnce(&SessionMeta) -> T) -> T {
        read(&self.meta.lock().unwrap_or_else(|e| e.into_inner()))
    }
    pub fn turn(&self) -> Option<TurnInfo> {
        self.turn.lock().unwrap().clone()
    }
    /// Keeps [`Session::last_wchan`].
    pub(super) fn clear_turn(&self) {
        let ended = self.turn.lock().unwrap().take();
        if let Some(t) = ended {
            *self.last_wchan.lock().unwrap_or_else(|e| e.into_inner()) = t.doing.wchan_row();
        }
    }
    /// What it sleeps on, or slept on when its last turn ended (idea 18's `wchan`).
    pub(super) fn death_wchan(&self) -> Option<crate::protocol::session::Wchan> {
        let live = self.turn.lock().unwrap().as_ref().and_then(|t| t.doing.wchan_row());
        live.or_else(|| self.last_wchan.lock().unwrap_or_else(|e| e.into_inner()).clone())
    }
    /// Whether a prompt holds the turn lock for its turn (`turn_claimed`).
    pub(super) fn turn_claimed(&self) -> bool {
        self.turn_claimed.load(Ordering::SeqCst)
    }
    pub fn queued(&self) -> u64 {
        self.queued.load(Ordering::SeqCst)
    }
    pub fn queue(&self) -> Vec<QueuedPrompt> {
        self.queue.lock().unwrap().clone()
    }
    pub async fn wait_queue_moved(&self) {
        self.queue_moved.notified().await;
    }

    /// Call once prep is authorized; `prepared` is the unbypassable generation lock.
    pub(crate) async fn prepare_turn(
        &self,
        prompt_id: &str,
        generation: u64,
        attempt_id: &str,
        connection_id: &str,
    ) -> anyhow::Result<(String, bool, bool, u64, String)> {
        anyhow::ensure!(
            !prompt_id.is_empty() && !attempt_id.is_empty() && !connection_id.is_empty(),
            "preparation identity is empty"
        );
        {
            let mut pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
            let current = self.cloud_generation.load(Ordering::SeqCst);
            anyhow::ensure!(generation >= current, "cloud generation is stale");
            if generation > current {
                // turn_lock may be held before `turn` is set; never replace a live harness.
                let _idle = self.turn_lock.try_lock().map_err(|_| {
                    anyhow::anyhow!("cannot replace generation during prompt handoff")
                })?;
                anyhow::ensure!(
                    self.turn().is_none() && !self.harness_turn.load(Ordering::SeqCst),
                    "cannot replace generation during active turn"
                );
                self.cloud_generation.store(generation, Ordering::SeqCst);
                pending.clear();
                self.prepared_done.lock().unwrap_or_else(|e| e.into_inner()).clear();
                self.queue_moved.notify_waiters();
            }
        }
        let mut wait = PreparationWait {
            session: self,
            prompt: prompt_id,
            generation,
            attempt: attempt_id,
            connection: connection_id,
            ready: false,
        };
        let mut registered = false;
        loop {
            let notified = self.queue_moved.notified();
            tokio::pin!(notified);
            // Register first so notify_waiters isn't lost.
            notified.as_mut().enable();
            let mut handoff_busy = false;
            {
                let mut pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
                anyhow::ensure!(
                    self.cloud_generation.load(Ordering::SeqCst) == generation,
                    "cloud generation changed while preparing turn"
                );
                if let Some(done) = self
                    .prepared_done
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .iter()
                    .find(|p| p.prompt_id == prompt_id)
                    .cloned()
                {
                    anyhow::ensure!(
                        done.generation == generation,
                        "accepted preparation generation mismatch"
                    );
                    wait.ready = true;
                    // Reauthorization has a fresh attempt; the accepted prompt is immutable.
                    return Ok((
                        done.turn_id,
                        done.queued,
                        true,
                        generation,
                        attempt_id.to_owned(),
                    ));
                }
                if registered {
                    anyhow::ensure!(
                        pending.iter().any(|p| p.prompt_id == prompt_id
                            && !p.abandoned
                            && p.generation == generation
                            && p.attempt_id == attempt_id
                            && p.connection_id == connection_id),
                        "preparation attempt was abandoned or replaced"
                    );
                } else {
                    // Deterministic turn ids; a retry rejoins the tail, not overtaking.
                    pending.retain(|p| !p.abandoned);
                    if let Some(existing) = pending.iter().find(|p| p.prompt_id == prompt_id) {
                        anyhow::ensure!(
                            existing.generation == generation
                                && existing.attempt_id == attempt_id
                                && existing.connection_id == connection_id,
                            "preparation is owned by another attempt"
                        );
                        registered = true;
                    }
                    if !registered {
                        let queued = self.turn().is_some()
                            || self.queued() != 0
                            || self.queue().iter().any(|q| !q.held)
                            || pending.iter().any(|p| !p.abandoned);
                        pending.push_back(PreparedTurn {
                            prompt_id: prompt_id.to_owned(),
                            turn_id: prompt_id.to_owned(),
                            queued,
                            abandoned: false,
                            attempt_id: attempt_id.to_owned(),
                            generation,
                            connection_id: connection_id.to_owned(),
                        });
                        registered = true;
                    }
                }
                if let Some(first) = pending.iter().find(|p| !p.abandoned)
                    && first.prompt_id == prompt_id
                    && self.turn().is_none()
                    && self.queue().iter().all(|q| q.held)
                    && self.queued() == 0
                {
                    match self.turn_lock.try_lock() {
                        Ok(_idle) => {
                            wait.ready = true;
                            return Ok((
                                first.turn_id.clone(),
                                first.queued,
                                false,
                                generation,
                                attempt_id.to_owned(),
                            ));
                        }
                        Err(_) => handoff_busy = true,
                    }
                }
            }
            if handoff_busy {
                // Notify may precede turn_lock's release; wake on the release too.
                tokio::select! {
                    _ = &mut notified => {},
                    _ = self.turn_lock.lock() => {},
                }
            } else {
                notified.await;
            }
        }
    }

    pub(super) fn prepared_turn_id(&self, prompt_id: &str) -> Option<String> {
        self.prepared
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|p| p.prompt_id == prompt_id && !p.abandoned)
            .map(|p| p.turn_id.clone())
    }

    /// Checks execute envelope's reservation; claim capability right before dispatch.
    pub(crate) fn validate_prepared(
        &self,
        prompt_id: &str,
        turn_id: &str,
        generation: u64,
        attempt_id: &str,
        connection_id: Option<&str>,
    ) -> anyhow::Result<()> {
        let pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
        anyhow::ensure!(
            self.cloud_generation.load(Ordering::SeqCst) == generation,
            "cloud generation is stale"
        );
        let done = self.prepared_done.lock().unwrap_or_else(|e| e.into_inner());
        anyhow::ensure!(
            pending.iter().chain(done.iter()).any(|p| !p.abandoned
                && p.prompt_id == prompt_id
                && p.turn_id == turn_id
                && p.generation == generation
                && p.attempt_id == attempt_id
                && connection_id.is_none_or(|connection| p.connection_id == connection)),
            "execution does not match prepared attempt"
        );
        Ok(())
    }

    pub(crate) fn abandon_prepared(
        &self,
        prompt_id: &str,
        generation: u64,
        attempt_id: &str,
        connection_id: &str,
    ) -> bool {
        let mut pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
        if self.cloud_generation.load(Ordering::SeqCst) != generation {
            return false;
        }
        let Some(item) = pending.iter_mut().find(|p| {
            p.prompt_id == prompt_id
                && !p.abandoned
                && p.generation == generation
                && p.attempt_id == attempt_id
                && p.connection_id == connection_id
        }) else {
            return false;
        };
        item.abandoned = true;
        self.queue_moved.notify_waiters();
        true
    }

    pub(crate) fn abandon_prepared_connection(&self, connection_id: &str) {
        let mut pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
        for item in pending.iter_mut().filter(|p| p.connection_id == connection_id) {
            item.abandoned = true;
        }
        self.queue_moved.notify_waiters();
    }

    pub(super) fn accept_prepared(&self, prompt_id: &str, turn_id: &str) {
        let mut pending = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
        let Some(pos) = pending.iter().position(|p| {
            p.prompt_id == prompt_id
                && !p.abandoned
                && p.turn_id == turn_id
                && p.generation == self.cloud_generation.load(Ordering::SeqCst)
        }) else {
            return;
        };
        let Some(item) = pending.remove(pos) else {
            return;
        };
        let mut done = self.prepared_done.lock().unwrap_or_else(|e| e.into_inner());
        done.push_back(item);
        while done.len() > 64 {
            done.pop_front();
        }
        self.queue_moved.notify_waiters();
    }
    pub fn moving(&self) -> Option<String> {
        self.moving.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
    /// A held prompt waits for Resume (`queue.rs`); a failed turn's hold re-queues, pausing
    /// nothing.
    pub fn queue_paused(&self) -> bool {
        let stop_held = self.stop_hold.load(Ordering::SeqCst) != 0;
        let queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        queue.iter().any(|q| q.held && q.waits_for_resume(stop_held))
    }
    pub fn pending_permissions(&self) -> Vec<(String, Value)> {
        self.permissions
            .lock()
            .unwrap()
            .pending
            .iter()
            .map(|(k, v)| (k.clone(), v.request.clone()))
            .collect()
    }
    /// An open sub-session below it waits on the person (`asks_below.rs`).
    pub(crate) fn waits_below(&self) -> bool {
        self.asks_below.lock().unwrap_or_else(|e| e.into_inner()).0 > 0
    }
    /// The summary's `pendingPermissions`, without the row.
    pub(crate) fn pending_permission_count(&self) -> usize {
        self.permissions.lock().unwrap_or_else(|e| e.into_inner()).pending.len()
    }
    pub(crate) fn has_pending_permissions(&self) -> bool {
        !self.permissions.lock().unwrap_or_else(|e| e.into_inner()).pending.is_empty()
    }
    pub(super) fn status(&self) -> SessionStatus {
        self.meta.lock().unwrap().status
    }
}
/// Cap on `Session::kept_messages`.
pub(super) const KEPT_MESSAGES: usize = 256;

/// Tags that have not expired, as a flat map.
pub fn live_tags(m: &SessionMeta) -> Value {
    let now = now_ms();
    let mut out = serde_json::Map::new();
    for (k, t) in &m.tags {
        if t.expires_at.map(|e| e > now).unwrap_or(true) {
            out.insert(k.clone(), Value::String(t.value.clone()));
        }
    }
    Value::Object(out)
}

/// [`short_text`] of `s`, masked first (`secret_scan`) so a cut secret leaves no head
/// (`TurnInfo::masked_preview`). Only the head plus `PREVIEW_SCAN_MARGIN` bytes scanned:
/// a shown secret ends inside. Whole 3.1 MB Chief compactor prompts were most of acpmux's
/// CPU on Leo's laptop (2026-11-15, 115 % with ~55 compactors a minute).
pub(crate) fn masked_preview(s: &str, max: usize) -> String {
    short_text(&crate::secret_scan::mask(preview_head(s, max)), max)
}

/// Bytes scanned past what a preview of `max` characters can show.
pub(crate) const PREVIEW_SCAN_MARGIN: usize = 64 * 1024;

/// `max` shown chars + `PREVIEW_SCAN_MARGIN` bytes of `s`; all if short or mostly space.
fn preview_head(s: &str, max: usize) -> &str {
    // 4 bytes a character at most, then the margin.
    let room = max.saturating_mul(4).saturating_add(PREVIEW_SCAN_MARGIN);
    if s.len() <= room.saturating_mul(2) {
        return s;
    }
    let mut end = room.saturating_mul(2);
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    let head = &s[..end];
    // Folded whitespace may fill the head, proving nothing: scan all.
    let shown: usize = head.split_whitespace().map(str::len).sum();
    if shown < room {
        return s;
    }
    head
}

/// Whitespace folded, cut to `max` chars (+"…"); reads only what it keeps.
pub(crate) fn short_text(s: &str, max: usize) -> String {
    let mut out = String::new();
    let mut count = 0usize;
    for (i, word) in s.split_whitespace().enumerate() {
        if i > 0 {
            if count == max {
                out.push('…');
                return out;
            }
            out.push(' ');
            count += 1;
        }
        for c in word.chars() {
            if count == max {
                out.push('…');
                return out;
            }
            out.push(c);
            count += 1;
        }
    }
    out
}

/// Text minus acpmux context (`prompt_context.rs`).
pub(crate) fn prompt_text(blocks: &[Value]) -> String {
    prompt_text_parts(blocks).0
}

/// `prompt_text` plus pasted blocks' (`_meta.cmux.pasted`) `{start, end}` in UTF-16
/// units (`text.slice`); one walk keeps them matched.
pub(crate) fn prompt_text_parts(blocks: &[Value]) -> (String, Vec<Value>) {
    let (mut text, mut units, mut pasted) = (String::new(), 0usize, Vec::new());
    let parts = blocks
        .iter()
        .filter(|b| !crate::prompt_context::is_context(b))
        .filter_map(|b| b.get("text").and_then(Value::as_str).map(|t| (b, t)));
    for (i, (block, part)) in parts.enumerate() {
        if i > 0 {
            text.push('\n');
            units += 1;
        }
        let start = units;
        text.push_str(part);
        units += part.encode_utf16().count();
        if block.pointer("/_meta/cmux/pasted").and_then(Value::as_bool) == Some(true) {
            let mut range = serde_json::Map::new();
            range.insert("start".into(), json!(start));
            range.insert("end".into(), json!(units));
            // Agent-looking paste is drawn as that agent's (`agent_text.rs`).
            let found = crate::agent_text::detect(part);
            if found.agent() {
                range.insert("agent".into(), agent_mark(&found));
            }
            pasted.push(Value::Object(range));
        }
    }
    (text, pasted)
}

/// `{from?, signals}` of a detection.
fn agent_mark(found: &crate::agent_text::Detected) -> Value {
    let mut mark = serde_json::Map::new();
    mark.insert("signals".into(), json!(found.signals));
    if let Some(from) = &found.from {
        mark.insert("from".into(), json!(from));
    }
    Value::Object(mark)
}

/// `agentText`: first typed (unmarked) block that reads as agent output, noted beside
/// the person's bubble.
fn typed_agent_text(blocks: &[Value]) -> Option<Value> {
    blocks
        .iter()
        .filter(|b| !crate::prompt_context::is_context(b))
        .filter(|b| b.pointer("/_meta/cmux/pasted").and_then(Value::as_bool) != Some(true))
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .map(crate::agent_text::detect)
        .find(crate::agent_text::Detected::agent)
        .map(|found| agent_mark(&found))
}

/// Adds `pasted` (`prompt_text_parts`) and `agentText` (`typed_agent_text`) to `msg`;
/// none if nothing pasted or its `text` isn't `prompt_text(blocks)`.
pub(crate) fn mark_pasted(msg: &mut Value, blocks: &[Value]) {
    let (text, pasted) = prompt_text_parts(blocks);
    if msg.get("text").and_then(Value::as_str) != Some(text.as_str()) {
        return;
    }
    if !pasted.is_empty() {
        msg["pasted"] = Value::Array(pasted);
    }
    // Only the person's prompt (`person_message` provenance counts). Skip an agent's
    // (agent-kind `_meta.provenance`, `fromAgent`) and daemon-made ones (unverified client,
    // task result, fan-in/inbox digest): they name their source.
    let provenance = msg.pointer("/_meta/provenance");
    let synthetic =
        provenance.and_then(|p| p.get("kind")).and_then(Value::as_str).is_some_and(|kind| {
            [
                crate::prompt_provenance::UNVERIFIED_KIND,
                "offer_result",
                super::digest::DIGEST_KIND,
                super::digest::inbox_digest::KIND,
            ]
            .contains(&kind)
        });
    let agents = synthetic || super::digest::agent_sender(provenance, None).is_some();
    if !agents
        && msg.get("fromAgent").is_none()
        && let Some(agent) = typed_agent_text(blocks)
    {
        msg["agentText"] = agent;
    }
}

/// What acpmux last set on a session (`Session::applied`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Applied {
    pub model: Option<String>,
    pub effort: Option<String>,
    /// Approval digests: resolved, spawned (`start_gate/preset_bind.rs`).
    pub preset_resolved: Option<String>,
    pub preset_spawned: Option<String>,
    /// OpenCode asks per tool (`opencode_ask.rs`); false after daemon restart
    /// (`policy_mode.rs`).
    pub opencode_asks: bool,
    /// `mode_set_by_cmux` of the last agent; see `restore_mode_mark`.
    pub replay_mark: Option<String>,
}

/// Newest first, each `updated_at` read once: it moves concurrently, and a shifting key
/// makes sort panic (Chief daemon, 2026-10-14). Ties keep id order.
pub(crate) fn newest_first(sessions: Vec<Arc<Session>>) -> Vec<Arc<Session>> {
    let mut keyed: Vec<_> = sessions
        .into_iter()
        .map(|s| {
            let at = s.meta.lock().unwrap_or_else(|e| e.into_inner()).updated_at;
            (at, s)
        })
        .collect();
    keyed.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.id.cmp(&b.1.id)));
    keyed.into_iter().map(|(_, s)| s).collect()
}

/// Output streams per agent generation and pipe (`Inbound::Stderr`), kept only inside a
/// string control, until its terminator, even after exit: a late line read fresh shows
/// payload. Never evicted (one per stalled control).
#[derive(Debug, Default)]
pub(crate) struct SessionStderr {
    open: std::collections::HashMap<(u64, crate::agent::StderrPipe), crate::stderr::StderrStream>,
}

impl SessionStderr {
    /// Cleans `line` in its source's stream.
    pub(crate) fn clean_line(
        &mut self,
        source: (u64, crate::agent::StderrPipe),
        line: &str,
    ) -> String {
        let mut stream = self.open.remove(&source).unwrap_or_default();
        let clean = stream.clean_line(line);
        if stream.is_open() {
            self.open.insert(source, stream);
        }
        clean
    }
}

/// Held `spawn_lock`; take/release each change the row
/// (`list_guard::Events::row_changed`) so a follow sees every start.
pub(super) struct SpawnLease<'a> {
    guard: Option<tokio::sync::MutexGuard<'a, ()>>,
    session: &'a Session,
    events: &'a super::list_guard::Events,
}

impl Drop for SpawnLease<'_> {
    fn drop(&mut self) {
        // Released first, then marked: a row built after the mark reads it free.
        drop(self.guard.take());
        self.events.row_changed(self.session);
    }
}

impl Hub {
    /// `session.spawn_lock`, held as a [`SpawnLease`].
    pub(super) async fn spawn_lease<'a>(&'a self, session: &'a Session) -> SpawnLease<'a> {
        let guard = session.spawn_lock.lock().await;
        self.events.row_changed(session);
        SpawnLease { guard: Some(guard), session, events: &self.events }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "session_preview_tests.rs"]
mod preview_tests;

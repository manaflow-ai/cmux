//! Installing stored and new sessions into the live table, catch-up, and the live session index.
//! Moved out of `hub/mod.rs` unchanged (only visibility kept equal: `pub(super)` there is `pub(crate)` here).

use super::*;
use crate::fast_mutex::FastMutex;

impl Hub {
    pub(crate) fn install_stored_session(
        &self,
        meta: SessionMeta,
        deferred: bool,
        hosted: bool,
        saved: bool,
    ) {
        if let Some(session) = self.install_stored(meta, deferred, hosted, saved) {
            // A session read from the store may be another row's parent: every closed row is
            // built again, and no cursor from before it is followed (`Events::changed`), which
            // costs one barrier, not a walk of every session per session read at start.
            self.events.changed(Some(&session));
        }
    }

    /// An evicted chat back in memory (`evict.rs`): as a start reads it, but its own row alone
    /// changes. It was in the list all along, so no other row reads it anew.
    pub(crate) fn install_stored_session_quiet(&self, meta: SessionMeta) {
        if let Some(session) = self.install_stored(meta, false, false, true) {
            self.events.row_changed(&session);
        }
    }

    pub(super) fn install_stored(
        &self,
        meta: SessionMeta,
        deferred: bool,
        hosted: bool,
        saved: bool,
    ) -> Option<Arc<Session>> {
        // An on-demand read may already have installed and updated this chat. Never replace it
        // with the snapshot the background list read earlier.
        let mut sessions = self.sessions.lock_or_recover();
        if sessions.contains_key(&meta.id) {
            return None;
        }
        let saved_meta = saved.then(|| meta.clone());
        let mut meta = meta;
        // An agent whose host still runs keeps its saved status until adoption reaches it:
        // it works on meanwhile, never shown idle (claude-sr2, 2026-10-26).
        let kept = deferred
            && hosted
            && matches!(
                meta.status,
                SessionStatus::Running | SessionStatus::Waiting | SessionStatus::Ready
            );
        if meta.status != SessionStatus::Closed && !kept {
            meta.status = SessionStatus::Idle;
        }
        // A kept Waiting loads working: the ask it waited on lives in its host, which asks it
        // again when adoption reaches it, and that ask sets it Waiting with what it asks
        // (`hosts.rs`, `Hub::set_waiting`). Until then nothing here is open to answer, and a
        // Waiting that says no reason is never shown (goal cloud-chat-waiting-always-explained).
        if kept && meta.status == SessionStatus::Waiting {
            meta.status = SessionStatus::Running;
        }
        // Every child's short name stays taken (`subsessions.rs`).
        if let Some(link) = &meta.subsession {
            self.subsessions.note_name(&link.started_by, &link.short_name);
        }
        // A live sub-session holds a slot of its parent (`subsessions.rs`). Idle-finished,
        // disconnected and closed children are retained in the store but do not use a slot.
        if let Some(link) = meta.subsession.as_ref() {
            self.subsessions.note_status(&link.started_by, &meta.id, meta.status);
        }
        let cut_off = fork_start::close_cut_off(&mut meta);
        let updated_at = meta.updated_at;
        let session = self.make_session(meta);
        if deferred {
            // Stored sessions installed during deferred startup stay subject to host readoption
            // (`log_load.rs` `wait_chat_adopted`); only newly created sessions bypass it.
            self.load_plan.lock().unwrap_or_else(|e| e.into_inner()).adopted.remove(&session.id);
        }
        if deferred
            && !hosted
            && updated_at > 0
            && let Some(after) = self.evicted.after()
            && crate::store::now_ms().saturating_sub(updated_at)
                >= u64::try_from(after.as_millis()).unwrap_or(u64::MAX)
        {
            // Already past the idle eviction window on disk: allow eviction as soon as
            // startup log recovery finishes instead of pinning every stored session for `after`.
            session.last_active.store(0, Ordering::SeqCst);
        }
        if let Some(meta) = saved_meta {
            session.meta_writer.note_saved(&meta, self.store.digest(&meta));
        }
        session.caught_up.store(false, Ordering::SeqCst);
        *session.transfer_authority.lock().unwrap_or_else(|e| e.into_inner()) = None;
        // Its log is read after the ready line (`log_load.rs`).
        *session.log_load.lock_or_recover() = false;
        session.log_loaded.store(false, Ordering::SeqCst);
        sessions.insert(session.id.clone(), session.clone());
        drop(sessions);
        // Closed for good: the next start finds it closed and says nothing again.
        if cut_off {
            self.save_meta(&session);
        }
        self.update_live_session_index(&session);
        Some(session)
    }

    /// Whether `wait_chat_adopted(id)` would return immediately without blocking.
    pub(crate) fn chat_adopted_now(&self, id: &str) -> bool {
        let plan = self.load_plan.lock().unwrap_or_else(|e| e.into_inner());
        plan.adopted.contains(id)
            || (!plan.adopting.contains(id) && (!plan.listed || *self.adoption_ready.borrow()))
    }

    /// Wait until every chat log is read, or their load failed (immediate outside a deferred
    /// daemon start). A request for one chat waits for its own log instead (`session_log`).
    pub(crate) async fn wait_logs(&self) {
        let mut rx = self.logs_ready.subscribe();
        let _ = rx.wait_for(|ready| *ready).await;
    }

    /// Meta is saved less often than events; after a hard stop the log can be
    /// ahead of it. Counts the tail past `lastSeq` once, so no sequence is
    /// handed out twice; only that tail is read.
    pub(crate) fn catch_up(&self, session: &Session) {
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_BEFORE_CATCH_UP_LOCK, "takes the append lock");
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
    }

    pub(super) fn catch_up_locked(&self, session: &Session, checked: bool) {
        let _ = self.catch_up_locked_until(session, checked, || false);
    }

    /// [`Self::catch_up_locked`] with a cooperative stop for a background log load. Shutdown
    /// persistence takes the same chat lock, so an interrupted scan must leave it promptly and
    /// must not continue rebuilding metadata after the store fence.
    pub(super) fn catch_up_locked_until(
        &self,
        session: &Session,
        checked: bool,
        mut should_stop: impl FnMut() -> bool,
    ) -> bool {
        // Once: every caller holds `append_lock`. Marked only once the tail is counted, since
        // `scan_events` reads the mark without that lock (review of #36022, finding 1).
        if session.caught_up.load(Ordering::SeqCst) {
            return true;
        }
        if should_stop() {
            return false;
        }
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_IN_CATCH_UP, "counts the tail");
        let after =
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).harness_failures.through_seq;
        let mut results = Vec::new();
        // Under the append lock; `turn_result` is indexed: an all-failure chat reads its copies.
        let restored = self.store.scan_back_read(
            checked,
            &session.id,
            after,
            u64::MAX,
            &|dir, kind| dir != b"mux" || kind != b"turn_result",
            &mut |record| {
                if should_stop() {
                    return false;
                }
                let success =
                    record.msg["status"] == "completed" && record.msg["stopReason"] != "cancelled";
                results.push(record);
                // A success settles everything before it; the bounded window settles the rest
                // (a streak older than it reads as starting at the window's oldest result).
                !success && results.len() < crate::session_liveness::RESTORE_RESULTS
            },
        );
        if should_stop() {
            return false;
        }
        let rebuilt = restored.is_ok() && !results.is_empty();
        if rebuilt {
            if should_stop() {
                return false;
            }
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            // A result past the saved metadata is one a kill lost the save of: its summary is the
            // chat's last turn before any request reads it (every chat request waits for this
            // read, `log_load.rs`), not only once the queue resume corrects it.
            if let Some(newest) = results.first() {
                Self::correct_last_turn(&mut meta, newest);
            }
            for record in results.into_iter().rev() {
                meta.harness_failures.observe(&record.msg, record.seq, record.at);
            }
        }
        let last_seq = session.meta.lock().unwrap().last_seq;
        if should_stop() {
            return false;
        }
        self.catch_up_harness_sandbox(session, last_seq);
        if should_stop() {
            return false;
        }
        let mut extra = 0;
        let mut last = last_seq;
        let scanned = self.store.scan(&session.id, last_seq, &mut |record| {
            if should_stop() {
                return false;
            }
            extra += 1;
            last = last.max(record.seq);
            true
        });
        if should_stop() {
            return false;
        }
        if scanned.is_ok() && extra > 0 {
            if should_stop() {
                return false;
            }
            // Where its own recovery at the log's end begins, read from the log: the saved one
            // is of before that tail (review of #37284 at 8b5f3063, F2). Unread, it names none,
            // and the owner compares by `lastSeq` alone.
            let recovered = self.recovery_tail(session, last).ok().flatten();
            let mut meta = session.meta.lock().unwrap();
            meta.recovered_after = recovered;
            meta.event_count += extra;
            meta.last_seq = last;
            // Whether the tail held a transcript record is not read here: say it may have.
            meta.transcript_seq = last;
            // The log ran ahead of the saved session (a hard stop): a newer command list may be
            // in that tail, so a client reads the log for it instead of trusting the saved one.
            meta.available_commands = None;
            session.seq.fetch_max(last, Ordering::SeqCst);
        }
        if should_stop() {
            return false;
        }
        // What an earlier run kept while a restore held the chat, and had not stored, is kept
        // again (review of #37284 at b7496c3f, F1). Until that list reads, the chat is not
        // caught up: the next append or read tries again, and its log is not read, so no queue
        // is rebuilt without the edits and removals it holds (review of #37284 at 23e76b07, F2).
        // Then the tool output bodies a killed run held back and wrote beside the log are stored,
        // before any record of this run and before its log is read (`store/deferred.rs`).
        if !self.take_back_kept(session) || !self.take_back_held(session) {
            if rebuilt && !should_stop() {
                self.save_meta(session);
            }
            return !should_stop();
        }
        if should_stop() {
            return false;
        }
        session.caught_up.store(true, Ordering::SeqCst);
        // Kept, so the next start scans only past what this one read.
        if rebuilt {
            self.save_meta(session);
        }
        true
    }

    /// Runs `work` for each session on up to 8 threads (sessions are independent).
    pub(crate) fn on_every_core(
        &self,
        sessions: &[Arc<Session>],
        work: impl Fn(&Arc<Session>) + Sync,
    ) {
        let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).clamp(1, 8);
        let next = std::sync::atomic::AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..workers.min(sessions.len()) {
                scope.spawn(|| {
                    while let Some(session) = sessions.get(next.fetch_add(1, Ordering::Relaxed)) {
                        work(session);
                    }
                });
            }
        });
    }

    pub(crate) fn make_session(&self, mut meta: SessionMeta) -> Arc<Session> {
        // A chat created after startup (new, forked, or imported) has no previous daemon host
        // to readopt; `install_stored` removes stored startup sessions from `adopted` before
        // publishing them.
        if !*self.adoption_ready.borrow() || !self.store_loaded() {
            self.chat_adopted(&meta.id);
        }
        // Hibernated before a restart: marked again; a turn, not an open, wakes it (`wake_for`).
        let hibernated_at = if meta.hibernated_ms != 0 { self.clock_now().max(1) } else { 0 };
        // Its gaps between turns, kept across the restart (`residency.rs` `Rhythm`).
        let idle_rhythm = self.restored_rhythm(&meta);
        // A chat of an agent that steers saved without `steering` (an older build) still steers once
        // adopted.
        meta.steering |= crate::claude_stdio::steers_by_info(meta.agent_info.as_deref())
            || super::steer_end::steers_unadvertised(meta.agent_info.as_deref());
        // Older builds saved the external adapter's flag as permission to send a second prompt.
        if super::steer_end::steer_wire(meta.agent_info.as_deref())
            == super::steer_end::SteerWire::Queue
        {
            meta.steering = false;
        }
        // A chat saved before synthetic full access existed (e.g. an older or hibernated
        // Antigravity session) still gets its synthetic Full access row on restore.
        let family = crate::web_modes::family_of(&meta);
        if let Some(modes) = meta.modes.as_mut() {
            permission_modes::augment_shared_standin_modes(&family, modes);
        }
        let steering = meta.steering;
        // Unstarted, an adopted chat goes by its saved `agentInfo`.
        let backgrounds_work = crate::claude_stdio::steers_by_info(meta.agent_info.as_deref());
        // A chat that moved away stays frozen after a restart: prompts, queue, drafts and
        // policy changes refuse as while it moved (`queue::moving_error`).
        let moving = match (&meta.moved_to, &meta.in_cloud) {
            (Some(_), _) => Some(transfer_out::MOVED_AWAY.to_owned()),
            // Nor does one that runs in Cloud (`in_cloud.rs`).
            (None, Some(_)) => Some(in_cloud::IN_CLOUD.to_owned()),
            (None, None) => None,
        };
        // Its creator may have its starts wait on its harness (`SessionMeta::wait_start`).
        let wait_start = meta.wait_start;
        let parent_print = views::parent_print_of(&meta);
        // A fork not started at a restart starts as the first daemon would.
        let (fork_from, rehydrate, rehydrate_note) = fork_start::restored(&meta);
        let id_shared = SharedSessionId::from(meta.id.as_str());
        let session = Arc::new(Session {
            id: meta.id.clone(),
            id_shared,
            seq: AtomicU64::new(meta.last_seq),
            book_hint: Arc::new(AtomicU64::new(meta.last_seq)),
            found_at_start: meta.last_seq,
            book_opened: Arc::default(),
            meta: meta.into(),
            child: Mutex::new(None),
            spawn_lock: Arc::new(Mutex::new(())),
            fork_lock: Mutex::new(()),
            close_lock: Mutex::new(()),
            harness_use: Arc::new(RwLock::new(())),
            idle_refusal_logged: AtomicU64::new(0),
            append_lock: Default::default(),
            time_breakdown: FastMutex::new(Default::default()),
            turn_clock: FastMutex::new(Default::default()),
            meta_writer: Default::default(),
            message_ids: FastMutex::new(None),
            prompt_index: FastMutex::new(None),
            log_deferral: FastMutex::new(Default::default()),
            reply_slot: Default::default(),
            history_fold: FastMutex::new(None),
            pending_synthetic_full_access: AtomicU64::new(0),
            loading: AtomicBool::new(false),
            replaying: FastMutex::new(Vec::new()),
            caught_up: AtomicBool::new(true),
            log_load: FastMutex::new(true),
            log_loaded: AtomicBool::new(true),
            log_skipped: AtomicBool::new(false),
            auto_resume_restored: AtomicBool::new(false),
            protected_hold: AtomicBool::new(false),
            auto_resume: Default::default(),
            rate_hold: Default::default(),
            rate_note: Default::default(),
            turn_lock: Mutex::new(()),
            releasing: AtomicBool::new(false),
            turn_claimed: AtomicBool::new(false),
            admit: FastMutex::new(()),
            prompt_admission: Arc::new(tokio::sync::Mutex::new(())),
            restoring: AtomicBool::new(false),
            restore_done: tokio::sync::Notify::new(),
            recovery_pending: AtomicBool::new(false),
            parked: FastMutex::new(None),
            unparked: FastMutex::new(std::collections::VecDeque::new()),
            unflushed: FastMutex::new(Vec::new()),
            kept_read: AtomicBool::new(false),
            held_read: AtomicBool::new(false),
            restore_token: AtomicU64::new(0),
            restore_lease: FastMutex::new(None),
            input_handoff: std::sync::Arc::new(Mutex::new(())),
            #[cfg(test)]
            sent_seam: Default::default(),
            turn: FastMutex::new(None),
            away: FastMutex::new(Default::default()),
            queued: AtomicU64::new(0),
            queue: FastMutex::new(Vec::new()),
            team_information: Default::default(),
            queue_moved: Notify::new(),
            moving: FastMutex::new(moving),
            given_up_move: Default::default(),
            ownership_epoch: AtomicU64::new(0),
            ownership_epoch_valid: AtomicBool::new(true),
            transfer_authority: FastMutex::new(Some((0, false))),
            restored: FastMutex::new(Vec::new()),
            inbox_digests: FastMutex::new(HashMap::new()),
            digest_bytes: AtomicU64::new(0),
            stream: Default::default(),
            permissions: Default::default(),
            permission_epoch: AtomicU64::new(0),
            input_since: AtomicU64::new(0),
            wait_reason: FastMutex::new(None),
            work_below_since: FastMutex::new(0),
            loop_timers: FastMutex::new(None),
            asks_below: FastMutex::new((0, 0)),
            held_messages: FastMutex::new(std::collections::VecDeque::new()),
            unread_after_work: AtomicBool::new(false),
            asks_in_flight: std::sync::atomic::AtomicUsize::new(0),
            asks_landed: Notify::new(),
            rehydrate: AtomicBool::new(rehydrate),
            resume_cut_ask: AtomicBool::new(false),
            resumed_cut: AtomicBool::new(false),
            rehydrate_note: FastMutex::new(rehydrate_note),
            claude_store: FastMutex::new(None),
            forum_retell: AtomicBool::new(false),
            forum_retold: FastMutex::default(),
            forum_telling: FastMutex::default(),
            launched_with_tools: std::sync::atomic::AtomicU8::new(0),
            codex_answer: FastMutex::default(),
            codex_answer_asked: FastMutex::default(),
            launch_env: FastMutex::new(None),
            credential: FastMutex::new(None),
            credential_set: Notify::new(),
            route_switch: AtomicBool::new(false),
            profile_respawn: AtomicBool::new(false),
            respawn_when_quiet: AtomicBool::new(false),
            respawn_required: AtomicBool::new(false),
            ending: FastMutex::new(None),
            detaching: AtomicBool::new(false),
            inbound: std::sync::OnceLock::new(),
            closed: tokio::sync::watch::channel(false).0,
            steering: AtomicBool::new(steering),
            backgrounds_work: AtomicBool::new(backgrounds_work),
            person: AtomicBool::new(false),
            wait_start: AtomicBool::new(wait_start),
            steer_now: Default::default(),
            steer_end: tokio::sync::watch::channel(None).0,
            fork_from: FastMutex::new(fork_from),
            agent_fork: FastMutex::new(None),
            applied: Default::default(),
            pending_start_effort: Default::default(),
            purged: Arc::new(AtomicBool::new(false)),
            replaced: AtomicBool::new(false),
            purging: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            stops: AtomicU64::new(0),
            cancels: AtomicU64::new(0),
            cancel_scopes: Default::default(),
            claim_runs: FastMutex::new(Default::default()),
            prefetch: FastMutex::new(None),
            start_retry_wake: Notify::new(),
            start_retry_waits: AtomicBool::new(false),
            start_retry_cancels: AtomicU64::new(start_retry::NO_RETRY),
            cancel_forced_turn: FastMutex::new(None),
            stalled_cut: FastMutex::new(None),
            unwritten_prompt: FastMutex::new(None),
            gathering: FastMutex::new(None),
            cold_batch: FastMutex::new(None),
            cold_batch_turn: AtomicBool::new(false),
            person_hold: FastMutex::new(None),
            cancel_forced_result_turn: FastMutex::new(None),
            stopping: FastMutex::new(None),
            cancel_delivered: FastMutex::new(None),
            stop_restart: FastMutex::new(None),
            stop_cause: FastMutex::new(None),
            last_text_yield: FastMutex::new(None),
            stopped_agent: AtomicU64::new(0),
            stop_respawn: AtomicU64::new(0),
            taps: AtomicU64::new(0),
            raw_line_tap: AtomicU64::new(0),
            muted_taps: AtomicU64::new(0),
            stop_hold: AtomicU64::new(0),
            turn_hold: AtomicU64::new(0),
            compacting: AtomicBool::new(false),
            compaction_metadata_fenced: AtomicBool::new(false),
            status_writes: AtomicU64::new(0),
            status_changes: AtomicU64::new(0),
            state_seq: AtomicU64::new(0),
            summary_gen: AtomicU64::new(0),
            parent_print: AtomicU64::new(parent_print),
            attached: std::sync::atomic::AtomicUsize::new(0),
            hidden: std::sync::atomic::AtomicUsize::new(0),
            idle: std::sync::atomic::AtomicUsize::new(0),
            turn_ended_seq: AtomicU64::new(0),
            stderr_tail: FastMutex::new(std::collections::VecDeque::new()),
            exit_line: FastMutex::new(Default::default()),
            stderr_stream: FastMutex::new(session::SessionStderr::default()),
            prompts: FastMutex::new(std::collections::VecDeque::new()),
            kept_messages: FastMutex::new(std::collections::VecDeque::new()),
            accepted_prompts: FastMutex::new(std::collections::VecDeque::new()),
            open_turns: FastMutex::new(Default::default()),
            pending_acceptances: FastMutex::new(std::collections::HashMap::new()),
            accepted_seq: tokio::sync::watch::channel(0).0,
            append_errors: 0.into(),
            last_progress: 0.into(),
            last_progress_at: 0.into(),
            heard: 0.into(),
            prompt_heard: 0.into(),
            goal_watch: FastMutex::new(Default::default()),
            heard_at: 0.into(),
            alive_logged_at: 0.into(),
            stalled_recheck: AtomicU64::new(0),
            open_tools: FastMutex::new(Default::default()),
            restoring_tools: FastMutex::new(None),
            unclosed_tools: FastMutex::new(Default::default()),
            interrupt_after: FastMutex::new(None),
            loaded_replay: FastMutex::new(None),
            terminal_ran: AtomicBool::new(false),
            loop_detector: Default::default(),
            harness_sandbox_calls: FastMutex::new(Default::default()),
            stalled_counted: FastMutex::new(None),
            stalled_gen: AtomicU64::new(0),
            sign_in_refused_turn: FastMutex::new(None),
            cut_cause: FastMutex::new(None),
            queued_prompt: FastMutex::new(Default::default()),
            last_model_at: AtomicU64::new(0),
            silent_turn: FastMutex::new(None),
            turn_cap_timer: FastMutex::new(None),
            last_wchan: FastMutex::new(None),
            inbox_state: Default::default(),
            inbox_loaded: AtomicBool::new(false),
            inbox_load: FastMutex::new(()),
            hub_ref: std::sync::OnceLock::new(),
            last_active: AtomicU64::new(self.clock_now().max(1)),
            evict_tried_at: AtomicU64::new(0),
            start_for: std::sync::atomic::AtomicU8::new(0),
            hibernated_at: AtomicU64::new(hibernated_at),
            idle_rhythm: FastMutex::new(idle_rhythm),
            wake_cause: FastMutex::new(None),
            policy_refusal: Default::default(),
            launch_backoff: Default::default(),
            agent_requests: std::sync::atomic::AtomicUsize::new(0),
            web_control_ended: AtomicBool::new(false),
            floor: Default::default(),
            subagents: Default::default(),
            fork_replay: Default::default(),
            harness_turn: AtomicBool::new(false),
            awaiting_reply: AtomicBool::new(false),
            logged_init: FastMutex::new(Default::default()),
            update_repeats: FastMutex::new(Default::default()),
            background_turns: Default::default(),
            processes: Default::default(),
            pr_creates: FastMutex::new(Default::default()),
            pr_closes: FastMutex::new(Default::default()),
            touch_queue: FastMutex::new(Default::default()),
            overlaps_told: FastMutex::new(Default::default()),
            start_calls: FastMutex::new(Default::default()),
            composers: FastMutex::new(Default::default()),
        });
        if let Some(hub) = self.hub_ref.get() {
            let _ = session.hub_ref.set(hub.clone());
        }
        // Found by its tags from now on (`permissions/display.rs`).
        self.child_tags.note(&session);
        // Its pull requests wait for a review verdict (`review_queue.rs`).
        self.note_session_prs(&session);
        self.restore_kept_credential(&session);
        session
    }

    /// Keep the hot-path index in step with a session's status. The complete session map is
    /// intentionally retained so an explicit history/restore lookup can still load a closed chat.
    pub(crate) fn update_live_session_index(&self, session: &Session) {
        let status = session.status();
        let wake_owner_return = status != SessionStatus::Closed
            && session.read_meta(|m| m.placed_by.is_some() && m.moved_to.is_none());
        let mut live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner());
        let mut agents = self.agent_session_ids.lock().unwrap_or_else(|e| e.into_inner());
        let became_live = if status == SessionStatus::Closed {
            live.remove(&session.id);
            false
        } else {
            live.insert(session.id.clone())
        };
        if matches!(status, SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting)
        {
            agents.insert(session.id.clone());
        } else {
            agents.remove(&session.id);
        }
        drop(agents);
        drop(live);
        if wake_owner_return {
            self.owner_return_wake.notify_one();
        }
        if became_live {
            self.live_session_wake.notify_waiters();
        }
    }

    /// Whether any non-closed session is resident in memory (matching [`Self::live_session_handles`]).
    pub(super) fn has_live_sessions(&self) -> bool {
        !self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).is_empty()
    }

    pub(crate) fn remove_live_session_index(&self, id: &str) {
        self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        self.agent_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // A purged session leaves the map; a replacement may take its id.
        self.chat_activity_cache.invalidate();
    }

    /// The sessions the daemon may need to summarize on a hot path. Closed records are looked up
    /// from `sessions` only by an explicit id/name request.
    pub(crate) fn indexed_live_sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.live_session_handles())
    }

    /// The sessions that are not closed, in no order and with no metadata read: the ones that
    /// may hold an agent or run a turn (a close ends both before its status). A timer that takes
    /// the first deadline of these reads them, not every closed record too.
    pub(crate) fn live_session_handles(&self) -> Vec<Arc<Session>> {
        // The ids are copied and that lock let go at the end of this statement, before `sessions`
        // is taken: never both at once, so no order against a purge (which holds `sessions`
        // while it updates the index) can deadlock.
        let ids: Vec<String> = self
            .live_session_ids
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect();
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        ids.into_iter().filter_map(|id| sessions.get(&id).cloned()).collect()
    }

    /// How many sessions the map holds, and how many of them are not closed, each read under
    /// its own lock (never both at once, as [`Hub::live_session_handles`]): not one snapshot.
    pub(crate) fn session_counts(&self) -> (usize, usize) {
        let live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).len();
        let all = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len();
        // An evicted chat counts as it did in memory: live unless closed (`evict.rs`).
        (all + self.evicted.len(), live + self.evicted.live_len())
    }

    // ------------------------------------------------------------ lookup

    pub fn sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.session_handles())
    }

    /// Every session, in no order and with no metadata read.
    pub(crate) fn session_handles(&self) -> Vec<Arc<Session>> {
        self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect()
    }

    /// Connect the optional v2 list tee. The v1 event path remains unchanged when no tee is
    /// installed, which is the default for an empty `acpmux.v2` setting.
    pub(crate) fn install_v2_tee(&self, tee: Arc<list_tee::TeeHandle>) {
        self.events.install_tee(tee);
    }

    /// The v2 list holds the hub machines' rows: `initialize` names
    /// [`list_tee::HUB_ROWS_FEATURE`] on every connection.
    pub(crate) fn v2_lists_hub_rows(&self) -> bool {
        self.events.tee_lists_hub_rows()
    }

    /// Every chat this daemon has, in memory or evicted (`evict.rs`). The map's lock is let go
    /// before the tier's is taken: held across it, every reader of the map (a send's resolve, a
    /// delivery's `session_get`) queued behind each resolve's scan of the tier, and a starved
    /// daemon answered no `send` for 20 s (a delivery probe, 2026-12-15).
    pub(crate) fn session_count(&self) -> usize {
        let resident = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len();
        resident + self.evicted.len()
    }
}

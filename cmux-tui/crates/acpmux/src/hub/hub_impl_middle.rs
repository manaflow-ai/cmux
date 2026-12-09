//! Middle `Hub` methods kept separate to stay within the source line budget.

use super::*;

impl Hub {
    pub(super) fn make_session(&self, mut meta: SessionMeta) -> Arc<Session> {
        // Hibernated before a restart: marked again; a turn, not an open, wakes it (`wake_for`).
        let hibernated_at = if meta.hibernated_ms != 0 { self.clock_now().max(1) } else { 0 };
        // Its gaps between turns, kept across the restart (`residency.rs` `Rhythm`).
        let idle_rhythm = self.restored_rhythm(&meta);
        // A Claude chat saved without `steering` (an older build) still steers once adopted.
        meta.steering |= crate::claude_stdio::steers_by_info(meta.agent_info.as_ref());
        // A chat saved before synthetic full access existed (e.g. an older or hibernated
        // Antigravity session) still gets its synthetic Full access row on restore.
        let family = crate::web_modes::family_of(&meta);
        if let Some(modes) = meta.modes.as_mut() {
            start_mode::augment_standin_modes(&family, modes);
        }
        let steering = meta.steering;
        // Unstarted, an adopted chat goes by its saved `agentInfo`.
        let backgrounds_work = crate::claude_stdio::steers_by_info(meta.agent_info.as_ref());
        // A chat that moved away stays frozen after a restart: prompts, queue, drafts and
        // policy changes refuse as while it moved (`queue::moving_error`).
        let moving = meta.moved_to.as_ref().map(|_| transfer_out::MOVED_AWAY.to_owned());
        // Its creator may have its starts wait on its harness (`SessionMeta::wait_start`).
        let wait_start = meta.wait_start;
        let parent_print = views::parent_print_of(&meta);
        // A fork not started at a restart starts as the first daemon would.
        let (fork_from, rehydrate, rehydrate_note) = fork_start::restored(&meta);
        let session = Arc::new(Session {
            id: meta.id.clone(),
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
            time_breakdown: StdMutex::new(Default::default()),
            turn_clock: StdMutex::new(Default::default()),
            meta_writer: Default::default(),
            message_ids: StdMutex::new(None),
            log_deferral: StdMutex::new(Default::default()),
            reply_slot: Default::default(),
            history_fold: StdMutex::new(None),
            pending_synthetic_full_access: AtomicU64::new(0),
            loading: AtomicBool::new(false),
            replaying: StdMutex::new(Vec::new()),
            caught_up: AtomicBool::new(true),
            log_load: StdMutex::new(true),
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
            admit: StdMutex::new(()),
            prompt_admission: Arc::new(tokio::sync::Mutex::new(())),
            restoring: AtomicBool::new(false),
            restore_done: tokio::sync::Notify::new(),
            recovery_pending: AtomicBool::new(false),
            parked: StdMutex::new(None),
            unparked: StdMutex::new(Vec::new()),
            unflushed: StdMutex::new(Vec::new()),
            kept_read: AtomicBool::new(false),
            held_read: AtomicBool::new(false),
            restore_token: AtomicU64::new(0),
            restore_lease: StdMutex::new(None),
            input_handoff: std::sync::Arc::new(Mutex::new(())),
            #[cfg(test)]
            sent_seam: Default::default(),
            turn: StdMutex::new(None),
            away: StdMutex::new(Default::default()),
            queued: AtomicU64::new(0),
            queue: StdMutex::new(Vec::new()),
            team_information: Default::default(),
            queue_moved: Notify::new(),
            moving: StdMutex::new(moving),
            ownership_epoch: AtomicU64::new(0),
            ownership_epoch_valid: AtomicBool::new(true),
            transfer_authority: StdMutex::new(Some((0, false))),
            restored: StdMutex::new(Vec::new()),
            inbox_digests: StdMutex::new(HashMap::new()),
            digest_bytes: AtomicU64::new(0),
            stream: Default::default(),
            permissions: Default::default(),
            permission_epoch: AtomicU64::new(0),
            input_since: AtomicU64::new(0),
            wait_reason: StdMutex::new(None),
            work_below_since: StdMutex::new(0),
            loop_timers: StdMutex::new(None),
            asks_below: StdMutex::new((0, 0)),
            held_messages: StdMutex::new(std::collections::VecDeque::new()),
            unread_after_work: AtomicBool::new(false),
            asks_in_flight: std::sync::atomic::AtomicUsize::new(0),
            asks_landed: Notify::new(),
            rehydrate: AtomicBool::new(rehydrate),
            resume_cut_ask: AtomicBool::new(false),
            resumed_cut: AtomicBool::new(false),
            rehydrate_note: StdMutex::new(rehydrate_note),
            forum_retell: AtomicBool::new(false),
            forum_retold: std::sync::Mutex::default(),
            forum_telling: std::sync::Mutex::default(),
            launched_with_tools: std::sync::atomic::AtomicU8::new(0),
            codex_answer: StdMutex::default(),
            codex_answer_asked: StdMutex::default(),
            launch_env: StdMutex::new(None),
            credential: StdMutex::new(None),
            credential_set: Notify::new(),
            route_switch: AtomicBool::new(false),
            profile_respawn: AtomicBool::new(false),
            respawn_when_quiet: AtomicBool::new(false),
            respawn_required: AtomicBool::new(false),
            ending: StdMutex::new(None),
            detaching: AtomicBool::new(false),
            inbound: std::sync::OnceLock::new(),
            closed: tokio::sync::watch::channel(false).0,
            steering: AtomicBool::new(steering),
            backgrounds_work: AtomicBool::new(backgrounds_work),
            person: AtomicBool::new(false),
            wait_start: AtomicBool::new(wait_start),
            steer_now: Default::default(),
            steer_end: tokio::sync::watch::channel(None).0,
            fork_from: StdMutex::new(fork_from),
            agent_fork: StdMutex::new(None),
            applied: Default::default(),
            pending_start_effort: Default::default(),
            purged: Arc::new(AtomicBool::new(false)),
            replaced: AtomicBool::new(false),
            purging: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            stops: AtomicU64::new(0),
            cancels: AtomicU64::new(0),
            claim_runs: StdMutex::new(Default::default()),
            prefetch: StdMutex::new(None),
            start_retry_wake: Notify::new(),
            start_retry_waits: AtomicBool::new(false),
            start_retry_cancels: AtomicU64::new(start_retry::NO_RETRY),
            cancel_forced_turn: StdMutex::new(None),
            unwritten_prompt: StdMutex::new(None),
            gathering: StdMutex::new(None),
            cold_batch: StdMutex::new(None),
            cold_batch_turn: AtomicBool::new(false),
            person_hold: StdMutex::new(None),
            cancel_forced_result_turn: StdMutex::new(None),
            stopping: StdMutex::new(None),
            stop_restart: StdMutex::new(None),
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
            stderr_tail: StdMutex::new(std::collections::VecDeque::new()),
            exit_line: StdMutex::new(Default::default()),
            stderr_stream: StdMutex::new(session::SessionStderr::default()),
            prompts: StdMutex::new(std::collections::VecDeque::new()),
            kept_messages: StdMutex::new(std::collections::VecDeque::new()),
            accepted_prompts: StdMutex::new(std::collections::VecDeque::new()),
            open_turns: StdMutex::new(Default::default()),
            pending_acceptances: StdMutex::new(std::collections::HashMap::new()),
            accepted_seq: tokio::sync::watch::channel(0).0,
            append_errors: 0.into(),
            last_progress: 0.into(),
            heard: 0.into(),
            prompt_heard: 0.into(),
            goal_watch: StdMutex::new(Default::default()),
            heard_at: 0.into(),
            alive_logged_at: 0.into(),
            stalled_recheck: AtomicU64::new(0),
            open_tools: StdMutex::new(Default::default()),
            unclosed_tools: StdMutex::new(Default::default()),
            loaded_replay: StdMutex::new(None),
            terminal_ran: AtomicBool::new(false),
            loop_detector: Default::default(),
            harness_sandbox_calls: StdMutex::new(Default::default()),
            stalled_counted: StdMutex::new(None),
            stalled_gen: AtomicU64::new(0),
            sign_in_refused_turn: StdMutex::new(None),
            queued_prompt: StdMutex::new(Default::default()),
            last_model_at: AtomicU64::new(0),
            silent_turn: StdMutex::new(None),
            turn_cap_timer: StdMutex::new(None),
            last_wchan: StdMutex::new(None),
            inbox_state: Default::default(),
            inbox_loaded: AtomicBool::new(false),
            inbox_load: StdMutex::new(()),
            hub_ref: std::sync::OnceLock::new(),
            last_active: AtomicU64::new(self.clock_now()),
            evict_tried_at: AtomicU64::new(0),
            start_for: std::sync::atomic::AtomicU8::new(0),
            hibernated_at: AtomicU64::new(hibernated_at),
            idle_rhythm: StdMutex::new(idle_rhythm),
            wake_cause: StdMutex::new(None),
            policy_refusal: Default::default(),
            launch_backoff: Default::default(),
            agent_requests: std::sync::atomic::AtomicUsize::new(0),
            web_control_ended: AtomicBool::new(false),
            floor: Default::default(),
            subagents: Default::default(),
            fork_replay: Default::default(),
            harness_turn: AtomicBool::new(false),
            awaiting_reply: AtomicBool::new(false),
            logged_init: StdMutex::new(Default::default()),
            update_repeats: StdMutex::new(Default::default()),
            background_turns: Default::default(),
            processes: Default::default(),
            pr_creates: StdMutex::new(Default::default()),
            pr_closes: StdMutex::new(Default::default()),
            touch_queue: StdMutex::new(Default::default()),
            overlaps_told: StdMutex::new(Default::default()),
            start_calls: StdMutex::new(Default::default()),
            composers: StdMutex::new(Default::default()),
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
    pub(super) fn update_live_session_index(&self, session: &Session) {
        let mut live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner());
        if session.status() == SessionStatus::Closed {
            live.remove(&session.id);
        } else {
            live.insert(session.id.clone());
        }
    }

    pub(super) fn remove_live_session_index(&self, id: &str) {
        self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // A purged session leaves the map; a replacement may take its id.
        self.chat_activity_cache.invalidate();
    }

    /// The sessions the daemon may need to summarize on a hot path. Closed records are looked up
    /// from `sessions` only by an explicit id/name request.
    pub(super) fn indexed_live_sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.live_session_handles())
    }

    /// The sessions that are not closed, in no order and with no metadata read: the ones that
    /// may hold an agent or run a turn (a close ends both before its status). A timer that takes
    /// the first deadline of these reads them, not every closed record too.
    pub(super) fn live_session_handles(&self) -> Vec<Arc<Session>> {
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
    pub(super) fn session_counts(&self) -> (usize, usize) {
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

    /// Every chat this daemon has, in memory or evicted (`evict.rs`).
    pub(crate) fn session_count(&self) -> usize {
        self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len() + self.evicted.len()
    }

    /// This daemon's own session `key` names: its id, its whole name, then a unique prefix of
    /// either. Only when none of those finds a session here and no peer lists one `key` names
    /// (by id, id prefix, whole name or `PEER/NAME`, `Hub::remote_strict_matches`), a bare key
    /// (no `/`) that is a sub-session's last name segment (`mac-ci-3` for `claude-sr2/mac-ci-3`,
    /// `session_name::ends_with_segments`) names it: so no key that found a session before
    /// short names, or was refused, finds another now. A short name only a peer's session has
    /// is the peer route's (`Hub::resolve_remote`); one several sessions share, here or on
    /// peers, is refused with their names. A miss is the plain `no session matches`
    /// (`Hub::unknown_session` adds the close names where a caller is told). A key with a `/`
    /// never matches by short name here: `HOST/NAME` stays a host's (`own_host.rs`).
    pub(super) fn resolve_here(&self, key: &str) -> Result<Arc<Session>, RpcError> {
        // The chats `key` may name that left memory come back first (`evict.rs`).
        self.rehydrate_named(key);
        let sessions = self.sessions.lock().unwrap();
        // A qualified id is authoritative for new routing. The old bare id,
        // name and prefix forms below remain compatible.
        if let Some((host, mux_id)) = SessionReceipt::split_qualified_id(key)
            && host == LOCAL_HOST_ID
            && let Some(s) = sessions.get(mux_id)
        {
            return Ok(s.clone());
        }
        if let Some(s) = sessions.get(key) {
            return Ok(s.clone());
        }
        // Names are read under each session's meta lock, never cloned: a
        // clone of every meta took ~45 ms with 2,500 sessions, on each Stop
        // (`acpmux session cancel NAME`) and every other call by name. One
        // pass sorts them into the tiers below.
        let bare = !key.contains('/');
        let (mut by_name, mut by_segment, mut by_prefix) = (Vec::new(), Vec::new(), Vec::new());
        for s in sessions.values() {
            let meta = s.meta.lock_or_recover();
            let alias = meta.tags.get("session.alias").map(|tag| tag.value.as_str());
            if meta.name == key || alias == Some(key) {
                by_name.push(s.clone());
            }
            if bare && crate::session_name::ends_with_segments(&meta.name, key) {
                by_segment.push((s.clone(), meta.status == SessionStatus::Closed));
            }
            if s.id.starts_with(key)
                || meta.name.starts_with(key)
                || alias.is_some_and(|alias| alias.starts_with(key))
            {
                by_prefix.push(s.clone());
            }
        }
        drop(sessions);
        if by_name.len() == 1 {
            return Ok(by_name.remove(0));
        }
        // A given name (`session_handle.rs`, "Mango") reaches its session as `key_route` tier 0
        // does, ahead of former names and prefixes (Leo, 2026-11-23: "the renaming paradigm
        // still hasn't hit yet").
        if by_name.is_empty()
            && let Some(found) = self.resolve_handle_here(key)
        {
            return found;
        }
        // No session has it as its name now: one that had it before a rename
        // (`former_names.rs`), ahead of short names and prefixes. A peer's session that has it
        // as its name now wins (`resolve_remote`).
        if by_name.is_empty()
            && let Some(found) = self.resolve_former_here(key)
            && self.remote_strict_matches(key) == 0
        {
            return found;
        }
        let named = |matched: &[Arc<Session>]| -> Vec<String> {
            matched
                .iter()
                .map(|s| {
                    format!("{} ({})", s.meta.lock().unwrap_or_else(|e| e.into_inner()).name, s.id)
                })
                .collect()
        };
        let tied = |mut names: Vec<String>| {
            names.sort();
            names.dedup();
            crate::session_name::ambiguous(key, &names)
        };
        // A short name here, only where the rules above find nothing here and no peer lists a
        // session `key` names: then this answers as it did before short names matched. The
        // peers' rows are read only with a local candidate in hand (a plain miss, as for every
        // request a peer's session serves, reads none), with this daemon's sessions unlocked.
        // A short name only a peer's session has is `resolve_remote`'s.
        if by_name.is_empty()
            && by_prefix.is_empty()
            && !by_segment.is_empty()
            && self.remote_strict_matches(key) == 0
        {
            // Closed ones count only when no live one, here or on a peer, has the short name
            // (`hub/key_route.rs`), so this agrees with the route the unix socket takes.
            let remote = self.remote_segment_names(key);
            let live = by_segment.iter().any(|(_, closed)| !closed)
                || remote.iter().any(|(_, closed)| !closed);
            let here: Vec<Arc<Session>> = by_segment
                .into_iter()
                .filter(|(_, closed)| !live || !closed)
                .map(|(s, _)| s)
                .collect();
            let there: Vec<String> =
                remote.into_iter().filter(|(_, closed)| !live || !closed).map(|(n, _)| n).collect();
            match (here.as_slice(), there.len()) {
                ([one], 0) => return Ok(one.clone()),
                // The one a peer has is `resolve_remote`'s.
                ([], 1) => return Err(crate::session_name::not_found(key, &[])),
                // Several, here or on peers: a tie, refused with every name.
                _ => {
                    let mut names = named(&here);
                    names.extend(there);
                    return Err(tied(names));
                }
            }
        }
        match by_prefix.len() {
            1 => Ok(by_prefix.remove(0)),
            0 => Err(crate::session_name::not_found(key, &[])),
            _ => Err(tied(named(&by_prefix))),
        }
    }

    /// This daemon's own sessions `key` names: [by id, name or a prefix of either; by short name
    /// and live; by short name and closed]. A peer's short name gives way to the first two, and
    /// to the third only when it is closed too (`Hub::resolve_remote`).
    pub(super) fn local_match_counts(&self, key: &str) -> [usize; 3] {
        self.rehydrate_named(key);
        let bare = !key.contains('/');
        let sessions = self.sessions.lock_or_recover();
        let mut counts = [0_usize; 3];
        for s in sessions.values() {
            let meta = s.meta.lock_or_recover();
            let alias = meta.tags.get("session.alias").map(|tag| tag.value.as_str());
            if s.id.starts_with(key)
                || meta.name.starts_with(key)
                || alias.is_some_and(|alias| alias.starts_with(key))
            {
                counts[0] = counts[0].saturating_add(1);
            } else if bare && crate::session_name::ends_with_segments(&meta.name, key) {
                let slot = if meta.status == SessionStatus::Closed { 2 } else { 1 };
                if let Some(count) = counts.get_mut(slot) {
                    *count = count.saturating_add(1);
                }
            }
        }
        counts
    }

    /// The one session here whose last name segment is the bare `key` (`HOST/SHORT` with this
    /// machine as `HOST`, `own_host.rs`): None when none is; refused when several are. Closed
    /// sessions count only when none is live, as in `key_route` and `resolve_here`.
    pub(super) fn resolve_short_here(&self, key: &str) -> Option<Result<Arc<Session>, RpcError>> {
        if key.contains('/') {
            return None;
        }
        self.rehydrate_named(key);
        let sessions = self.sessions.lock_or_recover();
        let (live, closed): (Vec<_>, Vec<_>) = sessions
            .values()
            .filter_map(|s| {
                let meta = s.meta.lock_or_recover();
                crate::session_name::ends_with_segments(&meta.name, key)
                    .then(|| (s.clone(), meta.name.clone(), meta.status == SessionStatus::Closed))
            })
            .partition(|(_, _, closed)| !closed);
        drop(sessions);
        let found = if live.is_empty() { closed } else { live };
        match found.as_slice() {
            [] => None,
            [(s, _, _)] => Some(Ok(s.clone())),
            many => Some(Err(crate::session_name::ambiguous(
                key,
                &many.iter().map(|(s, n, _)| format!("{n} ({})", s.id)).collect::<Vec<_>>(),
            ))),
        }
    }

    /// The refusal for a key no session here or on a peer names, with the names it nearly
    /// matched (`session_name::candidates`), so the caller can pick one instead of running
    /// `acpmux ls`. Reads every name: only where the refusal goes back to a caller.
    pub fn unknown_session(&self, key: &str) -> RpcError {
        let lower = key.to_ascii_lowercase();
        let mut names: Vec<String> = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .values()
            .filter_map(|s| {
                let name = s.meta.lock().unwrap_or_else(|e| e.into_inner()).name.clone();
                name.to_ascii_lowercase().contains(&lower).then_some(name)
            })
            .collect();
        names.extend(
            self.evicted.names().into_iter().filter(|n| n.to_ascii_lowercase().contains(&lower)),
        );
        names.extend(self.remote_names_containing(&lower));
        let close = crate::session_name::candidates(names.iter().map(String::as_str), key);
        crate::session_name::not_found(key, &close)
    }

    // ------------------------------------------------------------ logging

    pub(crate) fn append(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> EventRecord {
        self.append_with_host_seq(session, dir, kind, msg, None)
    }

    /// Persist one session-to-session message projection. The journal containing the copy is
    /// named by `session`; the payload keeps that id too so clients can route a replayed event.
    #[cfg(test)]
    pub(super) fn append_message_event(
        &self,
        session: &Session,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
    ) -> bool {
        self.append_message_event_scoped(session, sender, text, message_id, at, None, None)
    }

    /// `target_scope` names the receiving chat of a sender's copy, and `target_peer` the peer
    /// that holds it: a peer's chat may keep the raw id of one here (an export and import keeps
    /// ids), and a message to each is its own copy.
    #[allow(clippy::too_many_arguments)] // One copy's fields, each its own value.
    pub(super) fn append_message_event_scoped(
        &self,
        session: &Session,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
        target_scope: Option<&str>,
        target_peer: Option<&str>,
    ) -> bool {
        #[cfg(test)]
        if self
            .message_projection_failures
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&session.id)
        {
            return false;
        }
        let mut msg = json!({
            "sessionId": session.id.clone(),
            "sender": sender,
            "text": text,
            "at": at,
            "messageId": message_id,
        });
        if let Some(target) = target_scope {
            msg.set("_acpmuxTarget", json!(target));
            if let Some(peer) = target_peer {
                msg.set("_acpmuxTargetPeer", json!(peer));
            }
        }
        tool_paths::add_canonical_paths(session, "_acpmux/message", &mut msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        // A forwarded delivery can be accepted more than once while a caller retries
        // the same id.  Keep one projection per delivery id in the durable journal,
        // including after a daemon restart. Load the id index once, not once per
        // message or recovered record. The append lock serializes check and append.
        let mut index = session.message_ids.lock().unwrap_or_else(|e| e.into_inner());
        if index.is_none() {
            let mut ids = std::collections::HashSet::new();
            if let Err(error) =
                self.store.scan_kinds(&session.id, &["_acpmux/message"], &mut |record| {
                    if let Some(id) = record.msg.get("messageId").and_then(Value::as_str) {
                        let target = record.msg.get("_acpmuxTarget").and_then(Value::as_str);
                        let peer = record.msg.get("_acpmuxTargetPeer").and_then(Value::as_str);
                        ids.insert(message_key(id, target, peer));
                    }
                    true
                })
            {
                tracing::warn!(session = %session.id, %error, "cannot read message projection ids");
                return false;
            }
            *index = Some(ids);
        }
        let Some(ids) = index.as_mut() else { return false };
        let key = message_key(&message_id, target_scope, target_peer);
        if ids.contains(&key) {
            return true;
        }
        // The payload retains the acceptance time; the journal records when this
        // copy was appended, so recovering an old message cannot regress activity.
        // Published only once stored: a failed copy is repaired later (`message_events.rs`),
        // and that repair's copy is the one clients and peers hear.
        if self.append_at_locked(session, "mux", "_acpmux/message", msg, None, None, true, true).1 {
            ids.insert(key);
            true
        } else {
            false
        }
    }

    /// Record the sender-side copy when a prompt is accepted by peer `target_peer`'s chat
    /// `target_session`.
    #[allow(clippy::too_many_arguments)] // One copy's fields, each its own value.
    pub(super) fn append_sender_message_event(
        &self,
        sender_session: &str,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
        target_peer: &str,
        target_session: &str,
    ) -> bool {
        if let Ok(session) = self.resolve(sender_session)
            && session.id == sender_session
        {
            self.append_message_event_scoped(
                &session,
                sender,
                text,
                message_id,
                at,
                Some(target_session),
                Some(target_peer),
            )
        } else {
            false
        }
    }

    pub(crate) fn append_stored(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> bool {
        self.append_logged(session, dir, kind, msg, None).1
    }

    /// Append one record; `host_seq` names the agent host entry it logs.
    pub(super) fn append_with_host_seq(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
    ) -> EventRecord {
        self.append_logged(session, dir, kind, msg, host_seq).0
    }

    /// [`Hub::append_with_host_seq`], and whether THIS record is in the
    /// store (a purged session counts as stored: nothing is kept for it).
    /// The tap acknowledges a host entry on this result alone.
    pub(super) fn append_logged(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
    ) -> (EventRecord, bool) {
        self.append_at(session, dir, kind, msg, host_seq, None)
    }

    /// Persist a record without broadcasting it. Callers use this for a durable marker whose
    /// in-memory state is installed immediately afterward; the following state event is the
    /// first watcher-visible record.
    pub(super) fn append_quiet(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> EventRecord {
        let mut msg = msg;
        tool_paths::add_canonical_paths(session, kind, &mut msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        self.append_at_locked(session, dir, kind, msg, None, None, false, false).0
    }

    /// [`Hub::append_logged`] of a record that happened at `at` (Unix ms;
    /// None: now), as a fork's copy of its parent's turns did.
    pub(super) fn append_at(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
    ) -> (EventRecord, bool) {
        let mut msg = msg;
        // Off the append lock: it reads the disk.
        tool_paths::add_canonical_paths(session, kind, &mut msg);
        // A finished UI edit or shell call asks for a frame of the page (`turn_frames.rs`).
        turn_frames::record(&session.id, kind, &msg);
        // A check red twice in a row marks the turn for best-of-N (`best_of_n.rs`, RFD 0158 §3).
        best_of_n::record(&session.id, kind, &msg);
        // The turn's artifact card gathers its edits, tests and PRs (`turn_artifacts.rs`).
        turn_artifacts::record(&session.id, kind, &msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        self.append_at_locked(session, dir, kind, msg, host_seq, at, false, true)
    }

    /// [`Hub::append_at_locked`] of one record. A record the store refused is neither counted nor
    /// published, so no client or peer hears a copy the journal does not hold. `stored_only`: its
    /// caller appends it again when it is not stored (a restore parks it only otherwise,
    /// `restore_writer.rs`). `kept`: what the log stores for it.
    #[allow(clippy::too_many_arguments)]
    fn append_record_locked(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
        stored_only: bool,
        kept: log_deferral::Kept,
        notify: bool,
    ) -> (EventRecord, bool) {
        let msg = restore_writer::marked(msg);
        let (msg, kept) = match self.hold_restore_write(
            session,
            dir,
            kind,
            msg,
            host_seq,
            at,
            stored_only,
            kept,
            notify,
        ) {
            Ok(held) => return held,
            Err(back) => back,
        };
        self.write_record_locked(session, dir, kind, msg, host_seq, at, kept, notify)
    }

    /// [`Hub::append_record_locked`]'s write, once nothing holds the record back.
    #[allow(clippy::too_many_arguments)]
    fn write_record_locked(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
        kept: log_deferral::Kept,
        notify: bool,
    ) -> (EventRecord, bool) {
        let started = std::time::Instant::now();
        let seq = session.seq.fetch_add(1, Ordering::SeqCst) + 1;
        let at = at.unwrap_or_else(now_ms);
        // Record a harmless mux receipt instead of ambiguous completion metadata.
        // Hosted delivery must persist host_seq before acknowledging the entry; a
        // silent drop would lose its durable cursor and allow replay after reconnect.
        let fenced = dir == "in"
            && msg.pointer("/params/update").is_some_and(|u| session.fences_compaction_update(u));
        let record = if fenced {
            EventRecord {
                seq,
                at,
                dir: "mux".into(),
                kind: "compaction_metadata_fenced".into(),
                msg: json!({"sourceKind": kind}),
                host_seq,
            }
        } else {
            let record = EventRecord { seq, at, dir: dir.into(), kind: kind.into(), msg, host_seq };
            history_timing::stamp(session, record)
        };
        // The agent message runaway guard reads progress from here, not the store.
        if agent_pairs::progress_record(&record) {
            session.last_progress.store(seq, Ordering::SeqCst);
        }
        if session.purged.load(Ordering::SeqCst) {
            return (record, true);
        }
        // Bookkeeping never keeps the chat's agent awake (`idle.rs`): what its harness spent,
        // read after a turn (`usage_view.rs`), a restarted daemon taking its host back, and a
        // read mark (`seen.rs`), which a look writes whoever looked.
        if !idle::bookkeeping(&record.dir, &record.kind, &record.msg) {
            self.touch(session);
        }
        // A stub goes in without the record's recovery mark (`restore_writer.rs`).
        let stub = matches!(kept, log_deferral::Kept::Stub(_)) && !fenced;
        let appending = std::time::Instant::now();
        let appended = match kept {
            // A fenced record keeps its receipt.
            log_deferral::Kept::Stub(msg) if !fenced => self.store.append(
                &session.id,
                &EventRecord { msg, dir: record.dir.clone(), kind: record.kind.clone(), ..record },
            ),
            _ => self.store.append(&session.id, &record),
        };
        let store_time = appending.elapsed();
        let stored = match appended {
            Ok(()) => true,
            Err(e) => {
                session.append_errors.fetch_add(1, Ordering::SeqCst);
                tracing::warn!(session = %session.id, "append failed: {e}");
                false
            }
        };
        if stored {
            session.note_transfer_event(&record);
            let (save, backfill) = {
                let mut breakdown =
                    session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
                if breakdown.initialized {
                    breakdown.record(&record);
                    // Keep the saved copy within `SAVE_EVERY` records of the log, so a restart
                    // folds a few records and never the whole journal.
                    let due =
                        breakdown.last_seq() >= breakdown.saved_seq + time_breakdown::SAVE_EVERY;
                    let save = due.then(|| breakdown.save()).flatten();
                    if let Some((_, seq)) = &save {
                        breakdown.saved_seq = *seq;
                    }
                    (save, false)
                } else {
                    // A chat with no saved copy is folded once, here, never by an open.
                    (None, record.kind == "turn_result")
                }
            };
            if let Some((bytes, seq)) = save
                && let Some(dir) = self.store.session_path(&session.id)
            {
                self.write_time_breakdown(session, &dir.join(time_breakdown::FILE), &bytes, seq);
            }
            if backfill {
                self.start_time_breakdown_backfill(session);
            }
            // The review queue's index and the audit trail: O(1), never blocking on a write.
            self.observe_for_review(session, &record);
        }
        // A closed session's log is not held open: its last records (`status`,
        // then the agent's `stopped`) each close it again (`store.rs` Writers).
        if session.status() == SessionStatus::Closed {
            self.store.close_log(&session.id);
        }
        // A record the store refused (its journal's backlog full, a failed write) is neither
        // counted nor published: no viewer sees an event no log holds, which a later catch-up
        // from the log would contradict (rework stage 3, C3). It leaves a gap in the chat's
        // sequence, which every reader skips; a caller that must keep it appends it again.
        if !stored {
            return (record, false);
        }
        // The line is in the store: v2's book tee marks the chat, whatever `notify` says (a mark
        // and an atomic store, no I/O, never a wait; nothing with no tee installed).
        if let Some(tee) = self.book_tee.get() {
            #[cfg(test)]
            let started = std::time::Instant::now();
            tee.mark(session, seq);
            #[cfg(test)]
            book_tee::note_hook(started.elapsed());
        }
        {
            let mut m = session.meta.lock().unwrap();
            m.last_seq = seq;
            m.event_count += 1;
            m.updated_at = record.at;
            if paging::is_transcript(&record) {
                m.transcript_seq = seq;
            }
            if record.dir == "mux" && record.kind == "turn_result" {
                m.harness_failures.observe(&record.msg, record.seq, record.at);
            }
            // Where the journal's own recovery at its end begins, as the list names it.
            if stub {
                m.recovered_after = None;
            } else {
                restore_writer::note_recovery(&mut m, &record);
            }
            if record.dir == "mux" {
                m.harness_sandbox.observe(&record.kind, &record.msg, record.at);
            }
        }
        // Its last replies: O(1), once a read seeded them (`reply_slot.rs`).
        reply_slot::observe(session, &record);
        // The cost ledger's index: O(1), no IO (its writer thread writes the file).
        self.ledger.observe(session, &record);
        // Its row's sequence numbers and date moved, sent or not: its cached closed row is stale.
        session.summary_gen.fetch_add(1, Ordering::SeqCst);
        if matches!(
            kind,
            "status"
                | "permission_request"
                | "permission_decision"
                | "permission_auto"
                | "permission_group"
                | "permission_chat_allowance"
                | "turn_started"
                | "turn_result"
                | "turn_end"
                | "turn_error"
                | "stopping"
                | "unstuck"
                | "loop_detected"
                | "loop_cleared"
                | harness_sandbox::RECORD_KIND
                | "harness_sandbox_recovered"
                | work_below::RECORD_KIND
                | asks_below::RECORD_KIND
                | "queued"
                | "dequeued"
                | "queue_removed"
                | "queue_order"
                | "queue_restored"
                | "queue_paused"
                | "queue_resumed"
                | "created"
                | "tags"
                | "rules"
                | profile_respawn::RECORD_KIND
        ) {
            session.state_seq.fetch_add(1, Ordering::SeqCst);
        }
        let closed = session.status() == SessionStatus::Closed;
        self.chat_activity_cache.note(&session.id, &record.kind, closed);
        if notify {
            let event = HubEvent {
                session_id: session.id.clone(),
                record: Arc::new(record.clone()),
                remote: None,
                update_line: Default::default(),
                event_params: Default::default(),
                row: Default::default(),
                list_seq: 0,
                peer_batch: false,
            };
            // A live chat's streamed text changes only its own row, which is never cached, so the
            // closed rows keep their bytes while agents stream. Read after the metadata update
            // above: a close that follows appends its own `status` record, which marks them stale.
            let _ = if list_guard::streamed_chunk(&record.dir, &record.kind)
                && session.status() != SessionStatus::Closed
            {
                self.events.send_live_stream(event)
            } else if list_guard::reaches_other_rows(&record.dir, &record.kind) {
                let sent = self.events.send(event);
                self.note_rows_reading(session);
                sent
            } else {
                // Any other record changes its own chat's row only: the other closed rows keep
                // their bytes (`list_guard::Events::send_row`).
                self.events.send_row(session, event)
            };
        }
        crate::gauges::record_writes().note(store_time, started.elapsed());
        (record, stored)
    }
}

//! `Hub` method implementations kept separate from the type and module declarations.

use super::*;

impl Hub {
    pub fn run_id(&self) -> String {
        self.person.instance().to_owned()
    }

    pub fn new(config: Config, store: Box<dyn Store>) -> Arc<Self> {
        Self::new_with_mailbox(config, store, Mailbox::memory())
    }

    /// A daemon's hub: only the session list is read before it answers. The chat
    /// logs (their tails, queues and unsettled turns) load in `load_logs`, after
    /// the ready line (2026-10-20: reading 3.9 GB of logs first took 26.8 s).
    pub fn new_deferred(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, true, false, None, true)
    }

    pub fn new_with_mailbox(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, false, false, None, true)
    }

    /// A daemon serves immediately; metadata is read after its ready line.
    pub fn new_loading(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, true, true, None, true)
    }

    /// A hub whose configured peers may dial over `wireguard` first, as a daemon's do: for tests
    /// that run two daemons in one process and cut that carrier (`tests/carrier_faults.rs`).
    #[doc(hidden)]
    pub fn new_with_wireguard(
        config: Config,
        store: Box<dyn Store>,
        wireguard: Arc<crate::wireguard::Transport>,
    ) -> Arc<Self> {
        Self::build(config, store, Mailbox::memory(), false, false, Some(wireguard), true)
    }

    pub(crate) fn new_loading_with_wireguard(
        config: Config,
        store: Box<dyn Store>,
        mailbox: Mailbox,
        wireguard: Option<Arc<crate::wireguard::Transport>>,
    ) -> Arc<Self> {
        Self::build(config, store, mailbox, true, true, wireguard, false)
    }

    fn build(
        config: Config,
        store: Box<dyn Store>,
        mailbox: Mailbox,
        deferred: bool,
        loading: bool,
        wireguard: Option<Arc<crate::wireguard::Transport>>,
        start_peers: bool,
    ) -> Arc<Self> {
        let events = list_guard::Events::new(8192);
        let (peer_notices, peer_notices_rx) = mpsc::channel(4096);
        let peers_cfg = config.peers.clone();
        let handoffs = handoff::Handoffs::open(store.handoff_dir());
        // Loaded now, so a forced `sessions.allowFullAccess` off holds from the first request
        // after a restart, before the app pushes again (`start_mode_state.rs`).
        let start_mode_state =
            start_mode_state::StartModeCell::load(start_mode_state::state_file(&config).as_deref());
        // Loaded before the socket serves, so an agent that outlived the previous daemon is
        // known by its caller token from the first request (`caller_registry.rs`).
        let caller_registry =
            caller_registry::CallerRegistry::load(caller_registry::state_file(&config));
        // Beside the peer caches, in the home they are in; a memory store keeps neither.
        let home = store.peer_cache_dir().and_then(|p| p.parent().map(Path::to_path_buf));
        let peer_paths = Arc::new(crate::peer_last_good::LastGood::open(home.as_deref()));
        // `writeJournal.enabled`: the paused machines' replicas and journals (`paused_fs.rs`).
        let paused_fs = paused_fs::open(&config, home.as_deref());
        // A removed peer's kept remote tokens go with it (`peer_kept_tokens.rs`).
        peer_paths
            .tokens
            .retain(peers_cfg.iter().map(|(name, pc)| (name.as_str(), pc.url.as_str())));
        let suggestion_gate = StdMutex::new(crate::suggestion_gate::Gate::open(home.as_deref()));
        // Beside the session store in its home; a memory store keeps it in memory only.
        let ledger = ledger::Ledger::open(home.as_ref().map(|h| h.join("ledger")));
        let team_settings_path = home.as_ref().map(|h| h.join(team_settings::FILE));
        let peer_snapshots = peer_snapshot::PeerSnapshots::open(home);
        let briefs = dispatch::Briefs::open(store.briefs_path());
        let audit = audit_log::AuditLog::open(store.audit_dir());
        let usage_stats = usage_view::UsageCache::saved_in(store.usage_tracker_dir());
        let page_rule_sessions =
            StdMutex::new(inbox::page_rule::session_names(config.page_rule.as_ref()));
        let usage_limits = StdMutex::new(config.usage_warnings.limits());
        let peer_wake = Arc::new(StdMutex::new(config.peer_wake.as_ref().map(|w| w.argv.clone())));
        #[cfg(feature = "hub-carrier")]
        let hub_carrier =
            crate::hub_carrier::HubCarrierSlot::for_daemon(&config, wireguard.as_ref());
        let auto_resume_disabled =
            config.auto_resume_delays_ms.as_deref().is_some_and(<[_]>::is_empty);
        let hub = Arc::new(Self {
            hub_ref: std::sync::OnceLock::new(),
            config: RwLock::new(config),
            auto_resume_disabled: AtomicBool::new(auto_resume_disabled),
            usage_limits,
            page_rule_sessions,
            wireguard,
            #[cfg(feature = "hub-carrier")]
            hub_carrier,
            #[cfg(feature = "hub-carrier")]
            hub_carrier_serve: Default::default(),
            #[cfg(feature = "hub-carrier")]
            hub_carrier_websocket: std::sync::OnceLock::new(),
            #[cfg(feature = "hub-carrier")]
            machine_routes: Default::default(),
            script_fanout: Default::default(),
            peer_paths,
            store: Box::new(crate::store::ForkView::new(store)),
            mailbox,
            forum: std::sync::OnceLock::new(),
            forum_hosted: std::sync::OnceLock::new(),
            sessions: StdMutex::new(HashMap::new()),
            evicted: Default::default(),
            deleted: Default::default(),
            spoken_handle_renames: StdMutex::new(()),
            live_session_ids: StdMutex::new(std::collections::HashSet::new()),
            closed_summary_cache: StdMutex::new(Default::default()),
            live_row_cache: StdMutex::new(Default::default()),
            chat_activity_cache: Default::default(),
            book_tee: std::sync::OnceLock::new(),
            rows: Default::default(),
            #[cfg(test)]
            closed_summary_builds: AtomicU64::new(0),
            #[cfg(test)]
            closed_summary_parses: AtomicU64::new(0),
            #[cfg(test)]
            live_row_renders: AtomicU64::new(0),
            #[cfg(test)]
            summaries_built: AtomicU64::new(0),
            message_repairs: StdMutex::new(std::collections::HashSet::new()),
            #[cfg(test)]
            message_projection_failures: StdMutex::new(std::collections::HashSet::new()),
            harness_homes: StdMutex::new(crate::adopt::HarnessHomes::from_env()),
            inline_btw: StdMutex::new(HashMap::new()),
            events,
            link_v2: Arc::default(),
            list_guard: Default::default(),
            op_once: Default::default(),
            list_order: Default::default(),
            requests_in_flight: Default::default(),
            usage_stats,
            usage_answers: Default::default(),
            ledger,
            models_fanouts: std::sync::atomic::AtomicUsize::new(0),
            review_index: Default::default(),
            audit,
            shutdown: Notify::new(),
            scope: cmux_scope::Scope::new("acpmux hub"),
            ws_shutdown: Default::default(),
            restart_requested: std::sync::atomic::AtomicBool::new(false),
            fatal: crate::supervise::Fatal::default(),
            started_at: now_ms(),
            peers: Default::default(),
            remote_sessions: Default::default(),
            pending_peer_routes: Default::default(),
            mesh_book: Default::default(),
            team_directory: Default::default(),
            team_settings: team_settings::TeamSettingsCell::new(team_settings_path),
            hub_health: Default::default(),
            mesh_read_parts: Default::default(),
            mesh_read_flights: Default::default(),
            child_tags: Default::default(),
            peer_leases: StdMutex::new(HashMap::new()),
            peer_cache_writers: StdMutex::new(HashMap::new()),
            cache_write_gate: Arc::new(StdMutex::new(())),
            #[cfg(test)]
            cache_test_writes: AtomicU64::new(0),
            #[cfg(test)]
            remote_rows_copied: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_bytes: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_write_delay_ms: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_write_started: AtomicBool::new(false),
            #[cfg(test)]
            cache_test_delay_peer: StdMutex::new(None),
            #[cfg(test)]
            cache_test_flush_pause: StdMutex::new(None),
            #[cfg(test)]
            peer_notice_projection_hook: StdMutex::new(None),
            peer_config_gen: std::sync::atomic::AtomicU64::new(0),
            github_owners: Default::default(),
            channels: Default::default(),
            github_app: Default::default(),
            peer_snapshots,
            peer_notices,
            peer_wake,
            peer_notices_rx: Mutex::new(Some(peer_notices_rx)),
            peer_notices_stop: tokio::sync::watch::channel(false).0,
            peer_notices_finished: AtomicBool::new(false),
            peer_notices_done: Arc::new(Notify::new()),
            peer_cache_kick: Notify::new(),
            #[cfg(test)]
            cache_test_save_every_ms: AtomicU64::new(peer_cache::SAVE_EVERY_MS),
            model_lists: model_lists::ModelLists::default(),
            acp_cached: StdMutex::new(HashMap::new()),
            acp_cache_write: StdMutex::new(()),
            probed_choices: StdMutex::new(HashMap::new()),
            live_rechecks: StdMutex::new(HashMap::new()),
            live_ages: StdMutex::new(live_ages::LiveAges::default()),
            live_binary_check: std::sync::atomic::AtomicBool::new(false),
            acp_ages: StdMutex::new(live_ages::LiveAges::default()),
            acp_fingerprint_check: std::sync::atomic::AtomicBool::new(false),
            probed_binaries: StdMutex::new(HashMap::new()),
            refused_models: StdMutex::new(HashMap::new()),
            startup_ready: tokio::sync::watch::channel(true).0,
            kept_list_probes: tokio::sync::watch::channel(true).0,
            kept_list_probe_bound: StdMutex::new(None),
            local_ready: tokio::sync::watch::channel(start_peers).0,
            spawn_ready: tokio::sync::watch::channel(true).0,
            startup_work_done: tokio::sync::watch::channel(true).0,
            store_load: store_load::StoreLoad::new(loading),
            logs_ready: tokio::sync::watch::channel(true).0,
            load_plan: Default::default(),
            queues_resumed: AtomicBool::new(false),
            clone_boot: std::sync::OnceLock::new(),
            retention_wake: Arc::new(Notify::new()),
            lifecycle_wake: Arc::new(Notify::new()),
            cold_rehydrated: Default::default(),
            cold_wake: Arc::new(Notify::new()),
            cold_recent: Default::default(),
            cold_sealed: Default::default(),
            cold_sealed_wake: Arc::new(Notify::new()),
            pack_grown: Default::default(),
            pack_grown_wake: Arc::new(Notify::new()),
            pack_checked: Default::default(),
            #[cfg(test)]
            cold_segments_level: Default::default(),
            adoption_ready: tokio::sync::watch::channel(true).0,
            chat_adopted_wake: Notify::new(),
            catalog_ready: tokio::sync::watch::channel(true).0,
            model_caches_ready: tokio::sync::watch::channel(true).0,
            login_env_requested: AtomicBool::new(false),
            importing: StdMutex::new(std::collections::HashSet::new()),
            pending_forks: Default::default(),
            retention_running: Arc::new(AtomicBool::new(false)),
            handoffs,
            agent_hosts: AtomicBool::new(false),
            shutdown_plan: StdMutex::new(shutdown::ShutdownPlan::default()),
            settled_by_shutdown: std::sync::RwLock::new(Default::default()),
            ends_moved: Notify::new(),
            launchers: StdMutex::new(HashMap::new()),
            probe_errors: StdMutex::new(HashMap::new()),
            clock: StdMutex::new(crate::clock::TokioClock::new()),
            idle_child: StdMutex::new(Some(IDLE_CHILD)),
            idle_policy: std::sync::atomic::AtomicU8::new(IdlePolicyKind::Static as u8),
            start_hung: StdMutex::new(start_watch::START_HUNG),
            workflow_runs: crate::workflow_runs::Service::default(),
            bg_runner: StdMutex::new(None),
            bg_starts: tokio::sync::Mutex::new(()),
            bg_folders: bg_folder::BgFolders::default(),
            probe_only: StdMutex::new(None),
            idle_wake: Arc::new(Notify::new()),
            capacity_gate: auto_resume::CapacityGate::default(),
            idle_reaper: AtomicBool::new(false),
            resume_watch: resume::new_watch(),
            resumes: tokio::sync::watch::channel(0).0,
            person_prompts: tokio::sync::watch::channel(0).0,
            parked: crate::parked_wait::Parked::default(),
            paused_fs,
            stopping: AtomicBool::new(false),
            idle_pass: Mutex::new(()),
            pool: Arc::new(pool::PoolState::new()),
            web_modes: StdMutex::new(Default::default()),
            trust_gate: StdMutex::new(None),
            trust_home: StdMutex::new(None),
            remote_sandbox_exec: StdMutex::new(PathBuf::from(remote_sandbox::SANDBOX_EXEC)),
            #[cfg(target_os = "linux")]
            linux_bwrap_probe: StdMutex::new(None),
            vm_marker_root: StdMutex::new(PathBuf::from("/")),
            chats: std::sync::OnceLock::new(),
            chats_waiters: StdMutex::new(Vec::new()),
            session_recap: AtomicBool::new(away_recap::saved_setting()),
            terminal_chat_writable: AtomicBool::new(release_to_watch::saved_setting()),
            recap_due: StdMutex::new(HashMap::new()),
            host_moved: StdMutex::new(HashSet::new()),
            recap_wake: Arc::new(Notify::new()),
            surge_triage_due: StdMutex::new(HashMap::new()),
            surge_triager: StdMutex::new(None),
            surge_inbox: StdMutex::new(None),
            fleet_hold: StdMutex::new(session_hold::FleetHoldCache::default()),
            fleet_thaw: Notify::new(),
            surge_triage_journals: StdMutex::new(HashMap::new()),
            surge_subscribers: Default::default(),
            surge_digest_pace: StdMutex::new(HashMap::new()),
            prompt_triager: StdMutex::new(None),
            start_mode_state,
            caller_registry,
            full_access_pushes: tokio::sync::Mutex::new(()),
            family_gate: Arc::new(tokio::sync::RwLock::new(())),
            family_cut: tokio::sync::watch::channel(0).0,
            answer_fences: StdMutex::new(HashMap::new()),
            withdraws: StdMutex::new(HashMap::new()),
            #[cfg(test)]
            family_write_seam: Default::default(),
            #[cfg(test)]
            copy_seam: Default::default(),
            #[cfg(test)]
            fork_seam: Default::default(),
            #[cfg(test)]
            cancel_write_seam: Arc::new(Default::default()),
            #[cfg(test)]
            queued_log_seam: Default::default(),
            #[cfg(test)]
            queue_approval_off: AtomicBool::new(false),
            #[cfg(test)]
            prompt_start_seam: Default::default(),
            #[cfg(test)]
            prompt_admission_seam: Default::default(),
            #[cfg(test)]
            turn_shown_seam: Default::default(),
            #[cfg(test)]
            first_work_seam: Default::default(),
            #[cfg(test)]
            finish_seam: Default::default(),
            #[cfg(test)]
            purge_seam: Default::default(),
            #[cfg(test)]
            old_rules: std::sync::atomic::AtomicU8::new(0),
            #[cfg(test)]
            retry_seam: Default::default(),
            #[cfg(test)]
            settle_seam: Default::default(),
            #[cfg(test)]
            refuse_seam: Default::default(),
            harness_watch: Default::default(),
            watch_ticker: Default::default(),
            settings_watch: Default::default(),
            settings_changes: tokio::sync::watch::channel(0).0,
            git_watch: Default::default(),
            cpu_pressure: Default::default(),
            catalog: Arc::new(crate::catalog::CatalogService::new()),
            subscriptions: Arc::default(),
            chatgpt: Arc::new(crate::chatgpt::Service::default()),
            claude_token: Arc::new(crate::claude_token::Service::default()),
            health: Arc::new(crate::harness_health::HealthService::new()),
            web_token: WebToken::new(String::new()),
            person: Default::default(),
            presence: Default::default(),
            here: Default::default(),
            synced: std::sync::OnceLock::new(),
            workflow_index: Default::default(),
            suggestion_gate,
            page_replies: Default::default(),
            start_refusals: Default::default(),
            transfer_lease: StdMutex::new(transfer_watch::TRANSFER_LEASE),
            watched_moves: Default::default(),
            transfer_dial: StdMutex::new(None),
            parked_moves: Default::default(),
            background_timeout: StdMutex::new(processes::STOP_TIMEOUT),
            auto_background_after: StdMutex::new(auto_background::auto_background_from_env()),
            auto_background_armed: Default::default(),
            message_background_after: StdMutex::new(Some(
                auto_background::MESSAGE_BACKGROUND_AFTER,
            )),
            offers: Default::default(),
            lane_reports: Default::default(),
            lane_report_reads: Default::default(),
            wait_edges: Default::default(),
            subsessions: Default::default(),
            races_running: Default::default(),
            admitting: Default::default(),
            subsession_runs: Default::default(),
            open_waits: Default::default(),
            session_update_encodes: Default::default(),
            watcher_row_builds: Default::default(),
            wait_evaluations: Default::default(),
            subagent_retries: Default::default(),
            subagent_resumes: Default::default(),
            transfer_lease_changed: Notify::new(),
            secrets: Default::default(),
            mcp_connects: Default::default(),
            trust_waits: Default::default(),
            outbox: Default::default(),
            outbox_attempts: tokio::sync::Semaphore::new(8),
            ssh_carry_cooldown: Default::default(),
            mesh: Default::default(),
            mesh_relay: Default::default(),
            mesh_beat: Default::default(),
            join_transition: Default::default(),
            join_start: Default::default(),
            watches: Default::default(),
            peer_accepts: Default::default(),
            held_peer_asks: Default::default(),
            recent_creates: Default::default(),
            agent_pairs: Default::default(),
            pairing: Default::default(),
            #[cfg(all(unix, feature = "tailnet"))]
            tailnet_controller: std::sync::OnceLock::new(),
            tailnet_placements: Default::default(),
            briefs,
        });
        if let Ok(c) = hub.config.try_read() {
            hub.refresh_web_modes(&c);
        }
        hub.recover_transfers_in();
        hub.watch_rehydrates();
        if loading {
            hub.logs_ready.send_replace(false);
            hub.adoption_ready.send_replace(false);
        } else {
            hub.load_from_store(deferred);
        }
        if !deferred {
            hub.load_logs();
        }
        if tokio::runtime::Handle::try_current().is_ok() {
            // A self-weak keeps worker threads from owning the hub forever. Install it only for
            // runtime-backed hubs; tests that construct one outside Tokio retain a unique Arc so
            // they can configure fields before entering their runtime.
            let _ = hub.hub_ref.set(Arc::downgrade(&hub));
            // Chats read at start get the synced winners kept for them (`synced.rs`).
            if !loading {
                hub.synced_after_start();
            }
            // Chats made before it read their inboxes through it from now on (`Session::inbox`).
            for session in hub.sessions.lock().unwrap_or_else(|e| e.into_inner()).values() {
                let _ = session.hub_ref.set(Arc::downgrade(&hub));
            }
            // A copy's write tells the records of prompts it put on disk: their deliveries keep
            // them as proof (`open_delivery.rs`). Only a runtime-backed hub has peers to copy;
            // one built outside Tokio keeps a unique Arc, so a test can set fields first.
            let weak = Arc::downgrade(&hub);
            let written: peer_snapshot::Written =
                Arc::new(move |key, generation, link, records, since| {
                    weak.upgrade().is_none_or(|hub| {
                        hub.proof_written(&key.0, &key.1, (generation, link), &records, since)
                    })
                });
            *hub.peer_snapshots.written.lock().unwrap_or_else(|e| e.into_inner()) = Some(written);
            // It takes the notices' receiver: it cannot run twice.
            crate::supervise::once("peer notice", &hub.fatal, hub.clone().peer_notice_loop());
            hub.rehydrate_worker();
            if !loading {
                hub.watch_orphans();
                hub.bg_notify_resume_in_background();
            }
            hub.watch_titles();
            hub.watch_recaps();
            if start_peers {
                for (name, pc) in peers_cfg {
                    hub.start_peer(&name, &pc);
                }
            }
        }
        hub
    }

    /// Drive lifecycle timers from `clock` (tests pass a `ManualClock`).
    pub fn set_clock(&self, clock: Arc<dyn crate::clock::Clock>) {
        *self.clock.lock().unwrap() = clock;
        self.idle_wake.notify_one();
    }

    /// How long a start that waits on its harness (the person's, or one with `waitStart`) lets
    /// the harness do no work before it ends the start (`start_watch.rs`; tests shorten it).
    pub fn set_start_hung(&self, hung: std::time::Duration) {
        *self.start_hung.lock().unwrap_or_else(|e| e.into_inner()) = hung;
    }

    /// How long an unused session harness lives; None keeps it forever.
    pub fn set_idle_child(&self, idle: Option<std::time::Duration>) {
        *self.idle_child.lock().unwrap() = idle;
        self.idle_wake.notify_one();
    }

    /// Turns on the folder-trust gate for the app's agent pane, reading the
    /// agents' files and acpmux's record at `paths` (the daemon passes the
    /// user's; tests pass fixtures). None turns it off.
    pub fn set_trust_gate(&self, paths: Option<crate::trust::Paths>) {
        *self.trust_gate.lock_or_recover() = paths;
    }

    /// The gate's paths, while the gate is on.
    pub fn trust_gate(&self) -> Option<crate::trust::Paths> {
        self.trust_gate.lock_or_recover().clone()
    }

    /// Where adopt looks for harness sessions by default.
    pub fn harness_homes(&self) -> crate::adopt::HarnessHomes {
        self.harness_homes.lock_or_recover().clone()
    }

    /// Points adopt at other harness stores (tests use fixture stores).
    pub fn set_harness_homes(&self, homes: crate::adopt::HarnessHomes) {
        *self.harness_homes.lock_or_recover() = homes;
    }

    /// How many outbox deliveries are not settled yet (`outbox.rs`).
    pub fn outbox_unsettled(&self) -> usize {
        self.outbox.unsettled()
    }

    /// A background reader of [`Hub::subscribe`] fell `missed` events behind (rework stage 3,
    /// E4): counted, logged, and the chats it may have missed a turn's end of, the idle ones, to
    /// look at again.
    pub(super) fn lagged_reader(&self, reader: &'static str, missed: u64) -> Vec<Arc<Session>> {
        READER_LAGS.fetch_add(missed, Ordering::Relaxed);
        tracing::warn!(
            reader,
            missed,
            "a background event reader fell behind: it reads its chats again"
        );
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        sessions.values().filter(|s| s.turn().is_none()).cloned().collect()
    }

    /// Tests only: `session`'s record of `kind`, heard as the hub's own event.
    #[cfg(test)]
    pub(crate) fn emit_for_test(&self, session: &str, kind: &str, msg: Value) {
        let record = EventRecord {
            seq: 1,
            at: 0,
            dir: "mux".into(),
            kind: kind.into(),
            msg,
            host_seq: None,
        };
        let _ = self.events.send(HubEvent {
            session_id: session.into(),
            record: Arc::new(record),
            remote: None,
            update_line: Default::default(),
            event_params: Default::default(),
            row: Default::default(),
            list_seq: 0,
            peer_batch: false,
        });
    }

    pub fn subscribe(&self) -> broadcast::Receiver<HubEvent> {
        self.events.subscribe()
    }

    /// Which connections each event wakes (`server/interest.rs`): a connection's fan-out reads
    /// its own inbox, not [`Hub::subscribe`].
    pub(crate) fn fanout_router(&self) -> &Arc<crate::server::interest::Router> {
        self.events.router()
    }

    pub fn mailbox(&self) -> &Mailbox {
        &self.mailbox
    }

    pub(super) fn install_stored_session(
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
    pub(super) fn install_stored_session_quiet(&self, meta: SessionMeta) {
        if let Some(session) = self.install_stored(meta, false, false, true) {
            self.events.row_changed(&session);
        }
    }

    fn install_stored(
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
        let session = self.make_session(meta);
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

    /// Wait until every chat log is read, or their load failed (immediate outside a deferred
    /// daemon start). A request for one chat waits for its own log instead (`session_log`).
    pub(crate) async fn wait_logs(&self) {
        let mut rx = self.logs_ready.subscribe();
        let _ = rx.wait_for(|ready| *ready).await;
    }

    /// Meta is saved less often than events; after a hard stop the log can be
    /// ahead of it. Counts the tail past `lastSeq` once, so no sequence is
    /// handed out twice; only that tail is read.
    pub(super) fn catch_up(&self, session: &Session) {
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_BEFORE_CATCH_UP_LOCK, "takes the append lock");
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
    }

    fn catch_up_locked(&self, session: &Session, checked: bool) {
        // Once: every caller holds `append_lock`. Marked only once the tail is counted, since
        // `scan_events` reads the mark without that lock (review of #36022, finding 1).
        if session.caught_up.load(Ordering::SeqCst) {
            return;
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
                let success =
                    record.msg["status"] == "completed" && record.msg["stopReason"] != "cancelled";
                results.push(record);
                // A success settles everything before it; the bounded window settles the rest
                // (a streak older than it reads as starting at the window's oldest result).
                !success && results.len() < crate::session_liveness::RESTORE_RESULTS
            },
        );
        let rebuilt = restored.is_ok() && !results.is_empty();
        if rebuilt {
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
        self.catch_up_harness_sandbox(session, last_seq);
        if let Ok((extra, last)) = self.store.tail_after(&session.id, last_seq)
            && extra > 0
        {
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
        // What an earlier run kept while a restore held the chat, and had not stored, is kept
        // again (review of #37284 at b7496c3f, F1). Until that list reads, the chat is not
        // caught up: the next append or read tries again, and its log is not read, so no queue
        // is rebuilt without the edits and removals it holds (review of #37284 at 23e76b07, F2).
        // Then the tool output bodies a killed run held back and wrote beside the log are stored,
        // before any record of this run and before its log is read (`store/deferred.rs`).
        if !self.take_back_kept(session) || !self.take_back_held(session) {
            if rebuilt {
                self.save_meta(session);
            }
            return;
        }
        session.caught_up.store(true, Ordering::SeqCst);
        // Kept, so the next start scans only past what this one read.
        if rebuilt {
            self.save_meta(session);
        }
    }

    /// Runs `work` for each session on up to 8 threads (sessions are independent).
    pub(super) fn on_every_core(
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

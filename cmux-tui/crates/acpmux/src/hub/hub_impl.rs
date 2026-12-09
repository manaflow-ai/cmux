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
}

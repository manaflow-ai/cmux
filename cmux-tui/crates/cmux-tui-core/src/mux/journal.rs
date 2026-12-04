//! Session and shared journal plumbing: event publication, terminal output and resize journaling, readers, waits, producer manifests and journal ingress.

use super::*;

impl Mux {
    #[track_caller]
    pub(crate) fn publish_resource_event(&self) {
        // It publishes pending directories, which take the workspace registry: every caller holds
        // no registry, connection or state lock here, whether or not a directory waits (#32408).
        crate::lock_rank::HeldRank::check(
            crate::lock_rank::LockRank::WorkspaceRegistry,
            "workspace.registry",
        );
        self.publish_journal_event();
        // A close that took a space's last workspace deleted the space in its
        // commit (LAST-WORKSPACE-CLOSES-SPACE): clients refetch the spaces.
        if let Ok(Some(personal_revision)) =
            self.read_registry_state(crate::state::room_emptied::take_cascaded_personal_revision)
        {
            self.emit(MuxEvent::PersonalChanged { personal_revision });
        }
        // A terminal's first cwd report can precede its registration, and its
        // shell may then stay quiet. Each committed graph change is where such
        // a terminal can join the graph, so publish whatever report waited.
        self.publish_pending_terminal_directories();
    }

    pub(crate) fn publish_journal_event(&self) {
        self.journal_kernel.notify_commit();
        self.journal_maintenance_control.note_change();
        let mut epoch =
            self.journal_event_epoch.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        *epoch = epoch.wrapping_add(1);
        self.journal_event_changed.notify_all();
    }

    /// Test-only: output goes to the output store, never the journal.
    #[cfg(test)]
    pub(crate) fn journal_terminal_output(
        &self,
        terminal_id: Arc<TerminalPublicId>,
        generation: Arc<str>,
        bytes: Vec<u8>,
    ) {
        if bytes.is_empty() {
            return;
        }
        self.journal_ingress.send(crate::journal_ingress::JournalIngressEvent::TerminalOutput {
            terminal_id,
            generation,
            occurred_at_ms: crate::workspace_registry::unix_epoch_ms().unwrap_or(0),
            bytes,
        });
    }

    #[cfg(test)]
    pub(crate) fn try_journal_terminal_output(
        &self,
        terminal_id: Arc<TerminalPublicId>,
        generation: Arc<str>,
        occurred_at_ms: u64,
        bytes: Vec<u8>,
    ) -> Result<Option<(Vec<u8>, u64)>, String> {
        if bytes.is_empty() {
            return Ok(None);
        }
        match self.journal_ingress.try_send(
            crate::journal_ingress::JournalIngressEvent::TerminalOutput {
                terminal_id,
                generation,
                occurred_at_ms,
                bytes,
            },
        ) {
            Ok(()) => Ok(None),
            Err(crate::journal_ingress::JournalIngressTrySendError::Full {
                event,
                space_epoch,
            }) => Ok(match *event {
                crate::journal_ingress::JournalIngressEvent::TerminalOutput { bytes, .. } => {
                    Some((bytes, space_epoch))
                }
                _ => None,
            }),
            Err(crate::journal_ingress::JournalIngressTrySendError::Failed { event, error }) => {
                debug_assert!(matches!(
                    *event,
                    crate::journal_ingress::JournalIngressEvent::TerminalOutput { .. }
                ));
                Err(error)
            }
        }
    }

    pub(crate) fn flush_terminal_journal(&self) -> anyhow::Result<()> {
        self.journal_ingress.flush_terminal()
    }

    pub(crate) fn spawn_journal_writer(
        &self,
        name: &str,
        task: impl FnOnce() + Send + 'static,
    ) -> anyhow::Result<()> {
        self.journal_ingress.spawn_writer(name, task)
    }

    /// Sets this session's journal deadline (deadline tests: `JOURNAL_DEADLINE_TEST_WAIT`).
    #[cfg(test)]
    pub(crate) fn set_journal_durable_wait_for_test(&self, wait: Duration) {
        self.journal_ingress.set_durable_wait_for_test(wait);
    }

    #[cfg(test)]
    pub(crate) fn install_journal_failure_notifier_for_test(&self, notifier: SyncSender<String>) {
        self.journal_ingress.install_failure_notifier_for_test(notifier);
    }

    #[cfg(test)]
    pub(crate) fn install_journal_nonretryable_failure_hook_for_test(
        &self,
        entered: SyncSender<()>,
        release: Receiver<()>,
    ) {
        self.journal_ingress.install_nonretryable_failure_hook_for_test(entered, release);
    }

    pub(crate) fn terminal_journal_enabled(&self) -> bool {
        self.journal_ingress.enabled()
    }

    pub fn journal_local_frontend_event(
        &self,
        event: crate::FrontendJournalEvent,
    ) -> anyhow::Result<()> {
        let principal_id =
            crate::client_public_id::public_client_id(&self.session_public_id, 0)?.to_string();
        self.journal_frontend_event(principal_id, event)
    }

    pub(crate) fn session_public_id(&self) -> SessionPublicId {
        self.session_public_id.clone()
    }

    pub(crate) fn journal_frontend_event(
        &self,
        principal_id: String,
        event: crate::FrontendJournalEvent,
    ) -> anyhow::Result<()> {
        self.journal_ingress.send_durable(crate::journal_ingress::JournalIngressEvent::Frontend {
            principal_id,
            occurred_at_ms: crate::workspace_registry::unix_epoch_ms()?,
            event,
        })
    }

    /// A `terminal.output.gap` marker (surface/journal_reconnect.rs): small
    /// and structural, it carries no output. Offered to the terminal lane
    /// without a wait, as a geometry change is.
    pub(crate) fn journal_terminal_output_gap(
        self: &Arc<Self>,
        terminal_id: Arc<TerminalPublicId>,
        generation: Arc<str>,
        reason: &'static str,
    ) {
        let offer = self.journal_ingress.offer_terminal(
            crate::journal_ingress::JournalIngressEvent::TerminalOutputGap {
                terminal_id: terminal_id.clone(),
                generation,
                occurred_at_ms: crate::workspace_registry::unix_epoch_ms().unwrap_or(0),
                reason,
            },
        );
        self.note_terminal_offer(&terminal_id, offer);
    }

    /// Journals an accepted geometry change without a wait: the callers hold
    /// the terminal's geometry and parser locks, and a writer that cannot
    /// drain must not stop the terminal. A full terminal lane leaves a
    /// `journal_queue_full` gap marker in place of the change
    /// (journal_ingress/terminal_offer.rs).
    pub(crate) fn journal_terminal_resize(
        self: &Arc<Self>,
        terminal_id: Arc<TerminalPublicId>,
        generation: Arc<str>,
        cols: u16,
        rows: u16,
        cell_width: u16,
        cell_height: u16,
    ) {
        let offer = self.journal_ingress.offer_terminal(
            crate::journal_ingress::JournalIngressEvent::TerminalResize {
                terminal_id: terminal_id.clone(),
                generation,
                occurred_at_ms: crate::workspace_registry::unix_epoch_ms().unwrap_or(0),
                cols,
                rows,
                cell_width,
                cell_height,
            },
        );
        self.note_terminal_offer(&terminal_id, offer);
    }

    /// A refused record, and the marker that later stands for it, move the
    /// terminal's replay boundary: the next coalesced checkpoint covers it
    /// (and first offers the marker again, mux/journal_retention.rs). No log
    /// line here: the callers hold terminal locks and stderr can block; the
    /// marker in the journal is the record of the refusal.
    fn note_terminal_offer(
        self: &Arc<Self>,
        terminal_id: &TerminalPublicId,
        offer: crate::journal_ingress::TerminalOffer,
    ) {
        if offer.needs_checkpoint() {
            self.note_terminal_host_reconnect(terminal_id.clone());
        }
    }

    pub(crate) fn commit_session_journal_events<F>(
        &self,
        events: &[&crate::journal_ingress::JournalIngressEvent],
        deadline: Instant,
        sqlite_wait_cap: Duration,
        admit_commit: F,
    ) -> anyhow::Result<Vec<crate::journal_ingress::JournalBatchReceipt>>
    where
        F: FnOnce() -> anyhow::Result<()>,
    {
        // Lock order: workspace registry -> registry connection -> state.
        // The writer takes only the connection lock, so a request thread
        // that holds the registry or state never waits behind this commit's
        // fsync unless it needs the connection itself. A request thread that
        // sent an effect intent holds the registry while it waits for this
        // batch, so the writer must never take the registry lock.
        let writer_commit =
            crate::workspace_registry::registry_connection::JournalWriterCommitScope::enter();
        let stats = self.journal_ingress.stats();
        stats.set_phase(crate::diagnostics::WriterPhase::WaitingLock);
        let lock_wait_from = Instant::now();
        let connection = self.registry_connection.get_until(deadline);
        let lock_wait = lock_wait_from.elapsed();
        let Some(connection) = connection else {
            stats.commit_finished(lock_wait, Duration::ZERO);
            stats.set_phase(crate::diagnostics::WriterPhase::Idle);
            return Err(anyhow::Error::from(crate::JournalContention::MUTEX_DEADLINE)
                .context("waiting for the workspace registry connection (journal writer)"));
        };
        stats.set_phase(crate::diagnostics::WriterPhase::Committing);
        let commit_from = Instant::now();
        let remaining = deadline.saturating_duration_since(Instant::now());
        let commits = if remaining.is_zero() {
            Err(crate::JournalContention::COMMIT_DEADLINE.into())
        } else {
            self.registry_connection.append_journal_ingress_events_with_deadline(
                &connection,
                events,
                deadline,
                remaining.min(sqlite_wait_cap),
                admit_commit,
            )
        };
        drop(connection);
        drop(writer_commit);
        stats.commit_finished(lock_wait, commit_from.elapsed());
        stats.set_phase(crate::diagnostics::WriterPhase::Idle);
        let commits = commits?;
        // A batch of retry-row clears only (`AgentHookCleared`) wrote no journal row and changed no
        // resource: publishing it woke every session stream and journal waiter for nothing, twice
        // per projected hook. The delete published nothing when the request committed it itself.
        if events.iter().any(|event| {
            !matches!(event, crate::journal_ingress::JournalIngressEvent::AgentHookCleared { .. })
        }) {
            self.publish_journal_event();
        }
        Ok(commits)
    }

    /// Registry mutex contention, see [`crate::diagnostics::LockStats`].
    pub fn registry_lock_stats(&self) -> crate::diagnostics::LockStatsSnapshot {
        self.workspace_registry.stats().snapshot()
    }

    /// The registry and state locks by site (`server-stats` `locks`).
    pub fn lock_detail_stats(&self) -> crate::diagnostics::LocksSnapshot {
        crate::diagnostics::LocksSnapshot {
            registry: self.workspace_registry.stats().detail(),
            state: self.state.stats().detail(),
        }
    }

    /// Journal writer metrics, `None` for ephemeral sessions without a
    /// durable journal.
    pub fn journal_writer_stats(&self) -> Option<crate::diagnostics::JournalWriterSnapshot> {
        self.journal_ingress.enabled().then(|| self.journal_ingress.stats().snapshot())
    }

    /// The `server-stats` `disk` section, `None` for an in-memory registry.
    /// Reads on its own read-only connection, never under the registry lock
    /// (cost: `diagnostics/disk_usage.rs`). `with_checkpoints` adds the
    /// `disk_checkpoints` part.
    pub fn disk_usage_stats(
        &self,
        with_checkpoints: bool,
    ) -> Option<crate::diagnostics::DiskUsageSnapshot> {
        let database_path = self.journal_kernel.database_path()?;
        let mut cache = self.disk_usage.lock().unwrap_or_else(PoisonError::into_inner);
        Some(crate::diagnostics::read_disk_usage(database_path, &mut cache, with_checkpoints))
    }

    /// Resource projection and commit spans, see
    /// [`crate::diagnostics::ResourceProjectionStats`].
    pub fn resource_projection_stats(&self) -> crate::diagnostics::ResourceProjectionSnapshot {
        self.resource_projection_stats.snapshot()
    }

    /// Flush the registry commits made so far to disk, soon, off the
    /// caller's thread: after a reply went out, or after a background batch
    /// (`workspace_registry::wal_durability`).
    pub(crate) fn request_registry_flush(&self) {
        self.registry_connection.request_flush();
    }

    pub fn write_path_stats(&self) -> crate::diagnostics::WritePathSnapshot {
        let mut snapshot = self.registry_connection.write_path_stats().snapshot();
        (snapshot.wal_commits, snapshot.wal_synced_commits) =
            self.registry_connection.durability_counts();
        snapshot.registry_wal_frame_bytes = self.registry_connection.wal_frame_bytes();
        (snapshot.registry_wal_file_bytes, snapshot.registry_wal_file_high_water_bytes) =
            self.registry_connection.wal_file_bytes();
        snapshot
    }

    pub(crate) fn connection_stats(&self) -> &Arc<crate::diagnostics::ConnectionStats> {
        &self.connection_stats
    }

    pub fn uptime(&self) -> Duration {
        self.started_at.elapsed()
    }

    #[cfg(test)]
    pub(crate) fn hold_workspace_registry_for_test(
        &self,
        entered: SyncSender<()>,
        release: Receiver<()>,
    ) {
        let _registry = self.workspace_registry.lock().unwrap();
        entered.send(()).unwrap();
        release.recv().unwrap();
    }

    /// Holds the registry connection lock (the journal writer's only lock)
    /// until `release` fires.
    #[cfg(test)]
    pub(crate) fn hold_registry_connection_for_test(
        &self,
        entered: SyncSender<()>,
        release: Receiver<()>,
    ) {
        let _connection = self.registry_connection.get();
        entered.send(()).unwrap();
        release.recv().unwrap();
    }

    /// Caps the registry database at `pages` (its current size for None),
    /// so a commit that needs a page fails with SQLITE_FULL as on a full disk.
    #[cfg(test)]
    pub(crate) fn set_registry_max_page_count_for_test(
        &self,
        pages: Option<i64>,
    ) -> rusqlite::Result<()> {
        let connection = self.registry_connection.get();
        let pages = match pages {
            Some(pages) => pages,
            None => connection.query_row("PRAGMA page_count", [], |row| row.get(0))?,
        };
        let _: i64 =
            connection
                .query_row(&format!("PRAGMA max_page_count = {pages}"), [], |row| row.get(0))?;
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn journal_disk_full_for_test(&self) -> bool {
        self.journal_ingress.disk_full_for_test()
    }

    #[cfg(test)]
    pub(crate) fn install_journal_before_commit_for_test(
        &self,
        entered: SyncSender<()>,
        release: Receiver<()>,
    ) {
        self.registry_connection.set_journal_before_commit_for_test(entered, release);
    }

    #[cfg(test)]
    pub(crate) fn install_journal_failing_statement_after_hold_for_test(&self) {
        self.registry_connection.set_journal_failing_statement_after_hold_for_test();
    }

    #[cfg(test)]
    pub(crate) fn install_journal_statement_until_deadline_for_test(&self) {
        self.registry_connection.set_journal_statement_until_deadline_for_test();
    }

    #[cfg(test)]
    pub(crate) fn install_journal_after_commit_admission_for_test(
        &self,
        entered: SyncSender<()>,
        release: Receiver<()>,
    ) {
        self.registry_connection.set_journal_after_commit_admission_for_test(entered, release);
    }

    pub(crate) fn journal_event_epoch(&self) -> u64 {
        *self.journal_event_epoch.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    #[cfg(test)]
    pub(crate) fn wait_for_journal_event(&self, epoch: u64, timeout: Duration) -> u64 {
        let current = self.journal_event_epoch.lock().unwrap();
        if *current != epoch {
            return *current;
        }
        let (current, _) = self.journal_event_changed.wait_timeout(current, timeout).unwrap();
        *current
    }

    /// Like `wait_for_journal_event`, with no timeout: returns the new
    /// epoch, or `epoch` once `interrupt` has fired.
    pub(crate) fn wait_for_journal_event_until_interrupted(
        &self,
        epoch: u64,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
    ) -> u64 {
        let mut current =
            self.journal_event_epoch.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        while *current == epoch && !interrupt.is_fired() {
            current = self.journal_event_changed.wait(current).unwrap();
        }
        *current
    }

    /// Like `wait_for_shared_journal`, with no timeout.
    pub(crate) fn wait_for_shared_journal_until_interrupted(
        &self,
        epoch: u64,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
    ) -> u64 {
        self.journal_kernel.wait_until_interrupted(epoch, interrupt)
    }

    /// Wakes this mux's journal waiters when `interrupt` fires, so a
    /// session stream blocks until an event or its own close.
    pub(crate) fn wake_journal_waiters_on(
        self: &Arc<Self>,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
    ) {
        let mux = Arc::downgrade(self);
        interrupt.on_fire(move || {
            if let Some(mux) = mux.upgrade() {
                {
                    let _epoch =
                        mux.journal_event_epoch.lock().unwrap_or_else(|error| error.into_inner());
                    mux.journal_event_changed.notify_all();
                }
                mux.journal_kernel.notify_waiters();
            }
        });
    }

    pub(crate) fn resource_event_epoch(&self) -> u64 {
        self.journal_event_epoch()
    }

    pub(crate) fn resource_events_after(
        &self,
        revision: u64,
    ) -> anyhow::Result<crate::workspace_registry::ResourceEventPage> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .resource_events_after(revision)
    }

    /// A read-only reader for a `session.events` stream's resource pages and
    /// the registry generation its pages carry, or `None` for an in-memory
    /// registry (then the stream reads through `resource_events_after`).
    /// Takes the registry lock once, briefly, with no SQLite work.
    pub(crate) fn resource_event_reader(
        &self,
    ) -> anyhow::Result<Option<(crate::workspace_registry::SessionJournalReader, String)>> {
        let (database_path, generation) = {
            let registry =
                self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            (registry.session_journal_database_path(), registry.generation().to_owned())
        };
        database_path
            .as_deref()
            .map(crate::workspace_registry::SessionJournalReader::open)
            .transpose()
            .map(|reader| reader.map(|reader| (reader, generation)))
    }

    /// The journal head without decoding any record or sealed segment.
    pub(crate) fn session_journal_head(&self) -> anyhow::Result<u64> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .session_journal_head()
    }

    pub(crate) fn session_journal_after(
        &self,
        sequence: u64,
        limit: usize,
    ) -> anyhow::Result<crate::workspace_registry::SessionJournalPage> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .session_journal_after(sequence, limit)
    }

    /// Records in `(sequence, through]` of the kinds `kinds` accepts, and
    /// the sequence the read covered through (see
    /// `WorkspaceRegistry::session_journal_kinds_after`).
    pub(crate) fn session_journal_kinds_after(
        &self,
        sequence: u64,
        through: u64,
        kinds: crate::workspace_registry::session_journal::kind_read::JournalKinds,
        limit: usize,
    ) -> anyhow::Result<(Vec<crate::workspace_registry::SessionJournalRecord>, u64)> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .session_journal_kinds_after(sequence, through, kinds, limit)
    }

    pub(crate) fn session_journal_reader(
        &self,
    ) -> anyhow::Result<Option<crate::workspace_registry::SessionJournalReader>> {
        let database_path = self
            .workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .session_journal_database_path();
        database_path
            .as_deref()
            .map(crate::workspace_registry::SessionJournalReader::open)
            .transpose()
    }

    pub(crate) fn shared_journal_enabled(&self) -> bool {
        self.journal_kernel.enabled()
    }

    pub(crate) fn shared_journal_epoch(&self) -> u64 {
        self.journal_kernel.epoch()
    }

    pub(crate) fn shared_journal_handle(&self) -> Arc<crate::journal_kernel::JournalKernel> {
        self.journal_kernel.clone()
    }

    #[cfg(test)]
    pub(crate) fn wait_for_shared_journal(&self, epoch: u64, timeout: Duration) -> u64 {
        self.journal_kernel.wait(epoch, timeout)
    }

    pub(crate) fn shared_journal_after(
        &self,
        sequence: u64,
        limit: usize,
    ) -> crate::journal_kernel::SharedJournalRead {
        self.journal_kernel.read_after(sequence, limit)
    }

    pub(crate) fn journal_producer_manifests(
        &self,
    ) -> anyhow::Result<Vec<crate::JournalProducerManifest>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .journal_producer_manifests()
    }

    pub(crate) fn userland_journal_producer_manifests(
        &self,
    ) -> anyhow::Result<Vec<crate::JournalProducerManifest>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .userland_journal_producer_manifests()
    }

    pub(crate) fn put_journal_producer(
        &self,
        manifest: &crate::JournalProducerManifest,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::JournalAppendCommit> {
        let prepared = crate::journal_kernel::JournalKernel::prepare_producer(manifest)?;
        let commit = self
            .workspace_registry
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .put_journal_producer(manifest, origin, idempotency_key)?;
        if !commit.replayed {
            // Installation is version-monotonic, so concurrent successful
            // updates cannot publish their compiled validators out of order.
            self.journal_kernel.install_prepared_producer(prepared);
            self.publish_journal_event();
        }
        Ok(commit)
    }

    pub(crate) fn append_journal_ingress(
        &self,
        ingress: &crate::JournalIngress,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<crate::JournalAppendCommit> {
        let validated = match self.journal_kernel.validate_ingress(ingress) {
            Ok(validated) => validated,
            Err(validation_error) => {
                // A receipt is authoritative for an exact retry. Its ingress
                // may name a superseded manifest after a producer upgrade,
                // while a new ingress must still pass current validation.
                let replay = {
                    let registry = self
                        .workspace_registry
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    registry.replay_journal_ingress(ingress, origin, idempotency_key)?
                };
                if let Some(commit) = replay {
                    return self.finish_journal_ingress(ingress, origin, idempotency_key, commit);
                }
                return Err(validation_error);
            }
        };
        // A hook that changes no durable state is answered from memory: no
        // journal row, no registry commit (`agent_hooks_at_rest.rs`).
        if let Some(commit) = self.answer_agent_hook_at_rest(ingress, origin, idempotency_key) {
            // Its time is live state; the journal gets one coalesced row for
            // all terminals when the interval passed.
            self.save_agent_activity(false);
            return Ok(commit);
        }
        // So is a plugin report that repeats what the roster holds from it
        // (`agent_plugin_reports_at_rest.rs`).
        if let Some(commit) =
            self.answer_agent_plugin_report_at_rest(ingress, origin, idempotency_key)
        {
            return Ok(commit);
        }
        let in_flight = self.agent_hook_in_flight(ingress);
        let plugin_in_flight = self.agent_plugin_report_in_flight(ingress);
        let appended = if self.journal_ingress.enabled() {
            self.journal_ingress.send_producer(
                ingress.clone(),
                validated,
                origin.into(),
                idempotency_key.into(),
            )
        } else {
            let appended = self
                .workspace_registry
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .append_journal_ingress(ingress, &validated, origin, idempotency_key);
            if appended.as_ref().is_ok_and(|commit| !commit.replayed) {
                self.publish_journal_event();
            }
            appended
        };
        let result = appended.as_ref().ok();
        self.note_agent_hook_result(ingress, result, in_flight.as_ref(), origin, idempotency_key);
        self.note_agent_plugin_report_result(ingress, result, plugin_in_flight.as_ref());
        self.finish_journal_ingress(ingress, origin, idempotency_key, appended?)
    }

    /// Delete the retry row the hook's journal commit staged, now that the
    /// hook needs no retry. Only the agent hook producer stages one, so other
    /// producers have nothing to delete. With the journal writer running the
    /// delete rides its next batch, with other requests' commits: committed
    /// on this thread it took the registry lock and waited for the writer's
    /// connection between batches, which halved the hook rate under
    /// concurrent hooks. The request still waits for it, so the row is gone
    /// when the hook answers, as before.
    fn clear_projected_agent_hook(
        &self,
        ingress: &crate::JournalIngress,
        origin: &str,
        idempotency_key: &str,
    ) -> anyhow::Result<()> {
        if ingress.producer_id != crate::AGENT_HOOK_PRODUCER_ID {
            return Ok(());
        }
        if self.journal_ingress.accepts_durable()
            && self
                .journal_ingress
                .send_durable(crate::journal_ingress::JournalIngressEvent::AgentHookCleared {
                    producer_id: ingress.producer_id.clone(),
                    origin: origin.to_owned(),
                    idempotency_key: idempotency_key.to_owned(),
                })
                .is_ok()
        {
            return Ok(());
        }
        // No writer (a start, a stop, an in-memory registry), or its batch
        // failed or timed out: delete here. The delete is idempotent, so one
        // that also commits later in a batch is harmless.
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear_agent_hook_pending(&ingress.producer_id, origin, idempotency_key)
    }

    pub(super) fn finish_journal_ingress(
        &self,
        ingress: &crate::JournalIngress,
        origin: &str,
        idempotency_key: &str,
        commit: crate::JournalAppendCommit,
    ) -> anyhow::Result<crate::JournalAppendCommit> {
        // Replayed journal commits still need projection reconciliation. A
        // process can crash after the durable journal commit and before the
        // in-memory/resource projection update. The sequence guard makes this
        // a no-op for already-applied events while allowing restart repair.
        if !commit.replayed {
            self.apply_agent_presence(ingress, commit.sequence);
        }
        if let Err(error) = self.apply_agent_hook_record(ingress, commit.sequence) {
            if agent_hook_terminal_gone(&error) {
                if let Err(_bookkeeping_error) =
                    self.clear_projected_agent_hook(ingress, origin, idempotency_key)
                {
                    self.report_internal_diagnostic("terminal-gone agent hook cleanup deferred");
                }
            } else {
                if let Err(_bookkeeping_error) = self
                    .workspace_registry
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .enqueue_agent_hook_pending(
                        &ingress.producer_id,
                        origin,
                        idempotency_key,
                        commit.sequence,
                        ingress,
                        AgentHookPendingFailure {
                            error: AGENT_HOOK_RETRY_ERROR,
                            retry_class: agent_hook_retry_class(&error),
                        },
                    )
                {
                    self.report_internal_diagnostic(
                        "durable agent hook receipt remains staged after retry bookkeeping failure",
                    );
                }
                // Each report of this terminal is a row while this waits:
                // the row's projection is the retry.
                self.note_agent_hook_projection_pending(ingress);
            }
        } else {
            if let Err(_bookkeeping_error) =
                self.clear_projected_agent_hook(ingress, origin, idempotency_key)
            {
                self.report_internal_diagnostic(
                    "agent hook projection applied; retry bookkeeping cleanup deferred",
                );
            }
            // After the clear of this row: ends the terminal's wait when no
            // projection of it is left to try.
            self.note_agent_hook_projected(ingress);
        }
        // A replayed plugin event can repair a projection after a process
        // crash between the durable journal commit and the in-memory fold.
        // Hook replay remains owned by its durable retry projector, while the
        // generic plugin envelope is safe to fold repeatedly because the
        // reducer fences by journal sequence and observed timestamp.
        let is_plugin_event = ingress.payload.get("format").and_then(Value::as_str)
            == Some(crate::journal_reducers::AGENT_PLUGIN_FORMAT);
        // A replay can follow a crash before either projection or reducer
        // side effects. The reducer cursor makes folding an already-applied
        // sequence a no-op, so replay every agent event and repair a missing
        // roster fold without duplicating live deltas.
        if !commit.replayed
            || is_plugin_event
            || ingress.producer_id == crate::agent_hooks::AGENT_HOOK_PRODUCER_ID
        {
            self.fold_agent_roster(ingress, &commit);
        }
        Ok(commit)
    }
}

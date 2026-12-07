//! Notifications: per-surface unread markers, posting (CLI, terminal, resource), the durable notification ledger, reads, acks and clears.

use super::*;
use cmux_json::JsonSet as _;

mod staged;
pub(super) use staged::StagedNotification;

/// How long after an agent's hooks report a turn's end an OSC 7501 finish
/// from its terminal is that same turn's (Claude Code writes its record about
/// 1 ms from its Stop hook).
const HOOK_FINISH_SPAN_MS: u64 = 10_000;

impl Mux {
    pub fn surface_notification(&self, surface: SurfaceId) -> Option<SurfaceNotification> {
        match self.terminal_of_surface(surface) {
            Some(terminal_id) => {
                self.terminal_notifications.lock().unwrap().get(&terminal_id).copied()
            }
            None => self.placement_notifications.lock().unwrap().get(&surface).copied(),
        }
    }

    /// The terminal `surface` shows (a tab or its runtime), or the content
    /// binding of a terminal tab whose host still adopts.
    fn terminal_of_surface(&self, surface: SurfaceId) -> Option<TerminalPublicId> {
        let state = self.state.lock().unwrap();
        match state.surfaces.get(&surface).or_else(|| state.terminal_runtime_by_id(surface)) {
            Some(runtime) => runtime.terminal_public_id().cloned(),
            None => match state.resource_indexes.content_ids.get(&surface) {
                Some(ContentPublicId::Terminal(terminal_id)) => Some(terminal_id.clone()),
                _ => None,
            },
        }
    }

    pub(crate) fn terminal_notification(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<SurfaceNotification> {
        self.terminal_notifications.lock().unwrap().get(terminal_id).copied()
    }

    pub fn surface_notifications(&self) -> HashMap<SurfaceId, SurfaceNotification> {
        let state = self.state.lock().unwrap();
        self.surface_notifications_in_state(&state)
    }

    /// Post a notification from the legacy `notify` verb. This is the same
    /// durable path as `notification.create`, under a fresh key, so remote
    /// subscribers of the resource feed and a restarted daemon see it too.
    #[cfg(test)]
    pub(crate) fn post_notification(
        &self,
        title: String,
        body: String,
        level: NotificationLevel,
        surface: Option<SurfaceId>,
    ) -> anyhow::Result<u64> {
        self.post_notification_as(
            &Actor::Daemon,
            title,
            body,
            level,
            surface,
            NotificationSource::Cli,
        )
    }

    /// A fresh notification that `actor` posts, with an explicit source.
    pub fn post_notification_as(
        &self,
        actor: &Actor,
        title: String,
        body: String,
        level: NotificationLevel,
        surface: Option<SurfaceId>,
        source: NotificationSource,
    ) -> anyhow::Result<u64> {
        let key = format!("notify-{}", crate::workspace_registry::new_uuid_v4());
        self.create_durable_notification(actor, &key, title, None, body, level, surface, source)?
            .context("fresh notify key unexpectedly replayed")
    }

    /// Post what a program in `surface`'s terminal asked for with OSC 9,
    /// OSC 777 or OSC 99, or an OSC 7501 record's alert. The terminal
    /// publisher calls this for what an output reader queued
    /// (`mux/terminal_publisher.rs`); the reader already applied the rate
    /// limit to all but a record's finish. Adoption and a terminal's first
    /// view post a record's alerts directly
    /// (`Surface::publish_pending_progress`).
    ///
    /// An OSC 7501 record's finish is dropped when the terminal's agent
    /// reports that turn through hooks (`hooks_report_turn_end`): the hook's
    /// own finish ("Antigravity finished", with the agent's last message,
    /// after its background work) is that turn's notification, and the
    /// record's would be a second banner for it. A finish that posts passes
    /// the rate limit here. The record's other alerts (a wait, a sign-in, a
    /// failure) always post.
    pub(crate) fn post_terminal_notifications(
        &self,
        surface: SurfaceId,
        notifications: Vec<crate::terminal_metadata::TerminalNotification>,
    ) {
        let hooks_report_turn = notifications.iter().any(|notification| notification.program_done)
            && self.hooks_report_turn_end(surface, crate::session_ledger::now_ms());
        for notification in notifications {
            if notification.program_done
                && (hooks_report_turn || !self.admit_program_finish(surface, &notification))
            {
                continue;
            }
            if self
                .post_notification_as(
                    &Actor::Daemon,
                    notification.title,
                    notification.body,
                    notification.level,
                    Some(surface),
                    NotificationSource::Terminal,
                )
                .is_err()
            {
                self.report_internal_diagnostic("terminal notification not posted");
            }
        }
    }

    /// Whether an agent's hooks report the turn an OSC 7501 finish on
    /// `surface`'s terminal at `now_ms` ends. The terminal's agent record
    /// comes from hooks, and either that turn is open (working or waiting, in
    /// a hook session that has not ended), or the hooks reported its end
    /// within `HOOK_FINISH_SPAN_MS`. A program that finishes later in the same
    /// terminal (the agent quit; a hook session that never sent its end) is
    /// not covered, and its finish posts.
    fn hooks_report_turn_end(&self, surface: SurfaceId, now_ms: u64) -> bool {
        let Some(terminal) = self.terminal_of_surface(surface) else { return false };
        let live_session = self
            .agent_hook_fences
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&terminal)
            .is_some_and(|fence| !fence.ended);
        let records = self.agent_records.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(record) =
            records.get(&terminal).filter(|record| record.source == AgentSource::Hook)
        else {
            return false;
        };
        match record.state {
            AgentState::Working | AgentState::Blocked => live_session,
            AgentState::Idle | AgentState::Done => {
                now_ms.saturating_sub(record.since_ms) <= HOOK_FINISH_SPAN_MS
            }
            AgentState::Unknown => false,
        }
    }

    /// `Surface::admit_program_finish` for `surface`, when it is a terminal.
    fn admit_program_finish(
        &self,
        surface: SurfaceId,
        notification: &crate::terminal_metadata::TerminalNotification,
    ) -> bool {
        let runtime = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state.surfaces.get(&surface).or_else(|| state.terminal_runtime_by_id(surface)).cloned()
        };
        runtime.is_none_or(|runtime| runtime.admit_program_finish(notification))
    }

    /// A bell (BEL) in `surface`'s terminal marks its tab for attention like a
    /// notification (cx-on7iu, Lawrence 2026-10-14: a terminal bell must mark the
    /// sidebar row like a notification). It is a mark, not an alert: no desktop
    /// banner or sound (`desktop: false`), and none while the terminal still has
    /// an unread notification, so a program that rings in a loop marks its tab
    /// once and never pushes real notifications out of the ledger. The terminal's
    /// reader also posts at most one per cooldown (`PendingBells`).
    pub(crate) fn post_bell_notification(&self, surface: SurfaceId) {
        if self.surface_notification(surface).is_some_and(|marker| marker.unread) {
            return;
        }
        let key = format!("bell-{}", crate::workspace_registry::new_uuid_v4());
        if self
            .create_durable_notification_with(
                &Actor::Daemon,
                &key,
                "Bell".to_string(),
                None,
                String::new(),
                NotificationLevel::Info,
                Some(surface),
                NotificationSource::Terminal,
                false,
            )
            .is_err()
        {
            self.report_internal_diagnostic("bell notification not posted");
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn post_resource_notification(
        &self,
        public_id: NotificationPublicId,
        title: String,
        subtitle: Option<String>,
        body: String,
        level: NotificationLevel,
        surface: Option<SurfaceId>,
        terminal_id: Option<TerminalPublicId>,
        workspace_id: Option<WorkspacePublicId>,
        created_at_ms: u64,
        source: NotificationSource,
        desktop: bool,
        reply: bool,
    ) -> u64 {
        let id = self.next_notification_id();
        // Who holds the terminal now: a reply typed into it later must reach this same program.
        let poster = surface.and_then(|surface| self.surface(surface)).and_then(|surface| {
            NotificationPoster::of_terminal(
                surface.process_id()?,
                crate::platform::foreground_leader,
                crate::platform::process_executable,
            )
        });
        self.notification_posts.lock().unwrap_or_else(PoisonError::into_inner).insert(
            public_id.clone(),
            NotificationPost { notification: id, poster, delivery: None },
        );
        {
            const NOTIFICATION_LEDGER_CAPACITY: usize = 256;
            let mut ledger = self.notification_ledger.lock().unwrap();
            ledger.push_back(ResourceNotification {
                id: public_id,
                title,
                subtitle,
                body,
                level,
                terminal_id,
                workspace_id,
                created_at_ms,
                source,
                surface,
                desktop,
                reply,
            });
            let mut evicted = Vec::new();
            while ledger.len() > NOTIFICATION_LEDGER_CAPACITY {
                if let Some(old) = ledger.pop_front() {
                    evicted.push(old.id);
                }
            }
            if !evicted.is_empty() {
                let mut posts =
                    self.notification_posts.lock().unwrap_or_else(PoisonError::into_inner);
                for id in &evicted {
                    posts.remove(id);
                }
                drop(posts);
                let mut reads = self.notification_reads.lock().unwrap();
                for id in &evicted {
                    reads.remove(id);
                }
                self.notification_read_prunes.lock().unwrap().extend(evicted);
            }
        }
        // The ring and the `notification` event follow the commit
        // (`commit_notification_effect`), under the feed lock with the item.
        id
    }

    pub fn resource_notifications(&self, limit: usize) -> Vec<ResourceNotification> {
        let mut notifications = self
            .notification_ledger
            .lock()
            .unwrap()
            .iter()
            .rev()
            .take(limit.min(256))
            .cloned()
            .collect::<Vec<_>>();
        let state = self.state.lock().unwrap();
        for notification in &mut notifications {
            if let Some(terminal_id) = &notification.terminal_id {
                notification.surface = state
                    .placements_of_content(&ContentPublicId::Terminal(terminal_id.clone()))
                    .first()
                    .copied()
                    .or_else(|| state.terminal_catalog.get(terminal_id).map(|surface| surface.id));
            }
        }
        notifications
    }

    /// The event number and poster of a ledger row this run posted; `None`
    /// for a row restored from disk or evicted.
    pub fn notification_post(
        &self,
        notification: &NotificationPublicId,
    ) -> Option<NotificationPost> {
        self.notification_posts
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(notification)
            .cloned()
    }

    /// Keep the app's report of what it did with the banner of the row whose
    /// `notification` event number is `notification`. Memory only, dropped with the
    /// row's post. Errs when no row this run posted has that number.
    pub fn record_notification_delivery(
        &self,
        notification: u64,
        desktop: NotificationDesktopOutcome,
        reason: Option<&'static str>,
        at_ms: u64,
    ) -> anyhow::Result<NotificationPublicId> {
        let mut posts = self.notification_posts.lock().unwrap_or_else(PoisonError::into_inner);
        let (id, post) = posts
            .iter_mut()
            .find(|(_, post)| post.notification == notification)
            .ok_or_else(|| anyhow::anyhow!("no notification {notification} posted this run"))?;
        post.delivery = Some(NotificationDelivery { desktop, reason, at_ms });
        Ok(id.clone())
    }

    /// Client ids that acknowledged `notification`, sorted and unique.
    pub fn notification_read_by(&self, notification: &NotificationPublicId) -> Vec<String> {
        self.notification_reads
            .lock()
            .unwrap()
            .get(notification)
            .map(|clients| clients.iter().cloned().collect())
            .unwrap_or_default()
    }

    /// The public snapshot row for one ledger entry. Every producer of a
    /// `notification` resource value goes through here so create results,
    /// acknowledgement deltas, and session snapshots cannot drift.
    pub(crate) fn notification_snapshot_value(
        &self,
        notification: &ResourceNotification,
        session_id: &SessionPublicId,
        read_by: &[String],
    ) -> Value {
        let unread = notification
            .terminal_id
            .as_ref()
            .and_then(|terminal_id| self.terminal_notification(terminal_id))
            .is_some_and(|marker| marker.unread);
        let mut value = serde_json::json!({
            "id": notification.id,
            "session_id": session_id,
            "title": notification.title,
            "body": notification.body,
            "level": notification.level.as_str(),
            "created_at_ms": notification.created_at_ms.to_string(),
            "unread": unread,
            "read_by": read_by,
        });
        if let Some(terminal_id) = &notification.terminal_id {
            value.set("terminal_id", serde_json::json!(terminal_id));
        }
        if let Some(subtitle) = &notification.subtitle {
            value.set("subtitle", serde_json::json!(subtitle));
        }
        // Stored under `extra`, which every registry schema already accepts,
        // so a downgraded daemon still opens the receipt.
        value.set("extra", serde_json::json!({"source": notification.source.as_str()}));
        if let Some(workspace) = &notification.workspace_id {
            value.set_path(&["extra", "workspace_id"], serde_json::json!(workspace));
        }
        value
    }

    /// The snapshot row of a notification being created. Its ring goes up
    /// in the commit (`commit_notification_effect`), after this value is
    /// built, so a terminal's new notification is unread here explicitly.
    pub(crate) fn created_notification_value(
        &self,
        notification: &ResourceNotification,
        session_id: &SessionPublicId,
    ) -> Value {
        let mut value = self.notification_snapshot_value(notification, session_id, &[]);
        value.set("unread", Value::Bool(notification.terminal_id.is_some()));
        // A non-terminal tab (an agent chat) is named by its content, so a
        // restart finds the tab again to dedupe and acknowledge against.
        if notification.terminal_id.is_none()
            && let Some(surface) = notification.surface
            && let Some(ContentPublicId::Browser(browser)) = self
                .state
                .lock()
                .unwrap()
                .surfaces
                .get(&surface)
                .and_then(|surface| surface.resource_identity())
                .map(|identity| identity.content_id.clone())
        {
            value.set_path(&["extra", "browser_id"], serde_json::json!(browser));
        }
        value
    }

    /// Post a notification through the durable `notification.create` effect
    /// path under a caller-owned idempotency key. Replaying the same key
    /// returns `None` without posting again, so journal-driven producers
    /// (agent hooks) and the legacy `notify` verb share one durable ledger
    /// with the resource API and survive a daemon restart. A fresh post
    /// returns the session-local legacy notification id.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn create_durable_notification(
        &self,
        actor: &Actor,
        idempotency_key: &str,
        title: String,
        subtitle: Option<String>,
        body: String,
        level: NotificationLevel,
        surface: Option<SurfaceId>,
        source: NotificationSource,
    ) -> anyhow::Result<Option<u64>> {
        self.create_durable_notification_with(
            actor,
            idempotency_key,
            title,
            subtitle,
            body,
            level,
            surface,
            source,
            true,
        )
    }

    /// `create_durable_notification` with `desktop`: false records the
    /// notification and its unread mark with no desktop banner (a bell).
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn create_durable_notification_with(
        &self,
        actor: &Actor,
        idempotency_key: &str,
        title: String,
        subtitle: Option<String>,
        body: String,
        level: NotificationLevel,
        surface: Option<SurfaceId>,
        source: NotificationSource,
        desktop: bool,
    ) -> anyhow::Result<Option<u64>> {
        let staged = self.stage_durable_notification(
            actor,
            idempotency_key,
            title,
            subtitle,
            body,
            level,
            surface,
            source,
            desktop,
        )?;
        staged.map(|staged| self.commit_staged_notification(staged)).transpose()
    }

    /// Delete durable read marks for evicted notifications that the committed
    /// receipts no longer retain. Called after a notification create commits;
    /// ids still retained durably stay queued for a later create.
    pub(crate) fn prune_evicted_notification_reads(&self) {
        let candidates = std::mem::take(&mut *self.notification_read_prunes.lock().unwrap());
        if candidates.is_empty() {
            return;
        }
        let remaining =
            match self.workspace_registry.lock().unwrap().prune_notification_reads(&candidates) {
                Ok(remaining) => remaining,
                Err(_) => {
                    self.report_internal_diagnostic("notification read-mark prune deferred");
                    candidates
                }
            };
        if !remaining.is_empty() {
            self.notification_read_prunes.lock().unwrap().extend(remaining);
        }
    }

    /// Record that `client_id` read `notifications`. Unknown ids are reported,
    /// not rejected: a bounded ledger may have evicted them, and an
    /// acknowledgement of something already gone is complete by definition.
    /// The refreshed rows are published as one resource revision so every
    /// subscribed client converges on the same `read_by` sets.
    pub(crate) fn ack_notifications(
        &self,
        mutation: &WorkspaceMutation,
        expected_revision: Option<u64>,
        client_id: &str,
        notifications: &[NotificationPublicId],
    ) -> anyhow::Result<ResourcePatchCommit> {
        const OPERATION: &str = "notification.ack";
        validate_client_id(client_id)?;
        let fingerprint = serde_json::json!({
            "operation": OPERATION,
            "client_id": client_id,
            "notifications": notifications,
        });
        let mut registry = self.workspace_registry.lock().unwrap();
        if let Some(replay) = registry.replay_resource_patch(mutation, OPERATION, &fingerprint)? {
            return Ok(replay);
        }
        let session_id = registry.session_id().clone();
        let mut acknowledged: Vec<NotificationPublicId> = Vec::new();
        let mut unknown: Vec<NotificationPublicId> = Vec::new();
        let mut deltas = Vec::new();
        {
            let ledger = self.notification_ledger.lock().unwrap();
            let reads = self.notification_reads.lock().unwrap();
            for id in notifications {
                if acknowledged.contains(id) || unknown.contains(id) {
                    continue;
                }
                match ledger.iter().find(|entry| &entry.id == id) {
                    Some(entry) => {
                        let mut read_by = reads.get(id).cloned().unwrap_or_default();
                        read_by.insert(client_id.to_string());
                        let read_by = read_by.into_iter().collect::<Vec<_>>();
                        let value = self.notification_snapshot_value(entry, &session_id, &read_by);
                        deltas.push(serde_json::json!({
                            "kind":"upsert",
                            "sequence":0,
                            "resource":"notification",
                            "id":id,
                            "value":value,
                        }));
                        acknowledged.push(id.clone());
                    }
                    None => unknown.push(id.clone()),
                }
            }
        }
        let result = serde_json::json!({
            "client_id": client_id,
            "acknowledged": acknowledged,
            "unknown": unknown,
        });
        let commit = registry.commit_notification_ack(
            mutation,
            &fingerprint,
            expected_revision,
            client_id,
            &acknowledged,
            now_ms(),
            &result,
            &Value::Array(deltas),
        )?;
        if !commit.replayed {
            {
                let mut reads = self.notification_reads.lock().unwrap();
                for id in &acknowledged {
                    reads.entry(id.clone()).or_default().insert(client_id.to_string());
                }
            }
            self.state.lock().unwrap().resource_revision = commit.revision;
        }
        drop(registry);
        if !commit.replayed {
            self.publish_resource_event();
        }
        Ok(commit)
    }

    /// Remove retained notifications, for one terminal or the whole session.
    /// This is the source-of-truth form of a local `cmux notify --clear`: the
    /// rows leave the ledger, their durable receipts are masked by a clear
    /// record, every client receives a delete delta, and the console marker
    /// for the terminal is dropped.
    /// `clear_notifications_in` for one terminal or the session (tests).
    #[cfg(test)]
    pub(crate) fn clear_notifications(
        &self,
        mutation: &WorkspaceMutation,
        expected_revision: Option<u64>,
        terminal_id: Option<&TerminalPublicId>,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let scope = match terminal_id {
            Some(terminal) => NotificationClearScope::Terminal(terminal),
            None => NotificationClearScope::Session,
        };
        self.clear_notifications_in(mutation, expected_revision, scope)
    }

    /// `clear_notifications` for one terminal, one workspace (its own rows
    /// and those of every terminal and tab it shows), or the whole session.
    /// A workspace that is not in this session is an error.
    pub(crate) fn clear_notifications_in(
        &self,
        mutation: &WorkspaceMutation,
        expected_revision: Option<u64>,
        scope: NotificationClearScope<'_>,
    ) -> anyhow::Result<ResourcePatchCommit> {
        let workspace_members = match scope {
            NotificationClearScope::Workspace(workspace) => Some(
                self.workspace_notification_members(workspace)
                    .with_context(|| format!("unknown workspace {}", workspace.as_str()))?,
            ),
            _ => None,
        };
        // A one-row clear resolves its row's source under the feed lock: a
        // notification of that source commits its ledger row before its ring
        // and item, so a post racing the clear is either seen (its source
        // keeps its marker) or rings after the clear.
        let resolve = || match scope {
            NotificationClearScope::Notification(notification) => {
                Some(self.notification_row_members(notification))
            }
            _ => workspace_members,
        };
        // The clear reads the cleared scope's local items (every item for a
        // session-wide clear) in its transaction, and drops the rings, under
        // the feed lock (mux/feed_local.rs).
        let mut committed = None;
        let ringing = self.ringing_tabs();
        let cleared = |members: &Option<WorkspaceNotificationMembers>,
                       item: &cmux_feed_core::Item| {
            ClearedScope { scope, members: members.as_ref() }.covers_item(item)
        };
        let wrote = self.read_feed_items_resolved(resolve, cleared, |members, extra, feed| {
            let cleared_scope = ClearedScope { scope, members: members.as_ref() };
            let commit = self.apply_notification_clear(
                mutation,
                expected_revision,
                &cleared_scope,
                extra,
                feed,
            )?;
            let applied = !commit.replayed;
            committed = Some(commit);
            Ok(applied)
        })?;
        let commit = committed.context("notification clear did not run")?;
        if !commit.replayed {
            self.emit_rings_cleared(ringing);
            self.publish_resource_event();
        }
        if wrote {
            self.publish_journal_event();
        }
        Ok(commit)
    }

    /// The terminals and the tabs without a terminal whose ring is up: as many as ring, never
    /// the session.
    fn ringing_tabs(&self) -> (Vec<TerminalPublicId>, Vec<SurfaceId>) {
        let terminals = self
            .terminal_notifications
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .keys()
            .cloned()
            .collect();
        let surfaces = self
            .placement_notifications
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .keys()
            .copied()
            .collect();
        (terminals, surfaces)
    }

    /// Tells subscribers which rings a clear took down: `tab-changed` for each tab that showed
    /// one of `before` and shows none now. A ring is a marker on a tab and nothing else in the
    /// tree reads it, so those deltas are the whole change; a clear that took no ring down
    /// sends none. This sent `tree-changed` for every clear, which makes a delta client read
    /// the whole tree again (see `emit_notification_ring_changed`).
    fn emit_rings_cleared(&self, before: (Vec<TerminalPublicId>, Vec<SurfaceId>)) {
        let (terminals, surfaces) = before;
        // The marker lock is released before the state is read: the tree's decorations take
        // them in the other order (state, then markers).
        let gone: Vec<TerminalPublicId> = {
            let up = self
                .terminal_notifications
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            terminals.into_iter().filter(|terminal| !up.contains_key(terminal)).collect()
        };
        let mut placements: Vec<SurfaceId> = self.with_state(|state| {
            gone.into_iter()
                .flat_map(|terminal| {
                    state.placements_of_content(&ContentPublicId::Terminal(terminal)).to_vec()
                })
                .collect()
        });
        {
            let up = self
                .placement_notifications
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            placements.extend(surfaces.into_iter().filter(|surface| !up.contains_key(surface)));
        }
        for placement in placements {
            self.emit_tab_changed(placement);
        }
    }

    /// The `notification.clear` commit and its in-memory side; the caller
    /// holds the feed lock. `feed` is the feed after the clear's reads: a
    /// ring stays while an item it follows stays unread (moving, or owned
    /// elsewhere), as the tab ack keeps it.
    fn apply_notification_clear(
        &self,
        mutation: &WorkspaceMutation,
        expected_revision: Option<u64>,
        cleared_scope: &ClearedScope<'_>,
        extra: Option<crate::workspace_registry::RegistryTransactionWrite<'_>>,
        feed: &cmux_feed_core::Feed,
    ) -> anyhow::Result<ResourcePatchCommit> {
        const OPERATION: &str = "notification.clear";
        let terminal_id = match cleared_scope.scope {
            NotificationClearScope::Terminal(terminal) => Some(terminal),
            _ => None,
        };
        // A terminal or session clear keeps the fingerprint it always had, so
        // a retried key from an older daemon still replays.
        let mut fingerprint = serde_json::json!({
            "operation": OPERATION,
            "terminal_id": terminal_id,
        });
        match cleared_scope.scope {
            NotificationClearScope::Workspace(workspace) => {
                fingerprint.set("workspace_id", serde_json::json!(workspace));
            }
            NotificationClearScope::Notification(notification) => {
                fingerprint.set("notification_id", serde_json::json!(notification));
            }
            NotificationClearScope::Session | NotificationClearScope::Terminal(_) => {}
        }
        let mut registry =
            self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(replay) = registry.replay_resource_patch(mutation, OPERATION, &fingerprint)? {
            return Ok(replay);
        }
        let candidates: Vec<NotificationPublicId> = {
            let ledger =
                self.notification_ledger.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            ledger
                .iter()
                .filter(|entry| cleared_scope.covers_entry(entry))
                .map(|entry| entry.id.clone())
                .collect()
        };
        // Only durably committed rows are cleared. A row whose create receipt
        // is still in flight stays, so the clear cannot mask a receipt that
        // commits after it (the registry lock held here serializes the two).
        let cleared = registry.committed_notification_ids(&candidates)?;
        let deltas = cleared
            .iter()
            .map(|id| {
                serde_json::json!({
                    "kind":"delete",
                    "sequence":0,
                    "resource":"notification",
                    "id":id,
                })
            })
            .collect::<Vec<_>>();
        let result = serde_json::json!({ "cleared": cleared });
        let commit = registry.commit_notification_clear(
            mutation,
            &fingerprint,
            expected_revision,
            &cleared,
            &result,
            &Value::Array(deltas),
            extra,
        )?;
        if !commit.replayed {
            {
                let mut ledger = self
                    .notification_ledger
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                ledger.retain(|entry| !cleared.contains(&entry.id));
            }
            {
                let mut reads = self
                    .notification_reads
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                for id in &cleared {
                    reads.remove(id);
                }
            }
            {
                // A cleared row is never evicted, so its post goes here or never.
                let mut posts =
                    self.notification_posts.lock().unwrap_or_else(PoisonError::into_inner);
                for id in &cleared {
                    posts.remove(id);
                }
            }
            let unread = feed.items().filter(|item| item.is_unread()).collect::<Vec<_>>();
            let terminal_unread = |terminal: &TerminalPublicId| {
                unread
                    .iter()
                    .any(|item| item.context.terminal.as_deref() == Some(terminal.as_str()))
            };
            let tab_unread = |tabs: &HashMap<SurfaceId, TabPublicId>, surface: &SurfaceId| {
                tabs.get(surface).is_some_and(|tab| {
                    unread.iter().any(|item| {
                        item.context.terminal.is_none()
                            && item.context.tab.as_deref() == Some(tab.as_str())
                    })
                })
            };
            match (cleared_scope.scope, cleared_scope.members) {
                (NotificationClearScope::Terminal(terminal_id), _)
                    if !terminal_unread(terminal_id) =>
                {
                    self.terminal_notifications
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .remove(terminal_id);
                }
                (NotificationClearScope::Terminal(_), _) => {}
                (
                    NotificationClearScope::Workspace(_) | NotificationClearScope::Notification(_),
                    Some(members),
                ) => {
                    self.terminal_notifications
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .retain(|terminal, _| {
                            !members.terminals.contains(terminal) || terminal_unread(terminal)
                        });
                    self.placement_notifications
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .retain(|surface, _| {
                            !members.surfaces.contains(surface)
                                || tab_unread(&members.tabs, surface)
                        });
                }
                (
                    NotificationClearScope::Workspace(_) | NotificationClearScope::Notification(_),
                    None,
                ) => {}
                (NotificationClearScope::Session, _) => {
                    let tabs = self.with_state(|state| state.resource_indexes.tab_ids.clone());
                    self.terminal_notifications
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .retain(|t, _| terminal_unread(t));
                    self.placement_notifications
                        .lock()
                        .unwrap()
                        .retain(|surface, _| tab_unread(&tabs, surface));
                }
            }
            self.state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .resource_revision = commit.revision;
        }
        drop(registry);
        Ok(commit)
    }
}

/// What a `notification.clear` removes.
#[derive(Debug, Clone, Copy)]
pub(crate) enum NotificationClearScope<'a> {
    /// Every retained notification of the session.
    Session,
    /// One terminal's notifications.
    Terminal(&'a TerminalPublicId),
    /// One workspace's: its terminal-less rows (`notify --workspace`) and
    /// those of every terminal and tab it shows.
    Workspace(&'a WorkspacePublicId),
    /// One ledger row by its id (the notifications panel's Clear on a row,
    /// which has no terminal when an agent chat or a view posted it).
    Notification(&'a NotificationPublicId),
}

/// The terminals, views and tabs one workspace shows, read before the clear
/// takes the feed and registry locks.
#[derive(Debug, Default)]
pub(crate) struct WorkspaceNotificationMembers {
    terminals: HashSet<TerminalPublicId>,
    surfaces: HashSet<SurfaceId>,
    tabs: HashMap<SurfaceId, TabPublicId>,
}

/// A clear's scope with the members a workspace scope resolved to.
struct ClearedScope<'a> {
    scope: NotificationClearScope<'a>,
    members: Option<&'a WorkspaceNotificationMembers>,
}

impl ClearedScope<'_> {
    fn covers_entry(&self, entry: &ResourceNotification) -> bool {
        match self.scope {
            NotificationClearScope::Session => true,
            NotificationClearScope::Terminal(terminal) => {
                entry.terminal_id.as_ref() == Some(terminal)
            }
            NotificationClearScope::Notification(notification) => entry.id == *notification,
            NotificationClearScope::Workspace(workspace) => {
                entry.workspace_id.as_ref() == Some(workspace)
                    || entry.terminal_id.as_ref().is_some_and(|terminal| {
                        self.members.is_some_and(|members| members.terminals.contains(terminal))
                    })
                    || entry.surface.is_some_and(|surface| {
                        self.members.is_some_and(|members| members.surfaces.contains(&surface))
                    })
            }
        }
    }

    fn covers_item(&self, item: &cmux_feed_core::Item) -> bool {
        let terminal = item.context.terminal.as_deref();
        match self.scope {
            NotificationClearScope::Session => true,
            NotificationClearScope::Terminal(wanted) => terminal == Some(wanted.as_str()),
            // A one-row clear's members are the row's terminal or tab only when it is that
            // source's last row: its unread items go with it, so the tab's ring does too.
            NotificationClearScope::Workspace(_) | NotificationClearScope::Notification(_) => {
                self.members.is_some_and(|members| {
                    terminal.is_some_and(|terminal| {
                        members.terminals.iter().any(|known| known.as_str() == terminal)
                    }) || item
                        .context
                        .tab
                        .as_deref()
                        .is_some_and(|tab| members.tabs.values().any(|known| known.as_str() == tab))
                })
            }
        }
    }
}

impl Mux {
    /// What a one-row clear of `notification` reads with it: the row's
    /// terminal, or its view and tab for a row without one, when no other
    /// ledger row of that source remains; else nothing (its marker stays).
    pub(crate) fn notification_row_members(
        &self,
        notification: &NotificationPublicId,
    ) -> WorkspaceNotificationMembers {
        let mut members = WorkspaceNotificationMembers::default();
        let source = {
            let ledger = self.notification_ledger.lock().unwrap();
            let Some(row) = ledger.iter().find(|entry| entry.id == *notification) else {
                return members;
            };
            let same_source = |entry: &ResourceNotification| match &row.terminal_id {
                Some(terminal) => entry.terminal_id.as_ref() == Some(terminal),
                None => {
                    entry.terminal_id.is_none()
                        && row.surface.is_some()
                        && entry.surface == row.surface
                }
            };
            if ledger.iter().any(|entry| entry.id != row.id && same_source(entry)) {
                return members;
            }
            (row.terminal_id.clone(), row.surface)
        };
        match source {
            (Some(terminal), _) => {
                members.terminals.insert(terminal);
            }
            (None, Some(surface)) => {
                members.surfaces.insert(surface);
                let tab =
                    self.with_state(|state| state.resource_indexes.tab_ids.get(&surface).cloned());
                if let Some(tab) = tab {
                    members.tabs.insert(surface, tab);
                }
            }
            (None, None) => {}
        }
        members
    }

    /// The terminals, views and tabs `workspace` shows; None when it is not
    /// a workspace of this session.
    pub(crate) fn workspace_notification_members(
        &self,
        workspace: &WorkspacePublicId,
    ) -> Option<WorkspaceNotificationMembers> {
        self.with_state(|state| {
            let id =
                state.workspaces.iter().find(|candidate| candidate.public_id == *workspace)?.id;
            let mut members = WorkspaceNotificationMembers::default();
            for (surface_id, surface) in &state.surfaces {
                if Self::workspace_for_surface_in_state(state, *surface_id) != Some(id) {
                    continue;
                }
                members.surfaces.insert(*surface_id);
                if let Some(terminal) = surface.terminal_public_id() {
                    members.terminals.insert(terminal.clone());
                }
                if let Some(tab) = state.resource_indexes.tab_ids.get(surface_id) {
                    members.tabs.insert(*surface_id, tab.clone());
                }
            }
            Some(members)
        })
    }
}

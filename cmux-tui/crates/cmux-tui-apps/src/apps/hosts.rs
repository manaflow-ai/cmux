//! Host process lifecycle and mounts: lazy start on the first mount or run,
//! idle stop through a one-shot timer after the last mount closes, crash
//! restart after `Backoff` (mounts survive and re-render with `reset`),
//! restart with a new grant, and the messages a host sends.
//!
//! Messages to a host are queued under the supervisor lock
//! (`HostProcess::send` never blocks), so `init` always precedes the mounts
//! and runs that follow it, whichever thread asked.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_app_host::{FromHost, ToHost};
use serde_json::{Value, json};

use super::grants::Grant;
use super::host::{Exit, HostProcess};
use super::mirror::Origin;
use super::supervisor::{
    ApiError, HostKey, HostState, Inner, MAX_CRASHES, Mount, MountKey, Out, Responder, Supervisor,
};
use super::timer::TimerId;
use crate::backoff::Backoff;
use cmux_json::JsonSet as _;

/// A host that stays up this long after `ready` counts as healthy: its next
/// crash starts the backoff over.
const HEALTHY_AFTER: Duration = Duration::from_secs(30);
/// Daemon event subscriptions one host may hold.
const MAX_SUBSCRIPTIONS: usize = 256;

impl Supervisor {
    /// `apps-mount` from no gesture: what an app, a script or a test asks.
    /// Only the tests call it; the daemon passes its origin to `mount_as`.
    #[cfg(test)]
    pub fn mount(
        &self,
        client: u64,
        mount_id: &str,
        app: &str,
        interface: &str,
        context: Value,
    ) -> Result<Value, ApiError> {
        self.mount_as(client, mount_id, app, interface, context, Origin::Script)
    }

    /// `apps-mount`. `context.preview = true` runs an app that is not
    /// installed with no grants and no storage (store previews).
    /// `context.surface = "overlay"` opens the app's overlay, which only the
    /// person's own gesture (`origin` user) may do (`overlay.rs`).
    pub fn mount_as(
        &self,
        client: u64,
        mount_id: &str,
        app: &str,
        interface: &str,
        context: Value,
        origin: Origin,
    ) -> Result<Value, ApiError> {
        if mount_id.is_empty() || mount_id.len() > 128 {
            return Err(ApiError::new("bad-request", "mount_id must be 1 to 128 bytes"));
        }
        let preview = context.get("preview").and_then(Value::as_bool) == Some(true);
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let package = inner
                .catalog
                .packages
                .get(app)
                .ok_or_else(|| ApiError::new("apps.unknown", "no such app"))?;
            super::overlay::admit(package, interface, &context, origin)?;
            let export = package.export_for(interface).ok_or_else(|| {
                ApiError::new(
                    "apps.interface",
                    format!("{app} does not implement {interface} with a scene export"),
                )
            })?;
            let record = inner.mirror.apps.get(app);
            let installed = record.is_some_and(|r| r.installed);
            // Disabled overrides everything, previews included (V9).
            if installed && !record.is_some_and(|r| r.enabled) {
                return Err(ApiError::new("apps.disabled", "the app is disabled"));
            }
            if !preview && !installed {
                return Err(ApiError::new("apps.notInstalled", "the app is not installed"));
            }
            // Safe mode: no host, no stream, no mount; the place shows its
            // native view (R5).
            if super::safe_mode_bisect::held_off(&inner, app)
                && super::safe_mode::holds_off(package)
            {
                return Err(ApiError::new("apps.safe_mode", super::safe_mode::OFF));
            }
            // Paused by its budget: no host until Resume (budget.rs).
            if !preview && inner.ladders.get(app).is_some_and(|l| l.paused.is_some()) {
                return Err(ApiError::new("apps.paused", super::budget::PAUSED));
            }
            if self.config.host_binary.is_none() {
                return Err(ApiError::new("apps.unavailable", "this daemon has no app host"));
            }
            // A widget's context is built here from its spec and the layout (`widgets.rs`).
            let widget_spec = (interface == super::widgets::INTERFACE).then(|| {
                package
                    .manifest
                    .pointer("/implements")
                    .and_then(|i| i.get(super::widgets::INTERFACE))
                    .map(super::widgets::Spec::from_entry)
            });
            let (context, widget) = match widget_spec {
                Some(spec) => {
                    let spec = spec.ok_or_else(|| {
                        ApiError::new("apps.interface", format!("{app} has no widget"))
                    })?;
                    let layout = self.widget_layout_locked(&mut inner);
                    let (context, mut widget) =
                        super::widgets::mount_context(app, &spec, &context, layout)?;
                    inner.widgets.next_epoch = inner.widgets.next_epoch.wrapping_add(1);
                    widget.epoch = inner.widgets.next_epoch;
                    (context, Some(widget))
                }
                None => (context, None),
            };
            let key = MountKey { client, mount_id: mount_id.to_string() };
            // A view mounted again under its id (Reload) keeps its old scene
            // on screen until this one: its first scene replaces it.
            let replacing = inner.mounts.contains_key(&key);
            // A Reload keeps the pane's open (`pane_flow.rs`): it binds again below.
            inner.pane_opens.detach(&key);
            let mut context = context;
            // A Reload keeps the view's kept state (`view_state.rs`).
            super::view_state::carry(inner.mounts.get(&key), app, &export, &mut context);
            let mut outs = self.unmount_locked(&mut inner, &key);
            let host_key = HostKey { app: app.to_string(), preview };
            self.pane_mount_bind_locked(&mut inner, &key, &host_key, interface, &mut context);
            if !preview {
                self.note_launch_mount_locked(&mut inner, app);
            }
            let mut budget = super::budget::MountBudget::default();
            if widget.is_some() {
                budget.quiet_after(
                    super::widgets::QUIET_INTERVAL,
                    Instant::now(),
                    super::widgets::SETTLE,
                );
            }
            let ticks = widget.is_some();
            inner.mounts.insert(
                key.clone(),
                Mount {
                    host: host_key.clone(),
                    interface: interface.to_string(),
                    export: export.clone(),
                    context: context.clone(),
                    reset: replacing,
                    budget,
                    widget,
                },
            );
            if ticks {
                self.schedule_tick_locked(&mut inner, &key);
            }
            outs.extend(self.revive_host_locked(&mut inner, &host_key, |process| {
                process.send(&ToHost::Mount { mount: key.wire(), export, ctx: context });
            }));
            outs
        };
        self.emit(outs);
        Ok(json!({}))
    }

    /// Makes sure a process will serve `key`. A running host gets `deliver`
    /// at once; a new or restarting host gets the work when it spawns
    /// (mounts are re-sent from the mount table, runs from `queued_runs`).
    pub(super) fn revive_host_locked(
        &self,
        inner: &mut Inner,
        key: &HostKey,
        deliver: impl FnOnce(&HostProcess),
    ) -> Vec<Out> {
        if !inner.hosts.contains_key(key) {
            inner.hosts.insert(key.clone(), new_host());
            return self.spawn_locked(inner, key);
        }
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        if let Some(timer) = host.idle.take() {
            self.timers.cancel(timer);
        }
        match (host.state, host.process.clone()) {
            (HostState::Starting | HostState::Running, Some(process)) => deliver(&process),
            // An idle stop in flight becomes a restart that re-sends everything.
            (HostState::Stopping, Some(_)) => host.state = HostState::Restarting,
            // Restarting or waiting for the crash backoff: spawn re-sends.
            _ => {}
        }
        vec![]
    }

    pub fn unmount(&self, client: u64, mount_id: &str) -> Result<Value, ApiError> {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let key = MountKey { client, mount_id: mount_id.to_string() };
            if !inner.mounts.contains_key(&key) {
                return Err(ApiError::new("apps.mount.unknown", "no such mount"));
            }
            self.unmount_locked(&mut inner, &key)
        };
        self.emit(outs);
        Ok(json!({}))
    }

    pub(super) fn unmount_locked(&self, inner: &mut Inner, key: &MountKey) -> Vec<Out> {
        let Some(mount) = inner.mounts.remove(key) else { return vec![] };
        self.pane_mount_gone_locked(inner, key, &mount.host.app);
        self.signals_mount_gone(key);
        self.cancel_widget_timers(mount.widget.as_ref());
        if let Some(process) = inner.hosts.get(&mount.host).and_then(|h| h.process.clone()) {
            process.send(&ToHost::Unmount { mount: key.wire() });
        }
        self.idle_check_locked(inner, &mount.host)
    }

    /// `apps-dispatch`: user-origin events get a fresh gesture token; a
    /// token the client sent is always dropped (clients cannot mint).
    pub fn dispatch(
        &self,
        client: u64,
        mount_id: &str,
        node: &str,
        event: &str,
        mut payload: Value,
        user: bool,
    ) -> Result<Value, ApiError> {
        let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let key = MountKey { client, mount_id: mount_id.to_string() };
        let mount = inner
            .mounts
            .get_mut(&key)
            .ok_or_else(|| ApiError::new("apps.mount.unknown", "no such mount"))?;
        // A tap on a widget redraws at frame rate for a moment (`widgets.rs` SETTLE).
        if user && mount.widget.is_some() {
            mount.budget.settle(Instant::now(), super::widgets::SETTLE);
        }
        let host_key = mount.host.clone();
        if !payload.is_object() {
            payload = json!({});
        }
        if let Some(obj) = payload.as_object_mut() {
            obj.remove("gesture");
        }
        if user && !host_key.preview {
            let token = inner.gestures.mint(&host_key.app, Instant::now());
            payload.set("gesture", Value::String(token));
        }
        let running = inner
            .hosts
            .get(&host_key)
            .filter(|h| matches!(h.state, HostState::Starting | HostState::Running))
            .and_then(|h| h.process.clone());
        if let Some(process) = running {
            process.send(&ToHost::Dispatch {
                mount: key.wire(),
                node: node.into(),
                event: event.into(),
                payload,
            });
        }
        Ok(json!({}))
    }

    /// Spawns a process for an existing host record and queues `init`, every
    /// mount it holds (marked `reset` after a restart) and queued runs.
    pub(super) fn spawn_locked(&self, inner: &mut Inner, key: &HostKey) -> Vec<Out> {
        let generation = inner.next_generation;
        inner.next_generation += 1;
        let grant = Self::grant_for(inner, key);
        let Some(package) = inner.catalog.packages.get(&key.app).cloned() else {
            return self.fail_host_locked(inner, key, "the app is gone");
        };
        // Every path to a host (mount, run, restart) ends here.
        if super::safe_mode_bisect::held_off(inner, &key.app)
            && super::safe_mode::holds_off(&package)
        {
            return self.end_host_locked(inner, key, super::safe_mode::OFF, "off");
        }
        if !key.preview && inner.ladders.get(&key.app).is_some_and(|l| l.paused.is_some()) {
            return self.end_host_locked(inner, key, super::budget::PAUSED, "paused");
        }
        // The print the local watch last read (no disk work under the lock).
        // A save since then makes the folder's print differ from it, and the
        // copy (`rollback.rs`) is only taken while the folder still matches,
        // so the last good copy never holds files this host did not load.
        let print = (package.source == super::mirror::Source::Local && !key.preview)
            .then(|| inner.local_prints.get(&key.app).copied())
            .flatten()
            .filter(|print| *print != super::local_reload::UNREAD);
        let Some(main) = package.main_source() else {
            return self.fail_host_locked(inner, key, "runtime.main is missing");
        };
        let Some(binary) = self.config.host_binary.clone() else {
            return self.fail_host_locked(inner, key, "no app host binary");
        };
        let (me_message, me_exit) = (self.me.clone(), self.me.clone());
        let (key_message, key_exit) = (key.clone(), key.clone());
        let spawned = HostProcess::spawn(
            &binary,
            &self.config.host_args,
            &key.app,
            move |message| {
                if let Some(me) = me_message.upgrade() {
                    me.on_host_message(&key_message, generation, message);
                }
            },
            move |exit| {
                if let Some(me) = me_exit.upgrade() {
                    match exit {
                        Ok(exit) => me.on_host_exit(&key_exit, generation, exit),
                        Err(error) => me.on_host_start_failed(&key_exit, generation, &error),
                    }
                }
            },
        );
        let process = match spawned {
            Ok(process) => Arc::new(process),
            Err(error) => return self.fail_host_locked(inner, key, &format!("spawn: {error}")),
        };
        self.host_spawns.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let settings = super::app_settings::effective(&package, inner.mirror.apps.get(&key.app));
        let mut init = super::load_trial::init_message(&package, main, &grant, settings);
        if let ToHost::Init { state, .. } = &mut init {
            // `cmux.state` values the last process kept (a reload or regrant restart).
            *state = inner.hosts.get(key).and_then(|host| host.kept_state.clone());
        }
        process.send(&init);
        // The package may have been saved since a mount (a local reload): its
        // interface may now name another export, or be gone, which fails the
        // mount the way `mount` refuses it.
        let gone: Vec<MountKey> = inner
            .mounts
            .iter()
            .filter(|(_, m)| m.host == *key && package.export_for(&m.interface).is_none())
            .map(|(k, _)| k.clone())
            .collect();
        let mut failed = Vec::new();
        for mount in gone {
            if let Some(record) = inner.mounts.remove(&mount) {
                self.cancel_widget_timers(record.widget.as_ref());
                let reason = format!(
                    "{} does not implement {} with a scene export",
                    key.app, record.interface
                );
                failed.push(Out::Client(
                    mount.client,
                    json!({ "event": "apps-mount-failed", "mount_id": mount.mount_id, "reason": reason }),
                ));
            }
        }
        for (mount, record) in inner.mounts.iter_mut().filter(|(_, m)| m.host == *key) {
            if let Some(export) = package.export_for(&record.interface) {
                record.export = export;
            }
            process.send(&ToHost::Mount {
                mount: mount.wire(),
                export: record.export.clone(),
                ctx: record.context.clone(),
            });
        }
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        for run in std::mem::take(&mut host.queued_runs) {
            run.dispatch(host, &process);
        }
        if let Some(timer) = host.idle.take() {
            self.timers.cancel(timer);
        }
        host.generation = generation;
        host.process = Some(process);
        host.state = HostState::Starting;
        host.grant = grant;
        host.subs.clear();
        host.streams.clear();
        host.ready_at = None;
        host.inflight = 0;
        host.print = print;
        // A restart with nothing to do arms the idle stop like any other host.
        failed.extend(self.idle_check_locked(inner, key));
        failed
    }

    /// The host cannot run: its mounts fail and the record goes away.
    pub(super) fn fail_host_locked(
        &self,
        inner: &mut Inner,
        key: &HostKey,
        reason: &str,
    ) -> Vec<Out> {
        if !key.preview {
            inner.failed.insert(key.app.clone(), reason.to_string());
        }
        self.end_host_locked(inner, key, reason, "crashed")
    }

    /// Ends `key`'s host: its mounts fail with `reason`, its calls are
    /// refused and the record goes away. `state` is the `apps-host` state
    /// told: `crashed` (logged as an error) or `off` (safe mode).
    pub(super) fn end_host_locked(
        &self,
        inner: &mut Inner,
        key: &HostKey,
        reason: &str,
        state: &str,
    ) -> Vec<Out> {
        let level = if state == "crashed" { "error" } else { "info" };
        let mut outs = self.log_locked(inner, &key.app, level, format!("host: {reason}"));
        let failed: Vec<MountKey> =
            inner.mounts.iter().filter(|(_, m)| m.host == *key).map(|(k, _)| k.clone()).collect();
        for mount in failed {
            if let Some(gone) = inner.mounts.remove(&mount) {
                self.cancel_widget_timers(gone.widget.as_ref());
            }
            outs.push(Out::Client(
                mount.client,
                json!({ "event": "apps-mount-failed", "mount_id": mount.mount_id, "reason": reason }),
            ));
        }
        if let Some(host) = inner.hosts.remove(key) {
            if let Some(timer) = host.idle {
                self.timers.cancel(timer);
            }
            if let Some(process) = host.process {
                process.kill();
            }
            for (_, respond) in host.runs {
                outs.push(Out::Respond(respond, Err(ApiError::new("apps.host", reason))));
            }
            outs.extend(host.queued_runs.into_iter().map(|run| run.refuse("apps.host", reason)));
        }
        outs.push(Out::Broadcast(
            json!({ "event": "apps-host", "app": key.app, "state": state, "reason": reason }),
        ));
        outs
    }

    /// Arms the idle stop once a live host has no mounts and no runs, unless
    /// its `activation` keeps it up (`activation.rs`). A preview host stops
    /// at once.
    pub(super) fn idle_check_locked(&self, inner: &mut Inner, key: &HostKey) -> Vec<Out> {
        let busy =
            inner.mounts.values().any(|m| m.host == *key) || self.resident_locked(inner, key);
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        let live = matches!(host.state, HostState::Starting | HostState::Running);
        if busy
            || !live
            || !host.runs.is_empty()
            || !host.queued_runs.is_empty()
            || host.inflight > 0
            || !host.streams.is_empty()
            || host.idle.is_some()
        {
            return vec![];
        }
        if key.preview {
            return self.stop_host_locked(inner, key);
        }
        let me = self.me.clone();
        let timer_key = key.clone();
        let generation = host.generation;
        host.idle = Some(self.timers.schedule(self.config.idle_stop, move || {
            if let Some(me) = me.upgrade() {
                me.idle_fired(&timer_key, generation);
            }
        }));
        vec![]
    }

    fn idle_fired(&self, key: &HostKey, generation: u64) {
        let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        // A host that became resident after its timer was armed (an
        // `onEvent` app that subscribed) is kept: the timer only ends.
        let busy =
            inner.mounts.values().any(|m| m.host == *key) || self.resident_locked(&inner, key);
        if let Some(host) = inner.hosts.get_mut(key)
            && host.generation == generation
            && host.idle.take().is_some()
            && !busy
            && host.runs.is_empty()
            && host.inflight == 0
            && host.streams.is_empty()
        {
            self.stop_host_locked(&mut inner, key);
        }
        let outs = Self::inventory_demand_locked(&mut inner).into_iter().collect();
        drop(inner);
        self.emit(outs);
    }

    pub(super) fn stop_host_locked(&self, inner: &mut Inner, key: &HostKey) -> Vec<Out> {
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        if let Some(timer) = host.idle.take() {
            self.timers.cancel(timer);
        }
        match host.process.clone() {
            Some(process) => {
                host.state = HostState::Stopping;
                process.shutdown();
            }
            None => {
                inner.hosts.remove(key);
            }
        }
        vec![]
    }

    /// Uninstall or disable: every mount of the app fails, calls are refused
    /// at once, the host stops.
    pub(super) fn stop_app_locked(&self, inner: &mut Inner, app: &str, reason: &str) -> Vec<Out> {
        let mut outs = Vec::new();
        let doomed: Vec<MountKey> = inner
            .mounts
            .iter()
            .filter(|(_, m)| m.host.app == app && !m.host.preview)
            .map(|(k, _)| k.clone())
            .collect();
        for mount in doomed {
            if let Some(gone) = inner.mounts.remove(&mount) {
                self.cancel_widget_timers(gone.widget.as_ref());
            }
            outs.push(Out::Client(
                mount.client,
                json!({ "event": "apps-mount-failed", "mount_id": mount.mount_id, "reason": reason }),
            ));
        }
        let key = HostKey { app: app.to_string(), preview: false };
        outs.extend(self.cancel_provider_calls_locked(inner, &key, "revoked"));
        // Its web panes' calls end too (page_calls.rs).
        outs.extend(self.cancel_page_calls_locked(inner, Some(app), reason));
        if let Some(host) = inner.hosts.get_mut(&key) {
            host.grant = Grant { revoked: true, ..Grant::default() };
            host.streams.clear();
            outs.extend(host.queued_runs.drain(..).map(|run| run.refuse("apps.disabled", reason)));
            for (_, respond) in host.runs.drain() {
                outs.push(Out::Respond(respond, Err(ApiError::new("apps.disabled", reason))));
            }
        }
        outs.extend(self.stop_host_locked(inner, &key));
        outs
    }

    /// Grants changed: calls see the new grant at once; a running host
    /// restarts so the VM gets the new op list.
    pub(super) fn regrant_locked(&self, inner: &mut Inner, app: &str) -> Vec<Out> {
        let key = HostKey { app: app.to_string(), preview: false };
        let grant = Self::grant_for(inner, &key);
        // A web pane's calls made under the old grant do not outlive it,
        // whether or not the app has a host.
        let mut outs = self.cancel_page_calls_locked(inner, Some(app), "grants_changed");
        let Some(host) = inner.hosts.get_mut(&key) else { return outs };
        host.grant = grant;
        // A stream opened under the old grant does not outlive it.
        host.streams.clear();
        if let Some(timer) = host.idle.take() {
            self.timers.cancel(timer);
        }
        let restarting = host
            .process
            .clone()
            .filter(|_| matches!(host.state, HostState::Starting | HostState::Running));
        if let Some(process) = restarting {
            host.state = HostState::Restarting;
            process.shutdown();
            // Calls made under the old grant do not outlive it.
            outs.extend(self.cancel_provider_calls_locked(inner, &key, "revoked"));
        }
        outs
    }

    pub(super) fn on_host_message(&self, key: &HostKey, generation: u64, message: FromHost) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if inner.hosts.get(key).is_none_or(|h| h.generation != generation) {
                return;
            }
            let mut outs = self.host_message_locked(&mut inner, key, message);
            outs.extend(Self::inventory_demand_locked(&mut inner));
            outs
        };
        self.emit(outs);
    }

    fn host_message_locked(&self, inner: &mut Inner, key: &HostKey, message: FromHost) -> Vec<Out> {
        match message {
            FromHost::Ready { .. } => {
                let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
                if host.state == HostState::Starting {
                    host.state = HostState::Running;
                }
                host.ready_at = Some(Instant::now());
                if !key.preview {
                    inner.failed.remove(&key.app);
                }
                vec![Out::Broadcast(
                    json!({ "event": "apps-host", "app": key.app, "state": "running" }),
                )]
            }
            // A script that cannot start will not start after a restart either.
            FromHost::InitFailed { error } => {
                self.fail_host_locked(inner, key, &format!("init: {error}"))
            }
            FromHost::Mounted { mount, error } => {
                let Some(mount_key) = find_mount(inner, key, &mount) else { return vec![] };
                let Some(reason) = error else {
                    let mut outs = self.widget_mount_good_locked(inner, &mount_key);
                    outs.extend(self.good_mount_locked(inner, key));
                    return outs;
                };
                // Let it crash: a widget whose render threw keeps its last good scene, marked
                // stale, and mounts again after a bounded backoff (widgets.rs).
                if inner.mounts.get(&mount_key).is_some_and(|m| m.widget.is_some()) {
                    return self.widget_mount_failed_locked(inner, &mount_key, reason);
                }
                inner.mounts.remove(&mount_key);
                let mut outs = vec![Out::Client(
                    mount_key.client,
                    json!({ "event": "apps-mount-failed", "mount_id": mount_key.mount_id, "reason": reason }),
                )];
                outs.extend(self.idle_check_locked(inner, key));
                outs
            }
            FromHost::Scene { mount, ops } => {
                let Some(mount_key) = find_mount(inner, key, &mount) else { return vec![] };
                self.scene_locked(inner, key, &mount_key, ops, Instant::now())
            }
            FromHost::Call { cb, name, params, options } => {
                self.call_locked(inner, key, cb, name, params, options)
            }
            FromHost::Subscribe { sub, stream, .. } => {
                self.subscribe_locked(inner, key, sub, stream)
            }
            FromHost::Watch { watch, name, params, mount, every_seconds } => {
                self.watch_locked(inner, key, watch, &name, params, mount, every_seconds)
            }
            FromHost::Unwatch { watch, refresh } => {
                self.unwatch_locked(inner, key, watch, refresh);
                vec![]
            }
            FromHost::Unsubscribe { sub } => {
                let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
                host.subs.remove(&sub);
                host.streams.remove(&sub);
                // An `onEvent` host with no subscription left may idle out.
                self.idle_check_locked(inner, key)
            }
            FromHost::Open { cb, sub, name, params, options } => {
                self.open_stream_locked(inner, key, cb, sub, name, params, options)
            }
            FromHost::Consumed { sub } => Self::stream_consumed_locked(inner, key, sub),
            FromHost::Log { level, message } => self.log_locked(inner, &key.app, &level, message),
            FromHost::State { values } => {
                // The host caps it; checked again because the VM is untrusted.
                let bytes = crate::json_bytes::json_bytes(&values);
                if let Some(why) = cmux_app_host::protocol::kept_state_refusal(&values, bytes) {
                    return self.log_locked(inner, &key.app, "warn", why);
                }
                if let Some(host) = inner.hosts.get_mut(key) {
                    host.kept_state = Some(values);
                }
                vec![]
            }
            FromHost::Done { cb, ok, body } => {
                let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
                let Some(respond) = host.runs.remove(&cb) else { return vec![] };
                if let Some(token) = host.run_gestures.remove(&cb) {
                    inner.gestures.revoke(&token);
                }
                let result = if ok {
                    Ok(json!({ "value": body.get("value").cloned().unwrap_or(Value::Null) }))
                } else {
                    Err(ApiError::new(
                        body.get("code").and_then(Value::as_str).unwrap_or("command.failed"),
                        body.get("message").and_then(Value::as_str).unwrap_or("command failed"),
                    ))
                };
                let mut outs = vec![Out::Respond(respond, result)];
                outs.extend(self.idle_check_locked(inner, key));
                outs
            }
            FromHost::Fatal { reason, entry } => {
                let mut outs = self.log_locked(
                    inner,
                    &key.app,
                    "error",
                    format!("{entry}: the app hit its {} limit", reason.as_str()),
                );
                outs.extend(self.vm_killed_locked(inner, key, reason, Instant::now()));
                outs
            }
        }
    }

    /// Records a daemon event subscription when the grant can read the
    /// stream's declared `reads` op (`theme.changed` needs what `settings.get` needs), or a
    /// provider stream's family (`agent_cli.changed` needs what `agent_cli.list` needs).
    fn subscribe_locked(
        &self,
        inner: &mut Inner,
        key: &HostKey,
        sub: u64,
        stream: String,
    ) -> Vec<Out> {
        let Some(host) = inner.hosts.get(key) else { return vec![] };
        // An app with settings of its own hears `settings.changed` for them without
        // `settings:read`; cmux's settings still reach it only with that scope (publish checks it).
        let own_settings = stream == super::app_settings::STREAM
            && inner.catalog.packages.get(&key.app).is_some_and(super::app_settings::declares);
        if !(own_settings || Self::stream_readable(inner, key, host, &stream))
            || host.subs.len() >= MAX_SUBSCRIPTIONS
        {
            return vec![];
        }
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        let inventory = stream == super::subscriptions::INVENTORY_STREAM;
        let typing = stream == super::subscriptions::TERMINAL_INPUT_STREAM;
        let liveness = Out::StreamLiveness { key: key.clone(), sub, stream: stream.clone() };
        host.subs.insert(sub, stream);
        if inventory {
            return vec![];
        }
        // Fed by the person-typing signal, not the daemon's change events: it counts keys only
        // while an app listens.
        if typing {
            return vec![Out::InputDemand];
        }
        if inner.events_started {
            return vec![liveness];
        }
        inner.events_started = true;
        vec![Out::StartEvents, liveness]
    }

    /// The host's process did not start (`HostProcess::spawn` starts it on
    /// the host's own thread, off this lock): the host fails, its mounts
    /// with it, as an app that cannot run.
    pub(super) fn on_host_start_failed(
        &self,
        key: &HostKey,
        generation: u64,
        error: &std::io::Error,
    ) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if inner.hosts.get(key).is_none_or(|h| h.generation != generation) {
                return;
            }
            let reason = format!("spawn: {error}");
            let mut outs = self.cancel_provider_calls_locked(&mut inner, key, "host_exited");
            outs.extend(self.fail_host_locked(&mut inner, key, &reason));
            outs.extend(Self::inventory_demand_locked(&mut inner));
            outs
        };
        self.emit(outs);
    }

    pub(super) fn on_host_exit(&self, key: &HostKey, generation: u64, exit: Exit) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(host) = inner.hosts.get_mut(key).filter(|h| h.generation == generation) else {
                return;
            };
            host.process = None;
            host.streams.clear();
            self.signals_host_gone(key);
            if let Some(timer) = host.idle.take() {
                self.timers.cancel(timer);
            }
            let state = host.state;
            let queued = !host.queued_runs.is_empty();
            let runs: Vec<_> = host.runs.drain().map(|(_, r)| r).collect();
            let mut outs: Vec<Out> = runs
                .into_iter()
                .map(|r| Out::Respond(r, Err(ApiError::new("apps.host", exit.describe()))))
                .collect();
            outs.extend(self.cancel_provider_calls_locked(&mut inner, key, "host_exited"));
            // A background app (`activation.rs`) has work with no view: its
            // crash goes through the backoff and the crash limit.
            let has_work = queued
                || inner.mounts.values().any(|m| m.host == *key)
                || (!key.preview && self.background_wanted(&inner, &key.app, false));
            match state {
                HostState::Restarting => {
                    mark_reset(&mut inner, key);
                    outs.extend(self.spawn_locked(&mut inner, key));
                }
                HostState::Stopping => {
                    inner.hosts.remove(key);
                    outs.push(Out::Broadcast(
                        json!({ "event": "apps-host", "app": key.app, "state": "stopped" }),
                    ));
                }
                _ if !has_work => {
                    inner.hosts.remove(key);
                    outs.push(Out::Broadcast(json!({ "event": "apps-host", "app": key.app, "state": "crashed", "reason": exit.describe() })));
                }
                _ => outs.extend(self.crashed_locked(&mut inner, key, &exit)),
            }
            outs.extend(Self::inventory_demand_locked(&mut inner));
            outs
        };
        self.emit(outs);
    }

    fn crashed_locked(&self, inner: &mut Inner, key: &HostKey, exit: &Exit) -> Vec<Out> {
        let mut outs =
            self.log_locked(inner, &key.app, "error", format!("host crashed: {}", exit.describe()));
        outs.push(Out::Broadcast(json!({ "event": "apps-host", "app": key.app, "state": "crashed", "reason": exit.describe() })));
        let healthy = inner
            .hosts
            .get(key)
            .is_some_and(|host| host.ready_at.is_some_and(|at| at.elapsed() >= HEALTHY_AFTER));
        if healthy && let Some(ladder) = inner.ladders.get_mut(&key.app) {
            ladder.healthy();
        }
        let Some(host) = inner.hosts.get_mut(key) else { return vec![] };
        // State that may have broken the script is not handed to the next host.
        host.kept_state = None;
        if healthy {
            host.backoff.reset();
            host.crashes = 0;
        }
        host.crashes += 1;
        if host.crashes > MAX_CRASHES {
            outs.extend(self.fail_host_locked(inner, key, "the app crashed repeatedly"));
            return outs;
        }
        host.state = HostState::Waiting;
        let delay = host.backoff.next_delay();
        let me = self.me.clone();
        let timer_key = key.clone();
        let generation = host.generation;
        self.timers.schedule(delay, move || {
            if let Some(me) = me.upgrade() {
                me.restart_fired(&timer_key, generation);
            }
        });
        outs
    }

    fn restart_fired(&self, key: &HostKey, generation: u64) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(host) = inner.hosts.get(key) else { return };
            if host.generation != generation || host.state != HostState::Waiting {
                return;
            }
            let has_work = !host.queued_runs.is_empty()
                || inner.mounts.values().any(|m| m.host == *key)
                || (!key.preview && self.background_wanted(&inner, &key.app, false));
            if !has_work {
                inner.hosts.remove(key);
                return;
            }
            mark_reset(&mut inner, key);
            self.spawn_locked(&mut inner, key)
        };
        self.emit(outs);
    }

    /// A mount of `key` rendered without an error: the files its host
    /// loaded become the app's last good version, once per version.
    fn good_mount_locked(&self, inner: &mut Inner, key: &HostKey) -> Vec<Out> {
        let Some(print) = inner.hosts.get(key).and_then(|host| host.print) else { return vec![] };
        let kept = inner.last_good.get(&key.app).map(|good| good.print);
        if kept == Some(print) || inner.good_tried.get(&key.app) == Some(&print) {
            return vec![];
        }
        let Some(package) = inner.catalog.packages.get(&key.app) else { return vec![] };
        let out = Out::KeepGood {
            app: key.app.clone(),
            dir: package.dir.clone(),
            version: package.version.clone(),
            print,
        };
        inner.good_tried.insert(key.app.clone(), print);
        vec![out]
    }

    /// The answer to `OpRouter::stream_live` for one new subscription, if it is still current.
    pub(super) fn send_liveness(&self, key: &HostKey, sub: u64, stream: &str, live: bool) {
        let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(host) = inner.hosts.get(key) else { return };
        if host.subs.get(&sub).map(String::as_str) != Some(stream)
            || !Self::stream_readable(&inner, key, host, stream)
        {
            return;
        }
        if let Some(process) = &host.process {
            process.send(&ToHost::Event { sub, body: json!({ "live": live }) });
        }
    }

    /// Delivers a daemon change event to every subscribed host.
    pub fn publish(&self, stream: &str, body: Value) {
        // This family has one verified-provider ingress, never the generic router feed.
        if stream == super::subscriptions::INVENTORY_STREAM {
            return;
        }
        let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.signals_pushed_locked(&inner, stream);
        Self::publish_stream_locked(&inner, stream, body);
    }

    /// Publishes `body` to `stream`'s readable subscribers; true when at least one heard it
    /// (`terminal.input` disarms its signal after a window no app heard).
    pub fn publish_heard(&self, stream: &str, body: Value) -> bool {
        let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Self::publish_stream_locked(&inner, stream, body) > 0
    }
}

/// One app's host record: its current process and what that process holds.
pub(super) struct Host {
    pub generation: u64,
    pub process: Option<Arc<HostProcess>>,
    pub state: HostState,
    pub grant: Grant,
    pub subs: HashMap<u64, String>,
    pub runs: HashMap<u64, Responder>,
    /// The gesture token of each run that has one, revoked at its `done`.
    pub run_gestures: HashMap<u64, String>,
    /// Unsent runs for the replacement, separate from the outgoing process's responders.
    pub queued_runs: Vec<super::runs::PendingRun>,
    pub next_cb: u64,
    pub idle: Option<TimerId>,
    pub backoff: Backoff,
    pub crashes: u32,
    /// When the current process answered `ready`; a crash after a long
    /// healthy run starts the backoff over.
    pub ready_at: Option<Instant>,
    /// App calls being worked on (at most the VM's 64; the supervisor checks
    /// again because the VM is untrusted).
    pub inflight: usize,
    /// A local app's folder fingerprint when this process loaded it: a
    /// mount without an error keeps those files as the last good version
    /// (`rollback.rs`). `None` for other apps.
    pub print: Option<u64>,
    /// Kept up by the manifest's `activation` (`activation.rs`): stopped
    /// when the app may no longer run in the background.
    pub background: bool,
    /// The last `state` the host sent (`cmux.state`), in memory only. A
    /// restart of this record (a local reload, a grant change) hands it to
    /// the next host's `init`; a crash drops it, and it goes with the record
    /// when the app stops, is removed or idles out.
    pub kept_state: Option<Value>,
    /// Streams the app opened (`streams.rs`), by sub; dropping one closes it.
    pub streams: HashMap<u64, super::streams::OpenStream>,
}

pub(super) fn new_host() -> Host {
    Host {
        generation: 0,
        process: None,
        state: HostState::Starting,
        grant: Grant::default(),
        subs: HashMap::new(),
        runs: HashMap::new(),
        run_gestures: HashMap::new(),
        queued_runs: Vec::new(),
        next_cb: 1,
        idle: None,
        backoff: Backoff::new(Duration::from_millis(500), Duration::from_secs(60)),
        crashes: 0,
        ready_at: None,
        inflight: 0,
        print: None,
        background: false,
        kept_state: None,
        streams: HashMap::new(),
    }
}

pub(super) fn find_mount(inner: &Inner, key: &HostKey, wire: &str) -> Option<MountKey> {
    inner.mounts.iter().find(|(k, m)| m.host == *key && k.wire() == wire).map(|(k, _)| k.clone())
}

fn mark_reset(inner: &mut Inner, key: &HostKey) {
    for mount in inner.mounts.values_mut().filter(|m| m.host == *key) {
        mount.reset = true;
        // Held ops of the old process would land on the new tree.
        mount.budget.clear_pending();
        // A widget's fresh mount draws at frame rate, as any mount does.
        if mount.widget.is_some() {
            mount.budget.settle(Instant::now(), super::widgets::SETTLE);
        }
    }
}

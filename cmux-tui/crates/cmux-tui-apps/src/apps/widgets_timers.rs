use super::*;

impl Supervisor {
    /// Arms `key`'s next tick on its interval's wall-clock boundary, when it ticks and is shown.
    pub(in crate::apps) fn schedule_tick_locked(&self, inner: &mut Inner, key: &MountKey) {
        let Some(widget) = inner.mounts.get_mut(key).and_then(|m| m.widget.as_mut()) else {
            return;
        };
        if let Some(timer) = widget.timer.take() {
            self.timers.cancel(timer);
        }
        let Some(every) = widget.every.filter(|_| widget.visible) else { return };
        let now_ms = super::super::supervisor::now_ms();
        // A boundary not yet ticked for stays the target (one passed while hidden ticks at once).
        // A clock set back leaves the boundary too far ahead: aim at the next one from now.
        if widget.due_ms <= widget.last_tick_ms
            || widget.due_ms > now_ms.saturating_add(every.saturating_mul(1000))
        {
            widget.due_ms = now_ms.saturating_add(as_ms(next_tick_delay(now_ms, every)));
        }
        let delay = Duration::from_millis(widget.due_ms.saturating_sub(now_ms)).min(MAX_ARM);
        let me = self.me.clone();
        let timer_key = key.clone();
        let epoch = widget.epoch;
        widget.timer = Some(self.timers.schedule(delay, move || {
            if let Some(me) = me.upgrade() {
                me.tick_fired(&timer_key, epoch);
            }
        }));
    }

    fn tick_fired(&self, key: &MountKey, epoch: u64) {
        let mut inner = self.inner.lock().recover_poison();
        let Some(widget) = inner.mounts.get_mut(key).and_then(|m| m.widget.as_mut()) else {
            return;
        };
        if widget.epoch != epoch || !widget.visible {
            return;
        }
        widget.timer = None;
        let now_ms = super::super::supervisor::now_ms();
        // Armed for at most MAX_ARM: until the wall clock reaches the boundary, only re-arm.
        if now_ms >= widget.due_ms {
            self.send_tick_locked(&mut inner, key, now_ms);
        }
        self.schedule_tick_locked(&mut inner, key);
    }

    /// Moves `key`'s clock to `now_ms` in its host, when the host runs (a starting or restarting
    /// host mounts it fresh, with a fresh clock).
    pub(super) fn send_tick_locked(&self, inner: &mut Inner, key: &MountKey, now_ms: u64) {
        let Some(mount) = inner.mounts.get_mut(key) else { return };
        let Some(widget) = mount.widget.as_mut() else { return };
        widget.last_tick_ms = now_ms;
        widget.ticks = widget.ticks.saturating_add(1);
        mount.budget.settle(Instant::now(), SETTLE);
        let host = mount.host.clone();
        let running = inner
            .hosts
            .get(&host)
            .filter(|h| matches!(h.state, HostState::Starting | HostState::Running))
            .and_then(|h| h.process.clone());
        if let Some(process) = running {
            process.send(&ToHost::Tick { mount: key.wire(), now_ms });
        }
    }

    /// Let it crash: `key`'s render threw. The mount stays (the page keeps its last good scene and
    /// marks it stale, never a blank tile), and it is mounted again after `retry_delay`.
    pub(in crate::apps) fn widget_mount_failed_locked(
        &self,
        inner: &mut Inner,
        key: &MountKey,
        reason: String,
    ) -> Vec<Out> {
        let Some(widget) = inner.mounts.get_mut(key).and_then(|m| m.widget.as_mut()) else {
            return vec![];
        };
        widget.failures = widget.failures.saturating_add(1);
        let delay = retry_delay(widget.failures);
        if let Some(timer) = widget.retry.take() {
            self.timers.cancel(timer);
        }
        let me = self.me.clone();
        let timer_key = key.clone();
        let epoch = widget.epoch;
        widget.retry = Some(self.timers.schedule(delay, move || {
            if let Some(me) = me.upgrade() {
                me.widget_retry_fired(&timer_key, epoch);
            }
        }));
        vec![Out::Client(
            key.client,
            json!({
                "event": "apps-widget-health",
                "mount_id": key.mount_id,
                "stale": true,
                "reason": reason,
                "failures": widget.failures,
                "retry_ms": u64::try_from(delay.as_millis()).unwrap_or(u64::MAX),
            }),
        )]
    }

    /// A widget's render answered: a stale one is fresh again and its backoff starts over.
    pub(in crate::apps) fn widget_mount_good_locked(
        &self,
        inner: &mut Inner,
        key: &MountKey,
    ) -> Vec<Out> {
        let Some(widget) = inner.mounts.get_mut(key).and_then(|m| m.widget.as_mut()) else {
            return vec![];
        };
        if let Some(timer) = widget.retry.take() {
            self.timers.cancel(timer);
        }
        widget.retry_due = false;
        if widget.failures == 0 {
            return vec![];
        }
        widget.failures = 0;
        vec![Out::Client(
            key.client,
            json!({ "event": "apps-widget-health", "mount_id": key.mount_id, "stale": false }),
        )]
    }

    fn widget_retry_fired(&self, key: &MountKey, epoch: u64) {
        let outs = {
            let mut inner = self.inner.lock().recover_poison();
            let Some(mount) = inner.mounts.get_mut(key) else { return };
            let Some(widget) = mount.widget.as_mut() else { return };
            if widget.epoch != epoch {
                return;
            }
            widget.retry = None;
            // A hidden tile is not remounted (it would spend a render nobody sees): it is when shown.
            if !widget.visible {
                widget.retry_due = true;
                return;
            }
            self.widget_remount_locked(&mut inner, key)
        };
        self.emit(outs);
    }

    /// Mounts `key` again in its host: its first batch replaces the stale tree the page kept (and
    /// any ops held for it), at frame rate.
    pub(super) fn widget_remount_locked(&self, inner: &mut Inner, key: &MountKey) -> Vec<Out> {
        let Some(mount) = inner.mounts.get_mut(key) else { return vec![] };
        mount.reset = true;
        mount.budget.clear_pending();
        mount.budget.settle(Instant::now(), SETTLE);
        let (host, export, ctx) = (mount.host.clone(), mount.export.clone(), mount.context.clone());
        let wire = key.wire();
        self.revive_host_locked(inner, &host, |process| {
            process.send(&ToHost::Mount { mount: wire, export, ctx });
        })
    }

    /// Cancels a widget mount's timers (its tick and a pending remount), when it goes away.
    pub(in crate::apps) fn cancel_widget_timers(&self, widget: Option<&WidgetMount>) {
        for timer in widget.into_iter().flat_map(|w| [w.timer, w.retry]).flatten() {
            self.timers.cancel(timer);
        }
    }
}

#[cfg(test)]
impl Supervisor {
    /// Test hook: the tick a widget mount's timer would send, now.
    pub(in crate::apps) fn widget_tick_now(&self, client: u64, mount_id: &str) {
        let key = MountKey { client, mount_id: mount_id.to_string() };
        let mut inner = self.inner.lock().recover_poison();
        self.send_tick_locked(&mut inner, &key, super::super::supervisor::now_ms());
    }

    /// Test hook: whether a widget mount has its next tick armed (`None`: no such widget).
    pub(in crate::apps) fn widget_armed(&self, client: u64, mount_id: &str) -> Option<bool> {
        let key = MountKey { client, mount_id: mount_id.to_string() };
        let inner = self.inner.lock().recover_poison();
        inner.mounts.get(&key)?.widget.as_ref().map(|w| w.timer.is_some())
    }

    /// Test hook: whether a hidden widget mount owes a remount (`None`: no such widget).
    pub(in crate::apps) fn widget_retry_due(&self, client: u64, mount_id: &str) -> Option<bool> {
        let key = MountKey { client, mount_id: mount_id.to_string() };
        let inner = self.inner.lock().recover_poison();
        inner.mounts.get(&key)?.widget.as_ref().map(|w| w.retry_due)
    }
}

/// The layout as pages read it: `{revision, newtab: [...], sidebar: [...]}` (only `place` when
/// named), without tiles of apps that are not shown (`shown`).
pub(super) fn layout_json(
    layout: &Layout,
    shown: &std::collections::BTreeSet<String>,
    only: Option<Place>,
) -> Value {
    let mut out = Map::new();
    out.insert("revision".into(), json!(layout.revision));
    for place in Place::ALL {
        if only.is_some_and(|only| only != place) {
            continue;
        }
        let items: Vec<&Item> =
            layout.place(place).iter().filter(|item| shown.contains(&item.app)).collect();
        out.insert(place.as_str().into(), json!(items));
    }
    Value::Object(out)
}

/// Writes `value` as `name` in `dir` durably: temp file, fsync, rename.
pub(super) fn write_durably(
    dir: &std::path::Path,
    name: &str,
    value: &impl Serialize,
) -> std::io::Result<()> {
    use std::io::Write as _;
    std::fs::create_dir_all(dir)?;
    let temp = dir.join(format!("{name}.tmp"));
    let body = serde_json::to_vec_pretty(value).map_err(std::io::Error::other)?;
    let mut file = std::fs::File::create(&temp)?;
    file.write_all(&body)?;
    file.sync_all()?;
    std::fs::rename(&temp, dir.join(name))?;
    // The rename survives a crash only once the directory is synced. The file is already in
    // place, so a failed sync is logged, not an error the in-memory copy would disagree with.
    if let Err(error) = std::fs::File::open(dir).and_then(|d| d.sync_all()) {
        eprintln!("cmux-tui: sync of {}: {error}", dir.display());
    }
    Ok(())
}

pub(super) fn as_ms(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

/// The saved layout in `dir` (empty when none was saved). A file that does not parse as a layout
/// is renamed to `<name>.bad-<unix ms>` and logged, never overwritten by the next edit; one that
/// cannot be read (permissions, I/O) is an error, so nothing is saved over it.
pub(super) fn read_layout(dir: &std::path::Path) -> Result<Layout, std::io::Error> {
    let path = dir.join(LAYOUT_FILE);
    let raw = match std::fs::read(&path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Layout::default()),
        Err(error) => {
            eprintln!("cmux-tui: widget layout {} does not read: {error}", path.display());
            return Err(error);
        }
    };
    Ok(match serde_json::from_slice::<Layout>(&raw) {
        Ok(layout) => layout,
        Err(error) => {
            let aside =
                dir.join(format!("{LAYOUT_FILE}.bad-{}", super::super::supervisor::now_ms()));
            let kept = std::fs::rename(&path, &aside);
            eprintln!(
                "cmux-tui: widget layout {} does not read ({error}); kept as {} ({kept:?}), starting empty",
                path.display(),
                aside.display()
            );
            Layout::default()
        }
    })
}

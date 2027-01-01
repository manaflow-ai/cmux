use super::*;

#[derive(Clone, Debug)]
pub(super) struct ScheduledCacheTtl {
    target: CacheTtlTarget,
    spec: CacheTtlSpec,
    due: Instant,
}

/// A small cancellable queue. `now` is passed in by the caller instead of
/// being captured, which keeps timer behavior deterministic in unit tests.
#[derive(Default)]
pub(super) struct CacheTtlQueue {
    entries: HashMap<(String, String), ScheduledCacheTtl>,
    epochs: HashMap<String, (u64, Vec<CacheTtlSpec>, bool, String)>,
    observed: HashMap<String, CacheTtlTarget>,
    fired: HashSet<(String, String)>,
}

impl CacheTtlQueue {
    pub(super) fn observe(&mut self, target: CacheTtlTarget, now: Instant, now_ms: u64) {
        let session = target.session.clone();
        let signature =
            (target.idle_since, target.timers.clone(), target.eligible(), target.name.clone());
        self.observed.insert(session.clone(), target.clone());
        if self.epochs.get(&session) == Some(&signature) {
            return;
        }
        self.entries.retain(|(key, _), _| key != &session);
        self.fired.retain(|(key, _)| key != &session);
        self.epochs.insert(session.clone(), signature);
        if !target.eligible() {
            return;
        }
        for spec in &target.timers {
            if self.fired.contains(&(session.clone(), spec.id.clone())) {
                continue;
            }
            let elapsed = now_ms.saturating_sub(target.idle_since);
            let elapsed = if target.idle_since > 10_000_000_000 {
                Duration::from_millis(elapsed)
            } else {
                Duration::default()
            };
            self.entries.insert(
                (session.clone(), spec.id.clone()),
                ScheduledCacheTtl {
                    target: target.clone(),
                    spec: spec.clone(),
                    due: now + spec.after.saturating_sub(elapsed),
                },
            );
        }
    }

    pub(super) fn remove(&mut self, session: &str) {
        self.epochs.remove(session);
        self.observed.remove(session);
        self.fired.retain(|(key, _)| key != session);
        self.entries.retain(|(key, _), _| key != session);
    }

    pub(super) fn next_due(&self) -> Option<Instant> {
        self.entries.values().map(|entry| entry.due).min()
    }

    pub(super) fn take_due(&mut self, now: Instant) -> Vec<ScheduledCacheTtl> {
        let due = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.due <= now)
            .map(|(key, _)| key.clone())
            .collect::<Vec<_>>();
        due.into_iter()
            .filter_map(|key| {
                let entry = self.entries.remove(&key)?;
                self.fired.insert(key);
                Some(entry)
            })
            .collect()
    }

    pub(super) fn reload(
        &mut self,
        timers: HashMap<String, Vec<CacheTtlSpec>>,
        now: Instant,
        now_ms: u64,
    ) {
        let mut targets = self.observed.clone();
        self.entries.clear();
        self.epochs.clear();
        for target in targets.values_mut() {
            target.timers = timers.get(&target.kind).cloned().unwrap_or_default();
            self.observe(target.clone(), now, now_ms);
        }
    }
}

pub(super) fn cache_ttl_scheduler(mux: &Weak<Mux>, receiver: mpsc::Receiver<CacheTtlCommand>) {
    let mut queue = CacheTtlQueue::default();
    loop {
        let timeout = queue.next_due().map(|due| due.saturating_duration_since(Instant::now()));
        let command = match timeout {
            Some(timeout) => receiver.recv_timeout(timeout),
            None => receiver.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected),
        };
        match command {
            Ok(CacheTtlCommand::Observe(target)) => {
                queue.observe(target, Instant::now(), crate::startup_timings::unix_now_ms());
            }
            Ok(CacheTtlCommand::Remove(session)) => queue.remove(&session),
            Ok(CacheTtlCommand::Reload) => {
                if let Some(live) = mux.upgrade() {
                    queue.reload(
                        live.cache_ttl_timers(),
                        Instant::now(),
                        crate::startup_timings::unix_now_ms(),
                    );
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let Some(live) = mux.upgrade() else { return };
                for entry in queue.take_due(Instant::now()) {
                    let notice = Notice {
                        event: None,
                        key: format!("cache-ttl-{}-{}", entry.spec.id, entry.target.idle_since),
                        title: format!("{} cache ready", entry.target.name),
                        subtitle: Some(format!(
                            "cache-ttl:{} · agent:{}",
                            entry.spec.id, entry.target.kind
                        )),
                        body: format!(
                            "{} has been idle for a cache TTL; send a short prompt to keep its prompt cache warm.",
                            entry.target.kind
                        ),
                        level: NotificationLevel::Info,
                        restated: false,
                        failure: None,
                    };
                    live.post_agent_chat_notice(&entry.target.session, &notice);
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => return,
        }
    }
}

pub(super) fn parse_cache_ttl_timers(root: &Value) -> HashMap<String, Vec<CacheTtlSpec>> {
    let Some(families) = root.pointer("/notifications/agentIdleTimers").and_then(Value::as_object)
    else {
        return HashMap::new();
    };
    let mut parsed = HashMap::new();
    for (kind, values) in families {
        let Some(values) = values.as_array() else { continue };
        let mut specs = Vec::new();
        for value in values {
            let Some(object) = value.as_object() else { continue };
            let Some(id) = object.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())
            else {
                continue;
            };
            let Some(seconds) = object
                .get("afterSeconds")
                .and_then(Value::as_u64)
                .filter(|seconds| (1..=7 * 24 * 60 * 60).contains(seconds))
            else {
                continue;
            };
            if specs.iter().any(|spec: &CacheTtlSpec| spec.id == id) {
                continue;
            }
            specs.push(CacheTtlSpec { id: id.to_owned(), after: Duration::from_secs(seconds) });
        }
        if !specs.is_empty() {
            parsed.insert(kind.to_ascii_lowercase(), specs);
        }
    }
    parsed
}

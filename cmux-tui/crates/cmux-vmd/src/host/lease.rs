//! Leases (cmuxterm-hq RFD 0100 §6, session-end cleanup without a hosted reaper): the host keeps
//! its own clock on every machine, so a lost hub, a dropped delete or a crashed control plane
//! leaves no VM running forever.
//!
//! - **Renewal (host-wide, `--lease-grace-secs N`).** The hub renews the machines it knows on each
//!   heartbeat (`POST /v1/leases/renew {ids}`, or `{all: true}`). A running machine not renewed
//!   for N seconds is paused to disk and kept: the fail-safe is pause, never delete. A machine
//!   first seen (created here, or one a previous daemon left) starts its lease when first seen,
//!   so a restart never pauses a fleet at once. Off by default: no flag, no pause.
//! - **Max run (label `cmux.vmd/max-run-seconds`).** Running continuously longer than that is
//!   paused to disk.
//! - **Delete after (label `cmux.vmd/delete-after-seconds`).** Paused longer than that is deleted.
//!   This is the only delete here, and only the hub sets it: per platform#2632 it does so only
//!   once its stranded-work probe says nothing unpushed is on the machine.
//!
//! `GET /v1/leases` lists every machine with its lease, so the hub can diff what this host runs
//! against its records (an unknown `cmux-*` machine is an orphan: report and pause it).

use super::*;

/// The label that pauses a machine to disk once it has run this many seconds without a pause.
pub const MAX_RUN_LABEL: &str = "cmux.vmd/max-run-seconds";
/// The label that deletes a machine once it has been paused this many seconds.
pub const DELETE_AFTER_LABEL: &str = "cmux.vmd/delete-after-seconds";

/// How often the lease sweep looks.
pub(super) const LEASE_SWEEP: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LeaseAction {
    /// Not renewed within the grace: pause to disk, keep.
    PauseUnrenewed,
    /// Ran past its `max-run-seconds`: pause to disk, keep.
    PauseMaxRun,
    /// Paused past its `delete-after-seconds`: delete.
    DeleteAfter,
}

fn label_secs(m: &MachineMeta, key: &str) -> Option<u64> {
    m.labels.get(key).and_then(|v| v.trim().parse::<u64>().ok()).filter(|s| *s > 0)
}

/// What the lease sweep does to `m` at `now_ms`, given when its lease was last renewed (or first
/// seen) and the host's grace (None: renewal off). Pure, for tests.
pub fn due(
    m: &MachineMeta,
    now_ms: u64,
    renewed_ms: u64,
    grace: Option<Duration>,
) -> Option<LeaseAction> {
    let since = now_ms.saturating_sub(m.state_since_ms);
    match m.state {
        RunState::Running => {
            if let Some(g) = grace
                && now_ms.saturating_sub(renewed_ms) >= g.as_millis() as u64
            {
                return Some(LeaseAction::PauseUnrenewed);
            }
            // A meta.json from before `state_since_ms` reads 0: no clock to judge it by.
            if m.state_since_ms > 0
                && label_secs(m, MAX_RUN_LABEL).is_some_and(|s| since >= s * 1000)
            {
                return Some(LeaseAction::PauseMaxRun);
            }
            None
        }
        RunState::Paused => (m.state_since_ms > 0
            && label_secs(m, DELETE_AFTER_LABEL).is_some_and(|s| since >= s * 1000))
        .then_some(LeaseAction::DeleteAfter),
    }
}

impl Host {
    /// Whether any lease can act on this host: renewal on, or any machine carrying a lease label.
    pub(super) fn leases_wanted(&self) -> bool {
        self.cfg.lease_grace.is_some()
            || self.lock_state().machines.values().any(|m| {
                label_secs(m, MAX_RUN_LABEL).is_some()
                    || label_secs(m, DELETE_AFTER_LABEL).is_some()
            })
    }

    /// Renew the leases of `ids` (None: every machine) at now. Returns the ids renewed; an id
    /// this host does not have is skipped (the hub's diff reads `GET /v1/leases`).
    pub fn renew_leases(&self, ids: Option<&[String]>) -> Vec<String> {
        let now = now_ms();
        let mut st = self.lock_state();
        let known: Vec<String> = match ids {
            None => st.machines.keys().cloned().collect(),
            Some(ids) => ids.iter().filter(|id| st.machines.contains_key(*id)).cloned().collect(),
        };
        for id in &known {
            st.lease_renewed.insert(id.clone(), now);
        }
        known
    }

    /// Every machine with its lease, for the hub's diff.
    pub fn leases(&self) -> serde_json::Value {
        let now = now_ms();
        let grace = self.cfg.lease_grace;
        let st = self.lock_state();
        let mut machines: Vec<serde_json::Value> = st
            .machines
            .values()
            .map(|m| {
                let renewed = st.lease_renewed.get(&m.id).copied();
                json!({
                    "id": m.id,
                    "name": m.name,
                    "state": m.state,
                    "on_disk": m.on_disk,
                    "state_since_ms": m.state_since_ms,
                    "renewed_ms": renewed,
                    "expires_ms": grace.zip(renewed).map(|(g, r)| r + g.as_millis() as u64),
                    "max_run_seconds": label_secs(m, MAX_RUN_LABEL),
                    "delete_after_seconds": label_secs(m, DELETE_AFTER_LABEL),
                    "due": due(m, now, renewed.unwrap_or(now), grace),
                })
            })
            .collect();
        machines.sort_by(|a, b| a["id"].as_str().cmp(&b["id"].as_str()));
        json!({
            "now_ms": now,
            "grace_seconds": grace.map(|g| g.as_secs()),
            "machines": machines,
            "last": st.lease_last.clone(),
        })
    }

    /// One lease sweep at `now_ms`: pause what is unrenewed or past its max run (to disk, kept),
    /// delete what is past its delete-after. Returns what it did, by id.
    pub async fn sweep_leases(&self, now: u64) -> Vec<(String, LeaseAction)> {
        let grace = self.cfg.lease_grace;
        let due_now: Vec<(String, LeaseAction)> = {
            let mut st = self.lock_state();
            let ms: Vec<MachineMeta> = st.machines.values().cloned().collect();
            ms.iter()
                .filter_map(|m| {
                    let renewed = *st.lease_renewed.entry(m.id.clone()).or_insert(now);
                    due(m, now, renewed, grace).map(|a| (m.id.clone(), a))
                })
                .collect()
        };
        let mut done = Vec::new();
        for (id, action) in due_now {
            let r = match action {
                LeaseAction::PauseUnrenewed | LeaseAction::PauseMaxRun => {
                    let lock = self.machine_lock(&id);
                    let _g = lock.lock().await;
                    // A renew, resume or pause may have landed while we waited.
                    let still = {
                        let st = self.lock_state();
                        st.machines.get(&id).is_some_and(|m| {
                            let renewed = st.lease_renewed.get(&id).copied().unwrap_or(now);
                            due(m, now, renewed, grace) == Some(action)
                        })
                    };
                    if !still {
                        continue;
                    }
                    // To disk: kept, holding no RAM, and still there after a host reboot.
                    match self.machine(&id) {
                        Ok(m) => self.write_out(&id, &m).await.map(|_| ()),
                        Err(e) => Err(e),
                    }
                }
                LeaseAction::DeleteAfter => {
                    let still = self
                        .machine(&id)
                        .ok()
                        .is_some_and(|m| due(&m, now, now, None) == Some(action));
                    if !still {
                        continue;
                    }
                    self.delete(&id).await
                }
            };
            match r {
                Ok(()) => {
                    eprintln!("cmux-vmd: lease: {action:?} {id}");
                    done.push((id, action));
                }
                Err(e) => eprintln!("cmux-vmd: lease: {action:?} {id} failed: {e}"),
            }
        }
        {
            let mut st = self.lock_state();
            let live: std::collections::HashSet<String> = st.machines.keys().cloned().collect();
            st.lease_renewed.retain(|id, _| live.contains(id));
            if !done.is_empty() {
                st.lease_last = json!({"at_ms": now, "done": done.iter().map(|(id, a)| json!({"id": id, "action": a})).collect::<Vec<_>>()});
            }
        }
        done
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(state: RunState, since: u64, labels: &[(&str, &str)]) -> MachineMeta {
        MachineMeta {
            id: "m-1".into(),
            name: "cmux-x".into(),
            image: "default".into(),
            vcpus: 1,
            mem_mib: 256,
            labels: labels.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
            egress: Egress::default(),
            slot: 1,
            pid: 0,
            state,
            from_snapshot: None,
            created_unix_ms: 1,
            on_disk: state == RunState::Paused,
            state_since_ms: since,
            dirty_base: false,
            own_mem: false,
            lost: None,
        }
    }

    const G: Option<Duration> = Some(Duration::from_secs(600));

    #[test]
    fn off_by_default_does_nothing() {
        let r = m(RunState::Running, 1, &[]);
        assert_eq!(due(&r, u64::MAX / 2, 1, None), None);
        let p = m(RunState::Paused, 1, &[]);
        assert_eq!(due(&p, u64::MAX / 2, 1, None), None);
    }

    #[test]
    fn unrenewed_running_pauses_after_grace_only() {
        let r = m(RunState::Running, 1_000, &[]);
        assert_eq!(due(&r, 1_000 + 599_999, 1_000, G), None);
        assert_eq!(due(&r, 1_000 + 600_000, 1_000, G), Some(LeaseAction::PauseUnrenewed));
        // Renewed recently: kept running.
        assert_eq!(due(&r, 10_000_000, 9_999_000, G), None);
    }

    #[test]
    fn unrenewed_paused_is_kept_never_deleted() {
        let p = m(RunState::Paused, 1_000, &[]);
        assert_eq!(due(&p, 1_000_000_000, 0, G), None);
    }

    #[test]
    fn max_run_pauses() {
        let r = m(RunState::Running, 1_000, &[(MAX_RUN_LABEL, "60")]);
        assert_eq!(due(&r, 60_999, 60_999, None), None);
        assert_eq!(due(&r, 61_000, 61_000, None), Some(LeaseAction::PauseMaxRun));
        // No clock (a meta.json from before state_since_ms): never judged.
        let old = m(RunState::Running, 0, &[(MAX_RUN_LABEL, "60")]);
        assert_eq!(due(&old, 1_000_000_000, 1_000_000_000, None), None);
    }

    #[test]
    fn delete_after_deletes_only_paused() {
        let p = m(RunState::Paused, 1_000, &[(DELETE_AFTER_LABEL, "3600")]);
        assert_eq!(due(&p, 3_600_999, 0, G), None);
        assert_eq!(due(&p, 3_601_000, 0, G), Some(LeaseAction::DeleteAfter));
        let r = m(RunState::Running, 1_000, &[(DELETE_AFTER_LABEL, "1")]);
        assert_eq!(due(&r, 1_000_000, 1_000_000, None), None);
        let bad = m(RunState::Paused, 1_000, &[(DELETE_AFTER_LABEL, "0")]);
        assert_eq!(due(&bad, u64::MAX / 2, 0, None), None);
    }
}

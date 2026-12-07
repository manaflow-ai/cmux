//! Per-terminal shared sizing wrapper backed directly by `cmux-terminal-sizing`.
//!
//! Guarantees bit-for-bit parity with `cmux-tui` and `Packages/Shared/CmuxTerminalSizing`
//! for multi-view sizing, hidden-tab `set-size-counts`, `set-size-policy`, `set-client-sizing`,
//! `release-attached-view-size`, `note-size-activity`, and monotonic `size-state` broadcasts.

pub use cmux_terminal_sizing::{
    TerminalDeviceKind, TerminalGridSize, TerminalSizingEngine, TerminalSizingMode,
    TerminalSizingParticipant, TerminalSizingPolicy, TerminalSizingReason, TerminalSizingState,
};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_LEASE_ID: AtomicU64 = AtomicU64::new(1);

/// Identity supplied by a client connection on `set-client-info` / `attach-surface`.
#[derive(Debug, Clone, Default)]
pub struct SizingClientIdentity {
    pub client_id: u64,
    pub user_id: Option<String>,
    pub display_name: Option<String>,
    pub device_kind: TerminalDeviceKind,
    pub device_name: Option<String>,
    pub device_id: Option<String>,
    pub open_device_kinds: bool,
}

/// Outcome of a view sizing mutation (`resize-attached-view` / `release-attached-view-size` / etc.).
#[derive(Debug, Clone)]
pub struct SizingMutationOutcome {
    pub accepted: bool,
    pub outcome: &'static str,
    pub new_grid: Option<TerminalGridSize>,
    pub state_changed: bool,
    pub state: TerminalSizingState,
    pub participant: Option<String>,
}

/// Per-terminal shared sizing coordinator owning the `TerminalSizingEngine` and active leases.
#[derive(Debug)]
pub struct TerminalSizingSession {
    engine: TerminalSizingEngine,
    /// `lease` -> `participant_id`
    leases: HashMap<String, String>,
    /// `client_id` -> active `lease` (latest attachment on this surface)
    client_leases: HashMap<u64, String>,
    /// `participant_id` -> `client_id`
    participant_clients: HashMap<String, u64>,
    /// Participants that have reported at least one viewport size.
    reported_viewport: HashMap<String, TerminalGridSize>,
    /// Optional exclusive client owner (`set-client-sizing` `exclusive: true`).
    exclusive_participant: Option<String>,
}

impl TerminalSizingSession {
    pub fn new(cols: u16, rows: u16) -> Self {
        let initial = TerminalGridSize::new(cols.max(2), rows.max(1));
        Self {
            engine: TerminalSizingEngine::new(initial, TerminalSizingPolicy::default()),
            leases: HashMap::new(),
            client_leases: HashMap::new(),
            participant_clients: HashMap::new(),
            reported_viewport: HashMap::new(),
            exclusive_participant: None,
        }
    }

    pub fn current_state(&self) -> TerminalSizingState {
        self.engine.state().clone()
    }

    pub fn current_grid(&self) -> TerminalGridSize {
        self.engine.state().size()
    }

    pub fn participant_for_lease(&self, lease: &str) -> Option<&str> {
        self.leases.get(lease).map(String::as_str)
    }

    pub fn participant_for_client(&self, client_id: u64) -> Option<&str> {
        let lease = self.client_leases.get(&client_id)?;
        self.leases.get(lease).map(String::as_str)
    }

    /// Attach a new view, mint its lease & participant id, optionally apply `initial_size`.
    pub fn attach_view(
        &mut self,
        identity: &SizingClientIdentity,
        initial_size: Option<(u16, u16)>,
    ) -> (
        String,
        String,
        Option<TerminalGridSize>,
        bool,
        TerminalSizingState,
    ) {
        let prev_grid = self.current_grid();
        let lease_n = NEXT_LEASE_ID.fetch_add(1, Ordering::Relaxed);
        let lease = format!("lease-{lease_n}");
        let participant_id = if identity.client_id > 0 {
            format!("c{}", identity.client_id)
        } else {
            format!("c{lease_n}")
        };

        if let Some(old_lease) = self.client_leases.insert(identity.client_id, lease.clone()) {
            self.leases.remove(&old_lease);
        }
        self.leases.insert(lease.clone(), participant_id.clone());
        self.participant_clients
            .insert(participant_id.clone(), identity.client_id);

        let mut p = TerminalSizingParticipant::new(participant_id.clone(), identity.device_kind);
        p.user_id = identity.user_id.clone();
        p.display_name = identity.display_name.clone();
        p.device_name = identity.device_name.clone();
        p.device_id = identity.device_id.clone();
        if let Some((c, r)) = initial_size {
            let gs = TerminalGridSize::new(c, r).clamped();
            p.viewport = Some(gs);
            self.reported_viewport.insert(participant_id.clone(), gs);
        }

        let changed = self.engine.attach(p);
        let next_grid = self.current_grid();
        let new_grid = (next_grid != prev_grid).then_some(next_grid);
        (
            lease,
            participant_id,
            new_grid,
            changed,
            self.current_state(),
        )
    }

    /// Detach one lease (returns new grid if removing this view changes effective geometry).
    pub fn detach_lease(&mut self, lease: &str) -> SizingMutationOutcome {
        let prev_grid = self.current_grid();
        let Some(pid) = self.leases.remove(lease) else {
            return SizingMutationOutcome {
                accepted: false,
                outcome: "superseded",
                new_grid: None,
                state_changed: false,
                state: self.current_state(),
                participant: None,
            };
        };
        if let Some(cid) = self.participant_clients.get(&pid).copied()
            && self.client_leases.get(&cid).map(String::as_str) == Some(lease)
        {
            self.client_leases.remove(&cid);
        }
        self.participant_clients.remove(&pid);
        self.reported_viewport.remove(&pid);
        if self.exclusive_participant.as_deref() == Some(pid.as_str()) {
            self.exclusive_participant = None;
        }
        let changed = self.engine.detach(&pid);
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// Report a viewport size for an active lease (`resize-attached-view`).
    pub fn resize_lease(&mut self, lease: &str, cols: u16, rows: u16) -> SizingMutationOutcome {
        let prev_grid = self.current_grid();
        let Some(pid) = self.leases.get(lease).cloned() else {
            return SizingMutationOutcome {
                accepted: false,
                outcome: "superseded",
                new_grid: None,
                state_changed: false,
                state: self.current_state(),
                participant: None,
            };
        };
        let gs = TerminalGridSize::new(cols, rows).clamped();
        self.reported_viewport.insert(pid.clone(), gs);
        let mut changed = self.engine.report(&pid, gs);
        if self.engine.note_activity(&pid) {
            changed = true;
        }
        let next_grid = self.current_grid();
        let is_owner = self.engine.state().owners.iter().any(|o| o == &pid);
        let new_grid = (next_grid != prev_grid).then_some(next_grid);
        SizingMutationOutcome {
            accepted: is_owner || new_grid.is_some(),
            outcome: if is_owner || new_grid.is_some() {
                "applied"
            } else {
                "passive"
            },
            new_grid,
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// Direct resize (`resize-surface` without lease, e.g. from control socket / CLI).
    pub fn resize_direct(&mut self, client_id: u64, cols: u16, rows: u16) -> SizingMutationOutcome {
        if let Some(lease) = self.client_leases.get(&client_id).cloned() {
            return self.resize_lease(&lease, cols, rows);
        }
        let prev_grid = self.current_grid();
        let gs = TerminalGridSize::new(cols, rows).clamped();
        if self.engine.is_empty() {
            let policy = self.engine.policy().clone();
            self.engine = TerminalSizingEngine::new(gs, policy);
            return SizingMutationOutcome {
                accepted: true,
                outcome: "applied",
                new_grid: (gs != prev_grid).then_some(gs),
                state_changed: gs != prev_grid,
                state: self.current_state(),
                participant: None,
            };
        }
        let pid = format!("c{client_id}");
        if !self.engine.contains(&pid) {
            let mut p = TerminalSizingParticipant::new(pid.clone(), TerminalDeviceKind::Mac);
            p.viewport = Some(gs);
            let changed = self.engine.attach(p);
            self.reported_viewport.insert(pid.clone(), gs);
            let next_grid = self.current_grid();
            return SizingMutationOutcome {
                accepted: true,
                outcome: "applied",
                new_grid: (next_grid != prev_grid).then_some(next_grid),
                state_changed: changed,
                state: self.current_state(),
                participant: Some(pid),
            };
        }
        self.reported_viewport.insert(pid.clone(), gs);
        let mut changed = self.engine.report(&pid, gs);
        if self.engine.note_activity(&pid) {
            changed = true;
        }
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// Forget a view's viewport without detaching (`release-attached-view-size`).
    pub fn release_lease_size(&mut self, lease: &str) -> SizingMutationOutcome {
        let prev_grid = self.current_grid();
        let Some(pid) = self.leases.get(lease).cloned() else {
            return SizingMutationOutcome {
                accepted: false,
                outcome: "superseded",
                new_grid: None,
                state_changed: false,
                state: self.current_state(),
                participant: None,
            };
        };
        self.reported_viewport.remove(&pid);
        if self.exclusive_participant.as_deref() == Some(pid.as_str()) {
            self.exclusive_participant = None;
        }
        let changed = self.engine.clear_viewport(&pid);
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// Release direct client size (`release-surface-size`).
    pub fn release_client_size(&mut self, client_id: u64) -> SizingMutationOutcome {
        if let Some(lease) = self.client_leases.get(&client_id).cloned() {
            return self.release_lease_size(&lease);
        }
        let prev_grid = self.current_grid();
        let pid = format!("c{client_id}");
        if !self.engine.contains(&pid) {
            return SizingMutationOutcome {
                accepted: false,
                outcome: "superseded",
                new_grid: None,
                state_changed: false,
                state: self.current_state(),
                participant: None,
            };
        }
        self.reported_viewport.remove(&pid);
        let changed = self.engine.clear_viewport(&pid);
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// `set-client-sizing`: enable/disable sizing participation and optional exclusive claim.
    pub fn set_client_sizing(
        &mut self,
        client_id: u64,
        enabled: bool,
        exclusive: bool,
    ) -> Result<SizingMutationOutcome, String> {
        if exclusive && !enabled {
            return Err("bad request: exclusive set-client-sizing requires enabled=true".into());
        }
        let prev_grid = self.current_grid();
        let pid = self
            .client_leases
            .get(&client_id)
            .and_then(|l| self.leases.get(l))
            .cloned()
            .unwrap_or_else(|| format!("c{client_id}"));
        if exclusive && !self.reported_viewport.contains_key(&pid) {
            return Err(format!(
                "client {client_id} must report a size before claiming exclusive sizing"
            ));
        }

        let mut changed = false;
        if enabled {
            if self.engine.set_counts_override(&pid, None) {
                changed = true;
            }
            if exclusive {
                self.exclusive_participant = Some(pid.clone());
                if self.engine.note_activity(&pid) {
                    changed = true;
                }
            }
        } else {
            if self.exclusive_participant.as_deref() == Some(pid.as_str()) {
                self.exclusive_participant = None;
            }
            if self.engine.set_counts_override(&pid, Some(false)) {
                changed = true;
            }
        }
        let next_grid = self.current_grid();
        Ok(SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        })
    }

    /// `set-size-counts`: hide in place (`counts: Some(false)`) or restore (`counts: None/Some(true)`).
    pub fn set_size_counts(
        &mut self,
        lease: Option<&str>,
        participant: Option<&str>,
        client_id: u64,
        counts: Option<bool>,
    ) -> SizingMutationOutcome {
        let prev_grid = self.current_grid();
        let pid = if let Some(l) = lease {
            let Some(p) = self.leases.get(l).cloned() else {
                return SizingMutationOutcome {
                    accepted: false,
                    outcome: "superseded",
                    new_grid: None,
                    state_changed: false,
                    state: self.current_state(),
                    participant: None,
                };
            };
            p
        } else if let Some(p) = participant {
            p.to_string()
        } else if let Some(l) = self.client_leases.get(&client_id)
            && let Some(p) = self.leases.get(l)
        {
            p.clone()
        } else {
            return SizingMutationOutcome {
                accepted: false,
                outcome: "superseded",
                new_grid: None,
                state_changed: false,
                state: self.current_state(),
                participant: None,
            };
        };

        let mut changed = self.engine.set_counts_override(&pid, counts);
        if counts != Some(false) && self.engine.note_activity(&pid) {
            changed = true;
        }
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        }
    }

    /// `set-size-policy`: replace (or reset when `None`) this terminal's shared sizing policy.
    pub fn set_policy(&mut self, policy: Option<TerminalSizingPolicy>) -> SizingMutationOutcome {
        let prev_grid = self.current_grid();
        let next = policy.unwrap_or_default();
        let changed = self.engine.set_policy(next);
        let next_grid = self.current_grid();
        SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: None,
        }
    }

    /// `note-size-activity`: bump activity clock for the caller's participant (e.g. on keystroke).
    pub fn note_activity(&mut self, client_id: u64) -> Option<SizingMutationOutcome> {
        let prev_grid = self.current_grid();
        let lease = self.client_leases.get(&client_id)?;
        let pid = self.leases.get(lease)?.clone();
        let changed = self.engine.note_activity(&pid);
        let next_grid = self.current_grid();
        Some(SizingMutationOutcome {
            accepted: true,
            outcome: "applied",
            new_grid: (next_grid != prev_grid).then_some(next_grid),
            state_changed: changed,
            state: self.current_state(),
            participant: Some(pid),
        })
    }

    /// `reattach-view`: re-attach the caller's own view with optional `counts` override.
    pub fn reattach_view(
        &mut self,
        identity: &SizingClientIdentity,
        counts: Option<bool>,
    ) -> (String, Option<TerminalGridSize>, bool, TerminalSizingState) {
        let prev_grid = self.current_grid();
        let pid = format!("c{}", identity.client_id);
        let mut changed = if self.engine.contains(&pid) {
            self.engine.set_counts_override(&pid, counts)
        } else {
            let mut p = TerminalSizingParticipant::new(pid.clone(), identity.device_kind);
            p.user_id = identity.user_id.clone();
            p.display_name = identity.display_name.clone();
            p.device_name = identity.device_name.clone();
            p.device_id = identity.device_id.clone();
            p.counts_override = counts;
            self.engine.attach(p)
        };
        if counts != Some(false) && self.engine.note_activity(&pid) {
            changed = true;
        }
        let next_grid = self.current_grid();
        (
            pid,
            (next_grid != prev_grid).then_some(next_grid),
            changed,
            self.current_state(),
        )
    }
}

/// Serialize `TerminalSizingState` matching `cmux-tui-core::size_state_for_client`.
pub fn size_state_json(state: &TerminalSizingState, open_device_kinds: bool) -> Value {
    let view = state.for_client(open_device_kinds);
    serde_json::to_value(view.as_ref()).unwrap_or_else(|_| json!({}))
}

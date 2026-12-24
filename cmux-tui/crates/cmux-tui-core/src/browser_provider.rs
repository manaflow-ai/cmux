use std::collections::BTreeMap;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::resource::TabPublicId;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum BrowserProviderAuthentication {
    None,
    Bearer(String),
}

impl BrowserProviderAuthentication {
    pub(crate) fn name(&self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Bearer(_) => "bearer",
        }
    }

    pub(crate) fn bearer_token(&self) -> Option<&str> {
        match self {
            Self::None => None,
            Self::Bearer(token) => Some(token),
        }
    }
}

/// Who presents a provider's pages (`browser-provider-native-hosting-v1`).
///
/// `Daemon` is the original contract: the daemon sizes each attached target
/// to its own viewer with `Emulation.setDeviceMetricsOverride` and mirrors it
/// with a screencast. `Native` means the provider shows each page in its own
/// native view at native geometry: the daemon never overrides the page's
/// metrics, never brings a target to the front, and screencasts a target only
/// while a frame viewer (an attached TUI or remote client) is attached.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum BrowserProviderHosting {
    #[default]
    Daemon,
    Native,
}

impl BrowserProviderHosting {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Daemon => "daemon",
            Self::Native => "native",
        }
    }

    pub(crate) fn is_native(self) -> bool {
        self == Self::Native
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BrowserProviderRegistration {
    pub(crate) provider_id: String,
    pub(crate) endpoint: String,
    pub(crate) authentication: BrowserProviderAuthentication,
    pub(crate) hosting: BrowserProviderHosting,
    pub(crate) targets: BTreeMap<TabPublicId, String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BrowserProviderTargetLease {
    pub(crate) provider_id: String,
    pub(crate) endpoint: String,
    pub(crate) authentication: BrowserProviderAuthentication,
    pub(crate) hosting: BrowserProviderHosting,
    pub(crate) tab_id: TabPublicId,
    pub(crate) target_id: String,
    pub(crate) revision: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BrowserProviderSnapshot {
    pub(crate) provider_id: String,
    pub(crate) endpoint: String,
    pub(crate) authentication: BrowserProviderAuthentication,
    pub(crate) hosting: BrowserProviderHosting,
    pub(crate) targets: BTreeMap<TabPublicId, String>,
    pub(crate) revision: u64,
    pub(crate) clients: usize,
}

#[derive(Default)]
struct BrowserProviderState {
    registrations: BTreeMap<u64, BrowserProviderRegistration>,
    revision: u64,
    wake_epoch: u64,
}

/// Connection-scoped CDP leases published by the native cmux-browser process.
///
/// This registry is intentionally not durable. A DevTools endpoint and target
/// id are capabilities for one live browser process; persisting either would
/// let a restarted daemon attach a journal tab to an unrelated future target.
#[derive(Default)]
pub(crate) struct BrowserProviderRegistry {
    state: Mutex<BrowserProviderState>,
    changed: Condvar,
}

impl BrowserProviderRegistry {
    pub(crate) fn register(
        &self,
        client: u64,
        registration: BrowserProviderRegistration,
    ) -> anyhow::Result<BrowserProviderSnapshot> {
        let mut state = self.state.lock().unwrap();
        for (other_client, existing) in &state.registrations {
            if *other_client == client {
                continue;
            }
            anyhow::ensure!(
                existing.provider_id == registration.provider_id,
                "another cmux-browser provider is already attached"
            );
            anyhow::ensure!(
                existing.endpoint == registration.endpoint
                    && existing.authentication == registration.authentication
                    && existing.hosting == registration.hosting,
                "cmux-browser provider clients disagree on the CDP endpoint, authentication or hosting"
            );
        }

        if state.registrations.get(&client) != Some(&registration) {
            state.registrations.insert(client, registration);
            state.revision = state.revision.wrapping_add(1).max(1);
            self.changed.notify_all();
        }
        Self::snapshot_locked(&state).ok_or_else(|| anyhow::anyhow!("browser provider vanished"))
    }

    pub(crate) fn unregister(&self, client: u64) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.registrations.remove(&client).is_none() {
            return false;
        }
        state.revision = state.revision.wrapping_add(1).max(1);
        self.changed.notify_all();
        true
    }

    /// Whether a provider ever registered in this daemon's life, attached now or not: a
    /// provider that is away may be restarting, and its tabs then look unstarted.
    pub(crate) fn ever_registered(&self) -> bool {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner).revision != 0
    }

    pub(crate) fn snapshot(&self) -> Option<BrowserProviderSnapshot> {
        Self::snapshot_locked(&self.state.lock().unwrap())
    }

    pub(crate) fn target(&self, tab_id: &TabPublicId) -> Option<BrowserProviderTargetLease> {
        Self::target_locked(&self.state.lock().unwrap(), tab_id)
    }

    /// Wakes every thread parked in `wait_for_target` or `wait_for_revision_change`.
    /// Bumps `wake_epoch` under `self.state` so waiters evaluating `canceled()` outside
    /// the mutex re-check before parking on `self.changed` and cannot miss a wakeup.
    pub(crate) fn wake_waiters(&self) {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.wake_epoch = state.wake_epoch.wrapping_add(1);
        drop(state);
        self.changed.notify_all();
    }

    pub(crate) fn wait_for_target(
        &self,
        tab_id: &TabPublicId,
        canceled: impl Fn() -> bool,
    ) -> Option<BrowserProviderTargetLease> {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        loop {
            if let Some(lease) = Self::target_locked(&state, tab_id) {
                return Some(lease);
            }
            let seen_epoch = state.wake_epoch;
            drop(state);
            // Evaluate `canceled()` outside `self.state`: callers may upgrade and drop
            // `Arc<Mux>`, whose `Drop` calls `wake_waiters()` and acquires `self.state`.
            if canceled() {
                return None;
            }
            state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if Self::target_locked(&state, tab_id).is_some() || state.wake_epoch != seen_epoch {
                continue;
            }
            state = self.changed.wait(state).unwrap_or_else(std::sync::PoisonError::into_inner);
        }
    }

    pub(crate) fn wait_for_revision_change(
        &self,
        revision: u64,
        canceled: impl Fn() -> bool,
        timeout: Duration,
    ) -> bool {
        let deadline = Instant::now() + timeout;
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        loop {
            if state.revision != revision {
                return true;
            }
            let seen_epoch = state.wake_epoch;
            drop(state);
            if canceled() {
                return false;
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return true;
            }
            state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.revision != revision {
                return true;
            }
            if state.wake_epoch != seen_epoch {
                continue;
            }
            let (next, wait) = self
                .changed
                .wait_timeout(state, remaining)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state = next;
            if wait.timed_out() {
                return true;
            }
        }
    }

    fn target_locked(
        state: &BrowserProviderState,
        tab_id: &TabPublicId,
    ) -> Option<BrowserProviderTargetLease> {
        // A process can host multiple native windows. If two projections of
        // one tab are briefly alive, the oldest connected provider client is
        // the deterministic owner until it disconnects. Consumer clients may
        // all attach to that one target independently.
        let (_, registration) = state
            .registrations
            .iter()
            .find(|(_, registration)| registration.targets.contains_key(tab_id))?;
        Some(BrowserProviderTargetLease {
            provider_id: registration.provider_id.clone(),
            endpoint: registration.endpoint.clone(),
            authentication: registration.authentication.clone(),
            hosting: registration.hosting,
            tab_id: tab_id.clone(),
            target_id: registration.targets.get(tab_id)?.clone(),
            revision: state.revision,
        })
    }

    fn snapshot_locked(state: &BrowserProviderState) -> Option<BrowserProviderSnapshot> {
        let (_, first) = state.registrations.first_key_value()?;
        let mut targets = BTreeMap::new();
        for registration in state.registrations.values() {
            for (tab_id, target_id) in &registration.targets {
                targets.entry(tab_id.clone()).or_insert_with(|| target_id.clone());
            }
        }
        Some(BrowserProviderSnapshot {
            provider_id: first.provider_id.clone(),
            endpoint: first.endpoint.clone(),
            authentication: first.authentication.clone(),
            hosting: first.hosting,
            targets,
            revision: state.revision,
            clients: state.registrations.len(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn wait_for_target_wakes_immediately_on_wake_waiters_without_polling() -> anyhow::Result<()> {
        let registry = Arc::new(BrowserProviderRegistry::default());
        let tab = TabPublicId::random()?;
        let canceled = Arc::new(AtomicBool::new(false));
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (done_tx, done_rx) = std::sync::mpsc::channel();

        let reg_bg = Arc::clone(&registry);
        let tab_bg = tab.clone();
        let canceled_bg = Arc::clone(&canceled);
        let waiter = std::thread::spawn(move || {
            let _ = started_tx.send(());
            let lease = reg_bg.wait_for_target(&tab_bg, || canceled_bg.load(Ordering::Acquire));
            let _ = done_tx.send(lease.is_some());
        });

        assert!(started_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        std::thread::sleep(Duration::from_millis(15));
        assert!(done_rx.try_recv().is_err(), "waiter must stay parked while uncanceled");

        let started = Instant::now();
        canceled.store(true, Ordering::Release);
        registry.wake_waiters();

        assert_eq!(done_rx.recv_timeout(Duration::from_secs(2)), Ok(false));
        assert!(started.elapsed() < Duration::from_secs(1));
        let _ = waiter.join();
        Ok(())
    }

    #[test]
    fn wait_methods_do_not_deadlock_when_canceled_reenters_wake_waiters() -> anyhow::Result<()> {
        let registry = Arc::new(BrowserProviderRegistry::default());
        let tab = TabPublicId::random()?;

        let reg_for_target = Arc::clone(&registry);
        let lease = registry.wait_for_target(&tab, || {
            reg_for_target.wake_waiters();
            true
        });
        assert!(lease.is_none());

        let reg_for_rev = Arc::clone(&registry);
        let changed = registry.wait_for_revision_change(
            0,
            || {
                reg_for_rev.wake_waiters();
                true
            },
            Duration::from_secs(5),
        );
        assert!(!changed);
        Ok(())
    }
}

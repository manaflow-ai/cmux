//! The order a sweep of ACP model probes (`probe_models_kinds`) takes the background CLI slot in.
//!
//! A daemon start probes every ACP harness whose list is not fresh, one at a time on a machine
//! under 16 cores (`background_cli::budget_for`). Each probe is its own task, and they all wake
//! on the same events (startup, the lists' first read), so which one reached the gate's queue
//! first was a race: one launch ran ~25 probes, cursor, particle, omp, gemini, hermes, prime and
//! so on, and Antigravity's came 7 minutes in, while the person's picker waited on it.
//!
//! Now the harnesses the person uses go first ([`probe_order`]): the default harness, then those
//! with chats in memory (most recently updated first), then Antigravity, Claude and Codex, then
//! the rest by name. And each probe joins the gate's queue only after the one before it in that
//! order has ([`Turns`]): the gate is FIFO (tokio's semaphore is fair), so the queue is the order.

use std::collections::HashMap;

use crate::background_cli::{Asker, Gate};
use crate::config::HarnessProfile;

/// The families that go right after the person's own harnesses, in this order: Antigravity's
/// list is the one most often waited on, and Claude Code's and Codex's are everyone's.
const FIRST_FAMILIES: [&str; 3] = ["antigravity", "claude", "codex"];

/// `agents` (from the catalog, by name) in the order their probes take the gate: the default
/// harness, then harnesses with chats (`used`: each one's latest chat update, newest first), then
/// [`FIRST_FAMILIES`], then the rest; ties go by name, so the order is the same on every run
/// with the same inputs.
pub(crate) fn probe_order(
    agents: Vec<(String, HarnessProfile)>,
    default: Option<&str>,
    used: &HashMap<String, u64>,
) -> Vec<(String, HarnessProfile)> {
    let mut keyed: Vec<_> = agents
        .into_iter()
        .map(|(name, profile)| {
            let key = if default == Some(name.as_str()) {
                (0, 0, 0)
            } else if let Some(at) = used.get(&name) {
                (1, u64::MAX - at, 0)
            } else if let Some(rank) = first_family(&name, &profile) {
                (2, 0, rank)
            } else {
                (3, 0, 0)
            };
            (key, (name, profile))
        })
        .collect();
    // Equal keys go by name: the same order whatever order they came in.
    keyed.sort_by(|(a, (a_name, _)), (b, (b_name, _))| a.cmp(b).then_with(|| a_name.cmp(b_name)));
    keyed.into_iter().map(|(_, agent)| agent).collect()
}

/// Where `name` stands in [`FIRST_FAMILIES`], if it is one of them (`agy` is Antigravity's own
/// program name, which a discovered profile may carry).
fn first_family(name: &str, profile: &HarnessProfile) -> Option<usize> {
    if name == "agy" {
        return Some(0);
    }
    let family = crate::config::derive_family(name, profile);
    FIRST_FAMILIES.iter().position(|f| *f == family || *f == name)
}

impl crate::hub::Hub {
    /// [`Self::refresh_models`] of `harnesses` alone (`_acpmux/models {refresh: true,
    /// harnesses}`): a picker that refreshes the tab it shows asks that harness again, as a
    /// person (no background slot), and starts no other harness's CLI.
    pub async fn refresh_models_of(
        self: &std::sync::Arc<Self>,
        harnesses: std::collections::BTreeSet<String>,
    ) {
        if harnesses.is_empty() {
            return;
        }
        for name in &harnesses {
            self.model_lists.invalidate(crate::hub::model_lists::ListTag::Profile(name.clone()));
        }
        self.probe_models_with(true, true, Some(harnesses)).await;
    }

    /// The ACP probes of a sweep that run, in the order they take the gate: a sweep nobody waits
    /// on (`wait` false) leaves out what cannot answer (`skip_hopeless_probes`; `all`: a
    /// whole-catalog sweep), then [`probe_order`] by the default harness and the chats in memory.
    pub(in crate::hub) async fn probes_to_run(
        &self,
        agents: Vec<(String, HarnessProfile)>,
        wait: bool,
        all: bool,
    ) -> Vec<(String, HarnessProfile)> {
        let agents = if wait {
            agents
        } else {
            let skip = self.skip_hopeless_probes(&agents, all).await;
            agents.into_iter().filter(|(name, _)| !skip.contains(name)).collect()
        };
        let default = self.config.read().await.default_harness.clone();
        probe_order(agents, default.as_deref(), &self.harnesses_in_use())
    }

    /// Each harness with a chat in memory, and that chat's latest update.
    fn harnesses_in_use(&self) -> HashMap<String, u64> {
        let sessions: Vec<_> = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .values()
            .cloned()
            .collect();
        let mut used = HashMap::new();
        for session in sessions {
            let (harness, at) = session.read_meta(|m| (m.harness.clone(), m.updated_at));
            let latest = used.entry(harness).or_insert(at);
            *latest = (*latest).max(at);
        }
        used
    }
}

/// Where a sweep's queue stands: every turn below `next` is done queueing (in the gate's queue,
/// holding a slot, or dropped); `early` are those done out of order, waiting on one before them.
#[derive(Default)]
struct Line {
    next: usize,
    early: std::collections::BTreeSet<usize>,
}

/// Hands out one [`Turn`] per probe of a sweep, in its order.
pub(crate) struct Turns {
    line: std::sync::Arc<tokio::sync::watch::Sender<Line>>,
    handed: usize,
}

impl Default for Turns {
    fn default() -> Self {
        Self {
            line: std::sync::Arc::new(tokio::sync::watch::channel(Line::default()).0),
            handed: 0,
        }
    }
}

impl Turns {
    /// The next probe's turn: it joins the gate's queue once every turn before it has.
    pub(crate) fn next(&mut self) -> Turn {
        let turn = Turn { line: self.line.clone(), at: self.handed, done: false };
        self.handed += 1;
        turn
    }
}

/// One probe's place in its sweep's queue. Dropped unused (its task ended or was cancelled before
/// the gate), it is done: the turns after it wait only on those before it that are still to queue.
pub(crate) struct Turn {
    line: std::sync::Arc<tokio::sync::watch::Sender<Line>>,
    at: usize,
    done: bool,
}

impl Drop for Turn {
    fn drop(&mut self) {
        self.finish();
    }
}

impl Turn {
    /// This turn is done queueing: the line moves past it, and past every later turn done early.
    fn finish(&mut self) {
        if std::mem::replace(&mut self.done, true) {
            return;
        }
        let at = self.at;
        self.line.send_modify(|line| {
            line.early.insert(at);
            while line.early.remove(&line.next) {
                line.next += 1;
            }
        });
    }

    /// [`crate::background_cli::GATE`]'s slot, asked for in this turn's order.
    pub(crate) async fn slot(self, asker: Asker) -> Option<tokio::sync::SemaphorePermit<'static>> {
        self.slot_in(&crate::background_cli::GATE, asker).await
    }

    /// `gate`'s slot, asked for once every turn before this one is in the gate's queue (or holds a
    /// slot, or was dropped); the turns after it go on once this one is in the queue.
    pub(crate) async fn slot_in<'g>(
        mut self,
        gate: &'g Gate,
        asker: Asker,
    ) -> Option<tokio::sync::SemaphorePermit<'g>> {
        let at = self.at;
        // The sender lives in `self`, so the wait ends only on its turn.
        let _ = self.line.subscribe().wait_for(|line| line.next >= at).await;
        let mut slot = std::pin::pin!(gate.slot(asker));
        // The first poll puts this probe in the semaphore's queue (or takes a free slot).
        let first = std::future::poll_fn(|cx| std::task::Poll::Ready(slot.as_mut().poll(cx))).await;
        self.finish();
        match first {
            std::task::Poll::Ready(permit) => permit,
            std::task::Poll::Pending => slot.await,
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_order_tests.rs"]
mod tests;

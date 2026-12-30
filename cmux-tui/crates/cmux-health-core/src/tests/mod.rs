//! The fault-injection tests at model level, one module per part: register,
//! drive the clock until the part hangs, assert the exact action sequence
//! through the ticks (backoff, the cap, `failed`, the user's click), then
//! the recovery when the signal comes back, the receipts, and that no timer
//! is armed when every part is healthy or hidden.

mod before_detail;
mod before_model;
mod before_ops;
mod daemon;
mod host_reload;
mod observer_stall;
mod page;
mod parts;
mod perf_parity;
mod scale;
mod shared_stall;

use crate::model::Health;
use crate::{Action, Kind, Outcome, PartView, RepairAction};

fn model() -> Health {
    Health::new()
}

/// Ticks at each `nextTickMs` up to `until`: `(at, action, attempt)` of
/// every repair. The parts here are hung: the host reports each
/// `probePage` unanswered at once, so the ladder's first step follows at
/// the same tick (`page.rs` tests the probe's own timing and answers).
fn run(health: &mut Health, until: u64) -> Vec<(u64, RepairAction, u32)> {
    let mut out = Vec::new();
    while let Some(at) = health.next_tick_ms().filter(|&at| at <= until) {
        out.extend(tick_hung(health, at).into_iter().map(|a| (at, a.action, a.attempt)));
    }
    out
}

/// One tick at `at` where every page is hung: each `probePage` is reported
/// unanswered at once and the tick runs again, so the repairs it lets through
/// come at the same instant. Returns the repairs, not the probes.
fn tick_hung(health: &mut Health, at: u64) -> Vec<Action> {
    let mut out = Vec::new();
    loop {
        let (probes, repairs): (Vec<Action>, Vec<Action>) =
            health.tick(at).into_iter().partition(|a| a.action == RepairAction::ProbePage);
        out.extend(repairs);
        if probes.is_empty() {
            return out;
        }
        for a in probes {
            health.repair_result(&a.id, a.action, Some(a.token), false, at);
        }
    }
}

fn part(health: &Health, id: &str) -> Option<PartView> {
    health.snapshot().parts.into_iter().find(|p| p.id == id)
}

/// Receipts of `id`, oldest first: `(action, outcome)`.
fn receipts(health: &Health, id: &str) -> Vec<(RepairAction, Outcome)> {
    let mut all: Vec<_> = health
        .snapshot()
        .receipts
        .into_iter()
        .filter(|r| r.id == id)
        .map(|r| (r.action, r.outcome))
        .collect();
    all.reverse();
    all
}

fn register(health: &mut Health, id: &str, kind: Kind, label: &str, now: u64) {
    health.register(id, kind, label, Some(now), true);
}

//! Recently closed retention (reopen-closed.md S1b), ported from the app's `ClosedRetention.prune`
//! and `ClosedHistoryRetention.check` (swift-out step A). Pure arithmetic: no I/O.
//!
//! The daemons store no limit: the app compares each daemon's closed-history mirror with
//! `history.closed.maxGroups` and `history.closed.maxAgeDays` and, when it is over one, sends
//! `closed.delete {all, keep_newest, before_ms}`. [`plan`] says what to delete, or, within the
//! limits, when to look again.

use serde::{Deserialize, Serialize};

const DAY_MS: u64 = 86_400_000;

/// One daemon's mirror against the limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    /// Groups to keep; 0 keeps every group.
    pub max_groups: i64,
    /// Days to keep a group; 0 keeps groups of any age.
    pub max_age_days: i64,
    /// The mirror's closed items (one per group).
    pub count: i64,
    /// The mirror holds its limit (`SessionStateMirror.closedLimit`), so it may lack older groups.
    pub full: bool,
    /// The oldest item's close, Unix ms; absent with no items.
    #[serde(default)]
    pub oldest_ms: Option<u64>,
    pub now_ms: u64,
}

/// What one `closed.delete` deletes: groups closed before `before_ms`, and every group but the
/// newest `keep_newest`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Prune {
    pub before_ms: Option<u64>,
    pub keep_newest: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    /// The delete to send; `None`: within the limits.
    pub prune: Option<Prune>,
    /// Within the limits: milliseconds until the oldest group turns too old, plus one;
    /// `None`: nothing to wait for (the app cancels the daemon's deadline).
    pub after_ms: Option<i64>,
}

/// The prune that brings the mirror within the limits at `now_ms`, `None` when it already is. A
/// full mirror may lack older groups, so with a limit set it always asks; the daemon then deletes
/// only what is over. An age too large for u64 milliseconds keeps everything, like a cutoff
/// before 1970.
pub fn prune(facts: &Facts) -> Option<Prune> {
    let mut prune = Prune::default();
    if facts.max_groups > 0 && (facts.full || facts.count > facts.max_groups) {
        prune.keep_newest = Some(facts.max_groups);
    }
    if facts.max_age_days > 0 {
        let cutoff = (facts.max_age_days as u64)
            .checked_mul(DAY_MS)
            .and_then(|age| facts.now_ms.checked_sub(age));
        if let Some(cutoff) = cutoff
            && (facts.full || facts.oldest_ms.is_some_and(|oldest| oldest < cutoff))
        {
            prune.before_ms = Some(cutoff);
        }
    }
    (prune != Prune::default()).then_some(prune)
}

/// Within the limits: the wait until the oldest group passes `max_age_days`, plus one (1 when that
/// has passed), clamped to i64. The Swift's `oldest &+ age` wraps; its `age` multiply trapped on
/// an absurd day count, which here wraps instead.
pub fn age_recheck_ms(max_age_days: i64, oldest_ms: Option<u64>, now_ms: u64) -> Option<i64> {
    if max_age_days <= 0 {
        return None;
    }
    let due = oldest_ms?.wrapping_add((max_age_days as u64).wrapping_mul(DAY_MS));
    let wait = due.saturating_sub(now_ms).wrapping_add(1);
    Some(i64::try_from(wait).unwrap_or(i64::MAX))
}

/// The check `ClosedHistoryRetention` runs on each connected daemon.
pub fn plan(facts: &Facts) -> Plan {
    match prune(facts) {
        Some(prune) => Plan { prune: Some(prune), after_ms: None },
        None => Plan {
            prune: None,
            after_ms: age_recheck_ms(facts.max_age_days, facts.oldest_ms, facts.now_ms),
        },
    }
}

#[cfg(test)]
#[path = "closed_retention_tests.rs"]
mod tests;

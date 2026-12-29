//! Policy/CORS log helpers and payload formatting for [`crate::gate`].

use crate::policy::Policy;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::{Mutex, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use super::{MAX_LOG, MAX_LOG_TEXT};

pub(super) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// `entry`'s URL, reason and CORS `what` cut at MAX_LOG_TEXT characters.
fn clip_log_text(entry: &mut Value) {
    for key in ["url", "reason", "what"] {
        if let Some(text) = entry.get(key).and_then(Value::as_str) {
            let length = text.chars().count();
            if length > MAX_LOG_TEXT {
                let cut: String = text.chars().take(MAX_LOG_TEXT).collect();
                entry.set(key, json!(format!("{cut}… ({length} characters)")));
            }
        }
    }
}

/// Appends to the host's CORS log, keeping the newest MAX_LOG entries.
pub(super) fn push_cors_log(log: &Mutex<VecDeque<Value>>, mut entry: Value) {
    clip_log_text(&mut entry);
    let mut log = log.lock().unwrap_or_else(PoisonError::into_inner);
    if log.len() >= MAX_LOG {
        log.pop_front();
    }
    log.push_back(entry);
}

/// Appends to the session's policy log (blocked requests and private-data
/// entries), keeping the newest MAX_LOG: a page can block without end.
/// URLs and reasons are cut at MAX_LOG_TEXT characters; a block that
/// repeats the newest one (same URL, reason, kind and tab) adds to its
/// `count` and `lastAt`; once older entries are dropped the log starts with
/// `{blocked: "dropped", count}`.
pub(super) fn push_log(log: &Mutex<VecDeque<Value>>, mut entry: Value) {
    clip_log_text(&mut entry);
    let mut log = log.lock().unwrap_or_else(PoisonError::into_inner);
    let same = |last: &Value| {
        entry.get("blocked").is_some()
            && ["url", "reason", "blocked", "targetId"]
                .iter()
                .all(|key| last.get(key) == entry.get(key))
    };
    if let Some(last) = log.back_mut()
        && last.get("blocked").and_then(Value::as_str) != Some("dropped")
        && same(last)
    {
        let count = last.get("count").and_then(Value::as_u64).unwrap_or(1).saturating_add(1);
        last.set("count", json!(count));
        last.set("lastAt", entry.get("at").cloned().unwrap_or(Value::Null));
        return;
    }
    log.push_back(entry);
    let dropped_row = log.front().and_then(|first| first.get("blocked")).and_then(Value::as_str)
        == Some("dropped");
    if log.len() > MAX_LOG.saturating_add(usize::from(dropped_row)) {
        if dropped_row && let Some(mut first) = log.pop_front() {
            log.pop_front();
            let count = first.get("count").and_then(Value::as_u64).unwrap_or(0).saturating_add(1);
            first.set("count", json!(count));
            log.push_front(first);
        } else if let Some(first) = log.front_mut() {
            *first = json!({
                "blocked": "dropped",
                "count": 1,
                "url": "",
                "reason": format!("older entries past the newest {MAX_LOG} were dropped"),
            });
        }
    }
}

pub(super) fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

/// `{name, domains, totp}`, main's described secret.
pub(super) fn described(name: &str, domains: &[String], totp: bool) -> Value {
    json!({"name": name, "domains": domains, "totp": totp})
}

/// The effective policy as the runtime shows it: the narrower allow list,
/// the union of prohibited domains, IP blocking from either layer.
pub(super) fn effective(policy: &Policy) -> Value {
    let raw = |list: &[crate::policy::DomainPattern]| {
        list.iter().map(|p| p.raw.clone()).collect::<Vec<_>>()
    };
    let (base, agent) = (policy.base(), policy.agent());
    let allowed = agent.allowed.as_deref().or(base.allowed.as_deref()).map(raw);
    let mut prohibited = raw(&base.prohibited);
    for p in raw(&agent.prohibited) {
        if !prohibited.contains(&p) {
            prohibited.push(p);
        }
    }
    let mut effective = json!({
        "allowed": allowed,
        "prohibited": prohibited,
        "blockIPs": base.block_ips || agent.block_ips,
        "locked": policy.locked(),
    });
    // The sites lent to the session now (RFD 0125 D7.2), only when it
    // holds a grant.
    if let Some(leases) = policy.leases() {
        effective.set("leasedSites", json!(leases.live_sites(now_ms())));
    }
    effective
}

/// A rect from a page answer `{x, y, <w>, <h>}` with finite numbers and a
/// size that is not negative.
pub(super) fn rect_of(value: &Value, w: &str, h: &str) -> Option<crate::automation_input::Rect> {
    let number = |name: &str| value.get(name).and_then(Value::as_f64).filter(|n| n.is_finite());
    let rect = crate::automation_input::Rect {
        x: number("x")?,
        y: number("y")?,
        w: number(w)?,
        h: number(h)?,
    };
    (rect.w >= 0.0 && rect.h >= 0.0).then_some(rect)
}

//! `acpmux slots plan`: the router's word on how many warm lane slots a host keeps (RFD 0220).
//!
//! Each lane host's fill pass (cmux-infra `tools/lane_slots_fill.py`) sizes its slots from its
//! own `wt new` demand, and asks this first (`acpmux slots plan --host H --json`): a repo the plan
//! names takes the plan's target (`lane_slots.demand_targets(router=...)`), the rest keep the
//! local rule. The router knows one thing the host does not: whether it will ever send a lane
//! there. A host it never places a lane on (held, reserved, draining, retired, stopped, no agent
//! sessions, not a lane host, a person's own machine, a last-resort host) gets 0 of every repo it
//! keeps slots of, so its disk is not spent on checkouts no lane takes. A host the router places
//! on gets no entry: its own demand decides, and the pick's locality term (`place_ranked`) sends
//! lanes to the slots it keeps.
//!
//! Output: `{"host": H, "repos": {REPO: {"target": 0, "why": TEXT}}}`.

use super::{lane_hosts_ledger, last_resort, personal, registry_lanes};
use serde_json::{Map, Value, json};

/// Why the router never places a lane on `host` at `now_ms` (Unix ms), from `registry` alone:
/// `None` when it may, or when there is no registry (outside the fleet nothing is planned).
pub fn refusal_at(registry: Option<&Value>, host: &str, now_ms: u64) -> Option<String> {
    let reg = registry?;
    let hosts = lane_hosts_ledger(Some(reg), now_ms, &[], None, None)?;
    let lanes = match registry_lanes(&hosts, host) {
        None => return Some("not in the fleet registry".into()),
        Some(l) if !l.is_object() => {
            return Some("not a lane host (no lanes entry in fleet-registry.json)".into());
        }
        Some(l) => l,
    };
    if let Some(why) = lanes.get(super::HELD).and_then(Value::as_str) {
        return Some(why.to_owned());
    }
    if personal(Some(reg), host) {
        return Some("a person's own machine".into());
    }
    last_resort(Some(reg), host).then(|| "a last-resort host, which takes no agent lane".into())
}

/// The plan for `host`, which keeps slots of `repos`: every one at 0 when `refusal` says why the
/// router never places a lane there, else none (its own demand decides).
pub fn plan(host: &str, repos: &[String], refusal: Option<&str>) -> Value {
    let mut out = Map::new();
    if let Some(why) = refusal {
        for repo in repos {
            out.insert(
                super::lane_slots::repo_key(repo),
                json!({"target": 0, "why": format!("the router places no lane here: {why}")}),
            );
        }
    }
    json!({"host": host, "repos": out})
}

/// The repos a lane-slots file lists, whatever its age: the ones a plan of 0 has to name.
pub fn repos_in(bytes: &[u8]) -> Vec<String> {
    let doc: Value = serde_json::from_slice(bytes).unwrap_or(Value::Null);
    let mut repos: Vec<String> = doc
        .get("repos")
        .and_then(Value::as_object)
        .map(|r| r.keys().map(|k| super::lane_slots::repo_key(k)).collect())
        .unwrap_or_default();
    repos.retain(|r| !r.is_empty());
    repos.sort();
    repos.dedup();
    repos
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "slots_plan_tests.rs"]
mod tests;

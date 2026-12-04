//! Each host's placement cost in dollars, the `cost` field `place` reports on every host row. The
//! order does not read it. The cost itself comes from the `cmux-place-cost` program (from PATH,
//! or `$CMUX_PLACE_COST_BIN`), which is not part of this repo; without it every row's `cost` is
//! null.
//!
//! What this daemon reads and hands it: rent from the registry's `lane_place.hourly_usd` by the
//! host's `gcp.machine_type` (else `lanes.machine_type`); zero for an owned machine (no
//! provider); unknown for a provider host with no price. Round trip zero for this machine.

use std::io::{Read, Write};
use std::time::Duration;

use cmux_process::{Command, Stdio};

use serde_json::{Value, json};

use super::{Work, canonical, machine_names, provider};

/// USD per hour for `name` (by name or alias): its machine type's price, `Some(0.0)` for an
/// owned machine, `None` for a provider host with no price or a host the registry lacks.
pub(super) fn rent(registry: Option<&Value>, name: &str) -> Option<f64> {
    let registry = registry?;
    let want = canonical(name);
    let (key, m) = registry
        .get("machines")?
        .as_object()?
        .iter()
        .find(|(n, m)| machine_names(n, m).contains(&want))?;
    let kind = m
        .pointer("/gcp/machine_type")
        .or_else(|| m.pointer("/lanes/machine_type"))
        .and_then(Value::as_str);
    if let Some(kind) = kind {
        return registry.pointer("/lane_place/hourly_usd")?.get(kind)?.as_f64();
    }
    provider(key, m).is_none().then_some(0.0)
}

/// The `cost` field of each host row (`hosts`: name and whether it is this machine), in order:
/// one run of the program for the whole verdict. Null for every row when it cannot answer.
pub(super) fn host_costs<'a>(
    registry: Option<&Value>,
    hosts: impl Iterator<Item = (&'a str, bool)>,
    work: Work,
) -> Vec<Value> {
    host_costs_with(registry, &hosts.collect::<Vec<_>>(), work, &run_program)
}

fn host_costs_with(
    registry: Option<&Value>,
    hosts: &[(&str, bool)],
    work: Work,
    program: &dyn Fn(&Value) -> Option<Value>,
) -> Vec<Value> {
    if hosts.is_empty() {
        return Vec::new();
    }
    let nodes: Vec<Value> = hosts
        .iter()
        .map(|(name, local)| {
            json!({
                "name": name,
                "rentUsdPerHour": rent(registry, name),
                "rttMs": local.then_some(0.0),
            })
        })
        .collect();
    let costs = program(&json!({"work": work.as_str(), "nodes": nodes}))
        .and_then(|reply| reply.get("costs").and_then(Value::as_array).cloned())
        .filter(|costs| costs.len() == hosts.len());
    costs.unwrap_or_else(|| vec![Value::Null; hosts.len()])
}

/// Runs `cmux-place-cost` with `request` on stdin, for at most two seconds; `None` when it is not
/// installed, fails or says something other than JSON.
fn run_program(request: &Value) -> Option<Value> {
    let program = crate::tool_env::var("CMUX_PLACE_COST_BIN")
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| "cmux-place-cost".to_owned());
    let mut child = Command::new(program)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let wrote = child.stdin.take().map(|mut stdin| stdin.write_all(request.to_string().as_bytes()));
    // A child still running past it ends with its handle (cmux_process::Child's drop).
    // timeout: costs are advisory; past it placement goes on without them.
    let status = child.wait_timeout(Duration::from_secs(2)).ok()??;
    if !status.success() || !matches!(wrote, Some(Ok(()))) {
        return None;
    }
    let mut out = String::new();
    child.stdout.take()?.read_to_string(&mut out).ok()?;
    serde_json::from_str(&out).ok()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "placement_cost_tests.rs"]
mod tests;

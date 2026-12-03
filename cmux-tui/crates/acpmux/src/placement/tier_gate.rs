//! AutoCloud's per-plan caps at an agent's machine start (RFD 0172 step 4, `cmux-tier-caps`).
//!
//! Leo, 2026-11-30: "in a sense it's essentially like giving a fast-path to any agent so they can
//! autoscale, right? do we want to put a maximum concurrent ram usage on users per tier?"
//!
//! A run VM (`run_vm.rs`) is the agent's fast path to more machines: each heavy command forks
//! one. With `autocloud.tierCaps` on, the fork first asks [`admit`]: the person's machines
//! (`cloud.machine.list`) and plan (`cloud.plan.get`) go through `cmux_tier_caps::decide`. Under
//! the cap, or over it by the plan's burst while the pool has room, the fork goes. Past it, the
//! start waits in line and the agent reads why on stderr, once; it is asked again every [`POLL`]
//! until a machine stops or pauses. A start still waiting at [`WAIT_MAX`], or one the plan can
//! never hold, runs the command on this machine instead: a cap never fails a command (RFD 0144,
//! "Where a command runs"). A read that fails lets the fork go: the control plane's own limits
//! still hold, and the gate never blocks work on a read it could not make.
//!
//! Counted as the crate counts: running, starting and pausing machines hold their RAM; a paused
//! machine (paused to disk) holds none, only its disk; deleting and failed machines hold nothing.
//! The person's own machine (`origin.kind` `person`, or a desktop) is the interactive one, whose
//! share agents never take. Off by default (`autocloud.tierCaps`), until measured.

use cmux_tier_caps::{Decision, Kind, Machine, Pool, Request, State, Tier};
use serde_json::Value;
use std::future::Future;
use std::time::Duration;

/// How often a waiting start asks again.
pub const POLL: Duration = Duration::from_secs(15);
/// How long a start waits in line before its command runs here instead.
pub const WAIT_MAX: Duration = Duration::from_secs(10 * 60);
/// The user every listed machine is counted for: the credential lists the person's own.
pub const USER: &str = "self";
/// A fork's RAM when neither its size nor its source's is known: the smallest ladder size.
const DEFAULT_RAM_MB: u64 = 4 * 1024;
/// The stderr prefix of the gate's notes (the router's own words, `run_vm::is_note`'s family).
pub const NOTE: &str = "[run-vm] ";

/// Whether the caps are on: `autocloud.tierCaps: true` in the settings file.
pub fn on() -> bool {
    use crate::user_settings::{self, Settings};
    match user_settings::read() {
        Settings::Parsed(doc) => cmux_tier_caps::enabled_in(&doc),
        _ => false,
    }
}

/// What the gate reads each time it asks: the person's plan and machines, each as the read
/// route's value (`cloud.plan.get`, `cloud.machine.list`).
pub trait Fleet: Send + Sync {
    fn read(&self) -> impl Future<Output = Result<(Value, Value), String>> + Send;
}

/// What [`admit`] answers.
#[derive(Debug, Clone, PartialEq)]
pub enum Gate {
    /// Fork: admitted, in burst, or after a reclaim (the decision, for the row).
    Go(Decision),
    /// Run the command here, and why (the plan can never hold it, or it waited [`WAIT_MAX`]).
    Here(String),
}

/// The plan's tier from a `cloud.plan.get` value (`plan_id` at the top or under `plan`).
pub fn tier_of(plan: &Value) -> Tier {
    let id = plan
        .get("plan_id")
        .or_else(|| plan.pointer("/plan/plan_id"))
        .and_then(Value::as_str)
        .unwrap_or("free");
    Tier::of_plan_id(id)
}

/// The shared pool's RAM from the plan value's `usage.pool_ram_mb`, when the control plane sends
/// it; without it the pool is taken as roomy, so burst is held only by the plan's burst cap.
pub fn pool_of(plan: &Value) -> Pool {
    let mb = plan.pointer("/usage/pool_ram_mb").and_then(Value::as_u64);
    Pool::new(mb.unwrap_or(u64::MAX))
}

/// The machines of a `cloud.machine.list` value, as the crate counts them.
pub fn machines_of(list: &Value) -> Vec<Machine> {
    let rows = list.get("machines").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
    rows.iter().filter_map(machine_of).collect()
}

fn machine_of(row: &Value) -> Option<Machine> {
    let state = match row.get("status").and_then(Value::as_str)? {
        "provisioning" | "starting" => State::Provisioning,
        "running" | "pausing" => State::Running,
        "paused" => State::PausedToDisk,
        _ => return None,
    };
    let person = row.pointer("/origin/kind").and_then(Value::as_str) == Some("person")
        || row.get("desktop").and_then(Value::as_bool) == Some(true);
    let mb = |k: &str| row.pointer(&format!("/size/{k}")).and_then(Value::as_u64).unwrap_or(0);
    Some(Machine {
        id: row.get("id").and_then(Value::as_str).unwrap_or_default().to_owned(),
        user: USER.to_owned(),
        kind: if person { Kind::Interactive } else { Kind::Agent },
        state,
        ram_mb: mb("memory_mb"),
        disk_mb: mb("disk_mb"),
        burst: false,
        seq: row.get("created_at").and_then(Value::as_u64).unwrap_or(0),
    })
}

/// The fork of `source` as a request: `ram_mb` when the run VM is sized, else the source's; the
/// source's disk (a fork copies it).
pub fn request(source: &str, ram_mb: Option<u64>, tier: Tier, machines: &[Machine]) -> Request {
    let src = machines.iter().find(|m| m.id == source);
    Request {
        id: format!("fork-of-{source}"),
        user: USER.to_owned(),
        tier,
        kind: Kind::Agent,
        ram_mb: ram_mb
            .or_else(|| src.map(|m| m.ram_mb).filter(|mb| *mb > 0))
            .unwrap_or(DEFAULT_RAM_MB),
        disk_mb: src.map(|m| m.disk_mb).unwrap_or(0),
    }
}

/// Ask until the fork of `source` may go, or must run here. `note` gets the gate's lines for the
/// agent (stderr); `sleep` waits between asks. `poll` and `wait_max` are [`POLL`], [`WAIT_MAX`].
pub async fn admit<F, S, Fut>(
    fleet: &F,
    source: &str,
    ram_mb: Option<u64>,
    mut note: impl FnMut(&str),
    sleep: S,
    (poll, wait_max): (Duration, Duration),
) -> Gate
where
    F: Fleet,
    S: Fn(Duration) -> Fut,
    Fut: Future<Output = ()>,
{
    let mut waited = Duration::ZERO;
    let mut told = false;
    loop {
        let (plan, list) = match fleet.read().await {
            Ok(read) => read,
            Err(e) => {
                note(&format!("{NOTE}plan caps not read ({e}); the start goes"));
                return Gate::Go(Decision::Admit);
            }
        };
        let machines = machines_of(&list);
        let req = request(source, ram_mb, tier_of(&plan), &machines);
        let decision = cmux_tier_caps::decide(&req, &machines, pool_of(&plan));
        match decision {
            Decision::Refuse { reason } => return Gate::Here(reason),
            Decision::Queue { reason, .. } => {
                if waited >= wait_max {
                    let mins = wait_max.as_secs() / 60;
                    return Gate::Here(format!("still waiting after {mins} min: {reason}"));
                }
                if !told {
                    note(&format!("{NOTE}waiting for room on the plan: {reason}"));
                    told = true;
                }
                sleep(poll).await;
                waited = waited.saturating_add(poll);
            }
            go => {
                if told {
                    note(&format!(
                        "{NOTE}room on the plan after {} s; the start goes",
                        waited.as_secs()
                    ));
                }
                return Gate::Go(go);
            }
        }
    }
}

/// The person's usage against the plan's caps (`acpmux vm-usage`): active GB, machines and disk
/// against each cap, as `cmux_tier_caps::usage_view` writes it, and whether the gate is `enforced`.
pub fn usage_view(plan: &Value, list: &Value, enforced: bool) -> Value {
    let machines = machines_of(list);
    let tier = tier_of(plan);
    let mut view =
        cmux_tier_caps::usage_view(USER, tier, &machines, &cmux_tier_caps::Queue::default());
    if let Some(o) = view.as_object_mut() {
        o.insert("enforced".into(), Value::Bool(enforced));
    }
    view
}

/// `acpmux vm-usage`: the person's usage view on stdout, from this machine's Cloud credential.
#[cfg(unix)]
pub async fn usage_main() -> anyhow::Result<()> {
    let cloud = super::sub_fork::CloudMachines::from_env(|k| std::env::var(k).ok())
        .map_err(|e| anyhow::anyhow!("vm-usage: {e}"))?;
    let (plan, list) = cloud.read().await.map_err(|e| anyhow::anyhow!("vm-usage: {e}"))?;
    println!("{}", serde_json::to_string_pretty(&usage_view(&plan, &list, on()))?);
    Ok(())
}

/// `acpmux vm-usage` needs the unix Cloud client.
#[cfg(not(unix))]
pub async fn usage_main() -> anyhow::Result<()> {
    anyhow::bail!("vm-usage: Cloud reads need a unix build of acpmux")
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "tier_gate_tests.rs"]
mod tests;

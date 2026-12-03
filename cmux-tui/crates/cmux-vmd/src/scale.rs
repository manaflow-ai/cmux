//! `cmux-vmd fleet scale`: grow and shrink the vmd host fleet with load (Leo, 2026-11-30: "the
//! autoscaling of the vms themselves when there's lots of subagents").
//!
//! [`crate::place`] fills the hosts the fleet has and answers overflow when they are full; nothing
//! bought a host or gave one back. [`decide`] is that missing step. It reads the same counted
//! capacity (after the ledger's in-flight starts), the starts waiting for a slot (`--want N`: a burst
//! of subagents is many starts at once), and its own state between runs (schema `vmd-scale/v1`), and
//! answers one of:
//!
//! - `up`: the starts waiting exceed what the hosts still place, counting hosts already being added.
//!   It asks for enough hosts to hold the shortfall (each new host is assumed to hold as many slots as
//!   the largest host the fleet has), capped by `max_hosts`, at most once per `up_cooldown`.
//! - `down`: nothing is waiting, no host is being added, the last `up` is older than `down_after_up`,
//!   and a host has run nothing (no machine running, paused or starting, no memory committed) for
//!   `idle_grace`. Only one host per run, only above `min_hosts`, and only when the hosts left still
//!   place `keep_slots` machines. Picking the host idle longest.
//! - `hold`, with the reason.
//!
//! The gaps between `up` (demand now), `down` (idle for minutes, and long after the last up) are the
//! hysteresis: a burst that comes and goes cannot buy and release the same host back to back.
//!
//! Dry run by default: the decision record is printed and the state is saved, nothing is bought or
//! released. `--apply` acts, and only through the fleet registry's `vmd_scale` block:
//! `{"providers": [{"name", "argv", "terminal"}], "release": {"argv"}, "timeout_seconds", "root"}`.
//! A relative program in an argv resolves against `root`, itself relative to the registry file's
//! directory (default: that directory); an absolute program is used as is. A provider is given
//! `--class VxG --budget S --registry PATH` and answers `{"host": NAME}` (or `{"error": WHY}`,
//! `"terminal": true` ending the chain) on its last stdout line. A `down` first drains the host
//! (`POST /v1/host/drain`: it refuses new work and writes every machine to disk), then runs
//! `release` with `--host NAME --registry PATH`. With no `vmd_scale` block, `--apply` acts on nothing.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::place::{self, Class, HostCapacity, Policy};

pub const STATE_SCHEMA: &str = "vmd-scale/v1";
pub const DECISION_SCHEMA: &str = "vmd-scale-decision/v1";

/// The knobs, with defaults sized from acpmux's lane autoscale (2 min cooldown, 240 s provider budget).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScalePolicy {
    /// No second `up` within this of the last one.
    pub up_cooldown_ms: u64,
    /// No `down` within this of the last `up`.
    pub down_after_up_ms: u64,
    /// A host must be empty this long before it is released.
    pub idle_grace_ms: u64,
    /// A host asked for counts as coming capacity this long; past it, it is forgotten.
    pub add_ttl_ms: u64,
    pub min_hosts: u64,
    pub max_hosts: u64,
    /// Slots of the class the hosts left after a `down` must still place.
    pub keep_slots: u64,
    /// Slots a new host is assumed to hold when the fleet has no host to measure.
    pub new_host_slots: u64,
}

impl Default for ScalePolicy {
    fn default() -> Self {
        Self {
            up_cooldown_ms: 2 * 60 * 1000,
            down_after_up_ms: 15 * 60 * 1000,
            idle_grace_ms: 10 * 60 * 1000,
            add_ttl_ms: 10 * 60 * 1000,
            min_hosts: 1,
            max_hosts: 16,
            keep_slots: 1,
            new_host_slots: 8,
        }
    }
}

/// A host asked for and not yet seen accepting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Adding {
    /// The host a provider named, when it named one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    pub slots: u64,
    pub at_unix_ms: u64,
}

/// What `scale` keeps between runs (schema `vmd-scale/v1`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScaleState {
    pub schema: String,
    #[serde(default)]
    pub last_up_unix_ms: u64,
    #[serde(default)]
    pub last_down_unix_ms: u64,
    #[serde(default)]
    pub adding: Vec<Adding>,
    /// Hosts empty since, by name.
    #[serde(default)]
    pub idle_since: BTreeMap<String, u64>,
}

impl Default for ScaleState {
    fn default() -> Self {
        Self {
            schema: STATE_SCHEMA.to_owned(),
            last_up_unix_ms: 0,
            last_down_unix_ms: 0,
            adding: Vec::new(),
            idle_since: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum Action {
    Up { hosts: u64 },
    Down { host: String },
    Hold { reason: HoldReason },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HoldReason {
    /// The hosts (and hosts being added) hold what is waiting, and no host is idle past its grace.
    Enough,
    /// More is wanted, but an `up` ran within `up_cooldown`.
    UpCooldown,
    /// More is wanted, but the fleet is at `max_hosts`.
    MaxHosts,
    /// A host is idle past its grace, but an `up` ran within `down_after_up`, or one is still coming.
    DownAfterUp,
    /// A host is idle past its grace, but releasing it leaves too little (`min_hosts`, `keep_slots`).
    KeepFloor,
}

/// One run's answer (schema `vmd-scale-decision/v1`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScaleDecision {
    pub schema: String,
    pub class: String,
    pub at_unix_ms: u64,
    #[serde(flatten)]
    pub action: Action,
    pub want: u64,
    pub placeable_slots: u64,
    pub adding_slots: u64,
    pub hosts_accepting: u64,
    pub hosts_adding: u64,
    /// Slots one new host is counted as.
    pub host_slots: u64,
    /// Hosts empty past their grace, longest first.
    pub idle_hosts: Vec<String>,
}

/// A host that runs nothing: nothing to move before it goes.
fn empty(h: &HostCapacity) -> bool {
    h.machines_running == 0
        && h.machines_paused == 0
        && h.starts_in_flight == 0
        && h.committed_mib == 0
}

/// Decides one step and updates `st` with what this run saw (idle clocks, arrived hosts). The caller
/// records an applied `up` or `down` with [`ScaleState::upped`] and [`ScaleState::downed`].
pub fn decide(
    hosts: &[HostCapacity],
    class: &Class,
    policy: Policy,
    want: u64,
    sp: &ScalePolicy,
    st: &mut ScaleState,
    now: u64,
) -> ScaleDecision {
    let accepting: Vec<&HostCapacity> = hosts.iter().filter(|h| h.accepting).collect();
    // A host asked for is coming until it is seen accepting or its time runs out.
    st.adding.retain(|a| {
        now.saturating_sub(a.at_unix_ms) <= sp.add_ttl_ms
            && !a.host.as_ref().is_some_and(|n| accepting.iter().any(|h| h.host == *n))
    });
    // Idle clocks: start on an empty accepting host, stop on anything else.
    st.idle_since.retain(|n, _| accepting.iter().any(|h| h.host == *n && empty(h)));
    for h in accepting.iter().filter(|h| empty(h)) {
        st.idle_since.entry(h.host.clone()).or_insert(now);
    }
    let placeable = place::placeable(hosts, class, policy);
    let host_slots = accepting
        .iter()
        .map(|h| h.slots_total(class))
        .max()
        .filter(|n| *n > 0)
        .unwrap_or(sp.new_host_slots.max(1));
    let adding_slots: u64 = st.adding.iter().map(|a| a.slots).sum();
    let hosts_accepting = accepting.len() as u64;
    let hosts_adding = st.adding.len() as u64;
    let mut idle: Vec<(&String, &u64)> = st
        .idle_since
        .iter()
        .filter(|(_, since)| now.saturating_sub(**since) >= sp.idle_grace_ms)
        .collect();
    idle.sort_by_key(|(n, since)| (**since, (*n).clone()));
    let idle_hosts: Vec<String> = idle.iter().map(|(n, _)| (*n).clone()).collect();

    let shortfall = want.saturating_sub(placeable + adding_slots);
    let action = if shortfall > 0 {
        let need = shortfall.div_ceil(host_slots);
        let room = sp.max_hosts.saturating_sub(hosts_accepting + hosts_adding);
        if room == 0 {
            Action::Hold { reason: HoldReason::MaxHosts }
        } else if st.last_up_unix_ms > 0
            && now.saturating_sub(st.last_up_unix_ms) < sp.up_cooldown_ms
        {
            Action::Hold { reason: HoldReason::UpCooldown }
        } else {
            Action::Up { hosts: need.min(room) }
        }
    } else if want > 0 || idle_hosts.is_empty() {
        Action::Hold { reason: HoldReason::Enough }
    } else if hosts_adding > 0
        || (st.last_up_unix_ms > 0 && now.saturating_sub(st.last_up_unix_ms) < sp.down_after_up_ms)
    {
        Action::Hold { reason: HoldReason::DownAfterUp }
    } else {
        let keeps = |gone: &str| {
            let rest: Vec<HostCapacity> =
                hosts.iter().filter(|h| h.host != gone).cloned().collect();
            rest.iter().filter(|h| h.accepting).count() as u64 >= sp.min_hosts.max(1)
                && place::placeable(&rest, class, policy) >= sp.keep_slots
        };
        match idle_hosts.iter().find(|n| keeps(n)) {
            Some(host) => Action::Down { host: host.clone() },
            None => Action::Hold { reason: HoldReason::KeepFloor },
        }
    };
    ScaleDecision {
        schema: DECISION_SCHEMA.to_owned(),
        class: class.name.clone(),
        at_unix_ms: now,
        action,
        want,
        placeable_slots: placeable,
        adding_slots,
        hosts_accepting,
        hosts_adding,
        host_slots,
        idle_hosts,
    }
}

impl ScaleState {
    /// An `up` ran: hosts named by providers (None for one that named none) count as coming.
    pub fn upped(&mut self, hosts: &[Option<String>], slots: u64, now: u64) {
        self.last_up_unix_ms = now;
        self.adding.extend(hosts.iter().map(|h| Adding {
            host: h.clone(),
            slots,
            at_unix_ms: now,
        }));
    }

    /// A `down` ran on `host`.
    pub fn downed(&mut self, host: &str, now: u64) {
        self.last_down_unix_ms = now;
        self.idle_since.remove(host);
    }
}

/// The registry's `vmd_scale` block, its programs resolved against the block's `root`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    pub providers: Vec<Provider>,
    pub release: Option<Vec<String>>,
    pub budget_s: u64,
    pub registry: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Provider {
    pub name: String,
    pub argv: Vec<String>,
    pub terminal: bool,
}

const BUDGET_DEFAULT: u64 = 240;
const BUDGET_MAX: u64 = 3600;
/// Seconds a provider gets past its budget before it is killed.
const SLACK: u64 = 10;

/// The directory a relative program resolves against: the block's `root`, relative to the
/// registry file's directory, else that directory.
fn root_of(spec: &Value, registry: &Path) -> PathBuf {
    let dir = registry.parent().unwrap_or(Path::new("."));
    match spec.get("root").and_then(Value::as_str) {
        Some(root) => dir.join(root),
        None => dir.to_path_buf(),
    }
}

/// None when the registry has no `vmd_scale` block, or the block names no provider and no release.
pub fn plan(registry_json: &Value, registry: &Path) -> Option<Plan> {
    let spec = registry_json.get("vmd_scale")?;
    let ws = root_of(spec, registry);
    let resolve = |v: &Value| -> Option<Vec<String>> {
        let words: Vec<&str> = v.as_array()?.iter().filter_map(Value::as_str).collect();
        let (program, rest) = words.split_first()?;
        let mut argv = vec![ws.join(program).to_string_lossy().into_owned()];
        argv.extend(rest.iter().map(|w| (*w).to_owned()));
        Some(argv)
    };
    let providers: Vec<Provider> = spec
        .get("providers")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|p| {
            Some(Provider {
                name: p.get("name").and_then(Value::as_str).unwrap_or("provider").to_owned(),
                argv: resolve(p.get("argv")?)?,
                terminal: p.get("terminal").and_then(Value::as_bool) == Some(true),
            })
        })
        .collect();
    let release = spec.get("release").and_then(|r| r.get("argv")).and_then(resolve);
    let budget_s = spec
        .get("timeout_seconds")
        .and_then(Value::as_u64)
        .filter(|s| *s >= 1)
        .map_or(BUDGET_DEFAULT, |s| s.min(BUDGET_MAX));
    (!providers.is_empty() || release.is_some()).then(|| Plan {
        providers,
        release,
        budget_s,
        registry: registry.to_path_buf(),
    })
}

/// What one provider run answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    Host(String),
    Failed { why: String, terminal: bool },
}

/// The last stdout line of a provider, read as `{"host"}` or `{"error"}`.
pub fn read_answer(ok: bool, stdout: &str, declared_terminal: bool) -> Answer {
    let last: Option<Value> = stdout
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .and_then(|l| serde_json::from_str(l).ok());
    let terminal = declared_terminal
        || last.as_ref().and_then(|v| v.get("terminal")).and_then(Value::as_bool) == Some(true);
    match last.as_ref().and_then(|v| v.get("host")).and_then(Value::as_str) {
        Some(h) if ok && !h.is_empty() => Answer::Host(h.to_owned()),
        _ => Answer::Failed {
            why: last
                .as_ref()
                .and_then(|v| v.get("error"))
                .and_then(Value::as_str)
                .map_or_else(|| format!("no host (exit ok: {ok})"), str::to_owned),
            terminal,
        },
    }
}

/// Runs `argv` with `extra`, killed past `budget_s + SLACK`; (exit ok, stdout). Its stdout goes to a
/// temp file, so a chatty provider never blocks on a full pipe while it is waited on.
async fn run_argv(argv: &[String], extra: &[String], budget_s: u64) -> Result<(bool, String)> {
    let (program, rest) = argv.split_first().context("empty argv")?;
    let program = program.clone();
    let args: Vec<String> = rest.iter().chain(extra).cloned().collect();
    tokio::task::spawn_blocking(move || -> Result<(bool, String)> {
        use std::io::{Read as _, Seek as _};
        let mut out = tempfile_in_tmp()?;
        let mut cmd = cmux_process::Command::new(&program);
        cmd.args(&args).stdin(cmux_process::Stdio::null()).stdout(out.try_clone()?);
        let mut child = cmd.spawn().with_context(|| format!("spawn {program}"))?;
        let Some(status) = child.wait_timeout(Duration::from_secs(budget_s + SLACK))? else {
            let _ = child.kill();
            let _ = child.wait();
            anyhow::bail!("{program}: past its {budget_s} s budget");
        };
        let mut text = String::new();
        out.rewind()?;
        out.read_to_string(&mut text)?;
        Ok((status.success(), text))
    })
    .await
    .context("provider task")?
}

/// An unnamed file under the temp dir: unlinked at once, gone when closed.
fn tempfile_in_tmp() -> Result<std::fs::File> {
    let path = std::env::temp_dir().join(format!("vmd-scale-{}", uuid::Uuid::new_v4().simple()));
    let f = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&path)
        .with_context(|| format!("open {}", path.display()))?;
    let _ = std::fs::remove_file(&path);
    Ok(f)
}

/// Asks the providers in order for one host; the first host, or a terminal answer, ends the chain.
pub async fn add_one(plan: &Plan, class: &Class) -> (Option<String>, Vec<Value>) {
    let mut log = Vec::new();
    let extra = [
        "--class".to_owned(),
        class.name.clone(),
        "--budget".to_owned(),
        plan.budget_s.to_string(),
        "--registry".to_owned(),
        plan.registry.to_string_lossy().into_owned(),
    ];
    for p in &plan.providers {
        let answer = match run_argv(&p.argv, &extra, plan.budget_s).await {
            Ok((ok, stdout)) => read_answer(ok, &stdout, p.terminal),
            Err(e) => Answer::Failed { why: format!("{e:#}"), terminal: p.terminal },
        };
        match answer {
            Answer::Host(h) => {
                log.push(serde_json::json!({"provider": p.name, "host": h}));
                return (Some(h), log);
            }
            Answer::Failed { why, terminal } => {
                log.push(serde_json::json!({"provider": p.name, "error": why}));
                if terminal {
                    break;
                }
            }
        }
    }
    (None, log)
}

/// Runs the release argv for `host`; Ok on exit 0.
pub async fn release(plan: &Plan, host: &str) -> Result<()> {
    let argv = plan.release.as_ref().context("vmd_scale has no release argv")?;
    let extra = [
        "--host".to_owned(),
        host.to_owned(),
        "--registry".to_owned(),
        plan.registry.to_string_lossy().into_owned(),
    ];
    let (ok, stdout) = run_argv(argv, &extra, plan.budget_s).await?;
    anyhow::ensure!(ok, "release {host}: {}", stdout.lines().last().unwrap_or("failed"));
    Ok(())
}

#[cfg(test)]
#[path = "scale_tests.rs"]
mod tests;

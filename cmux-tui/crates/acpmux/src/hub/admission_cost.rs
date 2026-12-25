//! What a new session costs this host, measured, and whether that fits the room the host
//! measures now: the saturated hold's test (`admission.rs` `holds_saturated`), in place of a
//! count of live sessions against `lanes.max_lanes`.
//!
//! Leo, 2026-12-10: "dont get blocked by starting up cloud codex chats; i literally already have
//! codex logged in on this machine and you can just start a ton", and the same day: "it's fine to
//! put codex in the cloud on my mac. always. theoretically acpmux/cmux should barely need to have
//! anything resource-wise that gets expended when the agents themselves aren't running locally but
//! merely a view of what it is". A person's Mac refused a Codex start with "25 live sessions, past
//! its cap of 16, and is saturated (saturated:mem)": a count, while a Codex harness there used
//! 1.5% of a core and 93 MB (`ps`, 2026-12-10).
//!
//! The cost of a session of a harness family is the mean of what this daemon's live sessions of
//! that family use now (`session_usage.rs`: each one's process trees, its tool calls included, so
//! a session whose work runs on a fleet Mac through `CMUX_WORK_HOST` costs what its harness and its
//! ssh use here). With none of that family running, a prior: [`CODEX_PRIOR`] for Codex, the host
//! budget's [`NEW_SESSION_PRIOR`] for any other. A session that is only viewed here (its harness
//! runs on a peer) is created on that peer and never reaches this check: it costs this host
//! nothing.
//!
//! It fits when the host's measured available memory, less the host budget's low line, holds its
//! resident bytes, and when its CPU is under [`NEGLIGIBLE_CPU`] or the host's measured CPU headroom
//! (cores at the hot line less load1) holds it. A reading that is missing fits: an unread host is
//! never refused on a guess.

use cmux_host_budget::{NEW_SESSION_PRIOR, SessionCost};
use serde_json::Value;

/// A Codex harness with no Codex session here to measure: what one used on a busy Mac on
/// 2026-12-10 (1.5% of a core and 93 MB per process), rounded up.
pub(crate) const CODEX_PRIOR: SessionCost = SessionCost { cpu_cores: 0.1, rss_bytes: 256 << 20 };

/// Under a quarter of a core, a session cannot slow the sessions a host has, whatever its load.
pub(crate) const NEGLIGIBLE_CPU: f64 = 0.25;

/// The share of RAM kept free: the host budget's low line (`shadow.rs` `MEM_LOW_AVAILABLE`).
const MEM_FLOOR: f64 = 0.08;

/// Load per core at which CPU is hot (`shadow.rs` `CPU_HOT_LOAD_PER_CORE`).
const CPU_HOT_LOAD_PER_CORE: f64 = 1.25;

/// Default CPU busy percent limit when `/pressure/cpu_limit_pct` is absent
/// (`cmux_host_budget::Formula::default().cpu_busy_pct`).
const CPU_LIMIT_PCT: f64 = 90.0;

/// The room a host measures now, from its health reading (`shadow_admission::local_health`).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub(crate) struct Room {
    /// Bytes available above the floor; `None` unread.
    pub mem_bytes: Option<f64>,
    /// Cores free under the hot line; `None` unread. Negative past it.
    pub cpu_cores: Option<f64>,
}

impl Room {
    /// The room in a host's health JSON: `pressure.available_ram_fraction`, `ram.totalBytes`,
    /// `pressure.cpu_busy_pct` (against `pressure.cpu_limit_pct`, else 90%) or OS load
    /// (`load.0` / `pressure.load1`), and `pressure.cores` (or `cpus`).
    pub(crate) fn of(health: &Value) -> Self {
        let num = |p: &str| health.pointer(p).and_then(Value::as_f64).filter(|v| v.is_finite());
        let avail = num("/pressure/available_ram_fraction");
        let total = num("/ram/totalBytes");
        let cores = num("/pressure/cores").or_else(|| num("/cpus")).filter(|c| *c > 0.0);
        let cpu_cores = cores.and_then(|c| {
            if let Some(busy_pct) = num("/pressure/cpu_busy_pct") {
                let limit_pct = num("/pressure/cpu_limit_pct")
                    .filter(|p| *p > 0.0 && *p <= 100.0)
                    .unwrap_or(CPU_LIMIT_PCT);
                Some(c * (limit_pct - busy_pct) / 100.0)
            } else {
                let load = num("/load/0").or_else(|| num("/pressure/load1"))?;
                Some(c * CPU_HOT_LOAD_PER_CORE - load)
            }
        });
        Self { mem_bytes: avail.zip(total).map(|(a, t)| (a - MEM_FLOOR) * t), cpu_cores }
    }
}

/// Whether `cost` fits `room` (module docs).
pub(crate) fn fits(cost: &SessionCost, room: &Room) -> bool {
    let mem = room.mem_bytes.is_none_or(|m| m >= cost.rss_bytes as f64);
    let cpu = cost.cpu_cores < NEGLIGIBLE_CPU || room.cpu_cores.is_none_or(|c| c >= cost.cpu_cores);
    mem && cpu
}

/// The cost of a new session of `family` from the measured `(family, cpu_cores, rss_bytes)` of
/// this host's live sessions (module docs).
pub(crate) fn cost(family: &str, measured: &[(String, f64, u64)]) -> SessionCost {
    let same: Vec<_> = measured.iter().filter(|(f, _, _)| same_family(f, family)).collect();
    if same.is_empty() {
        return prior(family);
    }
    let n = same.len() as f64;
    SessionCost {
        cpu_cores: same.iter().map(|(_, c, _)| *c).sum::<f64>() / n,
        rss_bytes: (same.iter().map(|(_, _, r)| *r as f64).sum::<f64>() / n) as u64,
    }
}

fn prior(family: &str) -> SessionCost {
    if same_family(family, "codex") { CODEX_PRIOR } else { NEW_SESSION_PRIOR }
}

fn same_family(a: &str, b: &str) -> bool {
    let norm = |s: &str| s.trim().to_ascii_lowercase();
    let (a, b) = (norm(a), norm(b));
    a == b || a.starts_with(&b) || b.starts_with(&a)
}

/// The line the refusal and the log carry: what it costs and what room there is.
pub(crate) fn describe(family: &str, cost: &SessionCost, room: &Room) -> String {
    let gib = |b: f64| b / f64::from(1u32 << 30);
    let mem = room.mem_bytes.map_or("unread".into(), |m| format!("{:.1} GiB", gib(m)));
    let cpu = room.cpu_cores.map_or("unread".into(), |c| format!("{c:.1} cores"));
    format!(
        "a {family} session costs {:.2} cores and {:.2} GiB here (measured); the host has {mem} and {cpu} of room",
        cost.cpu_cores,
        gib(cost.rss_bytes as f64)
    )
}

/// Each sampled session's family and use, from `roots`' families (`Hub::usage_roots`).
pub(crate) fn measured(
    usage: &super::session_usage::AgentsUsage,
    family: &std::collections::HashMap<String, String>,
) -> Vec<(String, f64, u64)> {
    usage
        .sessions
        .iter()
        .filter_map(|u| Some((family.get(&u.id)?.clone(), u.load.cpu_cores, u.load.rss_bytes)))
        .collect()
}

impl super::Hub {
    /// This daemon's live sessions' process roots (as `host_pressure_status` reads them) and
    /// each one's harness family, for [`measured`] after `session_usage::sample` (blocking).
    pub(crate) fn usage_roots(
        &self,
    ) -> (Vec<super::session_usage::Roots>, std::collections::HashMap<String, String>) {
        let mut roots = Vec::new();
        let mut family = std::collections::HashMap::new();
        for s in self.indexed_live_sessions() {
            let harness = s.child.try_lock().ok().and_then(|c| c.as_ref().and_then(|c| c.pid));
            let mut pids: Vec<u32> = harness.into_iter().collect();
            pids.extend(self.bg_running_pids(&s));
            if pids.is_empty() {
                continue;
            }
            let active = s.turn().is_some();
            family.insert(
                s.id.clone(),
                s.read_meta(|m| m.family.clone().unwrap_or_else(|| m.harness.clone())),
            );
            roots.push(super::session_usage::Roots { id: s.id.clone(), active, pids });
        }
        (roots, family)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "admission_cost_tests.rs"]
mod tests;

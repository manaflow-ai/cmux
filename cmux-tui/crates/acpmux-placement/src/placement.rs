//! Where new work goes: the one placement engine `new --host auto` and
//! `dispatch --host auto` call (`pick`), and the sub-session tool's host
//! `auto` too, with this machine its only candidate (a family lives on one
//! daemon; `server/place.rs` `subsession_host`).
//!
//! Each candidate is a connected peer (or this machine) with its last health
//! reading (`peer_health.rs`). A host's room is counted in lanes it can still
//! take, from its own size, so a big busy machine beats a small idle one
//! (Leo, 2026-10-24: "not all machines are built equally"):
//!
//! - RAM: (free − `reserved_gb`) / `per_lane_gb`, under one lane while that headroom is short of
//!   the work's measured peak (`peak_gb` for an agent lane, `build_peak_gb` for a build): one
//!   lint, type check or rustc must fit next to the lanes there (2026-11-29: a held GCP lane VM
//!   with 31 GB and no swap hung when one lane's `tsgolint` reached 5.7 GB; 8 lanes died);
//! - CPU: (cores − 1-minute load) / `cores_per_lane`;
//! - disk: (free − `free_gb_floor`) / `disk_per_lane_gb`;
//! - lanes: the lane limit − live agents, counted as leo-workspace's `lane_admission.room_for`
//!   counts it: `max_lanes`, or `headroom_max_lanes` while the other three show room for a lane.
//!
//! The smallest of the four is its room. Among hosts with room, lanes against the cap decide
//! first, in lane_admission's pick order: under `max_lanes` (or no cap configured), then past it
//! on measured headroom, then a host with a cap whose reading has no live count, then full. Then
//! the registry's `lane_place.placement_preference`, as the lane placer does
//! (`tiers`): a list best first of providers (`freestyle`, `gcp`) and machine names, so a
//! Freestyle lane VM with room beats a less-loaded GCP one (Leo, 2026-10-29: Freestyle is
//! "pound for pound just cheaper than GCP"; 2026-10-31: "WHY GCP IF WE HAVE FREESTYLE???").
//! Hosts in no tier come after. Then the most room wins, then the
//! registry's `rank`, then fewer live agents. A host is passed over when its
//! room is under one lane or its budget verdict is over (memory pressure is
//! one of its terms). Swap used never passes a host over: a host keeps swap
//! full long after its load drops, with plenty of RAM free, which is not
//! pressure, so an entry's `max_swap_used_fraction` is information only. It
//! is refused when its role forbids the work. When every host
//! is passed over for room or load, the one least far past its limits
//! (lanes over its cap, RAM under its floor, counted in lanes) takes
//! the work anyway and the verdict says so (`overloaded`): load and lane
//! caps only warn, and no launch is refused for them (Leo's rulebook, as
//! lane-place does). A host whose resources are unknown (an old build, no reading yet,
//! or a machine only the mesh hub reaches, which carries no health) is never taken ahead
//! of a host known to be under its lane cap, even one short of RAM or CPU: its numbers
//! may be worse. Builds go only to
//! `lanes.build: true`; `"fallback"` takes a build only when no `true` host
//! has room. Hosts, sizes and roles come from fleet-registry.json's
//! `lanes` entries (no name here); a host with none is not a lane host. A
//! peer too old to report health is never refused for it: it takes the work only
//! when no host with a reading is under its cap, and its line says how to update it. A host the registry holds (`hold`, a reservation, `retired`, or a
//! `status` that says it is idle-stopped, stopped or paused) takes no new work at all.
//!
//! Without a registry (acpmux outside the fleet) every connected peer is a
//! candidate and the defaults below size it.

pub mod command_sampler;
pub mod command_shadow;
pub mod exec_conformance;
pub mod exec_conformance_report;
pub mod exec_conformance_tree;
pub mod exec_router;
pub mod local_share;
pub mod move_place;
pub mod move_targets;
pub mod placement_hold;
pub mod reach;
pub mod repo_manifest;
pub mod reservation_ledger;
mod role_holders;
pub use role_holders::fold_role_holders;
pub mod run_vm;
pub mod run_vm_env;
pub mod run_vm_rows;
pub mod run_vm_shell;
pub mod run_vm_tree;
pub mod sub_fork;
pub mod sub_fork_run;
pub mod sub_fork_wire;
pub mod tier_gate;
pub mod work_place;
pub mod work_wire;

/// AutoCloud's hidden settings key (RFD 0144), off unless the settings file says `true`.
pub const AUTO_CLOUD_KEY: &str = "cloud.autoCloud";

/// Whether the AutoCloud key is on in the settings file now, read straight from the file each
/// call. A missing or unreadable file, or anything but a literal `true`, is off. Every RFD 0144
/// placer (the command placer's shadow, sub-agent forks) reads the key through this one helper.
pub fn auto_cloud_on() -> bool {
    use crate::user_settings::{self, Settings};
    matches!(user_settings::read(), Settings::Parsed(doc) if auto_cloud_in(&doc))
}

/// Legacy Labs helpers retained for compatibility with older settings payloads and tests.
pub use cmux_tui_util::user_settings::LABS_AUTO_CLOUD_KEY;

/// Whether a parsed settings document turns the legacy `labs.autoCloud` flag on (`true` only).
/// Kept for older settings readers and compatibility tests.
/// `CMUX_LABS_AUTOCLOUD` (`cmux_tui_util::user_settings::LABS_AUTO_CLOUD_ENV`) wins when set.
pub fn labs_auto_cloud_in(doc: &Value) -> bool {
    use cmux_tui_util::user_settings as us;
    us::labs_auto_cloud_env().unwrap_or_else(|| us::labs_auto_cloud_in(doc))
}

/// Whether the legacy `labs.autoCloud` flag is on in the settings file now.
pub fn labs_auto_cloud_on() -> bool {
    use crate::user_settings::{self, Settings};
    if let Some(on) = cmux_tui_util::user_settings::labs_auto_cloud_env() {
        return on;
    }
    matches!(user_settings::read(), Settings::Parsed(doc) if labs_auto_cloud_in(&doc))
}

/// Legacy refusal text retained for older callers.
pub const LABS_AUTO_CLOUD_OFF: &str = "AutoCloud is not available yet (labs.autoCloud is off)";

/// Whether a parsed settings document turns AutoCloud on (`true` only, never a truthy string).
pub fn auto_cloud_in(doc: &Value) -> bool {
    crate::user_settings::value(doc, AUTO_CLOUD_KEY) == Some(Value::Bool(true))
}

use crate::host_drain_hold as hold;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::PathBuf;

/// What the work is: an agent lane, or a lane that builds and runs suites.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Work {
    Agent,
    Build,
}

impl Work {
    /// The work a host value names: `auto` an agent lane, `auto-build` a
    /// build; any other value is a host, not a placement.
    pub fn of_host(host: &str) -> Option<Self> {
        match host {
            "auto" => Some(Self::Agent),
            "auto-build" => Some(Self::Build),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Agent => "agent",
            Self::Build => "build",
        }
    }
}

/// Where a verdict of [`place`] put the work, in the words `new --host auto`
/// prints and the sub-session tool returns: `placed on NAME: 31 GB RAM free,
/// ...`. When no host had room the pick takes it anyway and the line says so
/// (`overloaded`). `None`: no host's role takes the work.
pub fn placed(verdict: &Value) -> Option<String> {
    verdict.get("pick")?.as_str()?;
    Some(format!("placed on {}", verdict.get("why").and_then(Value::as_str).unwrap_or_default()))
}

/// One host to weigh: its name, whether it is this machine, its last
/// health reading (`_acpmux/host_health` fields, or null), and when that
/// reading arrived (ms on this machine's clock; `None` when unknown). The
/// weighing reads `unreachable`, which `peer_at` derives from `health_at` and the failures
/// recorded (`reach.rs`); the shadow verdict reads `health_at` too (`shadow_admission.rs`).
/// `via_hub`: a machine only the mesh hub lists (`mesh_book_hosts`), which no link asks
/// for health, so its resources stay unknown whatever its build.
#[derive(Clone, Debug)]
pub struct Candidate {
    pub name: String,
    pub local: bool,
    pub health: Value,
    pub health_at: Option<u64>,
    pub via_hub: bool,
    /// Why it cannot be reached now (`reach.rs`): a stale reading, a failed health read, or a
    /// transfer to it that failed within the cooldown. Such a host takes no work, even as the
    /// overloaded fallback.
    pub unreachable: Option<String>,
}

impl Candidate {
    /// A connected peer from its `Hub::peers` row (`peer.rs` `summary`): its
    /// name, its last reading and `healthAt`. `None` for a row with no name.
    pub fn peer(row: &Value) -> Option<Self> {
        Self::peer_at(row, crate::store::now_ms(), &reach::Failures::load())
    }

    /// [`Candidate::peer`] at `now` (ms), with the transfer failures `failures` recorded.
    pub fn peer_at(row: &Value, now: u64, failures: &reach::Failures) -> Option<Self> {
        let name = row.get("name")?.as_str()?;
        let unreachable = reach::row_unreachable(row, now).or_else(|| failures.failure(name, now));
        Some(Self {
            unreachable,
            name: name.to_owned(),
            local: false,
            health: row.get("health").cloned().unwrap_or(Value::Null),
            health_at: row.get("healthAt").and_then(Value::as_u64),
            via_hub: row.get("via").and_then(Value::as_str) == Some("hub"),
        })
    }
}

/// One agent lane's measured peak, in GB: its biggest single tool, not its average (`lanes.peak_gb`
/// overrides it per host). 2026-11-29, a held GCP lane VM: `tsgolint` 5.7 GB RSS, OOM-killed; the
/// harness and its MCP servers sit near `per_lane_gb` (`lane_footprint.py`).
pub const DEFAULT_PEAK_GB: f64 = 6.0;
/// One build's measured peak, in GB (`lanes.build_peak_gb`): a 10 GB rustc OOM-killed on a GCP
/// lane VM (2026-11-18, `lane-build-scope`), a 10.6 GB task scope (2026-11-24, `session_budget.rs`).
pub const DEFAULT_BUILD_PEAK_GB: f64 = 11.0;

/// A lane host's sizes (`lanes` in fleet-registry.json).
#[derive(Clone, Debug, PartialEq)]
struct Lanes {
    rank: f64,
    build: Build,
    reserved_gb: f64,
    per_lane_gb: f64,
    /// The most one agent lane's work takes at once (`DEFAULT_PEAK_GB`), and one build.
    peak_gb: f64,
    build_peak_gb: f64,
    free_gb_floor: f64,
    disk_per_lane_gb: f64,
    cores_per_lane: f64,
    max_lanes: Option<f64>,
    /// lane-place's admission ceiling past `max_lanes` (`lane_admission.py`): a host may take
    /// lanes up to it while its RAM holds one more, so it, when set, is the lanes term's cap.
    headroom_max_lanes: Option<f64>,
    /// Why the host takes no new work: its registry entry's `hold` (`lane_hosts`).
    held: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Build {
    Yes,
    Fallback,
    No,
}

impl Default for Lanes {
    fn default() -> Self {
        Self {
            rank: 0.0,
            build: Build::Yes,
            reserved_gb: 4.0,
            per_lane_gb: 2.0,
            peak_gb: DEFAULT_PEAK_GB,
            build_peak_gb: DEFAULT_BUILD_PEAK_GB,
            free_gb_floor: 10.0,
            disk_per_lane_gb: 3.0,
            cores_per_lane: 1.0,
            max_lanes: None,
            headroom_max_lanes: None,
            held: None,
        }
    }
}

impl Lanes {
    fn from_registry(v: &Value) -> Self {
        let d = Self::default();
        let num = |k: &str, or: f64| {
            v.get(k).and_then(Value::as_f64).filter(|n| n.is_finite() && *n >= 0.0).unwrap_or(or)
        };
        Self {
            rank: num("rank", d.rank),
            build: match v.get("build") {
                Some(Value::Bool(true)) => Build::Yes,
                Some(Value::String(s)) if s == "fallback" => Build::Fallback,
                _ => Build::No,
            },
            reserved_gb: num("reserved_gb", d.reserved_gb),
            per_lane_gb: num("per_lane_gb", d.per_lane_gb).max(0.1),
            peak_gb: num("peak_gb", d.peak_gb),
            build_peak_gb: num("build_peak_gb", d.build_peak_gb),
            free_gb_floor: num("free_gb_floor", d.free_gb_floor),
            disk_per_lane_gb: num("disk_per_lane_gb", d.disk_per_lane_gb).max(0.1),
            cores_per_lane: num("cores_per_lane", d.cores_per_lane).max(0.1),
            max_lanes: v
                .get("max_lanes")
                .and_then(Value::as_f64)
                .filter(|n| n.is_finite() && *n >= 0.0),
            headroom_max_lanes: v
                .get("headroom_max_lanes")
                .and_then(Value::as_f64)
                .filter(|n| n.is_finite() && *n >= 0.0),
            held: v.get(HELD).and_then(Value::as_str).map(str::to_owned),
        }
    }

    /// The most lanes measured headroom may admit: `headroom_max_lanes` when it is at least
    /// `max_lanes`, else `max_lanes`; none without `max_lanes`.
    fn ceiling(&self) -> Option<f64> {
        let cap = self.max_lanes?;
        Some(self.headroom_max_lanes.filter(|c| *c >= cap).unwrap_or(cap))
    }

    /// Where `live` lanes stand against the cap, as leo-workspace's `lane_admission.room_for`
    /// counts them (the one count its picker, admission and cap watch read): under `max_lanes`;
    /// past it and under the ceiling only while `headroom` (the reading shows room for a lane);
    /// else full. Without `max_lanes`, no cap; with it and no live count, no count.
    fn cap_state(&self, live: Option<u64>, headroom: bool) -> CapState {
        let (Some(cap), Some(ceiling)) = (self.max_lanes, self.ceiling()) else {
            return CapState::NoCap;
        };
        let Some(live) = live else { return CapState::NoCount };
        let live = live as f64;
        if live < cap {
            CapState::Under
        } else if live < ceiling && headroom {
            CapState::Headroom
        } else {
            CapState::Full
        }
    }
}

/// A host's lanes against its cap (`Lanes::cap_state`, lane_admission's `room_for` states).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CapState {
    Under,
    Headroom,
    Full,
    /// No `max_lanes` configured: nothing caps it, so it ranks with `Under`.
    NoCap,
    /// A cap, and a reading with no live count: where it stands is not known, so it ranks after
    /// `Headroom`, still ahead of an unread host.
    NoCount,
    /// Not weighed against the cap: no reading, or refused before it.
    Unknown,
}

/// The key `lane_hosts` sets in a held machine's `lanes` value: why it is held.
const HELD: &str = "_held";

/// Why a machine's registry entry holds it at `now_ms` (Unix ms): its `hold`, as `true`, a
/// reason, or `{reason|why, owner, until}`. A hold whose `until` passed holds nothing; one whose
/// `until` cannot be read still holds (fail closed, as the registry's `reservations` readers do).
/// `None`: no hold, or `hold: false`/null. Any other value (a blank string, a number, a list)
/// cannot be read, and holds.
pub fn hold(machine: &Value, now_ms: u64) -> Option<String> {
    let hold = machine.get("hold")?;
    let text = |k: &str| hold.get(k).and_then(Value::as_str).filter(|s| !s.trim().is_empty());
    let (reason, until) = match hold {
        Value::Null | Value::Bool(false) => return None,
        Value::Bool(true) => (None, None),
        Value::String(s) if !s.trim().is_empty() => (Some(s.clone()), None),
        Value::Object(_) => (
            text("reason").or_else(|| text("why")).map(str::to_owned),
            hold.get("until").map(|u| u.as_str().and_then(crate::clock_text::rfc3339_ms)),
        ),
        _ => return Some(format!("held (its hold {hold} cannot be read)")),
    };
    if let Some(Some(end)) = until
        && end <= now_ms
    {
        return None;
    }
    let mut why = "held".to_owned();
    if let Some(owner) = text("owner") {
        why.push_str(&format!(" for {owner}"));
    }
    if let Some(until) = text("until") {
        why.push_str(&format!(" until {until}"));
    }
    if let Some(reason) = reason {
        why.push_str(&format!(": {reason}"));
    }
    Some(why)
}

/// Whether `name` (by name or alias) is a machine a person works at, so new work started there
/// from the command line goes to a fleet host instead (`new` with no `--host`): its registry
/// entry says `interactive: true`, or it holds the registry's role for a person's own machine
/// (`leo-mac`, "one of Leo's own Macs, where he works", or `attended`, "a person is the recovery
/// path"). False without a registry or for a machine it does not list.
pub fn interactive(registry: Option<&Value>, name: &str) -> bool {
    machine(registry, name).is_some_and(|m| {
        m.get("interactive").and_then(Value::as_bool) == Some(true)
            || has_role(m, "leo-mac")
            || has_role(m, "attended")
    })
}

/// Whether `dispatch --host auto` leaves `name` (by name or alias) out of a new lane's
/// candidates (design/agent-dispatch.md: "Do not select [three named hosts] for a new agent lane.
/// They are command, personal, and recovery/compute hosts rather than the automatic worker
/// pool."): a machine a person works at (`interactive`), or one that holds the
/// registry's role for a person's own apps (`leo-apps`, "Runs Leo-only apps"). False without a
/// registry or for a machine it does not list.
pub fn personal(registry: Option<&Value>, name: &str) -> bool {
    interactive(registry, name)
        || machine(registry, name).is_some_and(|m| {
            has_role(m, "leo-apps")
                // A registry entry marked `placement: "owner-only"` takes only its own sessions,
                // so no other machine's create is placed on it.
                || m.get("placement").and_then(Value::as_str) == Some("owner-only")
                // A registry entry with `lanes.auto_place: false` opts out of automatic picks.
                || m.pointer("/lanes/auto_place").and_then(Value::as_bool) == Some(false)
        })
}

/// Why a move's `--machine auto` never picks `name` (by name or alias), from the registry:
/// a person's own machine (`personal`: `interactive`, `leo-mac`, `attended` or `leo-apps`, which
/// the registry describes as one nothing shared may depend on), or a last-resort host
/// (`lanes.last_resort`), which takes no agent lane. A hold or reservation is `held`'s.
/// `None`: auto may pick it. A move that names the machine is the caller's choice.
pub fn auto_move_refusal(registry: Option<&Value>, name: &str) -> Option<String> {
    if personal(registry, name) {
        return Some(
            "a person's own machine (fleet-registry.json interactive, leo-mac, attended or \
             leo-apps): never a dependency, so auto never moves a chat there; name it to"
                .into(),
        );
    }
    last_resort(registry, name).then(|| {
        "a last-resort host (fleet-registry.json lanes.last_resort): it takes captures and \
         builds, never an agent lane; name it to"
            .into()
    })
}

/// Whether `row`'s only fault is a build that differs from this one (`outdated`, its disk copy
/// stale): with that left out it is up (`peer_down`). A move goes over ssh to the peer's own
/// daemon, so such a peer can still take one.
pub fn only_outdated(row: &Value) -> bool {
    if row.get("outdated").and_then(Value::as_bool) != Some(true) {
        return false;
    }
    let mut row = row.clone();
    if let Some(o) = row.as_object_mut() {
        o.remove("outdated");
    }
    link_down(&row).is_none()
}

/// The one command that refreshes the outdated peer `name`'s build (`cli/peer_status.rs`).
pub fn refresh_command(name: &str) -> String {
    format!("acpmux machine update {name}")
}

/// Whether the registry gives `name` (by name or alias) `lanes.last_resort: true`: a host
/// lane-place puts after every other one, and that takes a dispatch only for a capture or
/// build (design/agent-dispatch.md: "never selected for a general agent lane"). False without
/// a registry or for a machine it does not list.
pub fn last_resort(registry: Option<&Value>, name: &str) -> bool {
    machine(registry, name)
        .is_some_and(|m| m.pointer("/lanes/last_resort").and_then(Value::as_bool) == Some(true))
}

/// The registry's entry for `name`, by name or alias (`canonical`).
pub fn machine<'a>(registry: Option<&'a Value>, name: &str) -> Option<&'a Value> {
    let machines = registry?.get("machines")?.as_object()?;
    let want = canonical(name);
    machines.iter().find(|(n, m)| machine_names(n, m).contains(&want)).map(|(_, m)| m)
}

/// [`machine`] for many names: the registry's entries by every `canonical` name, indexed once
/// (the first machine in the registry's order that answers to a name keeps it, as [`machine`]
/// finds it).
pub fn machines_by_name(registry: Option<&Value>) -> HashMap<String, &Value> {
    let mut by = HashMap::new();
    let machines = registry.and_then(|r| r.get("machines")).and_then(Value::as_object);
    for (n, m) in machines.into_iter().flatten() {
        for name in machine_names(n, m) {
            by.entry(name).or_insert(m);
        }
    }
    by
}

/// Whether a registry machine entry holds `role`.
fn has_role(machine: &Value, role: &str) -> bool {
    machine
        .get("roles")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .any(|r| r == role)
}

/// The registry's lane hosts by every name they answer to (`name`, `aliases`).
/// `None`: no registry, so every candidate is sized by the defaults. A machine held now (its
/// `hold`, or a `reservations` entry: `held_at`) carries why in its `lanes` value, and
/// placement refuses it.
pub fn lane_hosts(registry: Option<&Value>) -> Option<Vec<(Vec<String>, Value)>> {
    lane_hosts_at(registry, crate::store::now_ms())
}

/// [`lane_hosts`] at `now_ms` (Unix ms), for the holds it reads.
pub fn lane_hosts_at(registry: Option<&Value>, now_ms: u64) -> Option<Vec<(Vec<String>, Value)>> {
    lane_hosts_with(registry, now_ms, &hold::read(&hold::path()))
}

/// [`lane_hosts_at`] with the machines a drain holds (`host_drain_hold.rs`), held like the rest.
pub fn lane_hosts_with(
    registry: Option<&Value>,
    now_ms: u64,
    drains: &[hold::Hold],
) -> Option<Vec<(Vec<String>, Value)>> {
    // A configured placement hold holds a host as a registry hold does (`placement_hold.rs`), read once here.
    lane_hosts_held(registry, now_ms, drains, placement_hold::load().as_ref())
}

/// [`lane_hosts_with`] with the placement hold document `pause` (`placement_hold::load`).
pub fn lane_hosts_held(
    registry: Option<&Value>,
    now_ms: u64,
    drains: &[hold::Hold],
    pause: Option<&Value>,
) -> Option<Vec<(Vec<String>, Value)>> {
    // acpmux's reservations file, about now only (`reservation_ledger::for_now`).
    let ledger = reservation_ledger::for_now(now_ms);
    lane_hosts_ledger(registry, now_ms, drains, pause, ledger.as_ref())
}

/// [`lane_hosts_held`] with the reservations `ledger` (`placement/reservation_ledger.rs`): a
/// host it reserves is held like a registry reservation.
pub fn lane_hosts_ledger(
    registry: Option<&Value>,
    now_ms: u64,
    drains: &[hold::Hold],
    pause: Option<&Value>,
    ledger: Option<&reservation_ledger::Ledger>,
) -> Option<Vec<(Vec<String>, Value)>> {
    let registry = registry?;
    let machines = registry.get("machines")?.as_object()?;
    Some(
        machines
            .iter()
            .map(|(name, m)| {
                let names = machine_names(name, m);
                let mut lanes = m.get("lanes").cloned().unwrap_or(Value::Null);
                let why = held_at(registry, m, &names, now_ms)
                    .or_else(|| ledger.and_then(|l| l.held(&names, now_ms)))
                    .or_else(|| hold::of(drains, &names).map(hold::why))
                    .or_else(|| pause.and_then(|p| placement_hold::host_held(p, name, now_ms)));
                if let (Some(why), Some(l)) = (why, lanes.as_object_mut()) {
                    l.insert(HELD.into(), json!(why));
                }
                (names, lanes)
            })
            .collect(),
    )
}

/// Why `names` (a machine's registry name and aliases, `canonical`) takes no new work at
/// `now_ms`: its `retired` flag, its `status` (`stopped`), its own `hold` (`hold`), its lanes'
/// `accept_new` false (a drain), else a top-level `reservations` entry naming it
/// (`{id, owner, hosts, from, until}`, active from `from` to `until`, so it lapses by itself; an
/// entry whose times cannot be read still holds, as leo-workspace's `fleet_reservations.py`
/// reads them).
fn held_at(registry: &Value, machine: &Value, names: &[String], now_ms: u64) -> Option<String> {
    // A machine the registry marks `retired` (true, or when and why) is gone for good; route-matrix and
    // lane-place skip the same flag.
    match machine.get("retired") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => {}
        Some(Value::String(s)) if !s.trim().is_empty() => return Some(format!("retired: {s}")),
        Some(_) => return Some("retired".into()),
    }
    // A server runs no agent session: its entry's `agent_sessions` false refuses every pick,
    // `--machine auto`, a move or resume onto it, and a start on it (leo-workspace
    // tools/agent_hosts.py reads the same flag). Leo, 2026-12-04: "we can only do ssh and such,
    // and we cant start and resume claude sessions there".
    if machine.get("agent_sessions") == Some(&Value::Bool(false)) {
        let why = machine.get("agent_sessions_why").and_then(Value::as_str);
        return Some(match why.map(str::trim).filter(|s| !s.is_empty()) {
            Some(why) => format!("no agent sessions: {why}"),
            None => "no agent sessions (agent_sessions false)".into(),
        });
    }
    // A CI fleet host runs no agent session either, unless its entry says `agent_sessions` true:
    // `runs` names ci-runner and no agent role, the rule lane placement's agent_hosts.py
    // `placement_refusal` already holds lane-place to. Leo, 2026-12-12: "DONT ... HOST ... AGENT
    // SESSIONS", "USE IT FOR ... CI". Before, only a host flagged `agent_sessions` false by hand was
    // refused here, so most CI runners stayed open to `--machine auto`, peer starts, moves and wakes,
    // and lanes other machines' agents started landed on them. Local starts on the host (CI jobs' own
    // chats) are not placements and are not refused.
    if machine.get("agent_sessions") != Some(&Value::Bool(true)) && ci_runner(machine) {
        return Some(CI_RUNNER_WHY.into());
    }
    if let Some(why) = stopped(machine) {
        return Some(why);
    }
    if let Some(why) = hold(machine, now_ms) {
        return Some(why);
    }
    let lanes = machine.get("lanes");
    // A machine that is never a lane host (`lanes.lane_host` false): a person's own box, no
    // override (Leo, 2026-11-27, of a personal machine: "then please don't rely on" it).
    if lanes.and_then(|l| l.get("lane_host")) == Some(&Value::Bool(false)) {
        let why = lanes.and_then(|l| l.get("lane_host_why")).and_then(Value::as_str);
        return Some(match why.map(str::trim).filter(|s| !s.is_empty()) {
            Some(why) => format!("never a lane host: {why}"),
            None => "never a lane host (lanes.lane_host false)".into(),
        });
    }
    // leo-workspace lane-place's drain flag: a lane host with `lanes.accept_new` false takes no new
    // lanes, so this pick skips it too and one field drains a host for every placer.
    if lanes.and_then(|l| l.get("accept_new")) == Some(&Value::Bool(false)) {
        let why = lanes.and_then(|l| l.get("accept_new_why")).and_then(Value::as_str);
        return Some(match why.map(str::trim).filter(|s| !s.is_empty()) {
            Some(why) => format!("draining: {why}"),
            None => "draining (lanes.accept_new false)".into(),
        });
    }
    reserved_at(registry, names, now_ms)
}

/// Why a CI runner takes no agent session (`ci_runner`), word for word as lane placement
/// tools/agent_hosts.py CI_WHY gives it, so both placers name one reason.
pub const CI_RUNNER_WHY: &str = "a CI runner (registry runs ci-runner, no agent role): the model \
    gateway refuses CI and build-fleet hosts' model calls; agents run on agent hosts (runs \
    agent-host, agent-exec, session-host or try-host)";

/// Whether registry entry `machine` is a CI runner with no agent role: its `runs` names
/// `ci-runner` and none of agent-host, agent-exec, session-host or try-host (lane placement
/// tools/agent_hosts.py `ci_runner`, AGENT_RUNS).
pub fn ci_runner(machine: &Value) -> bool {
    const AGENT_RUNS: [&str; 4] = ["agent-host", "agent-exec", "session-host", "try-host"];
    let runs: Vec<&str> = machine
        .get("runs")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    runs.contains(&"ci-runner") && !runs.iter().any(|r| AGENT_RUNS.contains(r))
}

/// Why a top-level `reservations` entry of the registry reserves `names` at `now_ms` (`held_at`).
fn reserved_at(registry: &Value, names: &[String], now_ms: u64) -> Option<String> {
    let time = |v: &Value| v.as_str().and_then(crate::clock_text::rfc3339_ms);
    // A list, or an entry's hosts, that cannot be read may name any machine: it holds them all.
    const UNREADABLE: &str = "held: the registry's reservations cannot be read";
    let entries = match registry.get("reservations") {
        None | Some(Value::Null) => return None,
        Some(Value::Array(entries)) => entries,
        Some(_) => return Some(UNREADABLE.into()),
    };
    for e in entries {
        let Some(hosts) = e.get("hosts").and_then(Value::as_array) else {
            return Some(UNREADABLE.into());
        };
        if hosts.iter().any(|h| !h.is_string()) {
            return Some(UNREADABLE.into());
        }
        let named = hosts.iter().filter_map(Value::as_str).any(|h| names.contains(&canonical(h)));
        if !named {
            continue;
        }
        let (from, until) = (e.get("from").map(time), e.get("until").map(time));
        let unreadable = matches!(from, Some(None)) || matches!(until, Some(None));
        let started = from.flatten().is_none_or(|f| f <= now_ms);
        let lasting = until.flatten().is_none_or(|u| now_ms <= u);
        if unreadable || (started && lasting) {
            let text = |k: &str| e.get(k).and_then(Value::as_str);
            return Some(format!(
                "reserved for {} until {} ({})",
                text("owner").unwrap_or("someone"),
                text("until").unwrap_or("released by hand"),
                text("id").unwrap_or("a reservation"),
            ));
        }
    }
    None
}

/// The `status` words that say a machine is off for now: leo-workspace's host_state.py reads an
/// `idle-stopped` one (and a `retired` one) as stopped, and reach and the stall reconciler skip it.
/// `retiring` is still up.
const STOPPED: [&str; 6] = ["idle-stopped", "stopped", "paused", "retired", "restarting", "stale"];

/// Why a machine's registry `status` keeps new work off it: it starts with one of `STOPPED`
/// (any case). It holds even while its peer link reads connected: a link that comes back for a
/// moment says nothing about whether the VM stays up, and a start forwarded to it was refused
/// with only an ssh hint. Deleting the status line, as the registry asks once it is started for
/// good, lets it take work again.
pub fn stopped(machine: &Value) -> Option<String> {
    let status = machine.get("status")?.as_str()?.trim().to_ascii_lowercase();
    let word = STOPPED.iter().find(|w| status.starts_with(**w))?;
    Some(format!("{word} (its fleet-registry.json status)"))
}

/// Why a peer row (`Hub::peers`, `peer.rs` `summary`) is no candidate now: its link is not up.
/// Both its `connected` flag and its live `state` must say up (`degraded` is slow, not gone), so
/// a flag left set while the link reconnects never makes it one. `None`: it is a candidate.
///
/// A machine only the mesh hub lists (`via: "hub"`, `mesh_book_hosts`) is one: its health comes
/// through the hub (`hub/hub_health.rs`), and a session placed there starts through the hub's
/// start relay (`server/mesh_control_send.rs` `start_through_hub`), as `acpmux session start
/// --machine` does. Until 2026-11-24 it never was (a pick of it failed with `no peer "HOST"`),
/// and on a lane VM, where every fleet host was hub-only, `machine pick` refused them all. A
/// caller that needs a direct link (a move over ssh, the app's machine list) asks [`link_down`].
pub fn peer_down(row: &Value) -> Option<String> {
    if row.get("outdated").and_then(Value::as_bool) == Some(true) {
        return Some("outdated peer build (stale disk copy)".into());
    }
    let state = row.get("state").and_then(Value::as_str);
    let flag = row.get("connected").and_then(Value::as_bool) == Some(true);
    let up = flag && state.is_none_or(|s| matches!(s, "connected" | "degraded"));
    (!up).then(|| format!("not connected ({})", state.unwrap_or("down")))
}

/// [`peer_down`] for a caller that reaches the machine over a direct link only: a machine only
/// the mesh hub lists is never one ([`hub_only`] says why).
pub fn link_down(row: &Value) -> Option<String> {
    if row.get("via").and_then(Value::as_str) == Some("hub")
        && row.get("outdated").and_then(Value::as_bool) != Some(true)
    {
        let name = row.get("name").and_then(Value::as_str).unwrap_or("HOST");
        return Some(hub_only(name));
    }
    peer_down(row)
}

/// Why a machine only the mesh hub reaches takes no placed work, and the two ways to start there.
pub fn hub_only(name: &str) -> String {
    format!(
        "only the mesh hub reaches it, and a new session starts only over a direct link: \
         `acpmux machine add {name}` links it, or start the session from a machine linked to it"
    )
}

/// `verdict` with each peer `down` names (its name and `peer_down`'s why) listed in `hosts` as
/// passed over, so `machine pick` says why a known machine took nothing. They never take work.
/// Why a Claude start cannot go to `c`: its health says a Claude session started there from
/// another machine has no sign-in (`signIn.claude.remote: false`,
/// `claude_cloud_auth::remote_sign_in_missing`), so the start would fail at create. `None` for
/// this machine (a local start signs in its own way) and for a host that says nothing, as an
/// older build does: its refusal at create still moves an automatic start on (`start_refusals`).
pub fn claude_signin_refusal(c: &Candidate) -> Option<String> {
    (!c.local && c.health.pointer("/signIn/claude/remote").and_then(Value::as_bool) == Some(false))
        .then(|| "no Claude sign-in for a session started from another machine".to_owned())
}

/// `candidates` without the hosts a start of harness family `family` cannot sign in on
/// (`claude_signin_refusal`), each in `down` with why. Other families keep every host.
pub fn signed_in(
    candidates: Vec<Candidate>,
    family: &str,
    down: &mut Vec<(String, String)>,
) -> Vec<Candidate> {
    if family != "claude" {
        return candidates;
    }
    let mut kept = Vec::with_capacity(candidates.len());
    for c in candidates {
        match claude_signin_refusal(&c) {
            Some(why) => down.push((c.name, why)),
            None => kept.push(c),
        }
    }
    kept
}

pub fn with_down(mut verdict: Value, down: &[(String, String)]) -> Value {
    if let Some(hosts) = verdict.get_mut("hosts").and_then(Value::as_array_mut) {
        hosts.extend(down.iter().map(|(name, why)| {
            json!({"name": name, "local": false, "ok": false, "room": null, "rank": null,
                "tier": null, "live": null, "why": "", "refused": why, "load": false})
        }));
    }
    verdict
}

mod registry_queries;
pub use registry_queries::*;
use registry_queries::{machine_names, provider, tier};

/// Bytes per decimal gigabyte used in placement resource messages.
pub const GB: f64 = 1e9;

#[path = "placement/placement_score.rs"]
mod score;
pub use score::{place, place_demoting};

#[path = "placement_cost.rs"]
mod cost;

#[path = "placement_sign_in.rs"]
pub mod sign_in;

#[cfg(test)]
#[path = "placement_tests.rs"]
mod tests;

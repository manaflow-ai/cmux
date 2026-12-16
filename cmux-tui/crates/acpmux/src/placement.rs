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

pub(crate) mod command_sampler;
pub(crate) mod command_shadow;
pub mod exec_conformance;
pub mod exec_conformance_report;
pub mod exec_conformance_tree;
pub mod exec_router;
pub mod fork_merge;
pub mod lane_slots;
pub mod local_share;
pub(crate) mod move_targets;
pub mod placement_hold;
pub mod reach;
pub mod reservation_ledger;
mod role_holders;
pub use role_holders::fold_role_holders;
pub mod run_vm;
pub mod run_vm_env;
pub mod run_vm_rows;
pub mod run_vm_shell;
pub mod run_vm_tree;
pub mod slots_plan;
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
pub(crate) const DEFAULT_PEAK_GB: f64 = 6.0;
/// One build's measured peak, in GB (`lanes.build_peak_gb`): a 10 GB rustc OOM-killed on a GCP
/// lane VM (2026-11-18, `lane-build-scope`), a 10.6 GB task scope (2026-11-24, `session_budget.rs`).
pub(crate) const DEFAULT_BUILD_PEAK_GB: f64 = 11.0;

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
    interactive(registry, name) || machine(registry, name).is_some_and(|m| has_role(m, "leo-apps"))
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
pub(crate) fn machine<'a>(registry: Option<&'a Value>, name: &str) -> Option<&'a Value> {
    let machines = registry?.get("machines")?.as_object()?;
    let want = canonical(name);
    machines.iter().find(|(n, m)| machine_names(n, m).contains(&want)).map(|(_, m)| m)
}

/// [`machine`] for many names: the registry's entries by every `canonical` name, indexed once
/// (the first machine in the registry's order that answers to a name keeps it, as [`machine`]
/// finds it).
pub(crate) fn machines_by_name(registry: Option<&Value>) -> HashMap<String, &Value> {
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
pub(crate) fn lane_hosts_with(
    registry: Option<&Value>,
    now_ms: u64,
    drains: &[hold::Hold],
) -> Option<Vec<(Vec<String>, Value)>> {
    // A configured placement hold holds a host as a registry hold does (`placement_hold.rs`), read once here.
    lane_hosts_held(registry, now_ms, drains, placement_hold::load().as_ref())
}

/// [`lane_hosts_with`] with the placement hold document `pause` (`placement_hold::load`).
pub(crate) fn lane_hosts_held(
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
pub(crate) fn lane_hosts_ledger(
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
pub(crate) fn stopped(machine: &Value) -> Option<String> {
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

/// Why `name` (by name or alias) takes no placed work now: the registry's `hold` or an active
/// reservation (`held_at`), acpmux's reservations file (`reservation_ledger.rs`), a drain,
/// or the configured placement hold (`placement_hold.rs`). `None`: not held, not listed, or no
/// registry, no ledger and no pause.
pub fn held(registry: Option<&Value>, name: &str) -> Option<String> {
    registry_held(registry, name).or_else(|| placement_hold::held_now(&canonical(name)))
}

/// [`held`] without the placement hold: the registry's hold or reservation, the reservations
/// file, or a drain. The wake placer asks it of the host it runs on: a held host's
/// running chats drain where they are, as the hold says, and are not moved off it.
pub fn registry_held(registry: Option<&Value>, name: &str) -> Option<String> {
    let want = canonical(name);
    let drains = hold::read(&hold::path());
    if let Some(h) = hold::of(&drains, std::slice::from_ref(&want)) {
        return Some(hold::why(h));
    }
    let now = crate::store::now_ms();
    let ledger = reservation_ledger::load;
    if let Some(registry) = registry
        && let Some((machine, names)) = registry_machine(registry, &want)
    {
        return held_at(registry, machine, &names, now)
            .or_else(|| ledger().and_then(|l| l.held(&names, now)));
    }
    // A machine the registry does not list may still be one the reservations file reserves.
    ledger().and_then(|l| l.held(std::slice::from_ref(&want), now))
}

/// Why `name` (by name or alias) is reserved for someone now: a registry `reservations` entry
/// (`reserved_at`), else acpmux's reservations file (`reservation_ledger.rs`). Narrower than
/// [`held`]: a drain or a hold is not a
/// reservation. A command-line `new --machine HOST` asks it (`cli/place.rs` `refuse_reserved`).
pub fn reserved(registry: Option<&Value>, name: &str) -> Option<String> {
    let want = canonical(name);
    let now = crate::store::now_ms();
    let names = registry
        .and_then(|r| registry_machine(r, &want))
        .map_or_else(|| vec![want.clone()], |(_, names)| names);
    registry
        .and_then(|r| reserved_at(r, &names, now))
        .or_else(|| reservation_ledger::load().and_then(|l| l.held(&names, now)))
}

/// The registry machine `want` (`canonical`) names, by name or alias, with all its names.
fn registry_machine<'a>(registry: &'a Value, want: &str) -> Option<(&'a Value, Vec<String>)> {
    registry
        .get("machines")?
        .as_object()?
        .iter()
        .map(|(n, m)| (m, machine_names(n, m)))
        .find(|(_, names)| names.iter().any(|n| n == want))
}

/// The tools every agent lane needs on its host.
pub const LANE_TOOLS: &[&str] = &["gh", "wt"];

/// The [`LANE_TOOLS`] the registry says `name` (by name or alias) does not give a lane: its declared `lane_tools`, else `gh` and `wt`
/// on a fleet origin (`origins.NAME.keys.fleet`) or a lane VM (`agent_vm`), else none. Empty
/// without a registry, for a machine it does not list, or when no machine declares `lane_tools`
/// (a registry that does not use them judges nothing). A lane started on such a host strands:
/// a redirected start on a host without them fails.
pub fn lane_tools_missing(registry: Option<&Value>, name: &str) -> Vec<&'static str> {
    let Some(machines) = registry.and_then(|r| r.get("machines")).and_then(Value::as_object) else {
        return Vec::new();
    };
    if !machines.values().any(|m| m.get("lane_tools").is_some()) {
        return Vec::new();
    }
    let want = canonical(name);
    let Some((key, m)) = machines.iter().find(|(n, m)| machine_names(n, m).contains(&want)) else {
        return Vec::new();
    };
    let has: Vec<String> = match m.get("lane_tools") {
        Some(tools) => tools
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect(),
        None => {
            let origin =
                registry.and_then(|r| r.pointer(&format!("/origins/{key}/keys/fleet"))).is_some();
            let vm = m.get("agent_vm").and_then(Value::as_bool) == Some(true);
            if origin || vm {
                LANE_TOOLS.iter().map(|t| (*t).to_owned()).collect()
            } else {
                Vec::new()
            }
        }
    };
    LANE_TOOLS.iter().copied().filter(|t| !has.iter().any(|h| h == t)).collect()
}

/// A machine's registry name and its aliases, `canonical`.
fn machine_names(name: &str, m: &Value) -> Vec<String> {
    let mut names = vec![canonical(name)];
    for a in m.get("aliases").and_then(Value::as_array).into_iter().flatten() {
        if let Some(a) = a.as_str() {
            names.push(canonical(a));
        }
    }
    names
}

/// A host name as the registry lists it: lowercase, without `.local`.
pub fn canonical(name: &str) -> String {
    let name = name.to_ascii_lowercase();
    name.strip_suffix(".local").map(str::to_owned).unwrap_or(name)
}

/// The registry entry for `name` (by name or alias, `canonical`): its
/// `lanes` value (null when it has none). `None`: not listed.
pub fn registry_lanes(hosts: &[(Vec<String>, Value)], name: &str) -> Option<Value> {
    let short = canonical(name);
    hosts.iter().find(|(names, _)| names.contains(&short)).map(|(_, l)| l.clone())
}

/// The disk `name` (by name or alias) keeps free, in bytes. It is the same floor lane-place holds
/// (`disk_floor_why`): the host's `lanes.min_free_gb`, else the registry's
/// `lane_place.min_free_gb`, else a legacy `lanes.free_gb_floor`, else the default every lane
/// host is sized with. The registry rejects `free_gb_floor` now, so reading only it left every
/// host at the 10 GB default while lane-place held 20: the daemon took starts lane-place refused.
/// `session move --host auto` passes over a host whose free disk, less the move's size, is under it.
pub fn disk_floor(registry: Option<&Value>, name: &str) -> u64 {
    let raw = lane_hosts(registry)
        .and_then(|hosts| registry_lanes(&hosts, name))
        .filter(Value::is_object);
    let gb = |v: Option<&Value>| v.and_then(Value::as_f64).filter(|n| n.is_finite() && *n >= 0.0);
    let host_min = gb(raw.as_ref().and_then(|l| l.get("min_free_gb")));
    let fleet_min =
        gb(registry.and_then(|r| r.get("lane_place")).and_then(|lp| lp.get("min_free_gb")));
    let legacy = raw.as_ref().and_then(|l| gb(l.get("free_gb_floor")));
    let floor = host_min.or(fleet_min).or(legacy).unwrap_or_else(|| {
        raw.as_ref().map(Lanes::from_registry).unwrap_or_default().free_gb_floor
    });
    (floor * GB) as u64
}

/// fleet-registry.json: `FLEET_REGISTRY`, else the copy `reach --install`
/// renders, else the leo-workspace checkout.
pub fn registry_path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("FLEET_REGISTRY").filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(p));
    }
    let home = dirs::home_dir()?;
    [".ssh/config.d/fleet-registry.json", "Projects/leo-workspace/machines/fleet-registry.json"]
        .iter()
        .map(|p| home.join(p))
        .find(|p| p.is_file())
}

pub fn load_registry() -> Option<Value> {
    let mut registry: Value =
        serde_json::from_slice(&std::fs::read(registry_path()?).ok()?).ok()?;
    fold_role_holders(&mut registry);
    Some(registry)
}

/// The providers `lane_place.placement_preference` may name besides machine names.
const PROVIDERS: [&str; 2] = ["freestyle", "gcp"];

/// Which provider a registry machine runs on, as lane-place's `host_provider` says: its
/// `provider` when declared, else `freestyle` for an `agent_vm` with a `cloud` block (a cmux
/// Cloud lane VM), else `gcp` for a GCE lane VM (a `gcp` block or a `gcp-` name), else none (an
/// owned machine).
fn provider<'a>(name: &str, m: &'a Value) -> Option<&'a str> {
    if let Some(p) = m.get("provider").and_then(Value::as_str) {
        return Some(p);
    }
    if m.get("agent_vm").and_then(Value::as_bool) == Some(true)
        && m.get("cloud").is_some_and(Value::is_object)
    {
        return Some("freestyle");
    }
    if m.get("gcp").is_some() || name.starts_with("gcp-") {
        return Some("gcp");
    }
    None
}

/// The place (0 best) and the list entry of `name`'s (by name or alias) tier in the registry's
/// `lane_place.placement_preference`, a list best first of providers and machine names: its
/// own name's place in the list, else its provider's (`provider`). `None`: no list, a list
/// that cannot be read (not a list of distinct providers or machine names, which lane-place
/// refuses; placement then weighs no tier, as before the list), or a host in no tier.
fn tier(registry: Option<&Value>, name: &str) -> Option<(usize, String)> {
    let registry = registry?;
    let machines = registry.get("machines")?.as_object()?;
    let order = registry.pointer("/lane_place/placement_preference")?.as_array()?;
    let order: Vec<&str> = order.iter().map(Value::as_str).collect::<Option<_>>()?;
    let distinct = order.iter().enumerate().all(|(i, p)| order.iter().take(i).all(|q| q != p));
    // Any provider a machine declares names a tier too, as lane-place's `placement_tiers` reads
    // it: the list leads with cherry, scaleway, ovh and hetzner-robot, and before this only
    // freestyle and gcp counted, so the whole list read as malformed, no host got a tier, and
    // the most room won: a GCP lane VM ahead of owned hosts with room (2026-12-01).
    let declared =
        |p: &str| machines.values().any(|m| m.get("provider").and_then(Value::as_str) == Some(p));
    let known =
        order.iter().all(|p| PROVIDERS.contains(p) || machines.contains_key(*p) || declared(p));
    if !distinct || !known {
        return None;
    }
    let want = canonical(name);
    let (key, m) = machines.iter().find(|(n, m)| machine_names(n, m).contains(&want))?;
    let place = |want: &str| order.iter().enumerate().find(|(_, o)| **o == want);
    if let Some((at, of)) = place(key) {
        return Some((at, (*of).to_owned()));
    }
    let own = provider(key, m)?;
    // Dedicated, flat-paid hardware (a declared provider that is not an hourly cloud nor a
    // machine's name) shares the best tier listed for any of them, as lane-place does: room
    // and load pick among cherry, scaleway, ovh and hetzner-robot, not the list's order.
    let dedicated = |p: &str| !PROVIDERS.contains(&p) && !machines.contains_key(p) && declared(p);
    if dedicated(own) {
        return order
            .iter()
            .enumerate()
            .find(|(_, p)| dedicated(p))
            .map(|(at, of)| (at, (*of).to_owned()));
    }
    let (at, of) = place(own)?;
    Some((at, (*of).to_owned()))
}

/// One host's verdict: its room in lanes, or why it is refused.
#[derive(Clone, Debug)]
struct Weighed {
    name: String,
    local: bool,
    lanes: Lanes,
    room: Option<f64>,
    /// How far its tightest term is past its limit, in lanes (0 or less; 0 with room or no
    /// reading): `-32` for a host 32 sessions over its lane cap. Room is clamped at 0, so this
    /// is what tells two hosts with no room apart in the overloaded fallback (`place`).
    short: f64,
    /// Live agents from the reading; `None` when it has none (unknown, never 0).
    live: Option<u64>,
    refused: Option<String>,
    /// `refused` is for room or load, not the host's role: it may still
    /// take the work when no host has room (`place`).
    load: bool,
    /// Its `placement_preference` tier (`tier`), counted only while it has room (`place`).
    tier: Option<(usize, String)>,
    /// It has no health reading (`unknown`): it takes the work only when no host with one is
    /// under its lane cap (`place`).
    unknown: bool,
    /// Its lanes against its cap (`Lanes::cap_state`).
    cap: CapState,
    /// Its own remote chain refused a start not long ago (`start_refusals.rs`, the line): it goes
    /// after every host with no such record, and is still picked when none of those qualifies.
    demoted: Option<String>,
    why: String,
    /// Free RAM in bytes from the reading: the new-chat chip's "This Mac: 12 GB free".
    ram_free: Option<f64>,
    /// Its AutoCloud enrollment block from the reading (`autocloud_enroll.rs`), as it said it;
    /// null from a machine on an older build: `place_mode`'s enrolled tier.
    auto_cloud: Value,
    /// This machine's AutoCloud local share (`local_share.rs`): its row's `share`, a room term.
    share: Option<local_share::Budget>,
    /// Ready warm lane slots of the placed lane's repo (`lane_slots.rs`), counted only for a
    /// host that takes the work; `None` with no repo asked or no reading of its slots.
    slots: Option<u64>,
}

impl Weighed {
    /// It has a reading and its lanes are not full (`CapState`): under `max_lanes`, or past it on
    /// measured headroom. A host with no cap configured, or whose reading has no live count,
    /// is not full: a host we can read goes ahead of one we cannot (`cap_rank` still puts one
    /// with no count after headroom).
    fn under_cap(&self) -> bool {
        !self.unknown && self.cap != CapState::Full
    }
}

/// Why `c` has no reading, and what to do about it, for its line.
fn unknown(c: &Candidate) -> String {
    let name = &c.name;
    if c.health.get("unsupported").is_some() {
        format!(
            "resources unknown: its acpmux build has no host health; update it (`acpmux machine update {name}`)"
        )
    } else if c.via_hub {
        format!(
            "resources unknown: only the mesh hub reaches it, and it has not answered a health \
             read through the hub yet (one is asked at each placement; `acpmux machine add \
             {name}` links it directly)"
        )
    } else {
        "resources unknown: no health reading yet (one comes within a minute of connecting)".into()
    }
}

const GB: f64 = 1e9;

/// A reading at `ptr` as a finite, non-negative number (a bad one is unknown).
fn reading(h: &Value, ptr: &str) -> Option<f64> {
    h.pointer(ptr).and_then(Value::as_f64).filter(|n| n.is_finite() && *n >= 0.0)
}

fn weigh(c: &Candidate, lanes: Option<Lanes>, work: Work) -> Weighed {
    let h = &c.health;
    let known = h.is_object() && h.get("unsupported").is_none();
    let live = h.get("liveSessions").and_then(Value::as_u64);
    let mut w = Weighed {
        name: c.name.clone(),
        local: c.local,
        lanes: lanes.clone().unwrap_or_default(),
        room: None,
        short: 0.0,
        live,
        refused: None,
        load: false,
        tier: None,
        unknown: !known,
        cap: CapState::Unknown,
        demoted: None,
        why: String::new(),
        ram_free: None,
        auto_cloud: h.get("autoCloud").cloned().unwrap_or(Value::Null),
        share: None,
        slots: None,
    };
    let Some(lanes) = lanes else {
        w.refused = Some("not a lane host (no lanes entry in fleet-registry.json)".into());
        return w;
    };
    // A held host takes no new work, even when no other host has room.
    if let Some(why) = &lanes.held {
        w.refused = Some(why.clone());
        return w;
    }
    // A host the transport cannot reach now takes nothing: a pick there fails at the copy or the
    // start, and the work lands wherever the caller falls back to (`reach.rs`).
    if let Some(why) = &c.unreachable {
        w.refused = Some(why.clone());
        return w;
    }
    if !known {
        w.why = unknown(c);
        return w;
    }
    let mut parts = Vec::new();
    let mut rooms = Vec::new();
    if let Some(free) = reading(h, "/ram/freeBytes") {
        w.ram_free = Some(free);
        parts.push(format!("{:.0} GB RAM free", free / GB));
        let spare = free / GB - lanes.reserved_gb;
        let peak = match work {
            Work::Agent => lanes.peak_gb,
            Work::Build => lanes.build_peak_gb,
        };
        // Short of one peak, the host has under one lane of RAM whatever `per_lane_gb` counts.
        let ram = if spare < peak { spare / peak.max(0.1) } else { spare / lanes.per_lane_gb };
        rooms.push(("RAM", ram));
    }
    let cores = reading(h, "/pressure/cores").or_else(|| reading(h, "/cpus"));
    let load = reading(h, "/load/0");
    if let (Some(cores), Some(load)) = (cores, load) {
        parts.push(format!("{:.1}/{cores:.0} cores busy", load.min(cores)));
        rooms.push(("CPU", (cores - load) / lanes.cores_per_lane));
    }
    if let Some(free) = reading(h, "/disk/freeBytes") {
        parts.push(format!("{:.0} GB disk free", free / GB));
        rooms.push(("disk", (free / GB - lanes.free_gb_floor) / lanes.disk_per_lane_gb));
    }
    // AutoCloud's local share (`local_share.rs`): this machine only, while AutoCloud is on.
    if let Some(budget) = local_share::of_candidate(c, &lanes, work) {
        parts.push(budget.line());
        rooms.extend(budget.room.map(|r| ("share", r)));
        w.share = Some(budget);
    }
    // Headroom, as lane_admission's `headroom_short` judges it: the reading shows room for a lane
    // in RAM, CPU and disk, within its budget. Past `max_lanes` only it admits lanes, up to the
    // ceiling. A reading without RAM free, or without load and cores, shows no headroom
    // (lane_admission: "its headroom could not be read"): a missing term is never room.
    // Memory admits on the pressure verdict and free RAM, never on swap used: macOS keeps swap it
    // paged out under an earlier load, so a Mac with 17 GB free and no pressure read "swap 12/13
    // GB used" and was refused. `max_swap_used_fraction` is information only, as in lane_place.
    let over_budget = h.pointer("/pressure/ok").and_then(Value::as_bool) == Some(false);
    let fits = rooms.iter().map(|r| r.1).min_by(f64::total_cmp).is_some_and(|r| r >= 1.0);
    let read = |term: &str| rooms.iter().any(|r| r.0 == term);
    let headroom = fits && read("RAM") && read("CPU") && !over_budget;
    w.cap = lanes.cap_state(live, headroom);
    let limit = if headroom { lanes.ceiling() } else { lanes.max_lanes };
    if let (Some(max), Some(live)) = (limit, live) {
        parts.push(format!("{live}/{max:.0} lanes"));
        rooms.push(("lanes", max - live as f64));
    }
    let tightest = rooms.iter().copied().min_by(|a, b| a.1.total_cmp(&b.1));
    let room = tightest.map(|(_, r)| r.max(0.0).floor());
    if let Some(r) = room {
        parts.push(format!("room for {r:.0}"));
    }
    w.why = parts.join(", ");
    w.room = room;
    w.short = tightest.map_or(0.0, |(_, r)| r.min(0.0));
    if over_budget {
        let over: Vec<&str> = h
            .pointer("/pressure/over")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect();
        w.refused = Some(format!("over its budget ({})", over.join(", ")));
        w.load = true;
    } else if let (Some((what, _)), Some(r)) = (tightest, room)
        && r < 1.0
    {
        w.refused = match (what, &w.share) {
            ("share", Some(b)) => b.refusal(),
            _ => None,
        }
        .or_else(|| Some(format!("no room: {what} is the limit")));
        w.load = true;
    }
    w
}

/// The pick and every host's verdict, as `_acpmux/place` returns them:
/// `{"pick": NAME|null, "local": bool, "overloaded": bool (no host had room and the pick
/// takes it anyway), "why": TEXT, "room": LANES|null (the pick's), "localOver": TEXT|null (why
/// this machine is over its budget or room), "work": "agent"|"build", "tier": {index, of}|null (the
/// pick's placement_preference tier, 1 best), "hosts": [{name, local, ok, room, rank, tier,
/// live, why, ramFree, refused}]}`.
pub fn place(candidates: &[Candidate], registry: Option<&Value>, work: Work) -> Value {
    place_demoting(candidates, &[], registry, work)
}

/// `place`, with the hosts `demoted` names (each with its line, `start_refusals::line`) ranked
/// after the others in the same set and the same lane-cap state: the record is one term of the
/// pick order, after reach, budget, the lane cap and the set a host is weighed in (with room at
/// all, unread, or passed over for room), and before the tier, the room number and load. So a
/// recorded host under its cap still goes ahead of any host at its cap, and a record never takes
/// a host out or makes "no host has room".
pub fn place_demoting(
    candidates: &[Candidate],
    demoted: &[(String, String)],
    registry: Option<&Value>,
    work: Work,
) -> Value {
    place_ranked(candidates, demoted, registry, work, None)
}

/// [`place_demoting`] for a lane of `repo` (`OWNER/NAME` or its short name): among hosts that
/// stand the same against their lane cap and refusal record, one holding a ready warm lane slot
/// of `repo` (`lane_slots.rs`, its reading's `laneSlots`) goes first, ahead of the tier and the
/// room count, so the lane's `wt new` takes a ready checkout (13.5 s against 59.7 s). A host
/// whose slots are unknown counts as none. `None`: no repo, so slots weigh nothing.
pub fn place_ranked(
    candidates: &[Candidate],
    demoted: &[(String, String)],
    registry: Option<&Value>,
    work: Work,
    repo: Option<&str>,
) -> Value {
    let repo = repo.map(lane_slots::repo_key).filter(|r| !r.is_empty());
    let hosts = lane_hosts(registry);
    let lanes_of = |name: &str| -> Option<Lanes> {
        let Some(hosts) = &hosts else { return Some(Lanes::default()) };
        registry_lanes(hosts, name).filter(Value::is_object).map(|l| Lanes::from_registry(&l))
    };
    let mut weighed: Vec<Weighed> =
        candidates.iter().map(|c| weigh(c, lanes_of(&c.name), work)).collect();
    for w in weighed.iter_mut() {
        let name = canonical(&w.name);
        w.demoted = demoted.iter().find(|(n, _)| canonical(n) == name).map(|(_, l)| l.clone());
    }
    if let Some(repo) = &repo {
        for (w, c) in weighed.iter_mut().zip(candidates) {
            if w.refused.is_some() || w.unknown {
                continue;
            }
            w.slots = lane_slots::ready(&c.health, repo);
            if let Some(n) = w.slots.filter(|n| *n > 0) {
                let s = if n == 1 { "" } else { "s" };
                w.why.push_str(&format!(", {n} ready {repo} lane slot{s}"));
            }
        }
    }
    if work == Work::Build {
        // A build host counts only with a reading that shows room: one whose
        // numbers are unknown never turns a fallback host with room away.
        let any_yes = weighed.iter().any(|w| {
            w.refused.is_none() && w.lanes.build == Build::Yes && w.room.is_some_and(|r| r >= 1.0)
        });
        for w in weighed.iter_mut() {
            // A role that takes no builds refuses one whatever its load, so that is the reason
            // it gives, not a load that passes: a sub-session told "over its budget" waited for
            // the load to drop and was refused again (cx-b0utmu). It takes no overloaded build.
            if w.lanes.build == Build::No && (w.refused.is_none() || w.load) {
                w.refused = Some("no builds here (lanes.build is false)".into());
                w.load = false;
                continue;
            }
            if w.refused.is_some() {
                continue;
            }
            match w.lanes.build {
                Build::Yes | Build::No => {}
                Build::Fallback if !any_yes => {}
                Build::Fallback => {
                    w.refused = Some("builds only when no build host has room".into())
                }
            }
        }
    }
    // A host that takes the work and shows room for a lane gets its placement_preference
    // tier, as lane-place gives one only to a host with headroom: a full, busy or unread host
    // gets none, so the next tier or the most room decides.
    for w in weighed.iter_mut() {
        if w.refused.is_none() && w.room.is_some_and(|r| r >= 1.0) {
            w.tier = tier(registry, &w.name);
            if let Some((at, of)) = &w.tier {
                w.why.push_str(&format!(
                    ", tier {} ({of}, lane_place.placement_preference)",
                    at.saturating_add(1)
                ));
            }
        }
    }
    // Lanes against the cap first (`cap_rank` below: under, then headroom, then the rest), then
    // the best placement_preference tier (a host in none after every one in one), then most
    // room, then the registry's rank, then fewer live agents. A host with a reading and room
    // goes first. With none, a host with no reading, unless a host passed over for room,
    // load is still under its lane cap: a host with no reading never goes ahead of one
    // known to be under its cap, since its numbers may be worse. Then the hosts passed over
    // only for room or load whose role takes the work.
    let takes = |w: &&Weighed| w.load && (work == Work::Agent || w.lanes.build != Build::No);
    let mut order: Vec<&Weighed> =
        weighed.iter().filter(|w| w.refused.is_none() && !w.unknown).collect();
    let mut overloaded = false;
    if order.is_empty() {
        let under: Vec<&Weighed> = weighed.iter().filter(|w| takes(w) && w.under_cap()).collect();
        let unread: Vec<&Weighed> =
            weighed.iter().filter(|w| w.refused.is_none() && w.unknown).collect();
        (order, overloaded) = match (unread.is_empty(), under.is_empty()) {
            (false, true) => (unread, false),
            (false, false) => (under, true),
            (true, _) => (weighed.iter().filter(takes).collect(), true),
        };
    }
    // Lanes against the cap first, in lane_admission's pick order: under `max_lanes` (or no cap
    // configured), then past it on headroom, then a cap with no live count read, then full. An
    // unread host stands between the last two (`under_cap` and the order above).
    // Then a recent remote-chain refusal (`place_demoting`), then a ready lane slot of the lane's
    // repo (`place_ranked`), then the tier, room, rank and load.
    let cap_rank = |w: &Weighed| match w.cap {
        CapState::Under | CapState::NoCap | CapState::Unknown => 0,
        CapState::Headroom => 1,
        CapState::NoCount => 2,
        CapState::Full => 3,
    };
    order.sort_by(|a, b| {
        let room = |w: &Weighed| w.room.unwrap_or(-1.0);
        let best = |w: &Weighed| w.tier.as_ref().map_or(usize::MAX, |t| t.0);
        let slot = |w: &Weighed| w.slots.is_some_and(|n| n > 0);
        cap_rank(a)
            .cmp(&cap_rank(b))
            .then(a.demoted.is_some().cmp(&b.demoted.is_some()))
            .then(slot(b).cmp(&slot(a)))
            .then(best(a).cmp(&best(b)))
            .then(room(b).total_cmp(&room(a)))
            // With no room, the host least far past its limits first: one 32 sessions over its
            // cap never ties with one at it (a lane host ran 38 against a cap of 6 on 2026-11-20).
            .then(b.short.total_cmp(&a.short))
            .then(a.lanes.rank.total_cmp(&b.lanes.rank))
            .then(a.live.unwrap_or(u64::MAX).cmp(&b.live.unwrap_or(u64::MAX)))
    });
    let pick = order.first();
    let why = match pick {
        Some(w) if overloaded => format!(
            "{}: {} ({}; no host has room, so the one least far past its limits takes it: load and lane caps only warn{})",
            w.name,
            w.why,
            w.refused.as_deref().unwrap_or_default(),
            w.demoted.as_deref().map(|d| format!("; picked although {d}")).unwrap_or_default()
        ),
        Some(w) if w.demoted.is_some() => format!(
            "{}: {} (picked although {}: no host without such a record stands as well against its lane cap and room)",
            w.name,
            w.why,
            w.demoted.as_deref().unwrap_or_default()
        ),
        Some(w) => format!("{}: {}", w.name, w.why),
        None => "no host has room for this; `acpmux machine pick --json` says why each was refused"
            .to_owned(),
    };
    // This machine's own verdict when its load or room turns it away: the composer's "This
    // Mac is busy" chip (design/remote-spin-up.md 2.3) says it, and offers the pick instead.
    let local_over = weighed.iter().find(|w| w.local && w.load).and_then(|w| w.refused.clone());
    let costs = cost::host_costs(registry, weighed.iter().map(|w| (&*w.name, w.local)), work);
    json!({
        "pick": pick.map(|w| w.name.clone()),
        "local": pick.is_some_and(|w| w.local),
        "overloaded": overloaded && pick.is_some(),
        "why": why,
        // The pick's room in lanes (null without a reading): the composer's "room for 5".
        "room": pick.and_then(|w| w.room),
        "localOver": local_over,
        "work": work.as_str(),
        "tier": pick.and_then(|w| w.tier.as_ref()).map(|(at, of)| json!({"index": at.saturating_add(1), "of": of})),
        // The lane's repo as the slots name it (null: none asked), and the pick's ready slots of it.
        "repo": repo,
        "laneSlots": pick.and_then(|w| w.slots),
        "hosts": weighed.iter().zip(costs).map(|(w, cost)| json!({
            "name": w.name,
            "local": w.local,
            "ok": w.refused.is_none(),
            "room": w.room,
            "rank": w.lanes.rank,
            // Its lane_place.placement_preference tier (1 is best) while it has room, else null.
            "tier": w.tier.as_ref().map(|(at, of)| json!({"index": at.saturating_add(1), "of": of})),
            "live": w.live,
            "why": w.why,
            // Free RAM in bytes (null without a reading): place_mode's chip.
            "ramFree": w.ram_free,
            // Its AutoCloud enrollment (null: an older build, not enrolled): `place_mode`.
            "autoCloud": w.auto_cloud,
            "refused": w.refused,
            // Refused only for room or load: it may still take work (`overloaded`).
            "load": w.load,
            // Its placement cost in dollars (`placement_cost.rs`); not ordered by.
            "cost": cost,
            // Its remote chain's recent refusal: it goes after every other host (`place_demoting`).
            "demoted": w.demoted,
            // This machine's AutoCloud local share; null when off or another host.
            "share": w.share.as_ref().map(local_share::Budget::to_json),
            // Ready warm lane slots of the asked repo (`place_ranked`); null when not weighed.
            "laneSlots": w.slots,
        })).collect::<Vec<_>>(),
    })
}

#[path = "placement_cost.rs"]
mod cost;

#[path = "placement_sign_in.rs"]
pub mod sign_in;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "placement_tests.rs"]
mod tests;

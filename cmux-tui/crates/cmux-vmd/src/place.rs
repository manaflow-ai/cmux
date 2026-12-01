//! Placement across many cmux-vmd hosts: put a machine on the host with the most free memory, while the
//! fleet keeps N+1 for each machine class.
//!
//! Each host reports a counted capacity ([`HostCapacity`], schema `vmd-capacity/v1`, served at
//! `GET /v1/capacity`). It comes from the daemon's own books, not from a guess: the guest memory it may
//! hand out (`max_mem_mib`), the memory committed to machines (running and paused, since a paused machine
//! stays resident), creates still on their way up, and free network slots.
//!
//! A class is one machine size, such as `2x4` (2 vCPUs, 4 GiB). A host's slots of a class are what its
//! free memory holds of that size. N+1 means the fleet can lose any one host and still rehome that
//! host's machines on the rest. So a placement is allowed only if, afterwards, for every host X, the
//! slots of this class free on all other hosts hold X's committed memory. With one host there is nothing
//! to rehome onto. Then the rule is a floor of `min_spare` free slots, and the fill record says
//! `n_plus_one: false`.
//!
//! When only the reserve is left, or no host fits, [`place`] answers [`Decision::Overflow`]. The caller
//! then sends the machine to the overflow tiers in order: the vendor first, then cold standby. Nothing
//! here buys a host; the per-class fill record ([`ClassFill`], schema `vmd-fill/v1`) is what a buy trigger
//! reads.
//!
//! A record can be up to `--max-age-s` old, and starts the fleet sent since are not in it: placing many at
//! once from one stale read put them all on the host with the most free memory (nine lanes on one 8-core
//! host, 2026-11-29). The [`crate::ledger::Ledger`] keeps each start this fleet placed until it is reported started,
//! refused or failed, and [`crate::ledger::Ledger::apply`] counts the ones a record does not show yet. A host also counts
//! its own creates on their way up (`starts_in_flight`).
//!
//! A refused start teaches a limit: [`crate::ledger::Ledger::refused`] sets the host's `start_limit` to the starts it took
//! at once before refusing, and the placer never sends it more than that in flight until the limit times
//! out ([`crate::ledger::LEARNED_TTL_MS`]) or grows back by one for each `start_limit` starts it takes (additive increase).
//! With [`Policy::steer_pct`], a host past that share of any limit (memory, vCPUs, a learned start limit)
//! after this start is used only when no host under it fits.
//!
//! Pure functions only: the daemon serves its own [`HostCapacity`], and `cmux-vmd fleet` reads them.

use serde::{Deserialize, Serialize};

pub const CAPACITY_SCHEMA: &str = "vmd-capacity/v1";
pub const FILL_SCHEMA: &str = "vmd-fill/v1";
pub const DECISION_SCHEMA: &str = "vmd-place/v1";
/// The steer line the brief names: a host past 80% of any limit is the last choice.
pub const DEFAULT_STEER_PCT: u8 = 80;

/// The overflow tiers, in the order a caller tries them once owned hosts answer [`Decision::Overflow`].
pub const OVERFLOW_TIERS: [&str; 2] = ["vendor", "cold-standby"];

/// One host's counted capacity, as its daemon serves it at `GET /v1/capacity`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(Default))]
pub struct HostCapacity {
    pub schema: String,
    /// The host's name, as the fleet knows it.
    pub host: String,
    pub at_unix_ms: u64,
    /// False while the host is held or draining: it takes no new machine and counts for no capacity.
    #[serde(default = "yes")]
    pub accepting: bool,
    pub mem_total_mib: u64,
    /// Memory kept for the host itself: `mem_total_mib - max_mem_mib`.
    pub reserve_mib: u64,
    /// Guest memory the daemon may hand out.
    pub max_mem_mib: u64,
    /// Guest memory a create cannot get: machines resident in RAM and creates on their way up, less
    /// machines paused in memory that a full host writes to disk to make room (`evict_paused`).
    pub committed_mib: u64,
    pub vcpus_total: u32,
    pub vcpus_committed: u32,
    pub machines_running: u32,
    pub machines_paused: u32,
    pub net_slots_free: u32,
    /// Creates on their way up: the host's own count, plus starts the fleet placed that the record does not
    /// show yet ([`crate::ledger::Ledger::apply`]).
    #[serde(default)]
    pub starts_in_flight: u32,
    /// Starts this host takes at once, learned from a refusal ([`crate::ledger::Ledger::refused`]); None: no limit known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_limit: Option<u32>,
}

fn yes() -> bool {
    true
}

/// The file in the daemon root that drains a host from placement: `accepting: false`. A create sent
/// straight to the host still works, so draining never breaks a caller that names the host.
pub const DRAIN_FILE: &str = "drain";

fn num(v: &serde_json::Value, path: &[&str]) -> u64 {
    path.iter().fold(v, |v, k| &v[*k]).as_u64().unwrap_or(0)
}

/// The host's total RAM, MiB (`/proc/meminfo` MemTotal).
pub fn mem_total_mib() -> Option<u64> {
    let info = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb: u64 = info
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse()
        .ok()?;
    Some(kb / 1024)
}

/// The kernel's hostname: a host's own name in its record (the fleet's `--host NAME` wins over it).
pub fn kernel_hostname() -> String {
    std::fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_owned())
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "localhost".into())
}

/// What the host reads off itself for its record, beside the daemon's own books.
#[derive(Debug, Clone)]
pub struct HostFacts {
    pub name: String,
    pub accepting: bool,
    pub mem_total_mib: Option<u64>,
    pub threads: u64,
    pub at_unix_ms: u64,
}

impl HostCapacity {
    /// A `vmd-capacity/v1` record from the daemon's two books: `view` is `Host::capacity` (`GET
    /// /v1/host`: budget, resident, reserved, machines by state, slots) and `contract` is
    /// `Host::contract_capacity` (the own-host contract's `GET /v1/capacity`: `mem_mib_free` with
    /// evictable paused machines counted free, `vcpus_free`). Committed memory is the budget less
    /// what a create can get, so placement counts exactly what `Host::reserve_evicting` admits.
    pub fn from_books(
        view: &serde_json::Value,
        contract: &serde_json::Value,
        f: &HostFacts,
    ) -> Self {
        let budget = num(view, &["mem_mib", "budget"]);
        let free = num(contract, &["mem_mib_free"]).min(budget);
        let total = f.mem_total_mib.unwrap_or(budget).max(budget);
        let slots_left = num(view, &["slots", "total"])
            .saturating_sub(num(view, &["slots", "used"]))
            + num(view, &["slots", "warm"]);
        let paused = num(view, &["machines", "paused_in_memory"])
            + num(view, &["machines", "paused_on_disk"]);
        let threads = f.threads;
        let starting = num(view, &["machines", "starting"]);
        Self {
            schema: CAPACITY_SCHEMA.to_owned(),
            host: f.name.clone(),
            at_unix_ms: f.at_unix_ms,
            accepting: f.accepting,
            mem_total_mib: total,
            reserve_mib: total - budget,
            max_mem_mib: budget,
            committed_mib: budget - free,
            vcpus_total: u32::try_from(threads).unwrap_or(u32::MAX),
            vcpus_committed: u32::try_from(threads.saturating_sub(num(contract, &["vcpus_free"])))
                .unwrap_or(u32::MAX),
            machines_running: u32::try_from(num(view, &["machines", "running"]))
                .unwrap_or(u32::MAX),
            machines_paused: u32::try_from(paused).unwrap_or(u32::MAX),
            net_slots_free: u32::try_from(slots_left).unwrap_or(u32::MAX),
            starts_in_flight: u32::try_from(starting).unwrap_or(u32::MAX),
            start_limit: None,
        }
    }
}

impl HostCapacity {
    pub fn free_mib(&self) -> u64 {
        self.max_mem_mib.saturating_sub(self.committed_mib)
    }

    /// Slots of `class` this host's free memory and network slots hold.
    pub fn slots_free(&self, class: &Class) -> u64 {
        (self.free_mib() / class.mem_mib.max(1)).min(u64::from(self.net_slots_free))
    }

    /// Whether a learned start limit lets one more start in now.
    pub fn takes_a_start(&self) -> bool {
        self.start_limit.is_none_or(|l| self.starts_in_flight < l)
    }

    /// The fullest of this host's limits, in percent, once one more `class` start is on it: memory, vCPUs
    /// and a learned start limit. A limit the record does not carry (0 total) does not count.
    pub fn peak_pct_after(&self, class: &Class) -> u64 {
        let pct = |used: u64, total: u64| (used * 100).checked_div(total).unwrap_or(0);
        let mem = pct(self.committed_mib + class.mem_mib, self.max_mem_mib);
        let cpu = pct(
            u64::from(self.vcpus_committed) + u64::from(class.vcpus),
            u64::from(self.vcpus_total),
        );
        let starts = self
            .start_limit
            .map_or(0, |l| pct(u64::from(self.starts_in_flight) + 1, u64::from(l.max(1))));
        mem.max(cpu).max(starts)
    }

    /// Slots of `class` the whole budget would hold on an empty host.
    pub fn slots_total(&self, class: &Class) -> u64 {
        self.max_mem_mib / class.mem_mib.max(1)
    }
}

/// One machine size.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Class {
    pub name: String,
    pub vcpus: u32,
    pub mem_mib: u64,
}

impl Class {
    /// `VxG`: V vCPUs and G GiB, such as `2x4`. The fleet registry's `2vcpu-4gib` reads as the same class.
    pub fn parse(s: &str) -> Option<Self> {
        let (v, g) = match s.strip_suffix("gib").and_then(|r| r.split_once("vcpu-")) {
            Some(vg) => vg,
            None => s.split_once('x')?,
        };
        let vcpus: u32 = v.parse().ok().filter(|n| *n > 0)?;
        let gib: u64 = g.parse().ok().filter(|n| *n > 0)?;
        Some(Self { name: format!("{vcpus}x{gib}"), vcpus, mem_mib: gib * 1024 })
    }

    /// The classes `cmux-vmd fleet` reports when none is named.
    pub fn defaults() -> Vec<Self> {
        ["2x4", "4x8", "8x16"].iter().filter_map(|s| Self::parse(s)).collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Policy {
    /// Free slots of a class the fleet keeps however many hosts it has (at least 1).
    pub min_spare: u64,
    /// Steer away from a host past this share of any limit after the start ([`HostCapacity::peak_pct_after`]):
    /// it is used only when no host under the line fits. None: no steering (most free memory wins).
    pub steer_pct: Option<u8>,
}

impl Default for Policy {
    fn default() -> Self {
        Self { min_spare: 1, steer_pct: None }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "decision", rename_all = "snake_case")]
pub enum Decision {
    Place { host: String },
    Overflow { reason: OverflowReason, tiers: Vec<String> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OverflowReason {
    /// No host is accepting.
    NoHosts,
    /// No accepting host has room for one machine of the class.
    Full,
    /// A host has room, but taking it would spend the N+1 reserve.
    Reserve,
    /// Every host with room is at the start limit it taught us by refusing ([`crate::ledger::Ledger::refused`]).
    StartLimit,
}

fn accepting(hosts: &[HostCapacity]) -> Vec<&HostCapacity> {
    hosts.iter().filter(|h| h.accepting).collect()
}

/// Whether the fleet still holds its reserve for `class` if `extra_mib` more is committed on `hosts[on]`.
fn holds_reserve(
    hosts: &[&HostCapacity],
    class: &Class,
    on: Option<usize>,
    policy: Policy,
) -> bool {
    let m = class.mem_mib.max(1);
    // Per host: memory committed and free slots of `class`, counting the candidate machine on `hosts[on]`.
    let rows: Vec<(u64, u64)> = hosts
        .iter()
        .enumerate()
        .map(|(i, h)| {
            let here = on == Some(i);
            let committed = h.committed_mib + if here { class.mem_mib } else { 0 };
            let free = h.max_mem_mib.saturating_sub(committed);
            let net = u64::from(h.net_slots_free).saturating_sub(u64::from(here));
            (committed, (free / m).min(net))
        })
        .collect();
    let total: u64 = rows.iter().map(|&(_, slots)| slots).sum();
    if total < policy.min_spare.max(1) {
        return false;
    }
    if rows.len() < 2 {
        return true;
    }
    // Lose any one host X: the rest must hold X's committed memory in free slots of this class.
    rows.iter().enumerate().all(|(x, &(committed_x, _))| {
        let rest: u64 = rows
            .iter()
            .enumerate()
            .filter(|&(y, _)| y != x)
            .map(|(_, &(_, slots))| slots * m)
            .sum();
        rest >= committed_x
    })
}

/// Where one machine of `class` goes: the accepting host with the most free memory that fits it and keeps
/// the reserve; else overflow.
pub fn place(hosts: &[HostCapacity], class: &Class, policy: Policy) -> Decision {
    let live = accepting(hosts);
    let overflow = |reason| Decision::Overflow {
        reason,
        tiers: OVERFLOW_TIERS.iter().map(|s| (*s).to_owned()).collect(),
    };
    if live.is_empty() {
        return overflow(OverflowReason::NoHosts);
    }
    let roomy: Vec<(usize, &HostCapacity)> =
        live.iter().copied().enumerate().filter(|(_, h)| h.slots_free(class) >= 1).collect();
    if roomy.is_empty() {
        return overflow(OverflowReason::Full);
    }
    let mut fits: Vec<(usize, &HostCapacity)> =
        roomy.into_iter().filter(|(_, h)| h.takes_a_start()).collect();
    if fits.is_empty() {
        return overflow(OverflowReason::StartLimit);
    }
    // Under the steer line first, then most free memory, then name.
    let over =
        |h: &HostCapacity| policy.steer_pct.is_some_and(|p| h.peak_pct_after(class) > u64::from(p));
    fits.sort_by(|(_, a), (_, b)| {
        over(a)
            .cmp(&over(b))
            .then_with(|| b.free_mib().cmp(&a.free_mib()))
            .then_with(|| a.host.cmp(&b.host))
    });
    match fits.into_iter().find(|&(i, _)| holds_reserve(&live, class, Some(i), policy)) {
        Some((_, h)) => Decision::Place { host: h.host.clone() },
        None => overflow(OverflowReason::Reserve),
    }
}

/// One host's line in a [`ClassFill`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostFill {
    pub host: String,
    pub accepting: bool,
    pub slots_total: u64,
    pub slots_used: u64,
    pub slots_free: u64,
    pub free_mib: u64,
    pub committed_mib: u64,
}

/// How full the fleet is for one class (schema `vmd-fill/v1`): what a buy trigger reads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ClassFill {
    pub schema: String,
    pub class: String,
    pub vcpus: u32,
    pub mem_mib: u64,
    pub at_unix_ms: u64,
    pub hosts_accepting: u64,
    /// Over accepting hosts: slots the whole budget holds, slots in use (memory-equivalent), slots free.
    pub slots_total: u64,
    pub slots_used: u64,
    pub slots_free: u64,
    /// Free slots the fleet keeps back: `slots_free - placeable_slots`.
    pub reserve_slots: u64,
    /// Machines of this class [`place`] would still put on owned hosts, one after another, before overflow.
    pub placeable_slots: u64,
    /// `slots_used / slots_total`, 0 to 100 (0 with no capacity).
    pub fill_pct: f64,
    /// True when the reserve covers losing any one host (two or more accepting hosts).
    pub n_plus_one: bool,
    pub hosts: Vec<HostFill>,
}

/// How many machines of `class` fit before [`place`] answers overflow, placed one by one as it would.
pub fn placeable(hosts: &[HostCapacity], class: &Class, policy: Policy) -> u64 {
    let mut sim: Vec<HostCapacity> = hosts.to_vec();
    let mut n = 0u64;
    // Bounded by the free slots, so this ends.
    let bound: u64 = sim.iter().filter(|h| h.accepting).map(|h| h.slots_free(class)).sum();
    while n < bound {
        let Decision::Place { host } = place(&sim, class, policy) else { break };
        let Some(h) = sim.iter_mut().find(|h| h.host == host) else { break };
        h.committed_mib += class.mem_mib;
        h.vcpus_committed = h.vcpus_committed.saturating_add(class.vcpus);
        h.net_slots_free = h.net_slots_free.saturating_sub(1);
        h.starts_in_flight = h.starts_in_flight.saturating_add(1);
        n += 1;
    }
    n
}

pub fn fill(hosts: &[HostCapacity], class: &Class, policy: Policy, at_unix_ms: u64) -> ClassFill {
    let lines: Vec<HostFill> = hosts
        .iter()
        .map(|h| {
            let total = h.slots_total(class);
            let free = h.slots_free(class);
            HostFill {
                host: h.host.clone(),
                accepting: h.accepting,
                slots_total: total,
                slots_used: total.saturating_sub(free),
                slots_free: free,
                free_mib: h.free_mib(),
                committed_mib: h.committed_mib,
            }
        })
        .collect();
    let live = || lines.iter().filter(|l| l.accepting);
    let slots_total: u64 = live().map(|l| l.slots_total).sum();
    let slots_used: u64 = live().map(|l| l.slots_used).sum();
    let slots_free: u64 = live().map(|l| l.slots_free).sum();
    let placeable_slots = placeable(hosts, class, policy);
    let hosts_accepting = live().count() as u64;
    ClassFill {
        schema: FILL_SCHEMA.to_owned(),
        class: class.name.clone(),
        vcpus: class.vcpus,
        mem_mib: class.mem_mib,
        at_unix_ms,
        hosts_accepting,
        slots_total,
        slots_used,
        slots_free,
        reserve_slots: slots_free.saturating_sub(placeable_slots),
        placeable_slots,
        fill_pct: if slots_total == 0 {
            0.0
        } else {
            (slots_used as f64 * 1000.0 / slots_total as f64).round() / 10.0
        },
        n_plus_one: hosts_accepting >= 2,
        hosts: lines,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GIB: u64 = 1024;

    fn host(name: &str, max_gib: u64, committed_gib: u64) -> HostCapacity {
        HostCapacity {
            schema: CAPACITY_SCHEMA.into(),
            host: name.into(),
            at_unix_ms: 0,
            accepting: true,
            mem_total_mib: max_gib * GIB + 2 * GIB,
            reserve_mib: 2 * GIB,
            max_mem_mib: max_gib * GIB,
            committed_mib: committed_gib * GIB,
            vcpus_total: 96,
            vcpus_committed: 0,
            machines_running: 0,
            machines_paused: 0,
            net_slots_free: 16_000,
            starts_in_flight: 0,
            start_limit: None,
        }
    }

    fn c24() -> Class {
        Class::parse("2x4").unwrap()
    }

    #[test]
    fn a_record_from_the_daemons_books() {
        let view = serde_json::json!({
            "mem_mib": {"budget": 40960, "resident": 12288, "reserved": 4096, "free": 24576},
            "machines": {"running": 2, "paused_in_memory": 1, "paused_on_disk": 3, "starting": 2},
            "slots": {"total": 16384, "used": 12, "warm": 8},
        });
        // One 4 GiB machine paused in memory is evictable, so the contract counts it free.
        let contract =
            serde_json::json!({"vcpus_free": 92, "mem_mib_free": 28672, "vms": 6, "max_vms": 13});
        let f = HostFacts {
            name: "h".into(),
            accepting: true,
            mem_total_mib: Some(43008),
            threads: 96,
            at_unix_ms: 7,
        };
        let h = HostCapacity::from_books(&view, &contract, &f);
        assert_eq!((h.max_mem_mib, h.committed_mib, h.free_mib()), (40960, 12288, 28672));
        assert_eq!((h.mem_total_mib, h.reserve_mib), (43008, 2048));
        assert_eq!((h.vcpus_total, h.vcpus_committed), (96, 4));
        assert_eq!((h.machines_running, h.machines_paused), (2, 4));
        assert_eq!(h.net_slots_free, 16384 - 12 + 8);
        assert_eq!((h.starts_in_flight, h.start_limit), (2, None));
        assert_eq!(h.slots_free(&c24()), 7);
        // No MemTotal: the budget stands in, and the reserve reads 0 rather than wrapping.
        let h = HostCapacity::from_books(&view, &contract, &HostFacts { mem_total_mib: None, ..f });
        assert_eq!(h.reserve_mib, 0);
        let empty = HostCapacity::from_books(
            &serde_json::json!({}),
            &serde_json::json!({}),
            &HostFacts {
                name: "e".into(),
                accepting: true,
                mem_total_mib: None,
                threads: 0,
                at_unix_ms: 0,
            },
        );
        assert_eq!((empty.max_mem_mib, empty.committed_mib, empty.net_slots_free), (0, 0, 0));
    }

    #[test]
    fn class_parse() {
        assert_eq!(c24(), Class { name: "2x4".into(), vcpus: 2, mem_mib: 4096 });
        assert_eq!(Class::parse("0x4"), None);
        assert_eq!(Class::parse("2x"), None);
        assert_eq!(Class::parse("2-4"), None);
        assert_eq!(Class::defaults().len(), 3);
        assert_eq!(Class::parse("2vcpu-4gib"), Some(c24()));
        assert_eq!(Class::parse("2vcpu-gib"), None);
    }

    #[test]
    fn picks_the_host_with_the_most_free_memory() {
        let hosts = [host("a", 100, 60), host("b", 100, 20), host("c", 100, 40)];
        assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "b".into() });
    }

    #[test]
    fn ties_break_by_name() {
        let hosts = [host("b", 100, 0), host("a", 100, 0)];
        assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "a".into() });
    }

    #[test]
    fn a_held_host_takes_nothing_and_counts_for_nothing() {
        let mut held = host("a", 100, 0);
        held.accepting = false;
        let hosts = [held.clone(), host("b", 100, 50)];
        // b alone: single-host floor, so b still places.
        assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "b".into() });
        let f = fill(&hosts, &c24(), Policy::default(), 7);
        assert_eq!((f.hosts_accepting, f.slots_total, f.n_plus_one), (1, 25, false));
        assert!(matches!(
            place(&[held], &c24(), Policy::default()),
            Decision::Overflow { reason: OverflowReason::NoHosts, .. }
        ));
    }

    #[test]
    fn full_hosts_overflow_to_the_vendor_then_cold_standby() {
        let hosts = [host("a", 8, 6), host("b", 8, 6)];
        match place(&hosts, &c24(), Policy::default()) {
            Decision::Overflow { reason, tiers } => {
                assert_eq!(reason, OverflowReason::Full);
                assert_eq!(tiers, vec!["vendor".to_owned(), "cold-standby".to_owned()]);
            }
            d => panic!("{d:?}"),
        }
    }

    #[test]
    fn one_host_keeps_min_spare_slots() {
        // 3 slots free; the floor is 1, so 2 place and the last is reserve.
        let hosts = [host("a", 12, 0)];
        assert_eq!(placeable(&hosts, &c24(), Policy::default()), 2);
        let f = fill(&hosts, &c24(), Policy::default(), 0);
        assert_eq!((f.slots_free, f.placeable_slots, f.reserve_slots), (3, 2, 1));
        let p = Policy { min_spare: 2, ..Policy::default() };
        assert_eq!(placeable(&hosts, &c24(), p), 1);
        let mut one_left = hosts;
        one_left[0].committed_mib = 8 * GIB;
        assert!(matches!(
            place(&one_left, &c24(), Policy::default()),
            Decision::Overflow { reason: OverflowReason::Reserve, .. }
        ));
    }

    #[test]
    fn n_plus_one_survives_losing_any_host() {
        // Three equal hosts of 10 slots: N+1 leaves room to rehome one host, so at most 20 of 30 are used.
        let hosts = [host("a", 40, 0), host("b", 40, 0), host("c", 40, 0)];
        let n = placeable(&hosts, &c24(), Policy::default());
        assert_eq!(n, 20);
        let f = fill(&hosts, &c24(), Policy::default(), 0);
        assert_eq!(
            (f.slots_total, f.slots_free, f.placeable_slots, f.reserve_slots),
            (30, 30, 20, 10)
        );
        assert!(f.n_plus_one);
        // After those 20, every host X's committed memory still fits on the other two.
        let mut sim = hosts.to_vec();
        for _ in 0..n {
            let Decision::Place { host } = place(&sim, &c24(), Policy::default()) else { panic!() };
            sim.iter_mut().find(|h| h.host == host).unwrap().committed_mib += 4 * GIB;
        }
        for x in 0..3 {
            let rest: u64 = (0..3).filter(|&y| y != x).map(|y| sim[y].free_mib()).sum();
            assert!(rest >= sim[x].committed_mib, "losing {x} strands machines");
        }
        assert!(matches!(
            place(&sim, &c24(), Policy::default()),
            Decision::Overflow { reason: OverflowReason::Reserve, .. }
        ));
    }

    #[test]
    fn a_big_host_is_its_own_reserve_problem() {
        // One big host and one small one: losing the big one must fit on the small one.
        let hosts = [host("big", 100, 0), host("small", 20, 0)];
        let n = placeable(&hosts, &c24(), Policy::default());
        let f = fill(&hosts, &c24(), Policy::default(), 0);
        assert_eq!(f.placeable_slots, n);
        // At most the small host's 5 slots can be committed on big, and big's commits plus small's must
        // leave the other able to absorb it: n is bounded by 2 * 5 = 10.
        assert!(n <= 10, "{n}");
        assert!(n >= 5, "{n}");
    }

    #[test]
    fn net_slots_bind_too() {
        let mut h = host("a", 100, 0);
        h.net_slots_free = 2;
        assert_eq!(h.slots_free(&c24()), 2);
        assert_eq!(placeable(&[h], &c24(), Policy::default()), 1);
    }

    #[test]
    fn fill_record_shape() {
        let hosts = [host("a", 40, 20), host("b", 40, 0)];
        let f = fill(&hosts, &c24(), Policy::default(), 42);
        let v = serde_json::to_value(&f).unwrap();
        assert_eq!(v["schema"], "vmd-fill/v1");
        assert_eq!(v["class"], "2x4");
        assert_eq!(v["slots_total"], 20);
        assert_eq!(v["slots_used"], 5);
        assert_eq!(v["slots_free"], 15);
        assert_eq!(v["fill_pct"], 25.0);
        assert_eq!(v["hosts"][0]["host"], "a");
        assert_eq!(
            f.reserve_slots + f.placeable_slots,
            f.slots_free,
            "reserve plus placeable is what is free"
        );
        let back: ClassFill = serde_json::from_value(v).unwrap();
        assert_eq!(back, f);
    }

    #[test]
    fn capacity_reads_without_accepting_as_accepting() {
        let mut v = serde_json::to_value(host("a", 10, 0)).unwrap();
        v.as_object_mut().unwrap().remove("accepting");
        let h: HostCapacity = serde_json::from_value(v).unwrap();
        assert!(h.accepting);
    }
}

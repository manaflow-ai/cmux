//! The router's score (RFD 0220 B7): power-of-d sampling over host equivalence classes.
//!
//! Hosts that the router cannot tell apart before it reads their numbers form one class
//! (RFD 0181's Borg row): the same provider and machine type, the same lane cap and build role,
//! the same registry roles. A decision samples `D` = 2 hosts from each class, plus the last host
//! that took this kind of work, weighs only those (`weigh`), and takes the best by the score
//! below. So one decision weighs about `2 × classes + 1` hosts whatever the fleet's size: the
//! classes stay a handful as the hosts grow from 46 to 500 (Mitzenmacher's "power of two
//! choices": the fullest host drops from about log n / log log n times the mean to about
//! log log n / log 2).
//!
//! The score, lexicographic (a lower term never outvotes a higher one):
//!
//! 1. **Fit, hard.** A reading, not refused (held, unreachable, over its budget, no builds
//!    here), its lanes under the cap or past it on measured headroom, room for one more lane.
//!    Then a host under its cap before one past it on headroom; a host whose remote chain
//!    refused a start lately (`start_refusals.rs`) after the rest; for a build, a `build: true`
//!    host before a `fallback` one.
//! 2. **Pack or spread**, by the work's class tag ([`Shape::of`]). Agent lanes pack: fill the
//!    fewest awake hosts up to [`PACK_TARGET`] (85% of the cap, the Erlang C knee), fullest
//!    first; past it, least full first. Builds spread: least loaded by load over cores.
//! 3. **Locality.** This machine first. (The checkout's host, the warm cache and the RTT from
//!    the launcher are not in a candidate's reading yet.)
//! 4. **Cost.** The registry's `placement_preference` tier, then rent per hour (an owned
//!    machine is 0).
//!
//! Ties go to the registry's `rank`, then more room, then fewer live agents, then candidate
//! order, so a decision does not depend on the order its sample came in.
//!
//! When no sampled host fits, each class is sampled again ([`RESAMPLES`] rounds), and only then
//! is every host weighed (`scanned`), so a fleet with one host left that fits still finds it:
//! sampling never turns a fit into an over-cap placement.

use std::collections::HashMap;
use std::sync::Mutex;

use serde_json::{Value, json};

use super::{Build, Candidate, CapState, Lanes, Weighed, Work, canonical, weigh};

/// Hosts sampled from each class per decision.
pub(crate) const D: usize = 2;
/// Rounds of sampling again before every host is weighed.
pub(crate) const RESAMPLES: usize = 2;
/// The admission target agent lanes pack to: 85% of the cap (RFD 0220, Erlang C).
pub(crate) const PACK_TARGET: f64 = 0.85;

/// How a kind of work spreads over hosts (its class tag).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Shape {
    /// Fill the fewest awake hosts to the target: idle rented machines bill.
    Pack,
    /// Least loaded first: CPU-heavy work.
    Spread,
}

impl Shape {
    pub(crate) fn of(work: Work) -> Self {
        match work {
            Work::Agent => Self::Pack,
            Work::Build => Self::Spread,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Pack => "pack",
            Self::Spread => "spread",
        }
    }
}

/// One candidate as the cell knows it: its index in the candidates, its lanes (`None`: not a
/// lane host), its tier and its rent.
#[derive(Clone, Debug)]
pub(super) struct Member {
    pub(crate) at: usize,
    pub(super) lanes: Option<Lanes>,
    pub(crate) tier: Option<(usize, String)>,
    pub(crate) rent: Option<f64>,
}

/// The candidates grouped into equivalence classes, built once per candidate set in one pass.
#[derive(Clone, Debug, Default)]
pub(crate) struct Cell {
    pub(super) members: Vec<Member>,
    /// Each class: its key and the indexes into `members` of its hosts.
    pub(crate) classes: Vec<(String, Vec<usize>)>,
    /// Each candidate's index in `members` by its canonical name.
    pub(crate) by_name: HashMap<String, usize>,
}

/// The registry's machines by every name they answer to: name → (registry key, entry).
pub(crate) fn machine_index(registry: Option<&Value>) -> HashMap<String, (&str, &Value)> {
    let mut by = HashMap::new();
    let Some(machines) = registry.and_then(|r| r.get("machines")).and_then(Value::as_object) else {
        return by;
    };
    for (key, m) in machines {
        for n in super::machine_names(key, m) {
            by.entry(n).or_insert((key.as_str(), m));
        }
    }
    by
}

/// The class key of registry machine `key` (`m`) with `lanes`: provider, machine type, lane cap,
/// build role and roles.
fn class_key(key: &str, m: Option<&Value>, lanes: Option<&Lanes>) -> String {
    let Some(m) = m else { return "unlisted".to_owned() };
    let provider = super::provider(key, m).unwrap_or("owned");
    let kind = m
        .pointer("/gcp/machine_type")
        .or_else(|| m.pointer("/lanes/machine_type"))
        .and_then(Value::as_str)
        .unwrap_or("-");
    let mut roles: Vec<&str> = m
        .get("roles")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    roles.sort_unstable();
    let cap = lanes.and_then(|l| l.max_lanes).map_or("-".to_owned(), |c| format!("{c}"));
    let build = match lanes.map(|l| l.build) {
        None => "none",
        Some(Build::Yes) => "build",
        Some(Build::Fallback) => "fallback",
        Some(Build::No) => "nobuild",
    };
    format!("{provider}/{kind}/{cap}/{build}/{}", roles.join("+"))
}

impl Cell {
    /// `candidates` in classes, with each one's lanes (`lane_hosts`), tier and rent.
    pub(crate) fn build(candidates: &[Candidate], registry: Option<&Value>) -> Self {
        let index = machine_index(registry);
        let lane_hosts = super::lane_hosts(registry);
        let lanes_by: Option<HashMap<&str, &Value>> = lane_hosts.as_ref().map(|hosts| {
            hosts.iter().flat_map(|(names, l)| names.iter().map(move |n| (n.as_str(), l))).collect()
        });
        let order = super::tier_order(registry);
        let mut cell = Cell::default();
        let mut by_key: HashMap<String, usize> = HashMap::new();
        for (at, c) in candidates.iter().enumerate() {
            let name = canonical(&c.name);
            let machine = index.get(&name).copied();
            let lanes = match &lanes_by {
                None => Some(Lanes::default()),
                Some(by) => {
                    by.get(name.as_str()).filter(|l| l.is_object()).map(|l| Lanes::from_registry(l))
                }
            };
            let tier = machine.and_then(|(k, m)| super::tier_in(order.as_deref(), k, m));
            let rent = super::cost::rent_of(registry, machine);
            let key = class_key(machine.map_or("", |m| m.0), machine.map(|m| m.1), lanes.as_ref());
            let class = *by_key.entry(key.clone()).or_insert_with(|| {
                cell.classes.push((key, Vec::new()));
                cell.classes.len() - 1
            });
            if let Some((_, hosts)) = cell.classes.get_mut(class) {
                hosts.push(cell.members.len());
            }
            cell.by_name.entry(name).or_insert(cell.members.len());
            cell.members.push(Member { at, lanes, tier, rent });
        }
        cell
    }
}

/// The router's decision: the pick (an index into the candidates), the hosts it weighed, and
/// whether it had to weigh every host (`scanned`).
#[derive(Clone, Debug)]
pub(crate) struct Routed {
    pub(crate) pick: Option<usize>,
    pub(crate) weighed: usize,
    pub(crate) classes: usize,
    pub(crate) scanned: bool,
    pub(crate) shape: Shape,
    pub(crate) why: String,
}

impl Routed {
    /// The `router` block of `place`'s verdict.
    pub(crate) fn to_json(&self, candidates: &[Candidate]) -> Value {
        json!({
            "pick": self.pick.and_then(|i| candidates.get(i)).map(|c| c.name.clone()),
            "d": D,
            "classes": self.classes,
            "weighed": self.weighed,
            "scanned": self.scanned,
            "shape": self.shape.as_str(),
            "why": self.why,
        })
    }
}

/// splitmix64: a sampler's random numbers, cheap and seedable for tests.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

/// A seed for one decision: the clock and a counter, so two decisions in one millisecond differ.
pub(crate) fn seed() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as u64);
    nanos ^ N.fetch_add(1, Ordering::Relaxed).wrapping_mul(0x9E37_79B9_7F4A_7C15)
}

/// The last host each kind of work went to (canonical name): sampled in every decision.
static LAST: Mutex<[Option<String>; 2]> = Mutex::new([None, None]);

fn slot(work: Work) -> usize {
    match work {
        Work::Agent => 0,
        Work::Build => 1,
    }
}

/// The last host `work` was routed to in this process.
pub(crate) fn last(work: Work) -> Option<String> {
    LAST.lock().ok().and_then(|l| l.get(slot(work)).cloned().flatten())
}

/// Records `name` as the last host `work` was routed to.
pub(crate) fn remember(work: Work, name: &str) {
    if let Ok(mut l) = LAST.lock() {
        if let Some(s) = l.get_mut(slot(work)) {
            *s = Some(canonical(name));
        }
    }
}

/// One sampled host, weighed, with its score.
struct Scored {
    at: usize,
    key: (u8, u8, u8, u8, i64, u8, usize, i64, i64, i64, u64, usize),
    why: String,
}

/// `w` fits `work` (score term 1): a reading, not refused, under its cap or past it on headroom,
/// room for one.
fn fits(w: &Weighed, work: Work) -> bool {
    w.refused.is_none()
        && !w.unknown
        && matches!(w.cap, CapState::Under | CapState::NoCap | CapState::Headroom)
        && w.room.is_some_and(|r| r >= 1.0)
        && !(work == Work::Build && w.lanes.build == Build::No)
}

/// Fixed-point, so the score is a total order with no float ties.
fn fixed(x: f64) -> i64 {
    (x * 1e6).round() as i64
}

fn score(m: &Member, c: &Candidate, demoted: &[(String, String)], work: Work) -> Option<Scored> {
    let w = weigh(c, m.lanes.clone(), work);
    if !fits(&w, work) {
        return None;
    }
    let name = canonical(&c.name);
    let demoted = demoted.iter().any(|(n, _)| canonical(n) == name);
    let fallback = work == Work::Build && w.lanes.build == Build::Fallback;
    // Under the cap before past it on measured headroom, as `place`'s order has it.
    let cap = u8::from(w.cap == CapState::Headroom);
    let live = w.live.unwrap_or(0) as f64;
    let (band, fill) = match Shape::of(work) {
        Shape::Pack => match w.lanes.max_lanes.filter(|c| *c > 0.0) {
            // Under the target after this lane: fullest first. Past it: least full first.
            Some(cap) if (live + 1.0) / cap <= PACK_TARGET => (0, -fixed(live / cap)),
            Some(cap) => (1, fixed(live / cap)),
            None => (0, 0),
        },
        Shape::Spread => {
            let h = &c.health;
            let cores = super::reading(h, "/pressure/cores")
                .or_else(|| super::reading(h, "/cpus"))
                .filter(|c| *c > 0.0);
            let load = super::reading(h, "/load/0");
            (0, cores.zip(load).map_or(i64::MAX, |(c, l)| fixed(l / c)))
        }
    };
    let local = u8::from(!c.local);
    let tier = m.tier.as_ref().map_or(usize::MAX, |t| t.0);
    let rent = m.rent.map_or(i64::MAX, fixed);
    Some(Scored {
        at: m.at,
        // Ties, deterministic whatever order the sample came in: the registry's `rank`, more
        // room, fewer live agents, then the candidates' order.
        key: (
            cap,
            u8::from(demoted),
            u8::from(fallback),
            band,
            fill,
            local,
            tier,
            rent,
            fixed(w.lanes.rank),
            -w.room.map_or(0, fixed),
            w.live.unwrap_or(0),
            m.at,
        ),
        why: w.why,
    })
}

/// Routes `work` over `cell`: `D` hosts sampled from each class plus `last`, weighed and scored;
/// each class sampled again when none of its hosts fits, then every host weighed when still
/// none does. `seed` picks the samples.
pub(crate) fn route(
    cell: &Cell,
    candidates: &[Candidate],
    demoted: &[(String, String)],
    work: Work,
    last: Option<&str>,
    seed: u64,
) -> Routed {
    let mut rng = Rng(seed);
    let mut seen = vec![false; cell.members.len()];
    let mut weighed = 0;
    let mut best: Option<Scored> = None;
    let mut consider = |i: usize, seen: &mut Vec<bool>, best: &mut Option<Scored>| {
        match seen.get_mut(i) {
            Some(s) if !*s => *s = true,
            _ => return false,
        }
        weighed += 1;
        let Some(m) = cell.members.get(i) else { return false };
        let Some(c) = candidates.get(m.at) else { return false };
        let Some(s) = score(m, c, demoted, work) else { return false };
        if best.as_ref().is_none_or(|b| s.key < b.key) {
            *best = Some(s);
        }
        true
    };
    if let Some(&i) = last.and_then(|l| cell.by_name.get(&canonical(l))) {
        consider(i, &mut seen, &mut best);
    }
    let mut open: Vec<usize> = (0..cell.classes.len()).collect();
    for _round in 0..=RESAMPLES {
        open.retain(|&class| {
            let Some((_, hosts)) = cell.classes.get(class) else { return false };
            let unseen = |seen: &Vec<bool>| hosts.iter().any(|&i| seen.get(i) == Some(&false));
            let mut fit = false;
            // `D` hosts of the class not weighed yet, drawn without replacement (a few tries
            // each, so a mostly weighed class costs no more than its size).
            let mut drawn = 0;
            let mut tries = 0;
            while drawn < D && tries < 4 * D && unseen(&seen) {
                tries += 1;
                let Some(&i) = hosts.get(rng.below(hosts.len())) else { continue };
                if seen.get(i) != Some(&false) {
                    continue;
                }
                drawn += 1;
                fit |= consider(i, &mut seen, &mut best);
            }
            // A class with a fit, or with every host weighed, is done.
            !fit && unseen(&seen)
        });
        if open.is_empty() {
            break;
        }
    }
    let mut scanned = false;
    if best.is_none() {
        scanned = true;
        for i in 0..cell.members.len() {
            consider(i, &mut seen, &mut best);
        }
    }
    let shape = Shape::of(work);
    let why = match &best {
        Some(s) => format!(
            "{}: {} ({}, d={D} over {} classes, {weighed} weighed{})",
            candidates.get(s.at).map_or("?", |c| c.name.as_str()),
            s.why,
            shape.as_str(),
            cell.classes.len(),
            if scanned { ", every host weighed" } else { "" }
        ),
        None => "no host fits: every host weighed, none under its cap with room".to_owned(),
    };
    Routed { pick: best.map(|s| s.at), weighed, classes: cell.classes.len(), scanned, shape, why }
}

#[cfg(test)]
#[path = "router_score_tests.rs"]
mod tests;

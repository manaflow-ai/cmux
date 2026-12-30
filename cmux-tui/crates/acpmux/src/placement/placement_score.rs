use super::*;
use cmux_tui_util::sort::SliceSortErased as _;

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
    // Then a recent remote-chain refusal (`place_demoting`), then the tier, room, rank and load.
    let cap_rank = |w: &Weighed| match w.cap {
        CapState::Under | CapState::NoCap | CapState::Unknown => 0,
        CapState::Headroom => 1,
        CapState::NoCount => 2,
        CapState::Full => 3,
    };
    order.sort_by_erased(|a, b| {
        let room = |w: &Weighed| w.room.unwrap_or(-1.0);
        let best = |w: &Weighed| w.tier.as_ref().map_or(usize::MAX, |t| t.0);
        cap_rank(a)
            .cmp(&cap_rank(b))
            .then(a.demoted.is_some().cmp(&b.demoted.is_some()))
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
        })).collect::<Vec<_>>(),
    })
}

use super::*;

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
pub(super) fn machine_names(name: &str, m: &Value) -> Vec<String> {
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
    crate::clock_text::f64_to_u64_sat(floor * GB)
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
pub(super) fn provider<'a>(name: &str, m: &'a Value) -> Option<&'a str> {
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
pub(super) fn tier(registry: Option<&Value>, name: &str) -> Option<(usize, String)> {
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

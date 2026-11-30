//! The membership rules against a direct transliteration of the Swift in
//! `WindowManager+Membership.swift`, case by case and over seeded random facts.

use crate::window_membership::*;
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet, HashSet};

/// A small deterministic generator, so a failing seed replays.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        self.0 >> 33
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.next() % 100 < percent
    }
    fn pick<'a>(&mut self, items: &'a [String]) -> &'a String {
        &items[(self.next() as usize) % items.len()]
    }
    fn subset(&mut self, items: &[String], percent: u64) -> Vec<String> {
        items.iter().filter(|_| self.chance(percent)).cloned().collect()
    }
}

fn ids(prefix: &str, n: usize) -> Vec<String> {
    (0..n).map(|i| format!("{prefix}{i}")).collect()
}

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|x| x.to_string()).collect()
}

// MARK: Swift transliterations

/// `Set(machines.filter { !$0.contains { opened($0) && opensMachine($0) } }.joined().filter { !opened($0) })`
fn swift_unopened(
    machines: &[Vec<String>],
    opened: &HashSet<String>,
    agent_only: &HashSet<String>,
) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for m in machines {
        let mut any = false;
        for id in m {
            if opened.contains(id) && !agent_only.contains(id) {
                any = true;
            }
        }
        if any {
            continue;
        }
        for id in m {
            if !opened.contains(id) {
                out.insert(id.clone());
            }
        }
    }
    out
}

/// `reconcileMembership` from its first line to the ephemeral merge, statement by statement.
fn swift_place(f: &PlaceFacts) -> PlacePlan {
    let mut pending = f.pending.clone();
    let mut background: BTreeSet<String> = f.background.iter().cloned().collect();
    let mut quiet: BTreeSet<String> = f.quiet.iter().cloned().collect();
    let mut placements = pending.clone();
    let owned: HashSet<String> = f.owned.iter().cloned().collect();
    let open: HashSet<String> = f.open_windows.iter().cloned().collect();
    for id in &f.live {
        if !owned.contains(id) && !placements.contains_key(id) {
            let homes = f.incognito_homes.get(id).cloned().unwrap_or_default();
            if let Some(home) = homes.into_iter().find(|w| open.contains(w)) {
                placements.insert(id.clone(), home);
            }
        }
    }
    background = background.into_iter().filter(|b| pending.contains_key(b)).collect();
    let mut opened = HashSet::new();
    for m in &f.cloud {
        for id in m {
            if owned.contains(id) || (placements.contains_key(id) && !background.contains(id)) {
                opened.insert(id.clone());
            }
        }
    }
    let agent_only: HashSet<String> = f.agent_only.iter().cloned().collect();
    let unopened = swift_unopened(&f.cloud, &opened, &agent_only);
    for id in &unopened {
        if background.remove(id) {
            pending.remove(id);
            placements.remove(id);
            quiet.remove(id);
        }
    }
    PlacePlan { placements, unopened, pending, background, quiet }
}

/// `reconcileMembership` from its `held` set to its quiet cleanup.
fn swift_hold(f: &HoldFacts) -> HoldPlan {
    let owned: HashSet<String> = f.owned.iter().cloned().collect();
    let live: HashSet<String> = f.live.iter().cloned().collect();
    let mut held: BTreeSet<String> = BTreeSet::new();
    for id in f.first_tab_held.iter().chain(&f.unopened).chain(&f.fronted) {
        held.insert(id.clone());
    }
    if f.ephemeral_pending {
        for id in &f.live {
            if !owned.contains(id) && f.placements.get(id).is_none() && f.local.contains(id) {
                held.insert(id.clone());
            }
        }
    }
    for (id, window) in &f.placements {
        if live.contains(id) && f.awaiting_restore.contains(window) {
            held.insert(id.clone());
        }
    }
    let mut pending = f.pending.clone();
    let mut background: BTreeSet<String> = f.background.iter().cloned().collect();
    for id in f.pending.keys() {
        if live.contains(id) && !held.contains(id) {
            pending.remove(id);
            background.remove(id);
        }
    }
    let mut quiet: BTreeSet<String> = f.quiet.iter().cloned().collect();
    let mut preferred: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for id in &f.live {
        if !owned.contains(id) && !held.contains(id) {
            if let Some(window) = f.placements.get(id) {
                if !quiet.contains(id) {
                    preferred.entry(window.clone()).or_default().push(id.clone());
                }
            }
        }
    }
    for id in f.quiet.iter() {
        if live.contains(id) && !held.contains(id) {
            quiet.remove(id);
        }
    }
    HoldPlan { held, preferred, pending, background, quiet }
}

/// `isDead` as the Swift reads, with its lookups as facts.
fn swift_is_dead(f: &DeadFacts) -> bool {
    if f.claimed || f.known {
        return false;
    }
    if let Some(seen) = &f.seen {
        if seen.has_daemon {
            return seen.daemon_loaded;
        }
        if !seen.cloud {
            return f.cloud_settled;
        }
        return seen.machine_left;
    }
    f.local_loaded && f.cloud_settled
}

// MARK: Random facts

fn random_place(rng: &mut Rng) -> PlaceFacts {
    let workspaces = ids("w", 1 + (rng.next() % 9) as usize);
    let windows = ids("win", 1 + (rng.next() % 4) as usize);
    let live = rng.subset(&workspaces, 80);
    let owned = rng.subset(&live, 40);
    let open_windows = rng.subset(&windows, 60);
    let mut pending = BTreeMap::new();
    for id in rng.subset(&workspaces, 30) {
        pending.insert(id, rng.pick(&windows).clone());
    }
    let background = rng.subset(&workspaces, 30);
    let quiet = rng.subset(&workspaces, 25);
    let mut incognito_homes = BTreeMap::new();
    for id in rng.subset(&live, 30) {
        incognito_homes.insert(id, rng.subset(&windows, 50));
    }
    let mut cloud = Vec::new();
    let mut rest: Vec<String> = live.clone();
    while !rest.is_empty() && rng.chance(70) {
        let n = 1 + (rng.next() as usize) % rest.len();
        cloud.push(rest.drain(..n).collect());
    }
    let agent_only = rng.subset(&workspaces, 20);
    PlaceFacts {
        live,
        owned,
        open_windows,
        pending,
        background,
        quiet,
        incognito_homes,
        cloud,
        agent_only,
    }
}

fn random_hold(rng: &mut Rng) -> HoldFacts {
    let workspaces = ids("w", 1 + (rng.next() % 9) as usize);
    let windows = ids("win", 1 + (rng.next() % 4) as usize);
    let live = rng.subset(&workspaces, 80);
    let mut placements = BTreeMap::new();
    for id in rng.subset(&workspaces, 50) {
        placements.insert(id, rng.pick(&windows).clone());
    }
    let mut pending = BTreeMap::new();
    for id in rng.subset(&workspaces, 30) {
        pending.insert(id, rng.pick(&windows).clone());
    }
    HoldFacts {
        owned: rng.subset(&live, 30),
        unopened: rng.subset(&workspaces, 15),
        background: rng.subset(&pending.keys().cloned().collect::<Vec<_>>(), 40),
        quiet: rng.subset(&workspaces, 25),
        first_tab_held: rng.subset(&workspaces, 15),
        fronted: rng.subset(&workspaces, 10),
        ephemeral_pending: rng.chance(40),
        local: rng.subset(&live, 60),
        awaiting_restore: rng.subset(&windows, 25),
        live,
        placements,
        pending,
    }
}

// MARK: Parity walks

#[test]
fn place_matches_the_swift_for_random_facts() {
    let mut rng = Rng(0x5eed_0001);
    for _ in 0..20_000 {
        let facts = random_place(&mut rng);
        assert_eq!(place(&facts), swift_place(&facts), "{facts:?}");
    }
}

#[test]
fn hold_matches_the_swift_for_random_facts() {
    let mut rng = Rng(0x5eed_0002);
    for _ in 0..20_000 {
        let facts = random_hold(&mut rng);
        assert_eq!(hold(&facts), swift_hold(&facts), "{facts:?}");
    }
}

#[test]
fn unopened_matches_the_swift_for_random_machines() {
    let mut rng = Rng(0x5eed_0003);
    for _ in 0..20_000 {
        let workspaces = ids("w", 1 + (rng.next() % 8) as usize);
        let mut machines = Vec::new();
        for _ in 0..(rng.next() % 4) {
            machines.push(rng.subset(&workspaces, 50));
        }
        let opened: HashSet<String> = rng.subset(&workspaces, 40).into_iter().collect();
        let agent: HashSet<String> = rng.subset(&workspaces, 30).into_iter().collect();
        let ours = unopened_cloud(&machines, |id| opened.contains(id), |id| !agent.contains(id));
        assert_eq!(ours, swift_unopened(&machines, &opened, &agent));
    }
}

#[test]
fn is_dead_matches_the_swift_for_every_fact() {
    for bits in 0u32..1 << 10 {
        let b = |i: u32| bits & (1 << i) != 0;
        let seen = b(9).then(|| SeenMachine {
            has_daemon: b(4),
            daemon_loaded: b(5),
            cloud: b(6),
            machine_left: b(7),
        });
        let facts =
            DeadFacts { claimed: b(0), known: b(1), seen, local_loaded: b(2), cloud_settled: b(3) };
        assert_eq!(is_dead(&facts), swift_is_dead(&facts), "{bits:#b}");
    }
}

// MARK: Cases

#[test]
fn a_cloud_machine_nobody_opened_holds_its_workspaces() {
    let machines = vec![s(&["a", "b"]), s(&["c", "d"])];
    let opened: HashSet<&str> = ["c"].into();
    let got = unopened_cloud(&machines, |id| opened.contains(id), |_| true);
    assert_eq!(got, s(&["a", "b"]).into_iter().collect());
}

#[test]
fn an_agent_chat_alone_does_not_open_its_machine() {
    // cmux#45947: a Cloud chat's own workspace joins, its machine's others stay held.
    let machines = vec![s(&["chat", "other"])];
    let got = unopened_cloud(&machines, |id| id == "chat", |id| id != "chat");
    assert_eq!(got, s(&["other"]).into_iter().collect());
}

#[test]
fn an_incognito_tab_goes_back_to_its_open_window() {
    let facts = PlaceFacts {
        live: s(&["new"]),
        open_windows: s(&["incog-2"]),
        incognito_homes: [("new".to_string(), s(&["incog-1", "incog-2"]))].into(),
        ..Default::default()
    };
    assert_eq!(place(&facts).placements.get("new").map(String::as_str), Some("incog-2"));
}

#[test]
fn a_claim_wins_over_an_incognito_home() {
    let facts = PlaceFacts {
        live: s(&["new"]),
        open_windows: s(&["incog", "claimed"]),
        pending: [("new".to_string(), "claimed".to_string())].into(),
        incognito_homes: [("new".to_string(), s(&["incog"]))].into(),
        ..Default::default()
    };
    assert_eq!(place(&facts).placements.get("new").map(String::as_str), Some("claimed"));
}

#[test]
fn a_background_claim_never_places_an_unopened_machines_workspace() {
    // #28609: a background create's claim does not open its machine.
    let facts = PlaceFacts {
        live: s(&["vm-a"]),
        pending: [("vm-a".to_string(), "win".to_string())].into(),
        background: s(&["vm-a"]),
        quiet: s(&["vm-a"]),
        cloud: vec![s(&["vm-a"])],
        ..Default::default()
    };
    let plan = place(&facts);
    assert!(plan.unopened.contains("vm-a"));
    assert!(plan.pending.is_empty() && plan.placements.is_empty());
    assert!(plan.background.is_empty() && plan.quiet.is_empty());
}

#[test]
fn a_foreground_claim_opens_its_machine() {
    let facts = PlaceFacts {
        live: s(&["vm-a", "vm-b"]),
        pending: [("vm-a".to_string(), "win".to_string())].into(),
        cloud: vec![s(&["vm-a", "vm-b"])],
        ..Default::default()
    };
    let plan = place(&facts);
    assert!(plan.unopened.is_empty());
    assert_eq!(plan.placements.get("vm-a").map(String::as_str), Some("win"));
}

#[test]
fn a_landed_claim_is_selected_and_cleared() {
    let facts = HoldFacts {
        live: s(&["a", "b"]),
        placements: [("a".to_string(), "w1".to_string()), ("b".to_string(), "w1".to_string())]
            .into(),
        pending: [("a".to_string(), "w1".to_string())].into(),
        background: s(&["a"]),
        ..Default::default()
    };
    let plan = hold(&facts);
    assert_eq!(plan.preferred.get("w1"), Some(&s(&["a", "b"])));
    assert!(plan.pending.is_empty() && plan.background.is_empty());
}

#[test]
fn a_quiet_claim_lands_without_a_selection() {
    let facts = HoldFacts {
        live: s(&["a"]),
        placements: [("a".to_string(), "w1".to_string())].into(),
        pending: [("a".to_string(), "w1".to_string())].into(),
        quiet: s(&["a"]),
        ..Default::default()
    };
    let plan = hold(&facts);
    assert!(plan.preferred.is_empty());
    assert!(plan.quiet.is_empty(), "the quiet mark goes once the workspace landed");
}

#[test]
fn an_unflagged_local_workspace_waits_while_an_ephemeral_one_is_made() {
    let facts = HoldFacts {
        live: s(&["local", "remote"]),
        local: s(&["local"]),
        ephemeral_pending: true,
        ..Default::default()
    };
    assert_eq!(hold(&facts).held, s(&["local"]).into_iter().collect());
}

#[test]
fn a_claim_for_a_window_awaiting_the_restore_waits() {
    let facts = HoldFacts {
        live: s(&["a"]),
        placements: [("a".to_string(), "launch".to_string())].into(),
        pending: [("a".to_string(), "launch".to_string())].into(),
        awaiting_restore: s(&["launch"]),
        ..Default::default()
    };
    let plan = hold(&facts);
    assert!(plan.held.contains("a"));
    assert_eq!(plan.pending.len(), 1, "a held claim stays pending");
    assert!(plan.preferred.is_empty());
}

#[test]
fn a_cloud_workspace_survives_a_disconnected_cloud() {
    // P-AUSTIN B7b: no daemon this run is not gone unless the machine left the account.
    let seen =
        SeenMachine { has_daemon: false, daemon_loaded: false, cloud: true, machine_left: false };
    let facts = DeadFacts {
        seen: Some(seen),
        local_loaded: true,
        cloud_settled: true,
        ..Default::default()
    };
    assert!(!is_dead(&facts));
}

#[test]
fn the_key_goes_to_a_receiver_first() {
    let facts = HandOffFacts {
        orders_windows_in: true,
        receivers: s(&["gone", "r"]),
        controlled: s(&["r", "x"]),
        recency: vec![RecentWindow { id: "x".into(), controlled: true, visible: true }],
        ..Default::default()
    };
    assert_eq!(hand_off_key(&facts).as_deref(), Some("r"));
}

#[test]
fn without_a_receiver_the_key_goes_to_the_most_recent_visible_window() {
    let facts = HandOffFacts {
        orders_windows_in: true,
        recency: vec![
            RecentWindow { id: "hidden".into(), controlled: true, visible: false },
            RecentWindow { id: "bare".into(), controlled: false, visible: true },
            RecentWindow { id: "y".into(), controlled: true, visible: true },
        ],
        ..Default::default()
    };
    assert_eq!(hand_off_key(&facts).as_deref(), Some("y"));
    assert_eq!(hand_off_key(&HandOffFacts { no_activate: true, ..facts }), None);
}

#[test]
fn sync_keeps_the_launch_window_and_closes_the_rest() {
    let facts = SyncFacts {
        windows: vec![
            ("open".into(), true),
            ("closed".into(), false),
            ("new".into(), true),
            ("later".into(), true),
        ],
        controllers: vec![
            ControllerFacts { id: "open".into(), key: false },
            ControllerFacts { id: "closed".into(), key: true },
            ControllerFacts { id: "removed".into(), key: false },
            ControllerFacts { id: "launch".into(), key: false },
        ],
        deferred: s(&["later"]),
        states: s(&["open", "closed", "removed", "launch"]),
        launch_window: Some("launch".into()),
    };
    let plan = sync_plan(&facts);
    assert_eq!(plan.make, s(&["new"]));
    assert_eq!(plan.close, s(&["closed", "removed"]));
    assert!(plan.closed_key);
    assert_eq!(plan.drop_states, s(&["removed"]));
}

#[test]
fn a_room_change_wants_the_rooms_last_workspace() {
    let facts = RepairFacts {
        preferred: s(&["moved"]),
        shown: Some("left".into()),
        visible: s(&["moved", "kept"]),
        profile_changed: true,
        remembered: Some("kept".into()),
    };
    let wanted = repair_wanted(&facts);
    assert_eq!(wanted.wanted, s(&["moved", "kept"]));
    assert!(wanted.gone);
    assert!(!keeps_page(&wanted, Some("kept")));
    assert!(keeps_page(&wanted, Some("other")));
    assert!(keeps_page(&wanted, None));
    let same_room = repair_wanted(&RepairFacts { profile_changed: false, ..facts });
    assert_eq!(same_room.wanted, s(&["moved"]));
}

#[test]
fn profile_tags_read_like_the_swift() {
    let facts = ProfileTagFacts {
        loaded: true,
        pins: vec![
            PinTag { session: "s1".into(), workspace: "w1".into(), profile: "p1".into() },
            PinTag { session: "s2".into(), workspace: "w2".into(), profile: "p2".into() },
        ],
        follows: [("room-b".to_string(), s(&["z", "a"])), ("room-a".to_string(), s(&["m"]))].into(),
        profiles: s(&["default", "work"]),
    };
    assert_eq!(profile_tags(&facts), "true|s1/w1=p1,s2/w2=p2|room-a>m,room-b>a+z|default,work");
    assert_eq!(profile_tags(&ProfileTagFacts::default()), "false|||");
}

// MARK: JSON

#[test]
fn every_op_answers_over_json() {
    assert!(OPS.iter().all(|op| handles(op)));
    assert!(!handles("registry_apply"));
    let unopened = respond(
        "membership_unopened_cloud",
        json!({ "machines": [["a", "b"]], "opened": [], "agentOnly": [] }).to_string().as_bytes(),
    );
    assert_eq!(unopened, Some(json!({ "unopened": ["a", "b"] })));
    let place = respond(
        "membership_place",
        json!({ "live": ["a"], "pending": { "a": "w" } }).to_string().as_bytes(),
    )
    .unwrap();
    assert_eq!(place["placements"], json!({ "a": "w" }));
    let hold = respond(
        "membership_hold",
        json!({ "live": ["a"], "placements": { "a": "w" }, "pending": { "a": "w" } })
            .to_string()
            .as_bytes(),
    )
    .unwrap();
    assert_eq!(hold["preferred"], json!({ "w": ["a"] }));
    assert_eq!(respond("membership_is_dead", b"{}"), Some(json!({ "dead": false })));
    assert_eq!(respond("membership_hand_off_key", b"{}"), Some(json!({ "window": null })));
    let sync =
        respond("membership_sync_plan", json!({ "windows": [["a", true]] }).to_string().as_bytes())
            .unwrap();
    assert_eq!(sync["make"], json!(["a"]));
    let wanted = respond("membership_repair_wanted", b"{}").unwrap();
    assert_eq!(wanted, json!({ "wanted": [], "gone": false }));
    assert_eq!(respond("membership_profile_tags", b"{}"), Some(json!({ "tags": "false|||" })));
    assert_eq!(respond("membership_place", b"not json"), None);
    assert_eq!(respond("membership_nope", b"{}"), None);
}

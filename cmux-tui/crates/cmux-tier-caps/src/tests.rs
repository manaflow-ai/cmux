use super::*;

const G: u64 = GIB;

fn agent(user: &str, id: &str, ram_gb: u64, state: State) -> Machine {
    Machine {
        id: id.into(),
        user: user.into(),
        kind: Kind::Agent,
        state,
        ram_mb: ram_gb * G,
        disk_mb: 16 * G,
        burst: false,
        seq: 0,
    }
}

fn req(user: &str, id: &str, tier: Tier, kind: Kind, ram_gb: u64) -> Request {
    Request { id: id.into(), user: user.into(), tier, kind, ram_mb: ram_gb * G, disk_mb: 16 * G }
}

fn big_pool() -> Pool {
    Pool::new(4096 * G)
}

#[test]
fn flag_is_off_by_default() {
    assert!(!enabled_in(&json!({})));
    assert!(!enabled_in(&json!({"autocloud": {"localShare": 50}})));
    assert!(enabled_in(&json!({"autocloud": {"tierCaps": true}})));
    assert!(enabled_in(&json!({"autocloud.tierCaps": true})));
    assert!(!enabled_in(&json!({"autocloud": {"tierCaps": "yes"}})));
}

#[test]
fn plan_ids_map_to_tiers() {
    assert_eq!(Tier::of_plan_id("go"), Tier::Plus);
    assert_eq!(Tier::of_plan_id("Team"), Tier::Pro);
    assert_eq!(Tier::of_plan_id("founders"), Tier::Pro);
    assert_eq!(Tier::of_plan_id("max"), Tier::Max);
    assert_eq!(Tier::of_plan_id("mystery"), Tier::Free);
}

#[test]
fn table_matches_the_rfd() {
    assert_eq!(
        caps(Tier::Plus),
        Caps { active_ram_mb: 128 * G, burst_ram_mb: 32 * G, machines: 10, disk_mb: 200 * G }
    );
    assert_eq!(
        (caps(Tier::Pro).active_ram_mb, caps(Tier::Pro).machines, caps(Tier::Pro).disk_mb),
        (512 * G, 40, 500 * G)
    );
    assert_eq!(
        (caps(Tier::Max).active_ram_mb, caps(Tier::Max).machines, caps(Tier::Max).disk_mb),
        (1024 * G, 100, 2048 * G)
    );
    for w in TABLE.windows(2) {
        let (a, b) = (w[0].1, w[1].1);
        assert!(
            a.active_ram_mb < b.active_ram_mb && a.machines < b.machines && a.disk_mb < b.disk_mb
        );
    }
}

#[test]
fn paused_to_disk_counts_zero_and_paused_in_memory_counts() {
    let ms = vec![
        agent("a", "1", 8, State::Running),
        agent("a", "2", 8, State::PausedInMemory),
        agent("a", "3", 8, State::PausedToDisk),
        agent("a", "4", 8, State::Stopped),
        agent("a", "5", 8, State::Provisioning),
    ];
    let u = usage("a", &ms);
    assert_eq!(u.active_ram_mb, 24 * G);
    assert_eq!(u.active_agents, 3);
    assert_eq!(u.disk_mb, 5 * 16 * G, "disk counts every saved machine");
    // Pro: 512 GB. 24 active + 16 fits; the paused-to-disk ones do not block it.
    assert_eq!(
        decide(&req("a", "6", Tier::Pro, Kind::Agent, 16), &ms, big_pool()),
        Decision::Admit
    );
}

#[test]
fn over_the_cap_queues_with_a_reason_not_a_failure() {
    let ms: Vec<Machine> = (0..8).map(|i| agent("a", &i.to_string(), 16, State::Running)).collect();
    // Plus: 128 GB, all used; 64 more is past the 32 GB burst.
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 64), &ms, big_pool());
    match d {
        Decision::Queue { axis: Axis::Ram, reason } => {
            assert!(reason.contains("128 GB"), "{reason}");
            assert!(reason.contains("pro plan allows more"), "{reason}");
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn burst_is_allowed_only_with_pool_slack() {
    let ms: Vec<Machine> = (0..7).map(|i| agent("a", &i.to_string(), 16, State::Running)).collect();
    let r = req("a", "x", Tier::Plus, Kind::Agent, 32); // 144 GB: 16 over the 128 GB cap
    assert_eq!(decide(&r, &ms, big_pool()), Decision::Burst { over_mb: 16 * G });
    // A 160 GB pool fits it, but would be 90% used after it (past 70%): queue.
    assert!(matches!(decide(&r, &ms, Pool::new(160 * G)), Decision::Queue { axis: Axis::Ram, .. }));
    // Past the 32 GB burst allowance even with slack: queue.
    let r2 = req("a", "y", Tier::Plus, Kind::Agent, 64);
    assert!(matches!(decide(&r2, &ms, big_pool()), Decision::Queue { axis: Axis::Ram, .. }));
}

#[test]
fn machine_cap_queues() {
    let ms: Vec<Machine> = (0..10).map(|i| agent("a", &i.to_string(), 2, State::Running)).collect();
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 2), &ms, big_pool());
    assert!(matches!(d, Decision::Queue { axis: Axis::Machines, .. }), "{d:?}");
    // A paused-to-disk machine frees a machine slot.
    let mut ms = ms;
    ms[0].state = State::PausedToDisk;
    assert_eq!(
        decide(&req("a", "x", Tier::Plus, Kind::Agent, 2), &ms, big_pool()),
        Decision::Admit
    );
}

#[test]
fn disk_cap_queues_and_counts_paused_machines() {
    let ms: Vec<Machine> =
        (0..12).map(|i| agent("a", &i.to_string(), 2, State::PausedToDisk)).collect();
    // Plus: 200 GB of disk; 12 x 16 = 192 kept, one more 16 GB is past it.
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 2), &ms, big_pool());
    assert!(matches!(d, Decision::Queue { axis: Axis::Disk, .. }), "{d:?}");
}

#[test]
fn a_machine_bigger_than_the_plan_is_refused_naming_the_upgrade() {
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 256), &[], big_pool());
    match d {
        Decision::Refuse { reason } => assert!(reason.contains("pro"), "{reason}"),
        other => panic!("{other:?}"),
    }
    assert!(matches!(
        decide(&req("a", "x", Tier::Free, Kind::Agent, 4), &[], big_pool()),
        Decision::Refuse { .. }
    ));
}

#[test]
fn the_interactive_share_is_held_back_from_agents_even_when_paused() {
    let mut me = agent("a", "me", 64, State::PausedToDisk);
    me.kind = Kind::Interactive;
    let mut ms: Vec<Machine> =
        (0..4).map(|i| agent("a", &i.to_string(), 16, State::Running)).collect();
    ms.push(me);
    // Plus: 128 GB; 64 kept for the person, 64 used by agents; 48 more is past cap and burst.
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 48), &ms, big_pool());
    assert!(matches!(d, Decision::Queue { axis: Axis::Ram, .. }), "{d:?}");
    // And the interactive VM itself resumes even with agents at the cap.
    let r = req("a", "me", Tier::Plus, Kind::Interactive, 64);
    assert_eq!(decide(&r, &ms, big_pool()), Decision::Admit);
}

#[test]
fn interactive_reclaims_a_fan_out_in_a_full_pool() {
    let pool = Pool::new(64 * G);
    let mut ms: Vec<Machine> = (0..8)
        .map(|i| {
            let mut m = agent("hog", &format!("h{i}"), 8, State::Running);
            m.seq = i;
            m
        })
        .collect();
    ms[2].burst = true;
    let d = decide(&req("b", "b-me", Tier::Plus, Kind::Interactive, 8), &ms, pool);
    // The burst machine goes first; nothing of b's is touched.
    assert_eq!(d, Decision::Reclaim { pause: vec!["h2".into()] });
    let d = decide(&req("b", "b-me", Tier::Plus, Kind::Interactive, 16), &ms, pool);
    // Then the hog's newest.
    assert_eq!(d, Decision::Reclaim { pause: vec!["h2".into(), "h7".into()] });
}

#[test]
fn runaway_fan_out_of_50_cannot_starve_another_user() {
    // The $20 plan: 50 starts, 10 machines at once; the rest queue and user b still starts.
    let pool = Pool::new(4096 * G);
    let mut machines = Vec::new();
    let mut q = Queue::default();
    for i in 0..50 {
        q.push(req("hog", &format!("h{i}"), Tier::Plus, Kind::Agent, 8));
    }
    q.push(req("b", "b1", Tier::Plus, Kind::Agent, 4));
    q.push(req("b", "b2", Tier::Plus, Kind::Agent, 4));
    q.push(req("b", "b-me", Tier::Plus, Kind::Interactive, 8));
    let admitted = q.drain(&mut machines, pool);
    let ids: Vec<&str> = admitted.iter().map(|(r, _)| r.id.as_str()).collect();
    assert_eq!(ids[0], "b-me", "the person's machine is served first");
    let pos_b2 = ids.iter().position(|i| *i == "b2").unwrap();
    assert!(pos_b2 <= 4, "b2 at {pos_b2}: {ids:?}");
    assert_eq!(usage("hog", &machines).active_agents, 10);
    assert_eq!(q.queued_for("hog"), 40, "the rest wait, nothing fails");
    assert_eq!(q.queued_for("b"), 0);
    // Five of the hog's finish and are deleted (a stopped one keeps its disk, which counts).
    let done: Vec<String> =
        machines.iter().filter(|m| m.user == "hog").take(5).map(|m| m.id.clone()).collect();
    machines.retain(|m| !done.contains(&m.id));
    assert_eq!(q.drain(&mut machines, pool).len(), 5);
    assert_eq!(q.queued_for("hog"), 35);
}

#[test]
fn runaway_fan_out_on_max_is_held_to_cap_plus_burst() {
    // Max: 1 TB + 256 GB burst over 32 GB machines = 40 machines, in a pool b also uses.
    let pool = Pool::new(2000 * G);
    let mut machines = Vec::new();
    let mut q = Queue::default();
    for i in 0..50 {
        q.push(req("hog", &format!("h{i}"), Tier::Max, Kind::Agent, 32));
    }
    q.push(req("b", "b1", Tier::Plus, Kind::Agent, 4));
    q.push(req("b", "b-me", Tier::Plus, Kind::Interactive, 8));
    let ids: Vec<String> = q.drain(&mut machines, pool).into_iter().map(|(r, _)| r.id).collect();
    assert_eq!(ids[0], "b-me");
    assert!(ids.iter().any(|i| i == "b1"), "{ids:?}");
    let hog = usage("hog", &machines);
    assert!(hog.agent_ram_mb <= (1024 + 256) * G, "{}", hog.agent_ram_mb / G);
    assert_eq!(hog.active_agents, 40);
    assert_eq!(q.queued_for("hog"), 10);
    assert!(pool_used(&machines) <= pool.capacity_ram_mb);
}

#[test]
fn a_third_user_arriving_after_the_fan_out_still_starts() {
    let pool = Pool::new(200 * G);
    let mut machines = Vec::new();
    let mut q = Queue::default();
    for i in 0..50 {
        q.push(req("hog", &format!("h{i}"), Tier::Max, Kind::Agent, 8));
    }
    q.drain(&mut machines, pool);
    // The hog holds what the pool lets it; a newcomer's start then fits or reclaims, never
    // waits behind the hog's 30-odd queued ones.
    q.push(req("c", "c-me", Tier::Pro, Kind::Interactive, 8));
    let out = q.drain(&mut machines, pool);
    assert!(out.iter().any(|(r, d)| r.id == "c-me" && d.admitted()), "{out:?}");
}

#[test]
fn decision_wire_carries_the_reason() {
    let d = Decision::Queue { axis: Axis::Ram, reason: "why".into() };
    assert_eq!(d.to_json(), json!({"admit": "queue", "axis": "ram", "reason": "why"}));
    assert_eq!(Decision::Admit.to_json(), json!({"admit": "now"}));
}

#[test]
fn usage_view_shows_active_against_cap() {
    let mut me = agent("a", "me", 8, State::Running);
    me.kind = Kind::Interactive;
    let ms = vec![me, agent("a", "1", 4, State::Running), agent("a", "2", 4, State::PausedToDisk)];
    let mut q = Queue::default();
    q.push(req("a", "3", Tier::Pro, Kind::Agent, 4));
    let v = usage_view("a", Tier::Pro, &ms, &q);
    assert_eq!(v["activeRamMb"], 12 * G);
    assert_eq!(v["capRamMb"], 512 * G);
    assert_eq!(v["activeAgentMachines"], 1);
    assert_eq!(v["diskMb"], 48 * G);
    assert_eq!(v["queued"], 1);
}

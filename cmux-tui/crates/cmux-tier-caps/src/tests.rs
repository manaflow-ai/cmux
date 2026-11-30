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
fn table_matches_the_decided_starting_points() {
    assert_eq!(caps(Tier::Plus).active_ram_mb, 16 * G);
    assert_eq!(caps(Tier::Pro).active_ram_mb, 48 * G);
    assert_eq!(caps(Tier::Max).active_ram_mb, 128 * G);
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
    // Pro: 48 GB. 24 active + 16 fits; the paused-to-disk ones do not block it.
    assert_eq!(
        decide(&req("a", "6", Tier::Pro, Kind::Agent, 16), &ms, big_pool()),
        Decision::Admit
    );
}

#[test]
fn over_the_cap_queues_with_a_reason_not_a_failure() {
    let ms = vec![agent("a", "1", 16, State::Running)];
    let d = decide(&req("a", "2", Tier::Plus, Kind::Agent, 8), &ms, Pool::new(64 * G));
    // 24 GB > 16 GB cap; burst is 4 GB, so 8 over is past it.
    match d {
        Decision::Queue { axis: Axis::Ram, reason } => {
            assert!(reason.contains("16 GB"), "{reason}");
            assert!(reason.contains("pro plan allows more"), "{reason}");
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn burst_is_allowed_only_with_pool_slack() {
    let ms = vec![agent("a", "1", 12, State::Running)];
    let r = req("a", "2", Tier::Plus, Kind::Agent, 8); // 20 GB: 4 over the 16 GB cap
    assert_eq!(decide(&r, &ms, big_pool()), Decision::Burst { over_mb: 4 * G });
    // A 24 GB pool would have 4 GB left after this start, under its 20% (4.8 GB) reserve: queue.
    let tight = Pool::new(24 * G);
    assert!(matches!(decide(&r, &ms, tight), Decision::Queue { axis: Axis::Ram, .. }));
    // Past the burst allowance even with slack: queue.
    let r2 = req("a", "3", Tier::Plus, Kind::Agent, 12);
    let ms2 = vec![agent("a", "1", 12, State::Running)];
    assert!(matches!(decide(&r2, &ms2, big_pool()), Decision::Queue { axis: Axis::Ram, .. }));
}

#[test]
fn machine_cap_queues() {
    let ms: Vec<Machine> = (0..4).map(|i| agent("a", &i.to_string(), 2, State::Running)).collect();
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
    let mut ms: Vec<Machine> =
        (0..8).map(|i| agent("a", &i.to_string(), 2, State::PausedToDisk)).collect();
    for m in &mut ms {
        m.disk_mb = 16 * G;
    }
    // Plus: 128 GB of disk; 8 x 16 = 128 already.
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 2), &ms, big_pool());
    assert!(matches!(d, Decision::Queue { axis: Axis::Disk, .. }), "{d:?}");
}

#[test]
fn a_machine_bigger_than_the_plan_is_refused_naming_the_upgrade() {
    let d = decide(&req("a", "x", Tier::Plus, Kind::Agent, 32), &[], big_pool());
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
    let mut me = agent("a", "me", 8, State::PausedToDisk);
    me.kind = Kind::Interactive;
    let ms = vec![me, agent("a", "1", 8, State::Running)];
    // Plus: 16 GB; 8 for the person, 8 used by agents; another 8 is past the cap and past burst.
    let d = decide(&req("a", "2", Tier::Plus, Kind::Agent, 8), &ms, big_pool());
    assert!(matches!(d, Decision::Queue { axis: Axis::Ram, .. }), "{d:?}");
    // And the interactive VM itself resumes even with agents at the cap.
    let r = req("a", "me", Tier::Plus, Kind::Interactive, 8);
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
    // A pool that would hold the hog's whole fan-out only if nobody else used it.
    let pool = Pool::new(400 * G);
    let mut machines = Vec::new();
    let mut q = Queue::default();
    for i in 0..50 {
        q.push(req("hog", &format!("h{i}"), Tier::Max, Kind::Agent, 8));
    }
    q.push(req("b", "b1", Tier::Plus, Kind::Agent, 4));
    q.push(req("b", "b2", Tier::Plus, Kind::Agent, 4));
    q.push(req("b", "b-me", Tier::Plus, Kind::Interactive, 8));
    let admitted = q.drain(&mut machines, pool);

    let ids: Vec<&str> = admitted.iter().map(|(r, _)| r.id.as_str()).collect();
    assert_eq!(ids[0], "b-me", "the person's machine is served first");
    assert!(ids.contains(&"b1") && ids.contains(&"b2"), "{ids:?}");
    // b's second start is served in round 2, not behind 50 of the hog's.
    let pos_b2 = ids.iter().position(|i| *i == "b2").unwrap();
    assert!(pos_b2 <= 4, "b2 at {pos_b2}: {ids:?}");

    // The hog: Max is 128 GB + 32 GB burst over 8 GB machines = 20 at most, and 32 machines.
    let hog = usage("hog", &machines);
    assert!(hog.agent_ram_mb <= (128 + 32) * G, "{}", hog.agent_ram_mb / G);
    assert_eq!(hog.active_agents, 20);
    assert_eq!(q.queued_for("hog"), 30, "the rest wait, nothing fails");
    assert_eq!(q.queued_for("b"), 0);
    assert!(pool_used(&machines) <= pool.capacity_ram_mb);

    // As the hog's machines finish, the queue drains in order.
    for m in machines.iter_mut().filter(|m| m.user == "hog").take(5) {
        m.state = State::Stopped;
    }
    let more = q.drain(&mut machines, pool);
    assert_eq!(more.len(), 5);
    assert_eq!(q.queued_for("hog"), 25);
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
    assert_eq!(v["capRamMb"], 48 * G);
    assert_eq!(v["activeAgentMachines"], 1);
    assert_eq!(v["diskMb"], 48 * G);
    assert_eq!(v["queued"], 1);
}

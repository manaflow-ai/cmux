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

#[test]
fn plan_id_whitespace_case_and_lengths_match_reference() {
    let cases = [
        "",
        " ",
        "go",
        "GO",
        "  Go\t",
        "g0",
        "pro",
        "Pro",
        "PRO ",
        "max",
        "Max",
        "mAx",
        "team",
        "TEAM",
        "founders",
        "Founders",
        "FOUNDERS",
        "founder",
        "founders!",
        "free",
        "plus",
        "go\u{00a0}",
        "p\u{00f6}o",
    ];
    for id in cases {
        let expected = match id.trim().to_ascii_lowercase().as_str() {
            "go" => Tier::Plus,
            "pro" | "team" | "founders" => Tier::Pro,
            "max" => Tier::Max,
            _ => Tier::Free,
        };
        assert_eq!(Tier::of_plan_id(id), expected, "id={id:?}");
    }
}

#[test]
fn gb_display_matches_f64_reference_including_fractional_and_large_values() {
    let samples = [
        0u64,
        1,
        512,
        1023,
        1024,
        1536,
        2048,
        3584,
        128 * GIB,
        512 * GIB,
        1024 * GIB,
        2048 * GIB,
        u64::MAX,
    ];
    for mb in samples {
        let g = mb as f64 / GIB as f64;
        let expected = if g.fract() == 0.0 { format!("{g:.0} GB") } else { format!("{g:.1} GB") };
        assert_eq!(Gb(mb).to_string(), expected, "mb={mb}");
    }
}

#[test]
fn enabled_in_handles_nested_flat_and_non_object_shapes() {
    assert!(!enabled_in(&json!(null)));
    assert!(!enabled_in(&json!([])));
    assert!(!enabled_in(&json!({"autocloud": [true]})));
    assert!(enabled_in(&json!({"autocloud": [true], "autocloud.tierCaps": true})));
    assert!(!enabled_in(&json!({"autocloud": {"tierCaps": false}, "autocloud.tierCaps": true})));
}

#[test]
fn reclaim_preserves_stable_tie_break_and_returns_none_when_short() {
    // Same burst=false, same user RAM, same seq=5: original slice order must be preserved.
    let mut m1 = agent("u1", "first", 8, State::Running);
    let mut m2 = agent("u1", "second", 8, State::Running);
    let mut m3 = agent("u2", "other", 16, State::Running);
    m1.seq = 5;
    m2.seq = 5;
    m3.seq = 1;
    let ms = vec![m1, m2, m3];
    // u1 and u2 both hold 16 GB agent RAM; u1's seq=5 beats u2's seq=1, and "first" beats "second".
    assert_eq!(reclaim(8 * G, &ms), Some(vec!["first".into()]));
    // Asking for more than total active agent RAM (32 GB) returns None without sorting.
    assert_eq!(reclaim(40 * G, &ms), None);
}

#[test]
fn drain_differential_parity_against_naive_reference() {
    fn ref_drain(
        items: &mut VecDeque<Request>,
        machines: &mut Vec<Machine>,
        pool: Pool,
    ) -> Vec<(Request, Decision)> {
        let mut next_seq = machines.iter().map(|m| m.seq.saturating_add(1)).max().unwrap_or(0);
        let mut out = Vec::new();
        let mut apply = |req: &Request, d: &Decision, ms: &mut Vec<Machine>| {
            if !d.admitted() {
                return;
            }
            if let Decision::Reclaim { pause } = d {
                for m in ms.iter_mut().filter(|m| pause.contains(&m.id)) {
                    m.state = State::PausedToDisk;
                    m.burst = false;
                }
            }
            ms.push(Machine {
                id: req.id.clone(),
                user: req.user.clone(),
                kind: req.kind,
                state: State::Provisioning,
                ram_mb: req.ram_mb,
                disk_mb: req.disk_mb,
                burst: matches!(d, Decision::Burst { .. }),
                seq: next_seq,
            });
            next_seq = next_seq.saturating_add(1);
        };
        let mut i = 0;
        while let Some(head) = items.get(i) {
            if head.kind == Kind::Interactive {
                let d = decide(head, machines, pool);
                if d.admitted() || matches!(d, Decision::Refuse { .. }) {
                    if let Some(req) = items.remove(i) {
                        apply(&req, &d, machines);
                        out.push((req, d));
                    }
                    continue;
                }
            }
            i += 1;
        }
        loop {
            let mut progressed = false;
            let mut seen: Vec<String> = Vec::new();
            let mut i = 0;
            while let Some(head) = items.get(i) {
                if seen.contains(&head.user) {
                    i += 1;
                    continue;
                }
                seen.push(head.user.clone());
                let d = decide(head, machines, pool);
                if d.admitted() || matches!(d, Decision::Refuse { .. }) {
                    if let Some(req) = items.remove(i) {
                        apply(&req, &d, machines);
                        out.push((req, d));
                    }
                    progressed = true;
                } else {
                    i += 1;
                }
            }
            if !progressed {
                return out;
            }
        }
    }

    // Exercise mixed tiers, interactive reclaim, un-admittable interactive, refusals, bursts,
    // and interleaved multi-user arrival order across several pool sizes.
    for pool_gb in [64u64, 160, 512, 2048] {
        let pool = Pool::new(pool_gb * G);
        let mut ms_opt = Vec::new();
        for u in 0..5 {
            for j in 0..4 {
                let mut m = agent(
                    &format!("u{u}"),
                    &format!("init-{u}-{j}"),
                    8,
                    if j == 3 { State::PausedToDisk } else { State::Running },
                );
                m.burst = j == 1;
                m.seq = (u * 4 + j) as u64;
                ms_opt.push(m);
            }
        }
        let mut ms_ref = ms_opt.clone();

        let requests = vec![
            req("u0", "r0", Tier::Free, Kind::Agent, 4),
            req("u1", "r1", Tier::Plus, Kind::Agent, 256),
            req("u2", "r2", Tier::Plus, Kind::Agent, 16),
            req("u1", "r3", Tier::Plus, Kind::Agent, 16),
            req("u2", "r4", Tier::Plus, Kind::Agent, 16),
            req("u3", "r5", Tier::Pro, Kind::Interactive, 32),
            req("u4", "r6", Tier::Max, Kind::Interactive, 128),
            req("u1", "r7", Tier::Plus, Kind::Agent, 8),
            req("u3", "r8", Tier::Pro, Kind::Agent, 32),
            req("u2", "r9", Tier::Plus, Kind::Agent, 8),
            req("u0", "r10", Tier::Pro, Kind::Agent, 16),
            req("u1", "r11", Tier::Plus, Kind::Agent, 8),
        ];

        let mut q_opt = Queue::default();
        let mut q_ref = VecDeque::new();
        for r in requests {
            q_opt.push(r.clone());
            q_ref.push_back(r);
        }

        let out_opt = q_opt.drain(&mut ms_opt, pool);
        let out_ref = ref_drain(&mut q_ref, &mut ms_ref, pool);
        assert_eq!(out_opt, out_ref, "pool_gb={pool_gb}");
        assert_eq!(ms_opt, ms_ref, "pool_gb={pool_gb}");
        assert_eq!(q_opt.items, q_ref, "pool_gb={pool_gb}");
    }
}

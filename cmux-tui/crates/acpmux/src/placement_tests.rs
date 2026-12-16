use super::*;

/// A registry shaped like fleet-registry.json; the names are made up.
fn registry() -> Value {
    json!({"machines": {
        "big": {"aliases": ["big-box"], "lanes": {"rank": 1, "build": true, "free_gb_floor": 20,
            "reserved_gb": 8, "per_lane_gb": 4, "disk_per_lane_gb": 5, "max_lanes": 12}},
        "small": {"lanes": {"rank": 1, "build": true, "free_gb_floor": 20, "reserved_gb": 4,
            "per_lane_gb": 3, "disk_per_lane_gb": 5, "max_lanes": 12}},
        "light": {"lanes": {"rank": 2, "build": "fallback", "free_gb_floor": 20,
            "reserved_gb": 6, "per_lane_gb": 3, "disk_per_lane_gb": 15, "max_lanes": 3}},
        "laptop": {"lanes": {"rank": 4, "build": false, "free_gb_floor": 20, "reserved_gb": 12,
            "per_lane_gb": 2, "disk_per_lane_gb": 3, "max_lanes": 3}},
        "desk": {"lanes": {"rank": 5, "build": false, "free_gb_floor": 20, "reserved_gb": 16,
            "per_lane_gb": 3, "disk_per_lane_gb": 5, "max_lanes": 4, "max_swap_used_fraction": 0.5}},
        "ci-mini": {"roles": ["ci-runner"]}
    }})
}

/// A health reading: GB of RAM free, cores, 1-minute load, GB of disk free, live agents.
fn health(ram_gb: f64, cores: u64, load: f64, disk_gb: f64, live: u64) -> Value {
    json!({
        "cpus": cores, "load": [load, load, load],
        "ram": {"freeBytes": (ram_gb * GB) as u64, "totalBytes": (ram_gb * 4.0 * GB) as u64},
        "swap": {"usedBytes": 0, "totalBytes": (8.0 * GB) as u64},
        "disk": {"freeBytes": (disk_gb * GB) as u64}, "liveSessions": live,
        "pressure": {"ok": true, "over": [], "cores": cores}
    })
}

fn c(name: &str, health: Value) -> Candidate {
    Candidate {
        name: name.into(),
        local: false,
        health,
        health_at: None,
        via_hub: false,
        unreachable: None,
    }
}

fn host<'a>(v: &'a Value, name: &str) -> &'a Value {
    v["hosts"].as_array().unwrap().iter().find(|h| h["name"] == name).unwrap()
}

#[test]
fn a_big_busy_machine_beats_a_small_idle_one() {
    // big: 60 GB free, 32 cores with 12 busy, 9 agents running. small: idle, but 16 GB and 8
    // cores. Room is counted from each machine's own size, never from its session count.
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["max_lanes"] = json!(40);
    let v = place(
        &[c("small", health(16.0, 8, 0.2, 200.0, 0)), c("big", health(60.0, 32, 12.0, 400.0, 9))],
        Some(&reg),
        Work::Agent,
    );
    // big: RAM (60 - 8) / 4 = 13, CPU 20, disk 76, lanes 31 → 13. small: RAM 4.
    assert_eq!(v["pick"], "big", "{v:#}");
    assert_eq!(host(&v, "big")["room"], 13.0, "{v:#}");
    assert_eq!(host(&v, "big")["live"], 9, "{v:#}");
    let why = v["why"].as_str().unwrap();
    assert!(why.starts_with("big: 60 GB RAM free, 12.0/32 cores busy, 400 GB disk free"), "{why}");
    assert!(why.ends_with("room for 13"), "{why}");
}

#[test]
fn builds_go_to_build_hosts_and_a_fallback_host_only_when_none_has_room() {
    let roomy = || health(40.0, 16, 1.0, 300.0, 0);
    let cands = [c("laptop", roomy()), c("desk", roomy()), c("light", roomy()), c("big", roomy())];
    let v = place(&cands, Some(&registry()), Work::Build);
    assert_eq!(v["pick"], "big", "{v:#}");
    assert_eq!(v["work"], "build");
    assert!(host(&v, "laptop")["refused"].as_str().unwrap().contains("no builds here"), "{v:#}");
    assert!(host(&v, "light")["refused"].as_str().unwrap().contains("only when no build"), "{v:#}");

    // The build host is full: the fallback host takes it; the no-build hosts never do.
    let full = health(9.0, 16, 1.0, 300.0, 0);
    let cands = [c("laptop", roomy()), c("light", roomy()), c("big", full)];
    let v = place(&cands, Some(&registry()), Work::Build);
    assert_eq!(v["pick"], "light", "{v:#}");

    // An agent lane may go to a no-build host.
    let v = place(&[c("laptop", roomy())], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "laptop", "{v:#}");
}

#[test]
fn an_over_budget_verdict_passes_a_host_over_but_never_refuses_the_work() {
    let mut busy = health(30.0, 15, 1.0, 300.0, 0);
    busy["pressure"] = json!({"ok": false, "over": ["cpu"], "cores": 15});
    let mut over = health(30.0, 15, 1.0, 300.0, 0);
    over["pressure"] = json!({"ok": false, "over": ["memory pressure warn"], "cores": 15});
    let v = place(&[c("desk", busy), c("small", over)], Some(&registry()), Work::Agent);
    assert!(["desk", "small"].contains(&v["pick"].as_str().unwrap_or_default()), "{v:#}");
    assert_eq!(v["overloaded"], true, "{v:#}");
    assert!(host(&v, "desk")["refused"].as_str().unwrap().contains("cpu"), "{v:#}");
    assert!(host(&v, "small")["refused"].as_str().unwrap().contains("memory pressure"), "{v:#}");
    assert!(v["why"].as_str().unwrap().contains("load and lane caps only warn"), "{v:#}");

    // A host whose entry sets no swap limit is never refused for a full swap.
    let mut full = health(30.0, 15, 1.0, 300.0, 0);
    full["swap"] = json!({"usedBytes": (8.0 * GB) as u64, "totalBytes": (8.0 * GB) as u64});
    let v = place(&[c("big", full)], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "big", "{v:#}");
}

#[test]
fn swap_left_full_after_load_drops_never_refuses_a_host_with_free_ram_and_no_pressure() {
    // A Mac with 17 GB RAM free, 6.4/15 cores busy, memory pressure ok and room for 8 was
    // refused "swap 12/13 GB used, at or over 50%": macOS keeps swap it paged out under an
    // earlier load, so swap used is no reading of pressure now. Admission reads the pressure
    // verdict and free RAM; swap used is information only.
    let mut idle = health(30.0, 15, 1.0, 300.0, 0);
    idle["swap"] = json!({"usedBytes": (12.0 * GB) as u64, "totalBytes": (13.0 * GB) as u64});
    let v = place(&[c("desk", idle)], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "desk", "{v:#}");
    assert_eq!(v["overloaded"], false, "{v:#}");
    assert_eq!(host(&v, "desk")["ok"], true, "{v:#}");
    assert!(host(&v, "desk")["refused"].is_null(), "{v:#}");
    assert!(host(&v, "desk")["room"].as_f64().unwrap() >= 1.0, "{v:#}");

    // The same full swap under memory pressure is still refused, by the pressure verdict.
    let mut pressed = health(30.0, 15, 1.0, 300.0, 0);
    pressed["swap"] = json!({"usedBytes": (12.0 * GB) as u64, "totalBytes": (13.0 * GB) as u64});
    pressed["pressure"] = json!({"ok": false, "over": ["memory pressure warn"], "cores": 15});
    let v = place(&[c("desk", pressed)], Some(&registry()), Work::Agent);
    assert!(host(&v, "desk")["refused"].as_str().unwrap().contains("memory pressure"), "{v:#}");
}

#[test]
fn a_host_at_its_lane_cap_or_out_of_ram_has_no_room_yet_the_work_still_goes_somewhere() {
    let full =
        [c("light", health(40.0, 12, 1.0, 300.0, 3)), c("laptop", health(12.5, 8, 1.0, 300.0, 0))];
    let v = place(&full, Some(&registry()), Work::Agent);
    assert_eq!(host(&v, "light")["refused"], "no room: lanes is the limit", "{v:#}");
    assert_eq!(host(&v, "laptop")["refused"], "no room: RAM is the limit", "{v:#}");
    // Both have no room: the one under its lane cap (laptop, 0/3) goes ahead of the one at it
    // (light, 3/3), whatever the registry's rank, and the verdict says it is past the room.
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("laptop"), &json!(true)), "{v:#}");
    let placed = placed(&v).unwrap();
    assert!(placed.starts_with("placed on laptop: ") && placed.contains("only warn"), "{placed}");
    // A host with room is still picked first, and that is no overload.
    let v = place(
        &[full[0].clone(), c("small", health(16.0, 8, 0.2, 200.0, 0))],
        Some(&registry()),
        Work::Agent,
    );
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("small"), &json!(false)), "{v:#}");
    // A role still refuses: a full no-build host never takes a build, even with nothing else.
    let v = place(&[full[1].clone()], Some(&registry()), Work::Build);
    assert_eq!(v["pick"], Value::Null, "{v:#}");
    assert!(v["why"].as_str().unwrap().starts_with("no host has room"), "{v:#}");
}

/// 2026-11-20: a lane host ran 38 sessions against a cap of 6 and ran out of memory. With no
/// host left with room, the fallback took the best-ranked one, however far past its cap: room
/// is clamped at 0, so a host 32 over tied with one at its cap. The one least far past its
/// limits takes the work now, and it is still taken, never refused.
#[test]
fn with_no_room_anywhere_the_host_least_far_past_its_limits_takes_the_work() {
    let lanes = |rank| {
        json!({"rank": rank, "build": false, "free_gb_floor": 20, "reserved_gb": 7,
            "per_lane_gb": 8, "disk_per_lane_gb": 20, "max_lanes": 6})
    };
    let reg = json!({"machines": {"crowded": {"lanes": lanes(1)}, "at-cap": {"lanes": lanes(2)}}});
    // crowded: 38/6 lanes and 2 GB free, under its 7 GB floor; at-cap: 6/6 and 20 GB free.
    let hosts = [
        c("crowded", health(2.0, 16, 30.0, 200.0, 38)),
        c("at-cap", health(20.0, 16, 4.0, 200.0, 6)),
    ];
    let v = place(&hosts, Some(&reg), Work::Agent);
    assert_eq!(host(&v, "crowded")["refused"], "no room: lanes is the limit", "{v:#}");
    assert_eq!(host(&v, "at-cap")["refused"], "no room: lanes is the limit", "{v:#}");
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("at-cap"), &json!(true)), "{v:#}");
    // In either order, and alone the crowded host still takes it: caps only warn.
    let v = place(&[hosts[1].clone(), hosts[0].clone()], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "at-cap", "{v:#}");
    let v = place(&hosts[..1], Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("crowded"), &json!(true)), "{v:#}");
    // RAM under its floor counts too: at the same lane count, more RAM short loses.
    let short_ram = [
        c("crowded", health(1.0, 16, 4.0, 200.0, 6)),
        c("at-cap", health(20.0, 16, 4.0, 200.0, 6)),
    ];
    let v = place(&short_ram, Some(&reg), Work::Agent);
    assert_eq!(host(&v, "crowded")["refused"], "no room: RAM is the limit", "{v:#}");
    assert_eq!(v["pick"], "at-cap", "{v:#}");
}

#[test]
fn an_old_peer_is_never_refused_for_its_build_and_ranks_after_one_with_a_reading() {
    let old = json!({"unsupported": true});
    let v = place(
        &[c("big", old.clone()), c("small", health(16.0, 8, 0.2, 200.0, 0))],
        Some(&registry()),
        Work::Agent,
    );
    assert_eq!(v["pick"], "small", "{v:#}");
    assert_eq!(host(&v, "big")["ok"], true, "{v:#}");
    assert!(host(&v, "big")["why"].as_str().unwrap().contains("unknown"), "{v:#}");
    // Alone, it is the pick; so is a peer with no reading yet.
    let v = place(&[c("big", old)], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "big", "{v:#}");
    let v = place(&[c("big", Value::Null)], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "big", "{v:#}");
}

#[test]
fn hosts_are_matched_by_name_or_alias_and_a_host_without_lanes_is_refused() {
    let roomy = || health(40.0, 16, 1.0, 300.0, 0);
    let v = place(
        &[c("Big-Box.local", roomy()), c("ci-mini", roomy()), c("stranger", roomy())],
        Some(&registry()),
        Work::Agent,
    );
    assert_eq!(v["pick"], "Big-Box.local", "{v:#}");
    for name in ["ci-mini", "stranger"] {
        assert!(host(&v, name)["refused"].as_str().unwrap().contains("not a lane host"), "{v:#}");
    }
}

#[test]
fn without_a_registry_every_candidate_is_sized_by_the_defaults() {
    let v = place(
        &[c("a", health(8.0, 4, 3.5, 100.0, 0)), c("b", health(30.0, 16, 2.0, 100.0, 5))],
        None,
        Work::Build,
    );
    assert_eq!(v["pick"], "b", "{v:#}");
}

#[test]
fn ties_go_to_the_registry_rank_then_fewer_live_agents() {
    let same = |live| health(20.0, 32, 0.0, 400.0, live);
    let mut reg = registry();
    reg["machines"]["small"]["lanes"]["reserved_gb"] = json!(8);
    reg["machines"]["small"]["lanes"]["per_lane_gb"] = json!(4);
    reg["machines"]["light"]["lanes"] = reg["machines"]["big"]["lanes"].clone();
    reg["machines"]["light"]["lanes"]["rank"] = json!(0);
    let v = place(&[c("big", same(0)), c("light", same(0))], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "light", "rank breaks a tie: {v:#}");
    let v = place(&[c("big", same(2)), c("small", same(1))], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "fewer live agents break a tie: {v:#}");
}

#[test]
fn an_unknown_build_host_never_turns_away_a_fallback_host_with_room() {
    let v = place(
        &[c("big", Value::Null), c("light", health(40.0, 12, 1.0, 300.0, 0))],
        Some(&registry()),
        Work::Build,
    );
    assert_eq!(v["pick"], "light", "{v:#}");
    assert_eq!(host(&v, "big")["ok"], true, "{v:#}");
}

#[test]
fn bad_readings_and_bad_registry_values_are_unknown_not_room() {
    // A negative load adds no CPU room; a NaN-free JSON can still carry negatives.
    let mut neg = health(60.0, 32, 0.0, 400.0, 0);
    neg["load"] = json!([-50.0, 0.0, 0.0]);
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["max_lanes"] = json!(-1);
    reg["machines"]["big"]["lanes"]["max_swap_used_fraction"] = json!(7);
    let mut full = neg.clone();
    full["swap"] = json!({"usedBytes": (8.0 * GB) as u64, "totalBytes": (8.0 * GB) as u64});
    let v = place(&[c("big", full)], Some(&reg), Work::Agent);
    // Swap 100% full is information only, whatever the fraction: free RAM decides.
    assert!(host(&v, "big")["refused"].is_null(), "{v:#}");
    let v = place(&[c("big", neg)], Some(&reg), Work::Agent);
    // No CPU term (load unknown) and no lane cap (max_lanes invalid): RAM (60 - 8) / 4 = 13.
    assert_eq!(host(&v, "big")["room"], 13.0, "{v:#}");
    assert!(!host(&v, "big")["why"].as_str().unwrap().contains("cores busy"), "{v:#}");
}

#[test]
fn the_registry_is_matched_by_canonical_name_everywhere() {
    let reg = registry();
    let hosts = lane_hosts(Some(&reg)).unwrap();
    assert_eq!(canonical("Big-Box.local"), "big-box");
    assert!(registry_lanes(&hosts, "LAPTOP.local").is_some_and(|l| l["build"] == false));
    assert!(registry_lanes(&hosts, "ci-mini").is_some_and(|l| l.is_null()));
    assert!(registry_lanes(&hosts, "stranger").is_none());
}

#[test]
fn a_reading_without_live_agents_leaves_the_lane_cap_out_never_counts_zero() {
    let mut h = health(40.0, 16, 1.0, 300.0, 0);
    h.as_object_mut().unwrap().remove("liveSessions");
    // light's cap is 3: with live unknown its room comes from RAM ((40 - 6) / 3 = 11), not 3 - 0.
    let v = place(&[c("light", h)], Some(&registry()), Work::Agent);
    assert_eq!(host(&v, "light")["room"], 11.0, "{v:#}");
    assert_eq!(host(&v, "light")["live"], Value::Null, "{v:#}");
}

/// A machine whose registry entry carries a `hold` takes no new work, even when every other host
/// is out of room; a hold whose `until` passed holds nothing, and one whose `until` cannot be
/// read still holds.
#[test]
fn a_held_host_is_never_a_placement_candidate() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    for held in [
        json!(true),
        json!("lawrence is using it"),
        json!({"owner": "lawrencecchen", "reason": "a teammate's", "until": "2999-01-01T00:00:00Z"}),
        json!({"until": "not a time"}),
    ] {
        let mut reg = registry();
        reg["machines"]["big"]["hold"] = held.clone();
        let v = place(&both, Some(&reg), Work::Agent);
        // small has no room (RAM 5 - 4 under one lane), so it takes the work anyway.
        assert_eq!(v["pick"], "small", "{held}: {v}");
        assert_eq!(v["overloaded"], true, "{held}: {v}");
        let big = host(&v, "big");
        assert_eq!(big["ok"], false);
        assert!(big["refused"].as_str().unwrap().starts_with("held"), "{big}");
        // Alone, the held host is still refused: a hold is not load.
        let v = place(&both[..1], Some(&reg), Work::Build);
        assert_eq!(v["pick"], Value::Null, "{held}: {v}");
    }
    let mut reg = registry();
    reg["machines"]["big"]["hold"] = json!({"owner": "lawrencecchen", "reason": "a teammate's", "until": "2999-01-01T00:00:00Z"});
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(
        host(&v, "big")["refused"],
        "held for lawrencecchen until 2999-01-01T00:00:00Z: a teammate's"
    );
    // Lapsed, or `hold: false`: big is a candidate again.
    for lapsed in [json!({"until": "2001-01-01T00:00:00Z"}), json!(false), Value::Null] {
        reg["machines"]["big"]["hold"] = lapsed.clone();
        assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big", "{lapsed}");
    }
    // By alias too, and at a chosen time.
    reg["machines"]["big"]["hold"] = json!({"until": "2026-10-30T20:50:00Z"});
    let hosts = lane_hosts_at(Some(&reg), 0).unwrap();
    assert!(registry_lanes(&hosts, "big-box").unwrap()[HELD].is_string());
    let after = crate::clock_text::rfc3339_ms("2026-10-30T20:50:01Z").unwrap();
    let hosts = lane_hosts_at(Some(&reg), after).unwrap();
    assert!(registry_lanes(&hosts, "big-box").unwrap().get(HELD).is_none());
}

/// A lane host the registry drains (`lanes.accept_new` false, leo-workspace lane-place's drain
/// flag) takes no new work here either. 2026-11-17: gcp-agent-lane-5 was drained for a
/// black-start drill, lane-place stopped placing there, and about 20 lanes still landed on it
/// through `--machine auto`, because this pick read `hold` but never `accept_new`.
#[test]
fn a_drained_lane_host_is_never_a_placement_candidate() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["accept_new"] = json!(false);
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v}");
    let big = host(&v, "big");
    assert_eq!(big["ok"], false);
    assert_eq!(big["refused"], "draining (lanes.accept_new false)", "{big}");
    // Its why, when the registry gives one, is the refusal's.
    reg["machines"]["big"]["lanes"]["accept_new_why"] = json!("black-start drill");
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(host(&v, "big")["refused"], "draining: black-start drill");
    // accept_new true, or absent, keeps it a candidate.
    for open in [json!(true), Value::Null] {
        reg["machines"]["big"]["lanes"]["accept_new"] = open.clone();
        assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big", "{open}");
    }
}

/// A server (`agent_sessions` false) is never a placement candidate, whatever its lanes say (Leo,
/// 2026-12-04: "we can only do ssh and such, and we cant start and resume claude sessions there").
#[test]
fn a_server_with_agent_sessions_off_is_refused() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["accept_new"] = json!(true);
    reg["machines"]["big"]["agent_sessions"] = json!(false);
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v}");
    assert_eq!(host(&v, "big")["refused"], "no agent sessions (agent_sessions false)");
    reg["machines"]["big"]["agent_sessions_why"] = json!("ssh only");
    assert_eq!(
        host(&place(&both, Some(&reg), Work::Agent), "big")["refused"],
        "no agent sessions: ssh only"
    );
    for on in [json!(true), Value::Null] {
        reg["machines"]["big"]["agent_sessions"] = on.clone();
        assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big", "{on}");
    }
}

/// A CI runner (`runs` ci-runner, no agent role) is never a placement candidate unless its entry
/// says `agent_sessions` true, the same rule lane-place holds (leo-workspace agent_hosts.py
/// `placement_refusal`). Leo, 2026-12-12: "DONT ... HOST ... AGENT SESSIONS", "USE IT FOR ... CI".
#[test]
fn a_ci_runner_takes_no_agent_session() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["accept_new"] = json!(true);
    reg["machines"]["big"]["runs"] = json!(["ci-runner", "github-runner:glaeda-hq-fleet-route"]);
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v}");
    assert_eq!(host(&v, "big")["refused"], CI_RUNNER_WHY);
    assert_eq!(registry_held(Some(&reg), "big").as_deref(), Some(CI_RUNNER_WHY));
    // An agent role beside ci-runner, or agent_sessions true, keeps it a candidate.
    reg["machines"]["big"]["runs"] = json!(["ci-runner", "agent-host"]);
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
    reg["machines"]["big"]["runs"] = json!(["ci-runner"]);
    reg["machines"]["big"]["agent_sessions"] = json!(true);
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
    // agent_sessions false still gives its own reason first.
    reg["machines"]["big"]["agent_sessions"] = json!(false);
    assert_eq!(
        host(&place(&both, Some(&reg), Work::Agent), "big")["refused"],
        "no agent sessions (agent_sessions false)"
    );
}

/// A machine that is never a lane host (`lanes.lane_host` false: Leo's own box; Leo,
/// 2026-11-27: "then please don't rely on" it) is refused even while it accepts new lanes.
#[test]
fn a_machine_that_is_never_a_lane_host_is_refused() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    let mut reg = registry();
    reg["machines"]["big"]["lanes"]["accept_new"] = json!(true);
    reg["machines"]["big"]["lanes"]["lane_host"] = json!(false);
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v}");
    assert_eq!(host(&v, "big")["refused"], "never a lane host (lanes.lane_host false)");
    reg["machines"]["big"]["lanes"]["lane_host_why"] = json!("Leo's personal box");
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(host(&v, "big")["refused"], "never a lane host: Leo's personal box");
    reg["machines"]["big"]["lanes"]["lane_host"] = json!(true);
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
}

/// A machine a person works at: `interactive: true`, or the registry's role for one (`leo-mac`,
/// `attended`), by name or alias. Fleet hosts and unlisted machines are not.
#[test]
fn interactive_machines_come_from_the_registry() {
    let reg = json!({"machines": {
        "cosmic": {"aliases": ["mbp"], "roles": ["mac-build", "leo-mac"]},
        "air": {"roles": ["attended", "leo-mac"]},
        "desk": {"interactive": true},
        "lane": {"roles": ["session-host", "codex-lanes"], "lanes": {}},
        "quiet": {"interactive": false}}});
    for name in ["cosmic", "MBP.local", "air", "desk"] {
        assert!(interactive(Some(&reg), name), "{name}");
    }
    for name in ["lane", "quiet", "unlisted"] {
        assert!(!interactive(Some(&reg), name), "{name}");
    }
    assert!(!interactive(None, "cosmic"), "no registry: nothing is interactive");
}

/// What `dispatch --host auto` leaves out (design/agent-dispatch.md): a person's machine, an
/// interactive one or one with the `leo-apps` role, and a host whose lanes say `last_resort`,
/// by name or alias.
#[test]
fn personal_and_last_resort_machines_come_from_the_registry() {
    let reg = json!({"machines": {
        "cosmic": {"aliases": ["mbp"], "roles": ["leo-mac"]},
        "desk": {"interactive": true},
        "apps": {"aliases": ["red"], "roles": ["leo-apps"], "lanes": {}},
        "spare": {"aliases": ["sixteen"], "lanes": {"last_resort": true}},
        "maybe": {"lanes": {"last_resort": "yes"}},
        "lane": {"roles": ["session-host"], "lanes": {"last_resort": false}}}});
    for name in ["cosmic", "MBP.local", "desk", "apps", "red"] {
        assert!(personal(Some(&reg), name), "{name}");
    }
    for name in ["spare", "lane", "unlisted"] {
        assert!(!personal(Some(&reg), name), "{name}");
    }
    assert!(!interactive(Some(&reg), "apps"), "leo-apps alone is not a machine a person works at");
    for name in ["spare", "Sixteen.local"] {
        assert!(last_resort(Some(&reg), name), "{name}");
    }
    for name in ["maybe", "lane", "cosmic", "unlisted"] {
        assert!(!last_resort(Some(&reg), name), "{name}");
    }
    assert!(!personal(None, "cosmic") && !last_resort(None, "spare"));
}

/// A machine the registry marks `retired` takes no new work, never even as the overflow pick.
#[test]
fn a_retired_host_is_never_a_placement_candidate() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    for (retired, why) in [(json!(true), "retired"), (json!("2026-10-31"), "retired: 2026-10-31")] {
        let mut reg = registry();
        reg["machines"]["big"]["retired"] = retired;
        let v = place(&both, Some(&reg), Work::Agent);
        assert_eq!(v["pick"], "small", "{v}");
        assert_eq!(host(&v, "big")["refused"], why, "{v}");
        assert_eq!(held(Some(&reg), "big").as_deref(), Some(why));
    }
    let mut reg = registry();
    reg["machines"]["big"]["retired"] = json!(false);
    assert!(held(Some(&reg), "big").is_none());
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
}

/// A host a `reservations` entry names takes no new work while the entry is active (from `from`
/// to `until`), by name or alias; an entry whose times cannot be read still holds it.
#[test]
fn a_reserved_host_is_never_a_placement_candidate() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(5.0, 8, 7.9, 30.0, 0))];
    let at = |t: &str| crate::clock_text::rfc3339_ms(t).unwrap();
    let mut reg = registry();
    reg["reservations"] = json!([{"id": "lawrence-2026-10-29", "owner": "lawrencecchen",
        "hosts": ["big-box"], "from": "2026-10-29T20:50:00Z", "until": "2026-10-30T20:50:00Z"}]);
    let hosts = lane_hosts_at(Some(&reg), at("2026-10-30T00:00:00Z")).unwrap();
    assert_eq!(
        registry_lanes(&hosts, "big").unwrap()[HELD],
        "reserved for lawrencecchen until 2026-10-30T20:50:00Z (lawrence-2026-10-29)"
    );
    for t in ["2026-10-29T20:00:00Z", "2026-10-30T21:00:00Z"] {
        let hosts = lane_hosts_at(Some(&reg), at(t)).unwrap();
        assert!(registry_lanes(&hosts, "big").unwrap().get(HELD).is_none(), "{t}");
    }
    // Live now: refused, never the overflow pick.
    reg["reservations"][0]["until"] = json!("2999-01-01T00:00:00Z");
    let v = place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v}");
    assert!(host(&v, "big")["refused"].as_str().unwrap().starts_with("reserved for lawrencecchen"));
    assert!(held(Some(&reg), "BIG-BOX.local").is_some());
    assert!(held(Some(&reg), "small").is_none());
    reg["reservations"][0]["until"] = json!("someday");
    reg["reservations"][0]["from"] = json!("2001-01-01T00:00:00Z");
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "small");
    reg["reservations"][0]["until"] = json!("2001-01-02T00:00:00Z");
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
}

/// A hold or a reservations list the registry cannot be read for fails closed: the machine (for
/// reservations, every machine it might name) takes no new work.
#[test]
fn unreadable_holds_and_reservations_hold() {
    let both =
        [c("big", health(60.0, 32, 1.0, 400.0, 0)), c("small", health(30.0, 8, 1.0, 300.0, 0))];
    for bad in [json!(" "), json!(3), json!(["x"])] {
        let mut reg = registry();
        reg["machines"]["big"]["hold"] = bad.clone();
        let v = place(&both, Some(&reg), Work::Agent);
        assert_eq!(v["pick"], "small", "{bad}: {v}");
        assert!(host(&v, "big")["refused"].as_str().unwrap().contains("cannot be read"), "{bad}");
    }
    for bad in [
        json!({"hosts": ["big"]}),
        json!([{"id": "r", "hosts": "big"}]),
        json!([{"id": "r"}]),
        json!([{"id": "r", "hosts": ["small", 7]}]),
    ] {
        let mut reg = registry();
        reg["reservations"] = bad.clone();
        let v = place(&both, Some(&reg), Work::Agent);
        assert_eq!(v["pick"], Value::Null, "{bad}: {v}");
        assert!(held(Some(&reg), "big").unwrap().contains("cannot be read"), "{bad}");
    }
    let mut reg = registry();
    reg["reservations"] = Value::Null;
    assert_eq!(place(&both, Some(&reg), Work::Agent)["pick"], "big");
}

/// The disk floor `session move --host auto` holds a host to: its `lanes.free_gb_floor`, by
/// name or alias, else the default lane host's.
#[test]
fn disk_floor_comes_from_the_registry_lanes_entry() {
    let reg = json!({"machines": {
        "lane": {"aliases": ["l1"], "lanes": {"free_gb_floor": 40}},
        "bare": {"lanes": {}},
        "none": {}}});
    assert_eq!(disk_floor(Some(&reg), "lane"), 40_000_000_000);
    assert_eq!(disk_floor(Some(&reg), "L1.local"), 40_000_000_000);
    let default = disk_floor(None, "x");
    assert_eq!(default, 10_000_000_000);
    for name in ["bare", "none", "unlisted"] {
        assert_eq!(disk_floor(Some(&reg), name), default, "{name}");
    }
}

#[test]
fn disk_floor_is_lane_places_min_free_gb_first() {
    let reg = json!({"lane_place": {"min_free_gb": 20}, "machines": {
        "plain": {"lanes": {}},
        "own": {"lanes": {"min_free_gb": 30}},
        "legacy": {"lanes": {"free_gb_floor": 40}}}});
    assert_eq!(disk_floor(Some(&reg), "plain"), 20_000_000_000, "the fleet floor lane-place holds");
    assert_eq!(disk_floor(Some(&reg), "own"), 30_000_000_000, "a host's own min_free_gb wins");
    assert_eq!(
        disk_floor(Some(&reg), "legacy"),
        20_000_000_000,
        "the fleet floor beats a legacy key"
    );
}

/// A registry with a Freestyle lane VM, a GCP lane VM, an owned host and a placement_preference.
fn tiered() -> Value {
    let lanes = json!({"rank": 1, "build": false, "free_gb_floor": 20, "reserved_gb": 4,
        "per_lane_gb": 4, "disk_per_lane_gb": 5, "max_lanes": 8});
    json!({
        "lane_place": {"placement_preference": ["freestyle", "gcp", "owned"]},
        "machines": {
            "fs-vm": {"agent_vm": true, "cloud": {"pool": true}, "lanes": lanes},
            "gcp-vm": {"agent_vm": true, "gcp": {"zone": "z"}, "lanes": lanes},
            "gcp-lane-2": {"agent_vm": true, "lanes": lanes},
            "owned": {"lanes": lanes},
            "other": {"lanes": lanes}
        }
    })
}

#[test]
fn a_freestyle_vm_with_room_beats_a_less_loaded_gcp_vm() {
    // fs-vm: room for 2 (RAM). gcp-vm: idle, room for 7. Freestyle's tier wins before load.
    let cands = [
        c("gcp-vm", health(60.0, 32, 0.0, 400.0, 0)),
        c("fs-vm", health(12.0, 8, 4.0, 200.0, 3)),
        c("other", health(60.0, 32, 0.0, 400.0, 0)),
    ];
    let v = place(&cands, Some(&tiered()), Work::Agent);
    assert_eq!(v["pick"], "fs-vm", "{v:#}");
    assert_eq!(v["tier"], json!({"index": 1, "of": "freestyle"}), "{v:#}");
    assert!(
        v["why"].as_str().unwrap().ends_with("tier 1 (freestyle, lane_place.placement_preference)"),
        "{v:#}"
    );
    assert_eq!(host(&v, "gcp-vm")["tier"], json!({"index": 2, "of": "gcp"}), "{v:#}");
    assert_eq!(host(&v, "other")["tier"], Value::Null, "{v:#}");

    // A GCE lane VM named gcp-* with no gcp block is gcp too, and beats a host in no tier.
    let cands = [
        c("other", health(60.0, 32, 0.0, 400.0, 0)),
        c("gcp-lane-2", health(12.0, 8, 4.0, 200.0, 3)),
    ];
    assert_eq!(place(&cands, Some(&tiered()), Work::Agent)["pick"], "gcp-lane-2");
    // A host listed by its own name takes that tier.
    let cands =
        [c("other", health(60.0, 32, 0.0, 400.0, 0)), c("owned", health(12.0, 8, 4.0, 200.0, 3))];
    let v = place(&cands, Some(&tiered()), Work::Agent);
    assert_eq!((&v["pick"], &v["tier"]["index"]), (&json!("owned"), &json!(3)), "{v:#}");
}

/// The registry's list as it reads on 2026-12-01: dedicated providers first (cherry, scaleway,
/// ovh, hetzner-robot, each declared by a machine's `provider`), then freestyle, gcp, named hosts.
fn owned_first() -> Value {
    let lanes = json!({"rank": 1, "build": false, "free_gb_floor": 20, "reserved_gb": 4,
        "per_lane_gb": 4, "disk_per_lane_gb": 5, "max_lanes": 8});
    json!({
        "lane_place": {"placement_preference":
            ["cherry", "scaleway", "ovh", "hetzner-robot", "freestyle", "gcp", "named"]},
        "machines": {
            "gcp-lane-9": {"agent_vm": true, "lanes": lanes},
            "ovh-a": {"provider": "ovh", "lanes": lanes},
            "hetzner-a": {"provider": "hetzner-robot", "lanes": lanes},
            "cherry-a": {"provider": "cherry", "lanes": lanes},
            "scw-a": {"provider": "scaleway", "lanes": lanes},
            "named": {"lanes": lanes}
        }
    })
}

/// Leo, 2026-12-01: "use our other servers". Before, the dedicated providers were unknown to
/// `tier`, so the whole list read as malformed and an idle GCP VM won on room over an owned host
/// with room (lane-place's router step and `--machine auto` both take this order).
#[test]
fn an_owned_host_with_room_beats_an_idle_gcp_vm() {
    let cands = [
        c("gcp-lane-9", health(60.0, 32, 0.0, 400.0, 0)),
        c("ovh-a", health(12.0, 8, 4.0, 200.0, 3)),
    ];
    let v = place(&cands, Some(&owned_first()), Work::Agent);
    assert_eq!(v["pick"], "ovh-a", "{v:#}");
    assert_eq!(v["tier"], json!({"index": 1, "of": "cherry"}), "{v:#}");
    assert_eq!(host(&v, "gcp-lane-9")["tier"], json!({"index": 6, "of": "gcp"}), "{v:#}");
    // Every dedicated host shares the best dedicated tier: room decides among them, not the
    // list's order (lane-place's placement_tiers).
    let cands = [
        c("cherry-a", health(12.0, 8, 4.0, 200.0, 3)),
        c("hetzner-a", health(60.0, 32, 0.0, 400.0, 0)),
        c("gcp-lane-9", health(60.0, 32, 0.0, 400.0, 0)),
    ];
    let v = place(&cands, Some(&owned_first()), Work::Agent);
    assert_eq!(v["pick"], "hetzner-a", "{v:#}");
    assert_eq!(host(&v, "cherry-a")["tier"]["index"], 1, "{v:#}");
    // A named host keeps its own place in the list.
    let v = place(&[c("named", health(12.0, 8, 4.0, 200.0, 3))], Some(&owned_first()), Work::Agent);
    assert_eq!(v["tier"], json!({"index": 7, "of": "named"}), "{v:#}");
    // A full owned host has no tier, so the GCP VM with room takes the lane.
    let cands = [
        c("gcp-lane-9", health(12.0, 8, 4.0, 200.0, 3)),
        c("ovh-a", health(60.0, 32, 0.0, 400.0, 8)),
    ];
    let v = place(&cands, Some(&owned_first()), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("gcp-lane-9"), &json!(false)), "{v:#}");
    // An entry that is neither a provider nor a machine still voids the list, as lane-place refuses it.
    let mut bad = owned_first();
    bad["lane_place"]["placement_preference"] = json!(["ovh", "nowhere"]);
    let cands = [
        c("gcp-lane-9", health(60.0, 32, 0.0, 400.0, 0)),
        c("ovh-a", health(12.0, 8, 4.0, 200.0, 3)),
    ];
    assert_eq!(place(&cands, Some(&bad), Work::Agent)["pick"], "gcp-lane-9");
}

#[test]
fn a_full_freestyle_vm_loses_to_a_gcp_vm_with_room() {
    // fs-vm is at its lane cap: no room, so no tier, and the gcp VM with room takes it.
    let cands =
        [c("fs-vm", health(60.0, 32, 0.0, 400.0, 8)), c("gcp-vm", health(12.0, 8, 4.0, 200.0, 3))];
    let v = place(&cands, Some(&tiered()), Work::Agent);
    assert_eq!(v["pick"], "gcp-vm", "{v:#}");
    assert_eq!(v["overloaded"], false, "{v:#}");
    assert_eq!(host(&v, "fs-vm")["tier"], Value::Null, "{v:#}");
    assert_eq!(host(&v, "fs-vm")["refused"], "no room: lanes is the limit", "{v:#}");
}

#[test]
fn no_or_a_malformed_placement_preference_keeps_the_most_room_first() {
    let cands =
        [c("fs-vm", health(12.0, 8, 4.0, 200.0, 3)), c("gcp-vm", health(60.0, 32, 0.0, 400.0, 0))];
    let mut reg = tiered();
    reg.as_object_mut().unwrap().remove("lane_place");
    let v = place(&cands, Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["tier"]), (&json!("gcp-vm"), &Value::Null), "{v:#}");
    for bad in
        [json!("freestyle"), json!(["freestyle", "freestyle"]), json!(["nowhere"]), json!([1])]
    {
        reg["lane_place"] = json!({"placement_preference": bad});
        let v = place(&cands, Some(&reg), Work::Agent);
        assert_eq!((&v["pick"], &v["tier"]), (&json!("gcp-vm"), &Value::Null), "{bad}: {v:#}");
    }
}

/// A machine the registry's `status` says is off (idle-stopped, stopped, paused or retired, as
/// leo-workspace's host_state.py reads it) takes no new work, even when its peer reads connected
/// and shows room, and is never the overloaded fallback; its verdict row says why. `retiring` is
/// still up.
#[test]
fn a_host_the_registry_status_marks_off_is_never_a_placement_candidate() {
    let roomy = || health(40.0, 16, 1.0, 300.0, 0);
    for (status, word) in [
        ("idle-stopped (2026-11-05: off the tailnet)", "idle-stopped"),
        ("Stopped for a resize", "stopped"),
        ("paused", "paused"),
        ("retired 2026-11-04", "retired"),
    ] {
        let mut reg = registry();
        reg["machines"]["small"]["status"] = json!(status);
        // light is at its lane cap, so it takes the work only as the overloaded fallback.
        let full = health(40.0, 12, 1.0, 300.0, 3);
        let v = place(&[c("small", roomy()), c("light", full)], Some(&reg), Work::Agent);
        assert_eq!((&v["pick"], &v["overloaded"]), (&json!("light"), &json!(true)), "{v:#}");
        let why = format!("{word} (its fleet-registry.json status)");
        assert_eq!(host(&v, "small")["refused"], json!(why), "{v:#}");
        assert_eq!(host(&v, "small")["load"], false, "{v:#}");
        let v = place(&[c("small", roomy())], Some(&reg), Work::Agent);
        assert!(v["pick"].is_null(), "{status}: {v:#}");
        assert_eq!(held(Some(&reg), "small").as_deref(), Some(why.as_str()));
    }
    let mut reg = registry();
    reg["machines"]["small"]["status"] = json!("retiring (hq#2507)");
    let v = place(&[c("small", roomy())], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v:#}");
}

/// A peer is a candidate only while its link is up: the `connected` flag and the live `state`
/// both say so (`degraded` is slow, not gone). A flag still set while the link reconnects is
/// down. Each down peer is listed in the verdict as passed over, and never picked.
#[test]
fn a_peer_whose_link_is_not_up_is_passed_over_with_why() {
    let row = |connected: bool, state: &str| json!({"name": "vm", "connected": connected, "state": state});
    assert_eq!(peer_down(&row(true, "connected")), None);
    assert_eq!(peer_down(&row(true, "degraded")), None);
    assert_eq!(peer_down(&json!({"name": "vm", "connected": true})), None, "no state: the flag");
    for state in ["reconnecting", "offline", "connecting", "restarting"] {
        assert_eq!(peer_down(&row(true, state)), Some(format!("not connected ({state})")));
        assert_eq!(peer_down(&row(false, state)), Some(format!("not connected ({state})")));
    }
    assert_eq!(peer_down(&json!({"name": "vm"})), Some("not connected (down)".into()));
    // A machine only the hub lists is a candidate (its start goes through the hub), but no
    // direct link reaches it.
    let hub = json!({"name": "swarm-01", "connected": true, "state": "connected", "via": "hub"});
    assert_eq!(peer_down(&hub), None);
    let why = link_down(&hub).expect("a hub-only machine has no link");
    assert!(why.starts_with("only the mesh hub reaches it"), "{why}");
    assert!(why.contains("`acpmux machine add swarm-01`"), "{why}");

    let v = place(&[c("small", health(40.0, 16, 1.0, 300.0, 0))], Some(&registry()), Work::Agent);
    let v = with_down(v, &[("vm".into(), "not connected (reconnecting)".into())]);
    assert_eq!(v["pick"], "small", "{v:#}");
    assert_eq!(host(&v, "vm")["ok"], false, "{v:#}");
    assert_eq!(host(&v, "vm")["refused"], "not connected (reconnecting)", "{v:#}");
}

#[test]
fn an_outdated_peer_is_passed_over_as_a_stale_disk_copy() {
    let row = json!({"name": "vm", "connected": true, "state": "connected", "outdated": true});
    assert_eq!(peer_down(&row), Some("outdated peer build (stale disk copy)".into()));
}

#[test]
fn a_loaded_local_machine_says_why_and_the_pick_names_its_room() {
    // This machine is over its budget; a peer has room. The reply says both, so the composer can
    // say "This Mac is busy · Run on far" and "room for N" without reading the hosts list.
    let mut busy = health(20.0, 16, 29.8, 200.0, 2);
    busy["pressure"] = json!({"ok": false, "over": ["load1 29.8 >= 15"], "cores": 16});
    let mut here = c("mac", busy);
    here.local = true;
    let v = place(&[here, c("far", health(16.0, 8, 0.5, 200.0, 0))], None, Work::Agent);
    assert_eq!(v["pick"], "far", "{v:#}");
    assert_eq!(v["local"], false, "{v:#}");
    assert_eq!(v["localOver"], "over its budget (load1 29.8 >= 15)", "{v:#}");
    // far: RAM (16 - 4) / 2 = 6, CPU 7.5 → 6.
    assert_eq!(v["room"], 6.0, "{v:#}");
    // A quiet local machine has no verdict to show.
    let mut here = c("mac", health(20.0, 16, 1.0, 200.0, 0));
    here.local = true;
    let v = place(&[here], None, Work::Agent);
    assert!(v["localOver"].is_null(), "{v:#}");
    assert_eq!(v["local"], true, "{v:#}");
}

#[test]
fn a_host_with_no_reading_never_goes_ahead_of_one_under_its_lane_cap() {
    // laptop is out of RAM (no room) but under its cap of 3 lanes; big has no reading.
    let short = c("laptop", health(12.5, 8, 1.0, 300.0, 0));
    let v = place(&[c("big", Value::Null), short.clone()], Some(&registry()), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("laptop"), &json!(true)), "{v:#}");
    assert_eq!(host(&v, "big")["ok"], true, "{v:#}");
    // An old build is no different, and neither is the order the hosts come in.
    let old = c("big", json!({"unsupported": true}));
    let v = place(&[short, old.clone()], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "laptop", "{v:#}");
    // A host at its cap is no reason to pass the unread one over: it takes the work, no overload.
    let full = c("light", health(40.0, 12, 1.0, 300.0, 3));
    let v = place(&[full, old], Some(&registry()), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("big"), &json!(false)), "{v:#}");
}

#[test]
fn an_unknown_hosts_line_says_why_and_what_to_do() {
    let why = |cand: Candidate| {
        let v = place(&[cand], Some(&registry()), Work::Agent);
        host(&v, "big")["why"].as_str().unwrap().to_owned()
    };
    let old = why(c("big", json!({"unsupported": true})));
    assert!(old.contains("`acpmux machine update big`"), "{old}");
    let hub = why(Candidate { via_hub: true, ..c("big", Value::Null) });
    assert!(hub.contains("only the mesh hub reaches it"), "{hub}");
    assert!(hub.contains("health read through the hub"), "{hub}");
    assert!(!hub.contains("build"), "a hub machine's build is not the reason: {hub}");
    let fresh = why(c("big", Value::Null));
    assert!(fresh.contains("no health reading yet"), "{fresh}");
    // A hub row says so; a linked peer's does not.
    let row = json!({"name": "big", "connected": true, "state": "connected", "via": "hub"});
    assert!(Candidate::peer(&row).unwrap().via_hub);
    assert!(!Candidate::peer(&json!({"name": "big"})).unwrap().via_hub);
}

#[test]
fn the_lane_cap_is_counted_as_lane_admission_room_for_counts_it() {
    // leo-workspace lane_place OneCapCountTest's rows: max_lanes 6, headroom_max_lanes 12. Under
    // max_lanes is under; past it and under the ceiling only while headroom holds; else full.
    let lanes = Lanes::from_registry(&json!({"max_lanes": 6, "headroom_max_lanes": 12}));
    for live in 0..15u64 {
        for headroom in [true, false] {
            let want = if live < 6 {
                CapState::Under
            } else if live < 12 && headroom {
                CapState::Headroom
            } else {
                CapState::Full
            };
            assert_eq!(
                lanes.cap_state(Some(live), headroom),
                want,
                "live {live}, headroom {headroom}"
            );
        }
    }
    // No cap configured, or a cap with no count read. A ceiling under max_lanes is no ceiling.
    let none = Lanes::from_registry(&json!({"headroom_max_lanes": 12}));
    assert_eq!(none.cap_state(Some(3), true), CapState::NoCap);
    assert_eq!(none.cap_state(None, true), CapState::NoCap);
    assert_eq!(lanes.cap_state(None, true), CapState::NoCount);
    let low = Lanes::from_registry(&json!({"max_lanes": 6, "headroom_max_lanes": 4}));
    assert_eq!(low.cap_state(Some(6), true), CapState::Full);

    // Through the pick: light (max_lanes 3) with headroom_max_lanes 5 and room takes lanes 3 and 4.
    let mut reg = registry();
    reg["machines"]["light"]["lanes"]["headroom_max_lanes"] = json!(5);
    let v = place(&[c("light", health(40.0, 12, 1.0, 300.0, 3))], Some(&reg), Work::Agent);
    // RAM (40 - 6) / 3 = 11, CPU 11, disk 18, lanes 5 - 3 = 2: room for 2.
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("light"), &json!(false)), "{v:#}");
    assert_eq!(host(&v, "light")["room"], 2.0, "{v:#}");
    assert!(host(&v, "light")["why"].as_str().unwrap().contains("3/5 lanes"), "{v:#}");
    // Without it, max_lanes is the limit: 3 of 3 is full.
    let v = place(&[c("light", health(40.0, 12, 1.0, 300.0, 3))], Some(&registry()), Work::Agent);
    assert_eq!(host(&v, "light")["refused"], "no room: lanes is the limit", "{v:#}");
    // Past max_lanes with no headroom (RAM short) is full: a host with no reading goes first.
    let short = c("light", health(8.0, 12, 1.0, 300.0, 4));
    let v = place(&[c("big", Value::Null), short.clone()], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "big", "{v:#}");
    // Under max_lanes with RAM short is still under: it goes ahead of the unread host.
    let under = c("light", health(8.0, 12, 1.0, 300.0, 2));
    let v = place(&[c("big", Value::Null), under], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "light", "{v:#}");
}

#[test]
fn a_read_host_with_no_cap_or_no_live_count_still_goes_ahead_of_an_unread_one() {
    // laptop is out of RAM (no room). Without max_lanes, or with no live count in its reading,
    // nothing shows it at its cap: a host we can read beats one we cannot.
    let mut reg = registry();
    reg["machines"]["laptop"]["lanes"].as_object_mut().unwrap().remove("max_lanes");
    let short = c("laptop", health(12.5, 8, 1.0, 300.0, 9));
    let v = place(&[c("big", Value::Null), short], Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("laptop"), &json!(true)), "{v:#}");
    let mut no_live = health(12.5, 8, 1.0, 300.0, 0);
    no_live.as_object_mut().unwrap().remove("liveSessions");
    let v = place(&[c("big", Value::Null), c("laptop", no_live)], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "laptop", "{v:#}");
}

#[test]
fn the_pick_order_is_under_then_headroom_then_unread_then_full() {
    // max_lanes 3, headroom_max_lanes 5 on light and desk-like copies: under (2 live), headroom
    // (4 live, room for a lane), full (5 live), and a host with no reading.
    let mut reg = registry();
    for name in ["light", "small", "big"] {
        let lanes = &mut reg["machines"][name]["lanes"];
        lanes["max_lanes"] = json!(3);
        lanes["headroom_max_lanes"] = json!(5);
    }
    let under = c("light", health(40.0, 12, 1.0, 300.0, 2));
    // small has more RAM room than light, but is past max_lanes on headroom: under goes first.
    let headroom = c("small", health(60.0, 16, 1.0, 300.0, 4));
    let full = c("big", health(60.0, 32, 1.0, 400.0, 5));
    let unread = c("laptop", Value::Null);
    let all = [full.clone(), unread.clone(), headroom.clone(), under];
    assert_eq!(place(&all, Some(&reg), Work::Agent)["pick"], "light");
    let v = place(&[full.clone(), unread.clone(), headroom], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v:#}");
    let v = place(&[full.clone(), unread], Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("laptop"), &json!(false)), "{v:#}");
    let v = place(&[full], Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("big"), &json!(true)), "{v:#}");
}

#[test]
fn a_cap_with_no_live_count_ranks_after_headroom_and_no_cap_ranks_with_under() {
    // max_lanes 3, headroom_max_lanes 5 on light and small; desk has no max_lanes at all.
    let mut reg = registry();
    for name in ["light", "small", "big"] {
        let lanes = &mut reg["machines"][name]["lanes"];
        lanes["max_lanes"] = json!(3);
        lanes["headroom_max_lanes"] = json!(5);
    }
    reg["machines"]["desk"]["lanes"].as_object_mut().unwrap().remove("max_lanes");
    let no_live = |ram: f64| {
        let mut h = health(ram, 12, 1.0, 300.0, 0);
        h.as_object_mut().unwrap().remove("liveSessions");
        h
    };
    // light has a cap and no count, with room for 11 (RAM); small is past max_lanes on headroom
    // with room for 1. Where light stands against its cap is not known: headroom goes first.
    let no_count = c("light", no_live(40.0));
    let headroom = c("small", health(60.0, 16, 1.0, 300.0, 4));
    let v = place(&[no_count.clone(), headroom.clone()], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "small", "{v:#}");
    assert_eq!(host(&v, "light")["room"], 11.0, "{v:#}");
    // A host with no cap configured ranks with under: ahead of the headroom host.
    let no_cap = c("desk", health(40.0, 16, 1.0, 300.0, 9));
    let v = place(&[headroom, no_count, no_cap], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "desk", "{v:#}");
    // With no room anywhere, the cap with no count still goes ahead of a full host.
    let full = c("big", health(60.0, 32, 1.0, 400.0, 5));
    let v = place(&[full, c("light", no_live(8.0))], Some(&reg), Work::Agent);
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("light"), &json!(true)), "{v:#}");
}

#[test]
fn headroom_needs_ram_and_load_read() {
    // light: max_lanes 3, headroom_max_lanes 5, 4 live. With RAM and load read it has headroom
    // (room for 1); a reading missing either shows none, so 4 of 3 lanes is full.
    let mut reg = registry();
    reg["machines"]["light"]["lanes"]["headroom_max_lanes"] = json!(5);
    let read = health(40.0, 12, 1.0, 300.0, 4);
    let v = place(&[c("light", read.clone())], Some(&reg), Work::Agent);
    assert_eq!((&host(&v, "light")["ok"], &host(&v, "light")["room"]), (&json!(true), &json!(1.0)));
    for missing in ["ram", "load"] {
        let mut h = read.clone();
        h.as_object_mut().unwrap().remove(missing);
        let v = place(&[c("light", h)], Some(&reg), Work::Agent);
        assert_eq!(host(&v, "light")["refused"], "no room: lanes is the limit", "{missing}: {v:#}");
        assert!(host(&v, "light")["why"].as_str().unwrap().contains("4/3 lanes"), "{v:#}");
    }
}

/// A host whose remote chain refused a start not long ago (`place_demoting`) goes after the
/// hosts that stand the same against their lane cap and room, and is never taken out: a host
/// under its cap with the record still goes ahead of one at its cap and of an unread one, and
/// with nothing else it is the pick `place` would make, so a record alone never makes "no host
/// has room".
#[test]
fn a_refusal_record_ranks_after_the_lane_cap_and_room_and_before_the_tier() {
    let reg = registry();
    let line = || vec![("big".to_owned(), "its remote chain refused a start at T".to_owned())];
    let roomy = || c("big", health(60.0, 32, 2.0, 400.0, 0));
    // Both under the cap, both with room: the one without a record, though it has less room.
    let v = place_demoting(
        &[roomy(), c("small", health(16.0, 8, 0.2, 200.0, 0))],
        &line(),
        Some(&reg),
        Work::Agent,
    );
    assert_eq!(v["pick"], "small", "{v:#}");
    assert_eq!(host(&v, "big")["demoted"], "its remote chain refused a start at T", "{v:#}");
    assert_eq!(host(&v, "big")["ok"], true, "demoted, not refused: {v:#}");
    // The other is at its lane cap, or has no reading, or has no room: the recorded one is
    // picked, not "overloaded", and says why.
    for small in [health(16.0, 8, 0.2, 200.0, 12), Value::Null, health(2.0, 8, 0.2, 200.0, 0)] {
        let v = place_demoting(&[roomy(), c("small", small)], &line(), Some(&reg), Work::Agent);
        assert_eq!((&v["pick"], &v["overloaded"]), (&json!("big"), &json!(false)), "{v:#}");
        assert!(v["why"].as_str().unwrap().contains("picked although its remote chain"), "{v:#}");
    }
    // Ahead of the tier: with both in the same cap state, the record outranks a better tier.
    let mut tiered = reg.clone();
    tiered["lane_place"] = json!({"placement_preference": ["big", "small"]});
    let v = place_demoting(
        &[roomy(), c("small", health(16.0, 8, 0.2, 200.0, 0))],
        &line(),
        Some(&tiered),
        Work::Agent,
    );
    assert_eq!(v["pick"], "small", "{v:#}");
    // Alone, the verdict is the one `place` gives.
    let alone = place_demoting(&[roomy()], &line(), Some(&reg), Work::Agent);
    assert_eq!(alone["pick"], place(&[roomy()], Some(&reg), Work::Agent)["pick"]);
    assert_eq!(alone["pick"], "big", "{alone:#}");
    // Every host recorded and none with room: the one `place` would take, never no pick.
    let full =
        || [c("big", health(2.0, 32, 2.0, 400.0, 0)), c("small", health(1.0, 8, 0.2, 200.0, 0))];
    let both = vec![line()[0].clone(), ("small".to_owned(), "x".to_owned())];
    let v = place_demoting(&full(), &both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], place(&full(), Some(&reg), Work::Agent)["pick"], "{v:#}");
    assert!(v["pick"].is_string(), "{v:#}");
    // Past the room too, the pick's why still says it has a record.
    assert_eq!(v["overloaded"], true, "{v:#}");
    assert!(v["why"].as_str().unwrap().contains("; picked although "), "{v:#}");
}

/// 2026-11-25: `machine pick` chose a host whose copy then failed with "Connection closed", and
/// the launch went elsewhere by hand. A host the transport cannot reach takes nothing, even the
/// overloaded fallback: the one it can reach takes the work, over its cap if it must.
#[test]
fn a_host_the_transport_cannot_reach_is_never_picked() {
    let gone = Candidate {
        unreachable: Some("unreachable: scp: Connection closed 30s ago".into()),
        ..c("big", health(60.0, 32, 0.0, 400.0, 0))
    };
    let v = place(
        &[gone.clone(), c("small", health(16.0, 8, 0.2, 200.0, 0))],
        Some(&registry()),
        Work::Agent,
    );
    assert_eq!(v["pick"], "small", "{v:#}");
    let big = host(&v, "big");
    assert_eq!(big["ok"], false, "{v:#}");
    assert_eq!(big["load"], false, "not a load refusal, so never the overloaded fallback: {v:#}");
    assert!(big["refused"].as_str().unwrap().contains("Connection closed"), "{v:#}");

    // The only other host is past its cap: it takes the work overloaded, not the unreachable one.
    let v = place(
        &[gone.clone(), c("small", health(16.0, 8, 0.2, 200.0, 12))],
        Some(&registry()),
        Work::Agent,
    );
    assert_eq!((&v["pick"], &v["overloaded"]), (&json!("small"), &json!(true)), "{v:#}");

    // Alone, it is no pick at all: the caller falls back as it does when no host takes the work.
    let v = place(&[gone], Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], Value::Null, "{v:#}");
}

/// A peer row's stale reading, failed read, or recorded transfer failure marks the candidate.
#[test]
fn a_peer_row_says_when_it_cannot_be_reached() {
    let now = 100 * reach::STALE_MS;
    let row =
        |at: u64| json!({"name": "lane", "connected": true, "health": {"cpus": 4}, "healthAt": at});
    let none = reach::Failures::default();
    assert_eq!(Candidate::peer_at(&row(now - 1_000), now, &none).unwrap().unreachable, None);
    let stale = Candidate::peer_at(&row(now - 2 * reach::STALE_MS), now, &none).unwrap();
    assert!(stale.unreachable.unwrap().contains("min old"));
    let mut failed = reach::Failures::default();
    failed.record("lane", "scp: Connection closed", now - 1_000);
    let c = Candidate::peer_at(&row(now - 1_000), now, &failed).unwrap();
    assert!(c.unreachable.unwrap().contains("scp: Connection closed"));
}

/// A lane host, 2026-11-28: room for 6 by its reading, but it refused every start. A
/// refused start passes it over for the next pick; the other host takes the work.
#[test]
fn a_host_that_refused_a_start_takes_no_pick_while_another_has_room() {
    let now = reach::STALE_MS;
    let row = |name: &str| {
        json!({"name": name, "connected": true, "state": "connected",
        "health": health(40.0, 12, 1.0, 300.0, 1), "healthAt": now})
    };
    let mut refused = reach::Failures::default();
    refused.record_refused("big", "session_new.invalid_params: chats is not a directory", now);
    let cands: Vec<_> = ["big", "small"]
        .iter()
        .map(|n| Candidate::peer_at(&row(n), now, &refused).unwrap())
        .collect();
    let v = place(&cands, Some(&registry()), Work::Agent);
    assert_eq!(v["pick"], "small", "{v:#}");
    let why = host(&v, "big")["refused"].as_str().unwrap_or_default().to_owned();
    assert!(why.starts_with("start refused: session_new.invalid_params"), "{why}");
}

#[test]
fn a_hub_only_host_with_a_pushed_reading_is_weighed_not_unknown() {
    // The row `mesh_book_hosts` builds from the address book: via the hub, health pushed.
    let now = reach::STALE_MS;
    let row = json!({"name": "big", "connected": true, "state": "connected", "via": "hub",
        "health": health(40.0, 12, 1.0, 300.0, 1), "healthAt": now});
    let cand = Candidate::peer_at(&row, now, &reach::Failures::default()).unwrap();
    assert!(cand.via_hub);
    let v = place(&[cand], Some(&registry()), Work::Agent);
    let why = host(&v, "big")["why"].as_str().unwrap_or_default().to_owned();
    assert!(!why.contains("resources unknown"), "{why}");
    assert_eq!(v["pick"], "big", "{v:#}");
}

#[test]
fn role_holders_fold_into_machine_roles() {
    let mut reg = json!({
        "machines": {"mac": {"roles": ["ci-runner"]}, "air": {}, "other": {"roles": ["x"]}},
        "role_holders": {"leo-mac": ["mac", "ghost"], "attended": ["air", "mac"], "ci-runner": ["mac"]}
    });
    fold_role_holders(&mut reg);
    // Held by role_holders, appended in sorted role order, no duplicate of the legacy ci-runner.
    assert_eq!(reg["machines"]["mac"]["roles"], json!(["ci-runner", "attended", "leo-mac"]));
    assert_eq!(reg["machines"]["air"]["roles"], json!(["attended"]));
    assert_eq!(reg["machines"]["other"]["roles"], json!(["x"]));
    // A holder that is no machine is ignored, not added.
    assert!(reg["machines"].get("ghost").is_none());
    assert!(interactive(Some(&reg), "air") && interactive(Some(&reg), "mac"));
    // Idempotent.
    let once = reg.clone();
    fold_role_holders(&mut reg);
    assert_eq!(reg, once);
}

/// A host whose health says a Claude start from another machine has no sign-in there is left out
/// of a Claude pick, in `down` with why; Codex work and this machine keep it, and a host that
/// says nothing (an older build) stays a candidate (2026-11-29: `--machine auto` picked such
/// hosts and every Claude start there failed at create).
#[test]
fn a_claude_pick_leaves_out_a_host_with_no_claude_sign_in() {
    let mut unsigned = health(40.0, 32, 1.0, 200.0, 0);
    unsigned["signIn"] = json!({"claude": {"remote": false}});
    let all = || vec![c("big", unsigned.clone()), c("small", health(10.0, 8, 1.0, 200.0, 0))];
    let mut down = Vec::new();
    let kept = signed_in(all(), "claude", &mut down);
    assert_eq!(kept.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), ["small"]);
    assert_eq!(down.len(), 1);
    assert_eq!(down[0].0, "big");
    assert!(down[0].1.contains("no Claude sign-in"), "{down:?}");
    let v = with_down(place(&kept, Some(&registry()), Work::Agent), &down);
    assert_eq!(v["pick"], "small");
    assert_eq!(host(&v, "big")["ok"], false);

    let mut down = Vec::new();
    assert_eq!(signed_in(all(), "codex", &mut down).len(), 2);
    assert!(down.is_empty());
    assert_eq!(place(&all(), Some(&registry()), Work::Agent)["pick"], "big");

    let mut here = c("big", unsigned.clone());
    here.local = true;
    assert!(claude_signin_refusal(&here).is_none(), "this machine signs in its own way");
    let mut said_yes = unsigned.clone();
    said_yes["signIn"] = json!({"claude": {"remote": true}});
    assert!(claude_signin_refusal(&c("big", said_yes)).is_none());
}

/// A host whose RAM headroom past `reserved_gb` is short of one lane's measured peak has under one
/// lane of room, however many `per_lane_gb` slices it holds: one lint, type check or rustc must fit
/// (2026-11-29: a held GCP lane VM, 31 GB and no swap, hung when one lane's `tsgolint` reached
/// 5.7 GB). A build needs a build's peak; `lanes.peak_gb` overrides the agent default.
#[test]
fn a_host_takes_a_lane_only_with_ram_for_one_peak() {
    let reg = json!({"machines": {
        "tight": {"lanes": {"reserved_gb": 2, "per_lane_gb": 2, "max_lanes": 8, "build": true}},
        "roomy": {"lanes": {"reserved_gb": 2, "per_lane_gb": 2, "max_lanes": 20, "build": true}},
        "sized": {"lanes": {"reserved_gb": 2, "per_lane_gb": 2, "max_lanes": 8, "peak_gb": 2}}
    }});
    // 7 GB free: 2.5 lanes of `per_lane_gb`, but 5 GB is short of a 6 GB peak.
    let tight = || c("tight", health(7.0, 16, 1.0, 200.0, 2));
    let v = place(&[tight()], Some(&reg), Work::Agent);
    assert_eq!(host(&v, "tight")["ok"], false, "{v}");
    assert_eq!(host(&v, "tight")["room"].as_f64(), Some(0.0));
    let v = place(&[tight(), c("roomy", health(30.0, 16, 1.0, 200.0, 2))], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "roomy");
    assert_eq!(
        host(&v, "roomy")["room"].as_f64(),
        Some(14.0),
        "past one peak, per_lane_gb counts the lanes"
    );
    // A host measured lighter keeps its per-lane count.
    let v = place(&[c("sized", health(7.0, 16, 1.0, 200.0, 2))], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "sized");
    // 12 GB free holds an agent lane's peak, not a build's.
    let mid = c("roomy", health(12.0, 16, 1.0, 200.0, 0));
    assert_eq!(
        host(&place(std::slice::from_ref(&mid), Some(&reg), Work::Agent), "roomy")["ok"],
        true
    );
    assert_eq!(host(&place(&[mid], Some(&reg), Work::Build), "roomy")["ok"], false);
}

#[test]
fn lane_tools_missing_reads_declared_derived_and_unused() {
    let reg = json!({
        "origins": {"origin-box": {"keys": {"fleet": "k"}}},
        "machines": {
            "mini": {"aliases": ["mini-a"], "lane_tools": ["gh", "wt"], "lanes": {}},
            "bare": {"lanes": {}},
            "half": {"lane_tools": ["gh"], "lanes": {}},
            "origin-box": {"lanes": {}},
            "vm": {"agent_vm": true}
        }
    });
    assert!(lane_tools_missing(Some(&reg), "MINI-A.local").is_empty());
    assert_eq!(lane_tools_missing(Some(&reg), "bare"), vec!["gh", "wt"]);
    assert_eq!(lane_tools_missing(Some(&reg), "half"), vec!["wt"]);
    assert!(lane_tools_missing(Some(&reg), "origin-box").is_empty());
    assert!(lane_tools_missing(Some(&reg), "vm").is_empty());
    // Not listed, no registry, or a registry that declares no lane_tools: nothing is judged.
    assert!(lane_tools_missing(Some(&reg), "elsewhere").is_empty());
    assert!(lane_tools_missing(None, "bare").is_empty());
    assert!(lane_tools_missing(Some(&registry()), "small").is_empty());
}

/// `health` with `laneSlots` as a host's reading carries them (`lane_slots.rs`).
fn with_slots(mut h: Value, slots: Value) -> Value {
    h["laneSlots"] = slots;
    h
}

#[test]
fn a_lane_goes_to_a_host_with_a_ready_slot_of_its_repo_ahead_of_more_room() {
    // big has more room; small holds a ready cmux slot. A cmux lane goes to small, where its
    // `wt new` takes the ready checkout (13.5 s against 59.7 s); any other lane still goes by room.
    let cands = [
        c("big", with_slots(health(60.0, 32, 2.0, 400.0, 0), json!({"cmux": 0, "cmux-infra": 1}))),
        c("small", with_slots(health(16.0, 8, 0.2, 200.0, 0), json!({"cmux": 2}))),
    ];
    let reg = registry();
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("manaflow-ai/cmux"));
    assert_eq!(v["pick"], "small", "{v:#}");
    assert_eq!(v["repo"], "cmux", "{v:#}");
    assert_eq!(v["laneSlots"], 2, "{v:#}");
    assert!(v["why"].as_str().unwrap().ends_with(", 2 ready cmux lane slots"), "{v:#}");
    assert_eq!(host(&v, "big")["laneSlots"], 0, "{v:#}");
    // No repo asked: slots weigh nothing, and the most room wins as before.
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, None);
    assert_eq!(v["pick"], "big", "{v:#}");
    assert!(v["repo"].is_null() && host(&v, "small")["laneSlots"].is_null(), "{v:#}");
    assert_eq!(place(&cands, Some(&reg), Work::Agent)["pick"], "big");
    // A cmux-infra lane: big holds its slot.
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("infra"));
    assert_eq!(v["pick"], "big", "{v:#}");
    assert!(v["why"].as_str().unwrap().ends_with(", 1 ready cmux-infra lane slot"), "{v:#}");
}

#[test]
fn a_slot_never_beats_the_lane_cap_and_unknown_slots_count_as_none() {
    let reg = registry();
    // small has a slot but is at its cap of 12 with no headroom; big is under its cap.
    let full = with_slots(health(16.0, 8, 0.2, 200.0, 12), json!({"cmux": 3}));
    let cands = [c("big", health(60.0, 32, 2.0, 400.0, 0)), c("small", full)];
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("cmux"));
    assert_eq!(v["pick"], "big", "{v:#}");
    // A host whose reading has no laneSlots (an older build, a stale file) is unknown: no slot.
    let cands =
        [c("big", health(60.0, 32, 2.0, 400.0, 0)), c("small", health(16.0, 8, 0.2, 200.0, 0))];
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("cmux"));
    assert_eq!(v["pick"], "big", "{v:#}");
    assert!(host(&v, "big")["laneSlots"].is_null(), "{v:#}");
    // A slot on a host passed over for its budget does not bring it back.
    let mut over = with_slots(health(30.0, 15, 1.0, 300.0, 0), json!({"cmux": 1}));
    over["pressure"] = json!({"ok": false, "over": ["cpu"], "cores": 15});
    let cands = [c("desk", over), c("small", health(16.0, 8, 0.2, 200.0, 0))];
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("cmux"));
    assert_eq!(v["pick"], "small", "{v:#}");
    assert!(host(&v, "desk")["laneSlots"].is_null(), "{v:#}");
}

#[test]
fn between_two_hosts_with_slots_the_room_count_decides() {
    let reg = registry();
    let cands = [
        c("small", with_slots(health(16.0, 8, 0.2, 200.0, 0), json!({"cmux": 4}))),
        c("big", with_slots(health(60.0, 32, 2.0, 400.0, 0), json!({"cmux": 1}))),
    ];
    let v = place_ranked(&cands, &[], Some(&reg), Work::Agent, Some("cmux"));
    assert_eq!(v["pick"], "big", "{v:#}");
}

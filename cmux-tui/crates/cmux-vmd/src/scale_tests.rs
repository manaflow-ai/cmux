use super::*;
use crate::place::CAPACITY_SCHEMA;

const MIN: u64 = 60 * 1000;

/// A host with `max_gib` to hand out and `used_gib` of it running machines.
fn host(name: &str, max_gib: u64, used_gib: u64) -> HostCapacity {
    HostCapacity {
        schema: CAPACITY_SCHEMA.to_owned(),
        host: name.to_owned(),
        at_unix_ms: 1,
        accepting: true,
        mem_total_mib: (max_gib + 2) * 1024,
        reserve_mib: 2048,
        max_mem_mib: max_gib * 1024,
        committed_mib: used_gib * 1024,
        machines_running: u32::try_from(used_gib / 4).unwrap(),
        net_slots_free: 16_000,
        ..HostCapacity::default()
    }
}

fn c() -> Class {
    Class::parse("2x4").unwrap()
}

fn run(hosts: &[HostCapacity], want: u64, st: &mut ScaleState, now: u64) -> ScaleDecision {
    decide(hosts, &c(), Policy::default(), want, &ScalePolicy::default(), st, now)
}

#[test]
fn a_subagent_burst_asks_for_enough_hosts_once() {
    // Two 32 GiB hosts, 8 slots each, half full: 8 free, one kept back as the spare (N+1 keeps more).
    let hosts = vec![host("a", 32, 16), host("b", 32, 16)];
    let mut st = ScaleState::default();
    let now = 100 * MIN;
    let d = run(&hosts, 30, &mut st, now);
    let Action::Up { hosts: n } = d.action else { panic!("{d:?}") };
    // The shortfall over 8-slot hosts.
    assert_eq!(n, (30 - d.placeable_slots).div_ceil(8));
    assert_eq!(d.host_slots, 8);
    st.upped(&vec![None; n as usize], d.host_slots, now);
    // The same burst a minute later: the hosts coming hold it; nothing more is asked.
    let d = run(&hosts, 30, &mut st, now + MIN);
    assert_eq!(d.action, Action::Hold { reason: HoldReason::Enough });
    assert_eq!(d.hosts_adding, n);
    // A bigger burst inside the cooldown waits for it.
    let d = run(&hosts, 200, &mut st, now + MIN);
    assert_eq!(d.action, Action::Hold { reason: HoldReason::UpCooldown });
    // Past it, it asks for the rest.
    assert!(matches!(run(&hosts, 200, &mut st, now + 3 * MIN).action, Action::Up { .. }));
}

#[test]
fn nothing_waiting_and_room_holds() {
    let hosts = vec![host("a", 32, 8), host("b", 32, 8)];
    let mut st = ScaleState::default();
    assert_eq!(run(&hosts, 2, &mut st, MIN).action, Action::Hold { reason: HoldReason::Enough });
}

#[test]
fn up_stops_at_max_hosts() {
    let hosts = vec![host("a", 8, 8)];
    let mut st = ScaleState::default();
    let sp = ScalePolicy { max_hosts: 3, ..ScalePolicy::default() };
    let d = decide(&hosts, &c(), Policy::default(), 100, &sp, &mut st, MIN);
    assert_eq!(d.action, Action::Up { hosts: 2 });
    st.upped(&[Some("x".into()), Some("y".into())], 2, MIN);
    let d = decide(&hosts, &c(), Policy::default(), 100, &sp, &mut st, 10 * MIN);
    assert_eq!(d.action, Action::Hold { reason: HoldReason::MaxHosts });
}

#[test]
fn an_added_host_stops_counting_as_coming_once_it_accepts_or_times_out() {
    let mut st = ScaleState::default();
    st.upped(&[Some("new".into()), None], 8, MIN);
    let hosts = vec![host("a", 32, 0), host("new", 32, 0)];
    run(&hosts, 0, &mut st, 2 * MIN);
    // "new" arrived; the unnamed one is still coming.
    assert_eq!(st.adding.len(), 1);
    run(&hosts, 0, &mut st, 30 * MIN);
    assert!(st.adding.is_empty());
}

#[test]
fn an_idle_host_is_released_after_its_grace_one_at_a_time() {
    let hosts = vec![host("busy", 32, 16), host("idle1", 32, 0), host("idle2", 32, 0)];
    let mut st = ScaleState::default();
    let t0 = 100 * MIN;
    // Seen empty now: its grace starts.
    assert_eq!(run(&hosts, 0, &mut st, t0).action, Action::Hold { reason: HoldReason::Enough });
    // Before the grace ends, nothing goes.
    assert_eq!(
        run(&hosts, 0, &mut st, t0 + 9 * MIN).action,
        Action::Hold { reason: HoldReason::Enough }
    );
    let d = run(&hosts, 0, &mut st, t0 + 10 * MIN);
    assert_eq!(d.action, Action::Down { host: "idle1".into() });
    assert_eq!(d.idle_hosts, vec!["idle1".to_owned(), "idle2".to_owned()]);
    st.downed("idle1", t0 + 10 * MIN);
    // A start on a host resets its clock.
    let mut busy2 = hosts.clone();
    busy2[2].committed_mib = 4096;
    busy2[2].machines_running = 1;
    run(&busy2, 0, &mut st, t0 + 11 * MIN);
    assert!(!st.idle_since.contains_key("idle2"));
}

#[test]
fn waiting_starts_keep_idle_hosts() {
    let hosts = vec![host("busy", 32, 16), host("idle", 32, 0)];
    let mut st = ScaleState::default();
    run(&hosts, 0, &mut st, MIN);
    assert_eq!(
        run(&hosts, 1, &mut st, 30 * MIN).action,
        Action::Hold { reason: HoldReason::Enough }
    );
}

#[test]
fn no_flapping_a_burst_that_ends_does_not_release_what_it_bought() {
    let mut st = ScaleState::default();
    let full = vec![host("a", 32, 32)];
    let t0 = 100 * MIN;
    assert!(matches!(run(&full, 8, &mut st, t0).action, Action::Up { hosts: 1 }));
    st.upped(&[Some("b".into())], 8, t0);
    // The new host joins empty and the burst is over (a has room again): its grace ran, but the up
    // is recent.
    let after = vec![host("a", 32, 16), host("b", 32, 0)];
    run(&after, 0, &mut st, t0 + 2 * MIN);
    assert_eq!(
        run(&after, 0, &mut st, t0 + 12 * MIN).action,
        Action::Hold { reason: HoldReason::DownAfterUp }
    );
    // Long after the up it goes; the burst's echo cannot buy it back inside the up cooldown either.
    assert_eq!(run(&after, 0, &mut st, t0 + 15 * MIN).action, Action::Down { host: "b".into() });
}

#[test]
fn the_last_host_and_the_keep_floor_stay() {
    let mut st = ScaleState::default();
    let one = vec![host("only", 32, 0)];
    run(&one, 0, &mut st, MIN);
    assert_eq!(
        run(&one, 0, &mut st, 30 * MIN).action,
        Action::Hold { reason: HoldReason::KeepFloor }
    );
    // Two hosts, the other full: the idle one is the only room left.
    let mut st = ScaleState::default();
    let two = vec![host("full", 32, 32), host("idle", 32, 0)];
    run(&two, 0, &mut st, MIN);
    assert_eq!(
        run(&two, 0, &mut st, 30 * MIN).action,
        Action::Hold { reason: HoldReason::KeepFloor }
    );
}

#[test]
fn a_held_host_is_never_idle_or_counted() {
    let mut held = host("held", 32, 0);
    held.accepting = false;
    let hosts = vec![host("a", 32, 0), held];
    let mut st = ScaleState::default();
    let d = run(&hosts, 0, &mut st, MIN);
    assert_eq!(d.hosts_accepting, 1);
    assert!(!st.idle_since.contains_key("held"));
}

#[test]
fn provider_answers() {
    assert_eq!(read_answer(true, "log\n{\"host\":\"h9\"}\n", false), Answer::Host("h9".into()));
    assert_eq!(
        read_answer(true, "{\"error\":\"quota\",\"terminal\":true}", false),
        Answer::Failed { why: "quota".into(), terminal: true }
    );
    assert!(matches!(
        read_answer(false, "{\"host\":\"h9\"}", true),
        Answer::Failed { terminal: true, .. }
    ));
    assert!(matches!(read_answer(true, "", false), Answer::Failed { terminal: false, .. }));
}

#[test]
fn the_plan_resolves_against_its_root() {
    let reg = Path::new("/ws/machines/fleet-registry.json");
    let v = serde_json::json!({"vmd_scale": {
        "root": "..",
        "providers": [{"name": "hetzner", "argv": ["tools/vmd_host_add.py", "--kind", "ax"], "terminal": true}],
        "release": {"argv": ["tools/vmd_host_release.py"]},
        "timeout_seconds": 99999,
    }});
    let p = plan(&v, reg).unwrap();
    assert_eq!(p.providers[0].argv, vec!["/ws/machines/../tools/vmd_host_add.py", "--kind", "ax"]);
    assert!(p.providers[0].terminal);
    assert_eq!(p.release.unwrap(), vec!["/ws/machines/../tools/vmd_host_release.py"]);
    assert_eq!(p.budget_s, 3600);
    // No root: programs resolve against the registry's own directory; absolute ones stay as is.
    let bare = serde_json::json!({"vmd_scale": {"release": {"argv": ["release.sh"]},
        "providers": [{"argv": ["/opt/add.sh"]}]}});
    let p = plan(&bare, reg).unwrap();
    assert_eq!(p.release.unwrap(), vec!["/ws/machines/release.sh"]);
    assert_eq!(p.providers[0].argv, vec!["/opt/add.sh"]);
    assert!(plan(&serde_json::json!({}), reg).is_none());
    assert!(plan(&serde_json::json!({"vmd_scale": {}}), reg).is_none());
}

#[tokio::test]
async fn add_one_runs_the_chain_until_a_host() {
    let dir = std::env::temp_dir().join(format!("vmd-scale-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let script = |name: &str, body: &str| {
        let p = dir.join(name);
        std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::process::Command::new("chmod").arg("+x").arg(&p).status().unwrap();
        p.to_string_lossy().into_owned()
    };
    let none = script("none.sh", "echo '{\"error\":\"no quota\"}'");
    let some = script("some.sh", "echo \"{\\\"host\\\":\\\"got-$2\\\"}\"");
    let plan = Plan {
        providers: vec![
            Provider { name: "a".into(), argv: vec![none.clone()], terminal: false },
            Provider { name: "b".into(), argv: vec![some], terminal: false },
        ],
        release: Some(vec![none]),
        budget_s: 5,
        registry: dir.join("r.json"),
    };
    let (host, log) = add_one(&plan, &c()).await;
    assert_eq!(host.as_deref(), Some("got-2x4"));
    assert_eq!(log.len(), 2);
    assert!(release(&plan, "x").await.is_ok());
    let _ = std::fs::remove_dir_all(&dir);
}

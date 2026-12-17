use super::*;

/// The note an Auto start's caller hears when its wait begins says a machine is being added
/// and how long the start waits; a Web caller's names no host.
#[test]
fn the_waiting_note_says_a_machine_is_being_added() {
    let over = OverCap { live: 9, max: 8, machine: "m".into(), source: "/r.json".into() };
    let ask = Ask {
        force: false,
        can_force: false,
        person: true,
        chief: false,
        name: None,
        who: "test",
        local: false,
        peers: true,
        redirect: true,
        auto: true,
        waiting: None,
        harness: None,
        caller: None,
    };
    let note = waiting_note(&over, &ask);
    assert_eq!(note["scalingUp"], json!(true));
    assert_eq!(note["live"], json!(9));
    assert_eq!(note["maxLanes"], json!(8));
    assert_eq!(
        note["waitSecs"],
        json!(super::super::admission_scale_up::AUTO_WAIT_BOUND.as_secs())
    );
    let text = note["warning"].as_str().unwrap();
    assert!(text.starts_with("this machine has 9 live sessions"), "{text}");
    assert!(text.contains("a machine is being added"), "{text}");
}

/// The cap counts what is resident (`residency::costs_for_cap`), not records: a
/// hibernated chat takes no lane, one whose agent host runs does whatever its status
/// (after a daemon restart every kept chat reads Idle until it is reattached), and a
/// resident filler is room a real start takes.
#[tokio::test]
async fn a_hibernated_session_does_not_count_toward_the_cap() {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let chat = || async {
        let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
        hub.new_session(req).await.unwrap()
    };
    let (busy, asleep, restarted, filler) =
        (chat().await, chat().await, chat().await, chat().await);
    hub.set_status(&busy, NotWaiting::Ready);
    hub.set_status(&filler, NotWaiting::Ready);
    let tags = json!({"filler": "true"});
    hub.set_tags(&filler, tags.as_object(), &[], None);
    // Hibernated: its record stays, its harness exited (`idle.rs`, `pause.rs`). Without
    // a harness yet the pause says `stopped`: no harness either way.
    for idle in [&asleep, &restarted] {
        let paused = hub.pause(idle).await;
        assert!(paused.is_ok(), "{paused:?}");
    }
    hub.set_status(&asleep, NotWaiting::Idle);
    asleep.hibernated_at.store(1, Ordering::SeqCst);
    hub.set_status(&restarted, NotWaiting::Idle);
    let none = std::collections::HashSet::new();
    let (live, fillers) = hub.live_sessions(&[], &none);
    assert_eq!(fillers, vec![filler.id.clone()]);
    assert_eq!(live, 2, "the busy chat and the filler's room; never the hibernated one");
    let hosted: std::collections::HashSet<String> = [restarted.id.clone()].into();
    assert_eq!(hub.live_sessions(&[], &hosted).0, 3, "its agent host runs: it counts");
    hub.set_status(&busy, NotWaiting::Closed);
    assert_eq!(hub.live_sessions(&[], &hosted).0, 2, "a closed chat never counts");
    hub.shutdown_all().await;
}

/// A registry that turns unreadable keeps its last good copy: a partial write
/// never drops the cap's warning.
#[test]
fn an_unreadable_registry_keeps_the_last_good_copy() {
    let dir = std::env::temp_dir().join(format!("acpmux-reg-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    // Its own last good copy: the process-wide one is shared with every test that admits.
    let mut last = None;
    let mut read_registry = |source: &Path, set: bool| read_registry_in(&mut last, source, set);
    let path = dir.join("fleet-registry.json");
    std::fs::write(&path, br#"{"machines":{"m":{"max_lanes":1}}}"#).unwrap();
    let fresh = dir.join("first-read-truncated.json");
    std::fs::write(&fresh, br#"{"machines":"#).unwrap();
    assert_eq!(read_registry(&fresh, false), (None, true), "no good copy yet: unreadable");
    let good = read_registry(&path, false).0.unwrap();
    std::fs::write(&path, br#"{"machines":{"m":"#).unwrap();
    assert_eq!(read_registry(&path, false), (Some(good.clone()), false));
    assert_eq!(read_registry(&dir.join("never-there.json"), false), (None, false));
    // FLEET_REGISTRY names a file that is missing: unreadable, or its last good copy.
    assert_eq!(read_registry(&dir.join("never-there.json"), true), (None, true));
    std::fs::remove_file(&path).unwrap();
    assert_eq!(read_registry(&path, true), (Some(good), false));
    let _ = std::fs::remove_dir_all(&dir);
    let unreadable = check(&Inputs {
        flag: None,
        registry: None,
        unreadable: true,
        source: &fresh,
        machine: None,
        live: 99,
    });
    assert_eq!(
        (&unreadable.under_floor, &unreadable.over),
        (&None, &None),
        "admitted: {unreadable:?}"
    );
    let why = unreadable.uncapped.unwrap_or_default();
    assert!(why.contains("cannot be read") && why.contains("first-read-truncated.json"), "{why}");
}

/// `acpmux machine ls` asks `_acpmux/peers`, which reads the registry each call: an
/// unchanged file is parsed once, not once per call, and a rewrite is parsed again.
#[test]
fn an_unchanged_registry_is_parsed_once() {
    let dir = std::env::temp_dir().join(format!("acpmux-reg-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("machines.json");
    std::fs::write(&path, br#"{"machines":{"m":{"max_lanes":1}}}"#).unwrap();
    let mut last = None;
    let before = PARSES.with(|n| n.get());
    let first = read_registry_in(&mut last, &path, true).0.unwrap();
    for _ in 0..99 {
        let again = read_registry_in(&mut last, &path, true).0.unwrap();
        assert!(Arc::ptr_eq(&first, &again), "an unchanged registry shares its one parse");
    }
    assert_eq!(PARSES.with(|n| n.get()) - before, 1, "100 reads, 1 parse (was 100)");
    std::fs::write(&path, br#"{"machines":{"m":{"max_lanes":2},"n":{}}}"#).unwrap();
    let rewritten = read_registry_in(&mut last, &path, true).0.unwrap();
    assert_eq!(rewritten["machines"]["m"]["max_lanes"], 2);
    assert_eq!(PARSES.with(|n| n.get()) - before, 2, "a rewrite is read again");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_create_whose_session_runs_counts_once() {
    let (starting, made, gone) =
        (Arc::new(Making::default()), Arc::new(Making::default()), Arc::new(Making::default()));
    made.made.set("child".to_owned()).unwrap();
    gone.made.set("ended".to_owned()).unwrap();
    let live: std::collections::HashSet<&str> = ["parent", "child"].into();
    // parent, child (once, not again for its create), the create still starting,
    // and the create whose session is not live (yet, or any more).
    assert_eq!(counted(&live, &[starting, made, gone]), 4);
    assert_eq!(counted(&live, &[]), 2);
}

#[tokio::test]
async fn the_session_a_create_inserts_is_claimed_by_its_own_admission() {
    let admitting = Admitting::default();
    let made = Arc::new(Making::default());
    admitting.0.lock().unwrap().push(made.clone());
    let admitted = Admitted {
        admitting: &admitting,
        made: made.clone(),
        warning: None,
        placed: None,
        freed: None,
    };
    claim("outside");
    assert_eq!(made.made.get(), None, "a session inserted outside the create is not its");
    admitted.run(async { claim("mine") }).await;
    assert_eq!(made.made.get().map(String::as_str), Some("mine"));
    drop(admitted);
    assert!(admitting.0.lock().unwrap().is_empty(), "a dropped admission is no longer counted");
}

/// The four lane hosts as leo-workspace's registry has them.
fn registry() -> Value {
    json!({
        "origins": {
            "huge-blue": {"hostnames": ["huge-blue"]},
            "air-blue": {"hostnames": ["air-blue", "air-blue.local", "macbook-air"]},
        },
        "machines": {
            "huge-blue": {"lanes": {"max_lanes": 12}},
            "cmux16": {"lanes": {"max_lanes": 3}},
            "big-red": {"lanes": {"max_lanes": 6}},
            "air-blue": {"aliases": ["macbook-air"], "lanes": {"max_lanes": 3}},
            "cmux-lawrence": {},
        },
    })
}

#[test]
fn this_machine_is_found_by_name_alias_or_origin_hostname() {
    let r = registry();
    assert_eq!(machine_of(&r, None, "huge-blue").as_deref(), Some("huge-blue"));
    assert_eq!(machine_of(&r, None, "cmux16").as_deref(), Some("cmux16"));
    assert_eq!(machine_of(&r, None, "cmux16.local").as_deref(), Some("cmux16"));
    assert_eq!(machine_of(&r, None, "Air-Blue.local").as_deref(), Some("air-blue"));
    assert_eq!(machine_of(&r, None, "MacBook-Air").as_deref(), Some("air-blue"));
    assert_eq!(machine_of(&r, None, "somewhere-else"), None);
    assert_eq!(machine_of(&r, Some("huge-blue"), "air-blue").as_deref(), Some("huge-blue"));
    assert_eq!(machine_of(&r, Some("nowhere"), "huge-blue"), None);
}

#[test]
fn each_host_warns_at_its_own_max_lanes_and_never_refuses() {
    // huge-blue at its 12 refused the stall reconciler's PONG (2026-10-26):
    // a cap only warns.
    let r = registry();
    let source = Path::new("/r/fleet-registry.json");
    let at = |machine: &str, live| {
        check(&Inputs {
            flag: None,
            registry: Some(&r),
            unreadable: false,
            source,
            machine: Some(machine),
            live,
        })
    };
    let over = |machine: &str, live, max| {
        Some(OverCap { live, max, machine: machine.into(), source: source.into() })
    };
    for (machine, max) in [("huge-blue", 12), ("cmux16", 3), ("big-red", 6), ("air-blue", 3)] {
        let last = at(machine, max as usize - 1);
        assert_eq!((&last.under_floor, &last.over), (&None, &None), "{machine} under its cap");
        // Taking the last free slot is marked for the warm spare, and warns nothing.
        assert_eq!(last.last_slot, over(machine, max as usize - 1, max), "{machine} last slot");
        assert_eq!(at(machine, max as usize - 2), Verdict::default(), "{machine} has room");
        for live in [max as usize, 16] {
            let v = at(machine, live);
            assert_eq!(v.under_floor, None, "{machine} at {live}: a cap never refuses");
            assert_eq!(v.over, over(machine, live, max), "{machine} at {live}: warned");
        }
    }
    assert_eq!(at("cmux-lawrence", 50).over, None, "no lanes entry: no warning");
    let cap = over("cmux16", 16, 3).unwrap();
    let message = cap.warning(true, true, Some("placed on big-red: 31 GB RAM free"), false);
    assert!(
        message.contains("16 live sessions")
            && message.contains("cap of 3")
            && message.contains("lanes.max_lanes of cmux16 in /r/fleet-registry.json")
            && message.contains("started anyway")
            && message.contains("`acpmux new --machine auto` (placed on big-red: 31 GB RAM free)"),
        "the warning names the count, the cap, where it comes from and a host with room: {message}"
    );
    assert!(cap.warning(true, true, None, false).contains("No connected host has room"));
    let adding = cap.warning(true, true, None, true);
    assert!(
        adding.contains("No connected host has room") && adding.contains("machine is being added"),
        "with nowhere to go the fleet adds a machine: {adding}"
    );
    let web_adding = cap.warning(false, false, None, true);
    assert!(web_adding.contains("machine is being added") && !web_adding.contains("cmux16"));
    assert!(
        !cap.warning(true, true, Some("placed on big-red"), true).contains("being added"),
        "a host with room is suggested instead"
    );
    let peer = cap.warning(true, false, None, false);
    assert!(!peer.contains("connected host"), "a peer hears of no peer: {peer}");
    let web = cap.warning(false, false, None, false);
    assert!(!web.contains("/r/"), "a Web client learns no path: {web}");
    assert!(!web.contains("cmux16"), "nor the machine: {web}");
}

#[test]
fn one_lane_per_host_caps_at_one() {
    let mut r = registry();
    r["lane_place"] = json!({"one_lane_per_host": true});
    let source = Path::new("/r/fleet-registry.json");
    let at = |live| {
        check(&Inputs {
            flag: None,
            registry: Some(&r),
            unreadable: false,
            source,
            machine: Some("huge-blue"),
            live,
        })
    };
    assert_eq!(at(0).over, None, "the first lane fits");
    assert_eq!(at(1).over.map(|o| o.max), Some(1), "a second lane is over");
}

#[test]
fn the_flag_warns_alongside_the_cap_and_without_a_registry() {
    let r = registry();
    let source = Path::new("");
    let none = check(&Inputs {
        flag: None,
        registry: None,
        unreadable: false,
        source,
        machine: None,
        live: 99,
    });
    assert_eq!((none.under_floor, none.over), (None, None), "no registry: admitted");
    let stray = check(&Inputs {
        flag: None,
        registry: Some(&r),
        unreadable: false,
        source,
        machine: None,
        live: 99,
    });
    assert_eq!((stray.under_floor, stray.over), (None, None), "not a registry machine: admitted");
    let dir = std::env::temp_dir().join(format!("acpmux-admission-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let flag = dir.join("under-floor");
    std::fs::write(&flag, "").unwrap();
    let refusal = check(&Inputs {
        flag: Some(&flag),
        registry: None,
        unreadable: false,
        source,
        machine: None,
        live: 0,
    })
    .under_floor;
    assert_eq!(refusal, Some(UnderFloor { flag: flag.clone() }));
    let both = check(&Inputs {
        flag: Some(&flag),
        registry: Some(&r),
        unreadable: false,
        source,
        machine: Some("cmux16"),
        live: 6,
    });
    assert!(both.under_floor.is_some());
    assert_eq!(both.over.unwrap().max, 3);
    let floor = UnderFloor { flag: flag.clone() };
    assert!(floor.warning(true).contains(&flag.display().to_string()));
    assert!(!floor.warning(false).contains(&flag.display().to_string()));
    let missing = dir.join("absent");
    let verdict = check(&Inputs {
        flag: Some(&missing),
        registry: Some(&r),
        unreadable: false,
        source,
        machine: Some("huge-blue"),
        live: 0,
    });
    assert_eq!(verdict, Verdict::default());
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(start_paused = true)]
async fn auto_waits_for_the_provider_machine_join_but_falls_back_safely() {
    use crate::peer_states::{Observed, PeerStates};
    use crate::protocol::peer_state::MachineLink;
    use std::time::Duration;

    // A spawned wait needs a 'static borrow; the test leaks its two small tables.
    let states: &'static PeerStates = Box::leak(Box::default());
    let (sender, receiver) = tokio::sync::watch::channel(None);
    let task = tokio::spawn(wait_for_scale_up(
        receiver,
        states,
        states.subscribe(),
        Duration::from_secs(10),
    ));
    sender.send(Some(Some("new-machine".into()))).unwrap();
    states.register("other-machine", 1, Observed::new(MachineLink::Connected, None, None));
    tokio::task::yield_now().await;
    assert!(!task.is_finished(), "an unrelated peer does not satisfy the wait");
    states.register("new-machine", 1, Observed::new(MachineLink::Connected, None, None));
    assert!(task.await.unwrap(), "a connected machine is used for placement");

    let states: &'static PeerStates = Box::leak(Box::default());
    let (_sender, receiver) = tokio::sync::watch::channel(None);
    let joined = tokio::spawn(wait_for_scale_up(
        receiver,
        states,
        states.subscribe(),
        Duration::from_secs(10),
    ));
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(10)).await;
    assert!(!joined.await.unwrap(), "the bound falls back to the existing over-cap start");

    let states = PeerStates::default();
    let (sender, receiver) = tokio::sync::watch::channel(None);
    let _ = sender.send(Some(None));
    let failed =
        wait_for_scale_up(receiver, &states, states.subscribe(), Duration::from_secs(1)).await;
    assert!(!failed, "a provider failure falls back immediately");

    assert!(!should_wait_for_scale_up(false, true), "an explicit machine never waits");
    assert!(should_wait_for_scale_up(true, true), "a movable create waits with no room");
    assert!(!should_wait_for_scale_up(true, false), "a peer with room takes it at once");
}

fn agent_ask(person: bool, force: bool) -> Ask<'static> {
    Ask {
        force,
        can_force: true,
        person,
        chief: false,
        name: None,
        who: "test",
        local: true,
        peers: true,
        redirect: false,
        auto: false,
        waiting: None,
        harness: None,
        caller: Some("lane-session"),
    }
}

/// Opted in, past the cap and saturated, a create no person asked for is held; a calm host
/// past its count only warns (the caller checks `over` first).
#[test]
fn an_over_cap_saturated_host_holds_a_create_no_person_asked_for() {
    assert!(holds_saturated(true, true, &agent_ask(false, false), false));
    // Off (the default), it only warns.
    assert!(!holds_saturated(false, true, &agent_ask(false, false), false));
    // A count alone on a calm host only warns.
    assert!(!holds_saturated(true, false, &agent_ask(false, false), false));
    // A person's own start, a forced one, and one a peer or a filler's room took go ahead.
    assert!(!holds_saturated(true, true, &agent_ask(true, false), false));
    assert!(!holds_saturated(true, true, &agent_ask(false, true), false));
    assert!(!holds_saturated(true, true, &agent_ask(false, false), true));
}

/// Leo, 2026-12-09: "i dont think the chief should be limited like this. it should be granted an
/// exception". Past the cap with the host saturated and the hold on, the Chief's own session is
/// admitted (and logged as exempt); an ordinary agent's create is still refused.
#[test]
fn the_chief_is_admitted_at_cap_and_saturated_and_an_ordinary_session_is_still_refused() {
    let chief = Ask { chief: true, caller: None, ..agent_ask(false, false) };
    assert!(!holds_saturated(true, true, &chief, false), "the Chief is never held");
    assert!(chief_exempt(true, true, &chief, false), "and its admission is logged as exempt");
    let ordinary = agent_ask(false, false);
    assert!(holds_saturated(true, true, &ordinary, false), "an ordinary create is still refused");
    assert!(!chief_exempt(true, true, &ordinary, false));
    // Nothing to log where the hold would not have refused anyway.
    assert!(!chief_exempt(false, true, &chief, false), "hold off");
    assert!(!chief_exempt(true, false, &chief, false), "host calm");
    assert!(!chief_exempt(true, true, &chief, true), "moved to a peer");
}

/// The Chief's own session declares `cmux.chief` in its create's tags (optchat-chief
/// `session_meta`); its children and every other create do not, and a blank home is no Chief.
#[test]
fn only_a_create_tagged_as_the_chiefs_own_session_asks_as_the_chief() {
    let chief =
        json!({"_meta": {"acpmux": {"tags": {"cmux.chief": "home", "cmux.chief.role": "turn"}}}});
    assert!(chief_asked(&chief));
    let child =
        json!({"_meta": {"acpmux": {"tags": {"mux.parent": "home", "priority": "interactive"}}}});
    assert!(!chief_asked(&child));
    assert!(!chief_asked(&json!({"_meta": {"acpmux": {"tags": {"cmux.chief": "  "}}}})));
    assert!(!chief_asked(&json!({"_meta": {"acpmux": {}}})));
    assert!(!chief_asked(&json!({})));
}

/// The hold is off unless the registry or the environment turns it on; `0` wins over both.
#[test]
fn the_saturated_hold_is_off_unless_opted_in() {
    let none = |_: &str| None;
    let env = |v: &'static str| move |k: &str| (k == SATURATED_HOLD_ENV).then(|| v.to_owned());
    let on = json!({"lane_place": {"hold_saturated": true}});
    let off = json!({"lane_place": {}});
    assert!(!saturated_hold_on(None, None, none));
    assert!(!saturated_hold_on(Some(&off), None, none));
    assert!(saturated_hold_on(Some(&on), None, none));
    assert!(saturated_hold_on(Some(&off), None, env("1")));
    assert!(!saturated_hold_on(Some(&on), None, env("0")));
}

/// A person's Mac turns the hold on in its own registry record while the fleet stays
/// warn-only, so daemon-side creates (fork, offer_session, sessions_new) that never pass
/// the shim are held past its cap there (2026-12-09). Its own `false` wins over
/// a fleet-wide `true`; another machine keeps the fleet setting; env `0` still wins.
#[test]
fn a_hosts_own_record_turns_the_saturated_hold_on() {
    let none = |_: &str| None;
    let env0 = |k: &str| (k == SATURATED_HOLD_ENV).then(|| "0".to_owned());
    let reg = json!({
        "lane_place": {},
        "machines": {
            "person-mac": {"lanes": {"max_lanes": 16, "hold_saturated": true}},
            "fleet-host": {"lanes": {"max_lanes": 12}}
        }
    });
    assert!(saturated_hold_on(Some(&reg), Some("person-mac"), none));
    assert!(!saturated_hold_on(Some(&reg), Some("fleet-host"), none));
    assert!(!saturated_hold_on(Some(&reg), None, none));
    assert!(!saturated_hold_on(Some(&reg), Some("person-mac"), env0));
    let fleet_on = json!({
        "lane_place": {"hold_saturated": true},
        "machines": {"quiet": {"lanes": {"hold_saturated": false}}, "other": {"lanes": {}}}
    });
    assert!(!saturated_hold_on(Some(&fleet_on), Some("quiet"), none));
    assert!(saturated_hold_on(Some(&fleet_on), Some("other"), none));
}

/// Only the saturated hold's refusal is queued for a slot; any other refusal is final.
#[test]
fn only_the_saturated_refusal_waits_for_a_slot() {
    let held =
        saturated_refusal(32, "a claude session costs 3.00 cores", "saturated:cpu", None, false);
    assert!(is_slot_refusal(&held));
    let note = slot_note(&held);
    assert_eq!(note["queued"], json!(true));
    assert_eq!(note["live"], json!(32));
    assert_eq!(note["cost"], json!("a claude session costs 3.00 cores"));
    assert!(!is_slot_refusal(&RpcError::internal("x".to_string())));
}

/// The refusal names the host, why it is saturated, what the session costs against the room and
/// where to start instead; no cap.
#[test]
fn the_saturated_refusal_names_the_next_step() {
    for (peer, scaling, want) in [
        (Some("peer-3"), false, "acpmux new --machine peer-3"),
        (None, true, "a machine is being added"),
        (None, false, "no connected host has room"),
    ] {
        let e = saturated_refusal(
            64,
            "a claude session costs 3.00 cores",
            "saturated:cpu",
            peer,
            scaling,
        );
        let text = e.message.clone();
        assert!(text.contains("saturated:cpu"), "{text}");
        assert!(text.contains("a claude session costs 3.00 cores"), "{text}");
        assert!(text.contains("64 live sessions"), "{text}");
        assert!(!text.contains("cap of"), "{text}");
        assert!(text.contains(want), "{text}");
        assert!(text.contains("--force-admit"), "{text}");
        let data = e.data.clone().unwrap();
        assert_eq!(data["reason"], json!(REASON));
        assert_eq!(data["suggestedHost"], json!(peer));
    }
}

/// Leo 2026-11-21: "lanes dont count if they are idle and out of usage".
#[test]
fn an_idle_session_whose_lane_failed_holds_no_lane() {
    let usage_limit = json!({"status": "ready", "updatedAt": 9, "createdAt": 1,
        "lastTurn": {"endedAt": 8, "status": "failed",
                     "errorText": "You've hit your usage limit"}});
    assert!(lane_failed(&usage_limit));
    assert!(idle_dead_lane(SessionStatus::Ready, || lane_failed(&usage_limit)));
    // An agent host still runs it after a restart: idle, its lane dead, not counted.
    assert!(idle_dead_lane(SessionStatus::Idle, || true));
    assert!(idle_dead_lane(SessionStatus::Disconnected, || true));
    // Inside a turn it holds its lane whatever its lane says, and is never asked.
    assert!(!idle_dead_lane(SessionStatus::Running, || panic!("asked mid-turn")));
    assert!(!idle_dead_lane(SessionStatus::Waiting, || panic!("asked mid-turn")));
    // A lane whose last turn completed, or that waits on a person, still counts.
    let done = json!({"status": "ready", "lastTurn": {"endedAt": 8, "status": "completed"}});
    assert!(!lane_failed(&done));
    assert!(!idle_dead_lane(SessionStatus::Ready, || lane_failed(&done)));
    let asking = json!({"status": "ready", "pendingPermissions": 1,
        "lastTurn": {"endedAt": 8, "status": "failed"}});
    assert!(!lane_failed(&asking));
    assert!(!idle_dead_lane(SessionStatus::Ready, || lane_failed(&asking)));
}

/// Admission counts real load, not every resident harness (`residency::parked`): a chat done for
/// hours, or waiting hours on a person's answer, takes no lane, as a hibernated one takes none; a
/// chat used lately, one with a turn running, or one with something queued still does. Before,
/// One Mac refused every new session with 41 counted against a cap of 16, most of them done
/// for 7 to 20 hours and one waiting on a permission for 77 hours (2026-12-12).
#[tokio::test]
async fn a_chat_done_or_waiting_for_hours_does_not_count_toward_the_cap() {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let chat = || async {
        let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
        hub.new_session(req).await.unwrap()
    };
    let (fresh, done, asking, asked_now) = (chat().await, chat().await, chat().await, chat().await);
    let now = crate::store::now_ms();
    let hours_ago = now - 3 * 3_600_000;
    for (s, ended) in
        [(&fresh, now), (&done, hours_ago), (&asking, hours_ago), (&asked_now, hours_ago)]
    {
        hub.set_status(s, NotWaiting::Ready);
        s.edit_meta_for_test(|m| {
            m.last_turn = Some(json!({"endedAt": ended, "status": "completed"}));
        });
    }
    // Waiting on the person's answer: one for hours, one since now.
    for (s, since) in [(&asking, hours_ago), (&asked_now, now)] {
        s.meta.lock().unwrap().status = SessionStatus::Waiting;
        s.input_since.store(since, Ordering::SeqCst);
    }
    let none = std::collections::HashSet::new();
    assert_eq!(
        hub.live_sessions(&[], &none).0,
        2,
        "the chat used now and the one asked now; never the one done for hours or waiting for hours"
    );
    hub.shutdown_all().await;
}

/// An agent host (max_lanes 12, max_cpu_fraction 0.5) ran 23 live lanes on 2026-12-16 with its swap
/// nearly full: a start straight to the daemon met no cap. At or past the cap a create is held
/// unless the host measures as not slowing down, as cmux-infra's `lane_admission.cap_lifted`.
#[test]
fn a_create_past_the_lane_cap_is_held_unless_the_host_is_not_slowing() {
    let lanes = json!({"max_lanes": 12, "max_cpu_fraction": 0.5});
    let health = |load: f64| json!({"pressure": {"load1": load, "cores": 15.0}});
    // load 12 on 15 cores is 0.8 a core, over its 0.5: held.
    let why = cap::held_why(Some(&lanes), &health(12.0), false, true);
    assert!(why.as_deref().is_some_and(|w| w.contains("0.80 a core")), "{why:?}");
    // quiet (load 3 on 15 cores), not saturated, room for one more: the cap lifts.
    assert_eq!(cap::held_why(Some(&lanes), &health(3.0), false, true), None);
    // saturated, or no room for one more, or load unread: held.
    assert!(cap::held_why(Some(&lanes), &health(3.0), true, true).is_some());
    assert!(cap::held_why(Some(&lanes), &health(3.0), false, false).is_some());
    assert!(cap::held_why(Some(&lanes), &json!({}), false, true).is_some());
    // no declared fraction: the slowing line is 2 a core.
    assert_eq!(cap::held_why(None, &health(25.0), false, true), None);
    assert!(cap::held_why(None, &health(30.0), false, true).is_some());
}

/// The cap's hold is on for every registry machine; its own `hold_saturated: false` or env `0`
/// turns it off. Its refusal waits in the slot queue like the saturated hold's.
#[test]
fn the_lane_cap_hold_is_on_and_its_refusal_waits_for_a_slot() {
    let none = |_: &str| None;
    let env0 = |k: &str| (k == SATURATED_HOLD_ENV).then(|| "0".to_owned());
    let reg = json!({"machines": {
        "lane-host": {"lanes": {"max_lanes": 12}},
        "quiet": {"lanes": {"max_lanes": 12, "hold_saturated": false}}
    }});
    assert!(cap::hold_on(Some(&reg), Some("lane-host"), none));
    assert!(!cap::hold_on(Some(&reg), Some("quiet"), none));
    assert!(!cap::hold_on(Some(&reg), Some("lane-host"), env0));
    let held = cap::refusal(23, 12, "its load is 0.80 a core, at or over 0.5", None, false);
    assert!(is_slot_refusal(&held));
    let note = slot_note(&held);
    assert_eq!(note["queued"], json!(true));
    assert_eq!(note["maxLanes"], json!(12));
    assert!(note["warning"].as_str().unwrap().contains("lane cap"), "{note}");
}

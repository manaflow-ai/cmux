use super::*;
use serde_json::json;

const NOW: u64 = 1_800_000_000_000;
const MIN: u64 = 60_000;

#[test]
fn dead_reads_like_lane_deaths() {
    let gone = json!({"status": "disconnected", "updatedAt": NOW - MIN});
    assert_eq!(dead_why(&gone, NOW, GRACE_MS).unwrap().why, "its agent stopped");
    assert!(dead_why(&json!({"status": "failed"}), NOW, GRACE_MS).is_some());
    assert!(dead_why(&json!({"status": "closed", "stuckSince": 1}), NOW, GRACE_MS).is_none());
    assert!(dead_why(&json!({"status": "idle"}), NOW, GRACE_MS).is_none());
    // Unreachable and stuck wait out the grace; seconds read as seconds.
    let away = |ago| json!({"status": "unreachable", "lastSeen": NOW - ago});
    assert!(dead_why(&away(5 * MIN), NOW, GRACE_MS).is_none());
    let d = dead_why(&away(11 * MIN), NOW, GRACE_MS).unwrap();
    assert!(d.host_down);
    let stuck = json!({"status": "running", "stuckSince": (NOW - 12 * MIN) / 1000});
    assert_eq!(dead_why(&stuck, NOW, GRACE_MS).unwrap().why, "it is stuck");
    assert!(dead_why(&json!({"status": "unreachable"}), NOW, GRACE_MS).is_none());
}

#[test]
fn fresh_host_no_progress_starts_the_existing_death_route() {
    let health = json!({"progressSessions": 2, "progressAgeMs": 11 * MIN});
    let since =
        no_progress_since(&health, NOW, NOW, 2 * MIN, GRACE_MS).expect("stale active turns");
    assert_eq!(since, NOW - 11 * MIN);

    let row = json!({"name": "lane-a", "status": "running", "stuckSince": since,
                     "tags": {"spawnedBy": "coord"}});
    let mut watch = Watch::default();
    let notices = watch.pass([("k", "vm-1", &row)], NOW, GRACE_MS, |_| true, |_| false);
    assert_eq!(notices.len(), 1);
    assert_eq!(notices[0].route, Route::Restart { number: 1 });
}

#[test]
fn no_progress_is_unknown_without_a_fresh_non_overloaded_signal() {
    let active = json!({"progressSessions": 2, "progressAgeMs": 9 * MIN});
    assert!(no_progress_since(&active, NOW, NOW, 2 * MIN, GRACE_MS).is_none());
    assert!(
        no_progress_since(&json!({"progressSessions": 2}), NOW, NOW, 2 * MIN, GRACE_MS).is_none()
    );
    assert!(
        no_progress_since(
            &json!({"progressSessions": 2, "progressAgeMs": 11 * MIN}),
            NOW - 11 * MIN,
            NOW,
            2 * MIN,
            GRACE_MS,
        )
        .is_none()
    );
    assert!(
        no_progress_since(
            &json!({"cpus": 4, "load": [4.0], "progressSessions": 2, "progressAgeMs": 11 * MIN}),
            NOW,
            NOW,
            2 * MIN,
            GRACE_MS,
        )
        .is_none()
    );
}

#[test]
fn no_progress_requires_health_younger_than_two_intervals() {
    let health = json!({"progressSessions": 1, "progressAgeMs": 11 * MIN});
    assert!(no_progress_since(&health, NOW + 1, NOW, 2 * MIN, GRACE_MS).is_none());
    assert!(no_progress_since(&health, NOW - 2 * MIN + 1, NOW, 2 * MIN, GRACE_MS).is_some());
    assert!(no_progress_since(&health, NOW - 2 * MIN, NOW, 2 * MIN, GRACE_MS).is_none());
}

#[test]
fn an_unreachable_row_does_not_say_its_machine_is_down() {
    let row = json!({"status": "unreachable", "lastSeen": NOW - 11 * MIN});
    let dead = dead_why(&row, NOW, GRACE_MS).expect("past the grace");
    assert!(dead.host_down);
    assert!(!dead.why.contains("does not answer"), "{}", dead.why);
    assert!(dead.why.contains("route"), "{}", dead.why);
    let step = step_line(&Route::StartHost, "vm-1/lane");
    assert!(step.contains("repair") && step.contains("route"), "{step}");
}

#[test]
fn parent_is_the_first_tag_then_parent_id() {
    let row = json!({"tags": {"spawnedBy": {"value": "coord"}, "lane.reportsTo": "x"}});
    assert_eq!(parent_of(&row).as_deref(), Some("coord"));
    let row = json!({"tags": {"mux.parent": " ", "lane.reportsTo": "lead"}});
    assert_eq!(parent_of(&row).as_deref(), Some("lead"));
    assert_eq!(parent_of(&json!({"parentId": "p1"})).as_deref(), Some("p1"));
    assert_eq!(parent_of(&json!({"tags": {}})), None);
}

#[test]
fn a_death_is_told_once_and_again_after_it_lived() {
    let dead = json!({"name": "lane-a", "status": "disconnected", "updatedAt": NOW - MIN,
                      "tags": {"spawnedBy": "coord"}});
    let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
    let mut w = Watch::default();
    let n = w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |p| p == "coord", |_| false);
    assert_eq!(n.len(), 1);
    assert_eq!(n[0].route, Route::Restart { number: 1 });
    assert!(n[0].text(NOW).contains("`acpmux session restart vm-1/lane-a`"));
    // Not sent: told again next pass. Sent: quiet.
    assert_eq!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).len(), 1);
    w.told(&n[0]);
    assert!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
    // Alive, then dead again: a new death.
    assert!(w.pass([("k", "vm-1", &alive)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
    assert_eq!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).len(), 1);
}

#[test]
fn the_third_death_in_an_hour_hands_over_instead_of_restarting() {
    let dead = |at: u64| {
        json!({"name": "lane-a", "status": "disconnected",
        "updatedAt": at, "tags": {"spawnedBy": "coord"}})
    };
    let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
    // Three deaths 20 min apart; each lives again in between.
    let run = |w: &mut Watch| {
        let mut out = Vec::new();
        for i in 0..3u64 {
            let at = NOW + i * 20 * MIN;
            let n = w.pass([("k", "vm-1", &dead(at))], at + MIN, GRACE_MS, |_| true, |_| false);
            w.told(&n[0]);
            out.push((n[0].deaths, n[0].route.clone()));
            // The same death read on later passes is not a second one.
            assert!(
                w.pass([("k", "vm-1", &dead(at))], at + 2 * MIN, GRACE_MS, |_| true, |_| false)
                    .is_empty()
            );
            assert!(
                w.pass([("k", "vm-1", &alive)], at + 3 * MIN, GRACE_MS, |_| true, |_| false)
                    .is_empty()
            );
        }
        out
    };
    let on = run(&mut Watch::new(MAX_DEATHS));
    assert_eq!(on[0], (1, Route::Restart { number: 1 }));
    assert_eq!(on[1], (2, Route::Restart { number: 1 }));
    let (deaths, last) = &on[2];
    assert_eq!(*deaths, 3);
    let Route::Handoff { why, after } = last else { panic!("{last:?}") };
    assert_eq!(*after, crate::death_route::Ending::Intensity);
    assert!(why.contains("died 3 times in 60 min"), "{why}");
    assert!(step_line(last, "vm-1/lane-a").starts_with("hand its work over: it died 3"));
    // Off (the default): counted the same, restarted as before.
    let off = run(&mut Watch::new(0));
    assert_eq!(off[2], (3, Route::Restart { number: 1 }));
}

#[test]
fn deaths_past_the_window_are_forgotten() {
    let dead = |at: u64| {
        json!({"status": "failed", "updatedAt": at,
        "tags": {"spawnedBy": "coord"}})
    };
    let alive = json!({"status": "idle", "tags": {"spawnedBy": "coord"}});
    let mut w = Watch::new(MAX_DEATHS);
    // A death every 40 min: never 3 within 60 min.
    for i in 0..6u64 {
        let at = NOW + i * 40 * MIN;
        let n = w.pass([("k", "vm-1", &dead(at))], at + MIN, GRACE_MS, |_| true, |_| false);
        assert!(n[0].deaths <= 2, "{}", n[0].deaths);
        assert_eq!(n[0].route, Route::Restart { number: 1 });
        w.told(&n[0]);
        w.pass([("k", "vm-1", &alive)], at + 2 * MIN, GRACE_MS, |_| true, |_| false);
    }
    // A day later nothing of it is kept.
    w.pass(std::iter::empty(), NOW + 24 * 60 * MIN, GRACE_MS, |_| true, |_| false);
    assert!(w.deaths.is_empty());
}

#[test]
fn a_starter_on_another_machine_is_not_told_here() {
    let dead = json!({"status": "failed", "tags": {"spawnedBy": "elsewhere"}});
    let mut w = Watch::default();
    assert!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |p| p == "coord", |_| false).is_empty());
    let orphan = json!({"status": "failed"});
    assert!(w.pass([("k", "vm-1", &orphan)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
}

/// A link this daemon closed because nothing used it (`peer_demand.rs` `idle_ended`) leaves
/// the peer's rows `unreachable` until the next use dials it again. That machine is fine:
/// its lanes are not told dead, ten minutes after every idle close (chief-subagents-2,
/// 2026-11-27: six false deaths in four hours). A real outage, and a lane that died before
/// the link went idle, are still told.
#[test]
fn an_idle_closed_link_is_not_a_dead_machine() {
    let away = json!({"name": "lane-a", "status": "unreachable", "lastSeen": NOW - 11 * MIN,
                      "tags": {"spawnedBy": "coord"}});
    let failed = json!({"name": "lane-b", "status": "failed", "tags": {"spawnedBy": "coord"}});
    let mut w = Watch::default();
    let idle = |h: &str| h == "vm-1";
    assert!(w.pass([("k", "vm-1", &away)], NOW, GRACE_MS, |_| true, idle).is_empty());
    assert_eq!(w.pass([("k2", "vm-1", &failed)], NOW, GRACE_MS, |_| true, idle).len(), 1);
    // The same row on a machine whose link dropped on its own is a dead machine.
    assert_eq!(w.pass([("k", "vm-2", &away)], NOW, GRACE_MS, |_| true, idle).len(), 1);
}

/// 2026-11-30: cosmic-gray told lanes on three lane VMs dead ("has not heard
/// from its machine") while `lane_failover` found them alive by another route. A row that reads
/// `unreachable` is a dead machine only when every route is silent: the mesh hub's heartbeat
/// (`answers_elsewhere`) and a peer daemon that still lists the machine's rows alive.
#[test]
fn a_machine_another_route_hears_is_not_dead() {
    let away = |n: &str| {
        json!({"name": n, "status": "unreachable", "lastSeen": NOW - 11 * MIN,
               "tags": {"spawnedBy": "coord"}})
    };
    let (a, b) = (away("lane-a"), away("lane-b"));
    let live = json!({"name": "lane-c", "status": "running", "tags": {"spawnedBy": "coord"}});
    // The hub heard vm-16's heartbeat: its route is down, not the machine.
    let hub = |h: &str| h == "vm-16";
    let mut w = Watch::default();
    assert!(w.pass([("k", "vm-16", &a)], NOW, GRACE_MS, |_| true, hub).is_empty());
    // Another daemon's row of vm-63 reads alive: the machine answers.
    let rows = [("k1", "vm-63", &b), ("k2", "vm-63", &live)];
    assert!(w.pass(rows, NOW, GRACE_MS, |_| true, |_| false).is_empty());
    // Every route silent: still a dead machine, told once.
    let n = w.pass([("k", "vm-35", &a)], NOW, GRACE_MS, |_| true, hub);
    assert_eq!(n.len(), 1);
    assert_eq!(n[0].dead.why, UNREACHABLE_WHY);
}

/// 2026-11-28 06:18Z: a daemon whose own links dropped told four lanes on answering
/// machines dead. Machines that fail together are one outage, said once; one machine down
/// alone is still a dead machine.
#[test]
fn many_machines_down_at_once_are_one_outage_not_many_deaths() {
    let away = |h: &str| {
        json!({"name": format!("lane-{h}"), "status": "unreachable", "lastSeen": NOW - 11 * MIN,
               "tags": {"spawnedBy": "coord"}})
    };
    let up = json!({"name": "lane-up", "status": "idle", "tags": {"spawnedBy": "coord"}});
    let hosts = ["vm-1", "vm-2", "vm-3", "vm-4"];
    let rows: Vec<(String, Value)> = hosts.iter().map(|h| (h.to_string(), away(h))).collect();
    let mut w = Watch::default();
    let pass = |w: &mut Watch, rows: &[(String, Value)], extra: &Value| {
        let mut all: Vec<(&str, &str, &Value)> =
            rows.iter().map(|(h, v)| (h.as_str(), h.as_str(), v)).collect();
        all.push(("ok-key", "vm-ok", extra));
        w.pass(all, NOW, GRACE_MS, |_| true, |_| false)
    };
    assert!(pass(&mut w, &rows, &up).is_empty(), "no death told");
    assert_eq!(w.outage_began(), Some((4, 5)));
    assert!(pass(&mut w, &rows, &up).is_empty());
    assert_eq!(w.outage_began(), None, "said once while it lasts");
    // Three machines down of five is not enough; neither is half of a crowd.
    let mut w = Watch::default();
    assert_eq!(pass(&mut w, &rows[..3], &up).len(), 3);
    assert_eq!(w.outage_began(), None);
    // Four down among many that answer is four dead machines.
    let many: Vec<(String, Value)> =
        (0..20).map(|i| (format!("ok-{i}"), up.clone())).chain(rows.iter().cloned()).collect();
    let mut w = Watch::default();
    assert_eq!(pass(&mut w, &many, &up).len(), 4);
    assert_eq!(w.outage_began(), None);
    // The links return: a machine still down after the outage is told.
    let mut w = Watch::default();
    assert!(pass(&mut w, &rows, &up).is_empty());
    assert_eq!(pass(&mut w, &rows[..1], &up).len(), 1);
    assert_eq!(w.outage_began(), None);
}

/// cosmic-gray 2026-11-28 23:06Z: a daemon that started after one wedged for 14 h loaded
/// every peer's rows `unreachable` with a `lastSeen` hours old, and its first pass, before
/// the links were back, told 19 lanes on answering machines dead. A machine is down for a
/// daemon from when it started; one still down a grace later is told.
#[test]
fn a_restart_does_not_read_its_cached_rows_as_dead_machines() {
    let away = json!({"name": "lane-a", "status": "unreachable", "lastSeen": NOW - 14 * 60 * MIN,
                      "tags": {"spawnedBy": "coord"}});
    let failed = json!({"name": "lane-b", "status": "failed", "updatedAt": NOW - 60 * MIN,
                        "tags": {"spawnedBy": "coord"}});
    let mut w = Watch::default().born_at(NOW - MIN);
    let rows = |w: &mut Watch, at: u64| {
        w.pass([("k", "vm-1", &away), ("k2", "vm-2", &failed)], at, GRACE_MS, |_| true, |_| false)
    };
    // A minute after the start: the agent that failed is told, the machine is not yet.
    let n = rows(&mut w, NOW);
    assert_eq!(n.iter().map(|n| n.key.as_str()).collect::<Vec<_>>(), ["k2"]);
    w.told(&n[0]);
    assert!(rows(&mut w, NOW + 8 * MIN).is_empty());
    // Still down a grace after the start: a dead machine, with its real `lastSeen`.
    let n = rows(&mut w, NOW + 9 * MIN);
    assert_eq!(n.len(), 1);
    assert_eq!(n[0].dead.since_ms, NOW - 14 * 60 * MIN);
    assert!(n[0].dead.host_down);
    // A watch with no start set reads `lastSeen` as before.
    assert_eq!(
        Watch::default().pass([("k", "vm-1", &away)], NOW, GRACE_MS, |_| true, |_| false).len(),
        1
    );
}

/// hetzner-2 2026-11-28 02:28Z to 07:57Z: two `disconnected` lanes whose `updatedAt` moved
/// were told to their starter every minute (649 notices). A row that stays dead is one death,
/// told once and counted once; it lives again and dies again for a second.
#[test]
fn a_dead_row_whose_time_moves_is_one_death() {
    let dead = |at: u64| {
        json!({"name": "lane-a", "status": "disconnected", "updatedAt": at,
               "tags": {"spawnedBy": "coord"}})
    };
    let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
    let mut w = Watch::new(MAX_DEATHS);
    let n = w.pass([("k", "vm-1", &dead(NOW))], NOW, GRACE_MS, |_| true, |_| false);
    assert_eq!(n.len(), 1);
    w.told(&n[0]);
    for i in 1..10u64 {
        let at = NOW + i * MIN;
        let again = w.pass([("k", "vm-1", &dead(at))], at, GRACE_MS, |_| true, |_| false);
        assert!(again.is_empty(), "pass {i}: {again:?}");
    }
    // Not yet told: the retry carries the first `since`, so its prompt id is the same.
    let mut w2 = Watch::new(MAX_DEATHS);
    let first = w2.pass([("k", "vm-1", &dead(NOW))], NOW, GRACE_MS, |_| true, |_| false);
    let retry =
        w2.pass([("k", "vm-1", &dead(NOW + MIN))], NOW + MIN, GRACE_MS, |_| true, |_| false);
    assert_eq!(first[0].prompt_id(), retry[0].prompt_id());
    assert_eq!(retry[0].deaths, 1, "one death, not one a move");
    // Alive, then dead again: the second death is told.
    assert!(
        w.pass([("k", "vm-1", &alive)], NOW + 11 * MIN, GRACE_MS, |_| true, |_| false).is_empty()
    );
    let n = w.pass(
        [("k", "vm-1", &dead(NOW + 12 * MIN))],
        NOW + 12 * MIN,
        GRACE_MS,
        |_| true,
        |_| false,
    );
    assert_eq!(n.len(), 1);
    assert_eq!(n[0].deaths, 2);
}

#[test]
fn a_machine_down_within_the_grace_asks_it_to_start() {
    let dead = Dead { why: UNREACHABLE_WHY, since_ms: NOW - 11 * MIN, host_down: true };
    // Past the 10 min watch grace but within the 20 min host grace recovery uses.
    let r = route_of("k", "vm-1", &dead, NOW, 20 * MIN, 1, MAX_DEATHS);
    // `route_of` reads a down host as startable (#61428), so within the grace the starter
    // is told to start it, not "nothing to do"; #61325 had expected `Route::None` for the
    // code before #61428, and the two merged into a red.
    assert_eq!(r, Route::StartHost);
}

/// The watch read its rows every minute even with none to read (daemon_idle on the fleet,
/// 2026-11-29: `lane-death-watch` ran at 60 s in a daemon with no peers). With no change, the
/// rows can only come to read dead when a `lastSeen` or `stuckSince` grace ends: the watch sleeps
/// until the first of those, and with none it has no deadline at all.
#[test]
fn idle_wake_the_watch_sleeps_until_the_first_grace_ends_and_with_none_has_no_deadline() {
    let watch = Watch::new(MAX_DEATHS).born_at(NOW - 2 * MIN);
    assert_eq!(watch.next_due([], NOW, GRACE_MS), None, "no rows: nothing can come to read dead");
    let running = json!({"status": "running"});
    let gone = json!({"status": "disconnected", "updatedAt": NOW - MIN});
    let closed = json!({"status": "closed", "stuckSince": NOW - MIN});
    assert_eq!(watch.next_due([&running, &gone, &closed], NOW, GRACE_MS), None);
    // Away 1 min (seen after this daemon started): dead at its grace from then.
    let away = json!({"status": "unreachable", "lastSeen": NOW - MIN});
    assert_eq!(watch.next_due([&away], NOW, GRACE_MS), Some(NOW - MIN + GRACE_MS));
    // Away since before this daemon started: its grace counts from the start.
    let long_away = json!({"status": "unreachable", "lastSeen": NOW - 30 * MIN});
    assert_eq!(watch.next_due([&long_away], NOW, GRACE_MS), Some(NOW - 2 * MIN + GRACE_MS));
    // Stuck in seconds, as the rows say it; the first grace to end wins.
    let stuck = json!({"status": "running", "stuckSince": (NOW - 9 * MIN) / 1000});
    assert_eq!(watch.next_due([&away, &stuck], NOW, GRACE_MS), Some(NOW - 9 * MIN + GRACE_MS));
    // Past its grace already: read dead by this pass, so no deadline of its own.
    let stuck_long = json!({"status": "running", "stuckSince": NOW - 11 * MIN});
    assert_eq!(watch.next_due([&stuck_long], NOW, GRACE_MS), None);
    let away_unseen = json!({"status": "unreachable"});
    assert_eq!(watch.next_due([&away_unseen], NOW, GRACE_MS), None, "never seen: never reads dead");
}

/// A lane whose link went stale, read over a second route: a machine that answers is degraded
/// (no death told), one the probe found silent is dead, and one no probe could read is unknown,
/// never dead (a probe with no data must not read as a valid zero).
#[test]
fn a_second_route_reads_degraded_dead_or_unknown_never_absent_as_dead() {
    let away = |n: &str| {
        json!({"name": n, "status": "unreachable", "lastSeen": NOW - 11 * MIN,
               "tags": {"spawnedBy": "coord"}})
    };
    let failed = json!({"name": "lane-f", "status": "failed", "tags": {"spawnedBy": "coord"}});
    let (a, b, c) = (away("lane-a"), away("lane-b"), away("lane-c"));
    let mut w = Watch::default();
    let rows = [
        ("ka", "vm-up", &a),
        ("kb", "vm-down", &b),
        ("kc", "vm-dark", &c),
        ("kf", "vm-up", &failed),
    ];
    let n = w.pass(rows, NOW, GRACE_MS, |_| true, |_| false);
    let rows_told = n.iter().filter(|n| n.dead.host_down).count();
    assert_eq!(rows_told, 2, "vm-up has a row that reads (failed), so its stale link is not down");
    let probe = |h: &str| match h {
        "vm-up" => SecondRoute::Answers,
        "vm-down" => SecondRoute::Silent,
        _ => SecondRoute::Unknown,
    };
    let out = second_route_verdict(n, probe);
    let by = |h: &str| out.iter().find(|n| n.host == h).cloned();
    // Stale link, machine answers elsewhere: degraded, nothing told for it.
    assert!(out.iter().all(|n| !(n.host == "vm-up" && n.dead.host_down)));
    // Every route silent: dead, with the death line.
    let down = by("vm-down").expect("dead machine told");
    assert_eq!(down.dead.why, UNREACHABLE_WHY);
    assert!(down.text(NOW).starts_with("[lane death]"), "{}", down.text(NOW));
    // No probe had data: unknown, never told as a death.
    let dark = by("vm-dark").expect("unknown still told");
    assert_eq!(dark.dead.why, UNKNOWN_WHY);
    let t = dark.text(NOW);
    assert!(t.starts_with("[lane unknown]") && !t.contains("died"), "{t}");
    // A lane whose agent failed is a death whatever its machine's routes say.
    assert!(out.iter().any(|n| n.key == "kf"));

    // A stale link the second route answers, alone: nothing told.
    let only = w.pass([("ka2", "vm-up2", &a)], NOW, GRACE_MS, |_| true, |_| false);
    assert_eq!(only.len(), 1);
    assert!(second_route_verdict(only, |_| SecondRoute::Answers).is_empty());
}

#[test]
fn a_silent_machine_whose_last_reading_was_overloaded_reads_overloaded_not_dead() {
    // 2026-11-30T20:15:00Z: a 32-core lane VM at load 147.
    let at = 1_796_069_700_000;
    let busy = json!({"cpus": 32, "load": [147.2, 120.0, 90.0]});
    let why = overloaded_why(&busy, Some(at)).expect("load past its cores");
    assert_eq!(why, "its machine is overloaded (load 147/32 at 20:15Z), not answering");
    // At its cores is overloaded; below, missing or unread keeps the unreachable wording.
    assert!(overloaded_why(&json!({"cpus": 32, "load": [32.0]}), Some(at)).is_some());
    assert!(overloaded_why(&json!({"cpus": 32, "load": [31.9, 50.0, 50.0]}), Some(at)).is_none());
    assert!(overloaded_why(&json!({"cpus": 32}), Some(at)).is_none());
    assert!(overloaded_why(&json!({"cpus": 0, "load": [9.0]}), Some(at)).is_none());
    assert!(overloaded_why(&Value::Null, None).is_none());
    assert!(overloaded_why(&busy, None).unwrap().contains("at an unknown time"));

    // The notice says it in place of the unreachable line; without it, the line stands.
    let mut w = Watch::new(0);
    let row = json!({"status": "unreachable", "lastSeen": NOW - 11 * MIN, "name": "lane",
        "tags": {"spawnedBy": "coord"}});
    let mut notices = w.pass([("k", "vm-1", &row)], NOW, GRACE_MS, |_| true, |_| false);
    let mut n = notices.pop().expect("a death");
    assert_eq!(n.why(), UNREACHABLE_WHY);
    assert!(n.text(NOW).contains(UNREACHABLE_WHY));
    n.overloaded = Some(why.clone());
    assert_eq!(n.why(), why);
    let text = n.text(NOW);
    assert!(text.contains(&why) && !text.contains(UNREACHABLE_WHY), "{text}");
}

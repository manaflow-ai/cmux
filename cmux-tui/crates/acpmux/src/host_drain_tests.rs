use super::*;
use serde_json::json;

const NOW: u64 = 1_790_000_000_000;
const MIN: u64 = 60_000;
/// Every class carried: what the plan says once a build carries it.
const ALL: Carries = Carries::ALL;
/// None carried: the classes said as held.
const NONE: Carries = Carries::NONE;

/// A ready chat of this machine that holds nothing.
fn chat(id: &str) -> Value {
    json!({"sessionId": id, "name": id, "status": "ready", "updatedAt": NOW - 60 * MIN,
           "queued": 0, "pendingPermissions": 0, "turn": null, "peer": null, "bgTasksRunning": 0})
}

/// A `bgWaits` entry (`rearm.rs`'s wire form) with `left_min` minutes to its deadline.
fn wait(id: &str, left_min: u64) -> Value {
    let line = format!(
        "acpmux pr-wait 58117 --repo manaflow-ai/cmux --sha e0ef135d --timeout {}",
        (left_min * 60).max(30)
    );
    let mut w = crate::rearm::parse(&line, NOW).unwrap().to_json();
    w["id"] = json!(id);
    w
}

/// `row` running one task of the daemon's, and its holder's answer naming the command.
fn with_task(mut row: Value, command: &str, ran_min: u64) -> (Value, Value) {
    row["bgTasksRunning"] = json!(1);
    row["bgWaits"] = json!([]);
    let asked = json!({"schema": "acpmux.move-interrupts.v1", "processes": [], "backgroundTasks": [
        {"id": "bg-1", "command": command, "description": null, "cwd": "/w",
         "startedAt": NOW - ran_min * MIN}]});
    (row, asked)
}

fn one(row: &Value, asked: Option<&Value>, opts: &Opts, carries: &Carries) -> SessionPlan {
    session(row, asked, &[], opts, carries, NOW)
}

fn target(name: &str, room: f64, rearm: bool) -> Target {
    Target { name: name.into(), room, rearm }
}

fn planned(rows: &[Value], to: To, targets: Vec<Target>, opts: Opts) -> Plan {
    plan(Input {
        host: "old",
        rows,
        interrupts: &BTreeMap::new(),
        to,
        targets,
        peer_rearms: true,
        opts,
        carries: NONE,
        now_ms: NOW,
    })
}

#[test]
fn a_chat_that_holds_nothing_moves_with_its_queue_and_draft() {
    let mut row = chat("a");
    row["queued"] = json!(2);
    row["hasDraft"] = json!(true);
    let p = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(p.verdict, Verdict::Move);
    assert!(p.carried.iter().any(|c| c == "2 queued prompts"), "{:?}", p.carried);
    assert!(p.carried.iter().any(|c| c == "its draft"));
    assert!(p.waited.is_empty() && p.lost.is_empty() && p.held.is_empty());
}

#[test]
fn a_wait_is_carried_and_needs_a_destination_that_rearms() {
    let mut row = chat("a");
    row["bgTasksRunning"] = json!(1);
    row["bgWaits"] = json!([wait("bg-1", 40)]);
    let p = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(p.verdict, Verdict::Move);
    assert!(p.carried.iter().any(|c| c.contains("a wait") && c.contains("started again there")));
    assert_eq!(p.waits.len(), 1);
    // Auto: only a host that re-arms takes it, even with less room.
    let rows = [row.clone()];
    let got = planned(
        &rows,
        To::Auto,
        vec![target("big", 5.0, false), target("arm", 1.0, true)],
        Opts::default(),
    );
    assert_eq!(got.sessions[0].target, "arm");
    let none = planned(&rows, To::Auto, vec![target("big", 5.0, false)], Opts::default());
    assert_eq!(none.sessions[0].verdict, Verdict::Held);
    assert!(none.sessions[0].held[0].contains("re-arms"));
    // A named peer that does not re-arm holds it too.
    let peer = plan(Input {
        host: "old",
        rows: &rows,
        interrupts: &BTreeMap::new(),
        to: To::Peer("new".into()),
        targets: Vec::new(),
        peer_rearms: false,
        opts: Opts::default(),
        carries: NONE,
        now_ms: NOW,
    });
    assert_eq!(peer.sessions[0].verdict, Verdict::Held);
}

#[test]
fn a_wait_about_to_end_is_waited_for() {
    let mut row = chat("a");
    row["bgTasksRunning"] = json!(1);
    row["bgWaits"] = json!([wait("bg-1", 0)]);
    let p = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(p.verdict, Verdict::Wait);
    assert!(p.waited[0].contains("ends within a minute"));
}

#[test]
fn a_timer_is_carried_only_by_a_build_that_carries_it() {
    let (row, asked) = with_task(chat("a"), "sleep 3600", 20);
    let held = one(&row, Some(&asked), &Opts::default(), &NONE);
    assert_eq!(held.verdict, Verdict::Held);
    assert!(held.held[0].contains("40m left") && held.held[0].contains("does not carry it yet"));
    assert!(held.carried.iter().all(|c| !c.contains("timer")));
    let carried = one(&row, Some(&asked), &Opts::default(), &ALL);
    assert_eq!(carried.verdict, Verdict::Move);
    assert!(carried.carried.iter().any(|c| c.contains("a timer `sleep 3600` (40m left)")));
}

#[test]
fn a_timer_near_its_end_is_waited_for_and_a_long_one_is_lost_only_by_name() {
    let (row, asked) = with_task(chat("a"), "sleep 1500; echo wake up", 20);
    let near = one(&row, Some(&asked), &Opts::default(), &NONE);
    assert_eq!(near.verdict, Verdict::Wait);
    assert!(near.waited[0].contains("ends in 5m"), "{:?}", near.waited);
    let (row, asked) = with_task(chat("a"), "sleep 2h", 20);
    let lose = Opts { allow_loss: true, ..Opts::default() };
    let lost = one(&row, Some(&asked), &lose, &NONE);
    assert_eq!(lost.verdict, Verdict::Move);
    assert!(lost.lost[0].contains("`sleep 2h`"));
}

#[test]
fn a_command_is_waited_for_and_started_again_only_when_asked_and_carried() {
    let (row, asked) = with_task(chat("a"), "cargo test -p acpmux", 4);
    let waited = one(&row, Some(&asked), &Opts::default(), &ALL);
    assert_eq!(waited.verdict, Verdict::Wait);
    assert!(waited.waited[0].contains("`cargo test -p acpmux`"));
    assert!(waited.waited[0].contains("--restart-tasks"));
    assert!(waited.restarted.is_empty());
    let restart = Opts { restart_tasks: true, ..Opts::default() };
    let again = one(&row, Some(&asked), &restart, &ALL);
    assert_eq!(again.verdict, Verdict::Move);
    assert!(again.restarted[0].contains("started again there"));
    // Asked of a build that does not restart: still waited for, and the flag is not offered.
    let not_yet = one(&row, Some(&asked), &restart, &NONE);
    assert_eq!(not_yet.verdict, Verdict::Wait);
    assert!(not_yet.restarted.is_empty());
    assert!(!not_yet.waited[0].contains("--restart-tasks"));
}

#[test]
fn a_task_whose_command_was_not_read_is_never_started_again() {
    let mut row = chat("a");
    row["bgTasksRunning"] = json!(2);
    row["bgWaits"] = json!([wait("bg-1", 40)]);
    let restart = Opts { restart_tasks: true, ..Opts::default() };
    let p = one(&row, None, &restart, &ALL);
    assert_eq!(p.verdict, Verdict::Wait);
    assert!(p.restarted.is_empty());
    assert!(p.waited[0].contains("1 background task whose command was not read"));
}

#[test]
fn a_chat_whose_tasks_are_unknown_stays() {
    let mut row = chat("a");
    row.as_object_mut().unwrap().remove("bgTasksRunning");
    let p = one(&row, None, &Opts { allow_loss: true, ..Opts::default() }, &ALL);
    assert_eq!(p.verdict, Verdict::Held);
    assert!(p.held[0].contains("unknown"));
}

#[test]
fn the_harness_s_own_work_is_waited_for_and_lost_only_by_name() {
    let mut row = chat("a");
    row["workingBelow"] = json!(true);
    row["subagentsRunning"] = json!(2);
    let asked = json!({"processes": [{"command": "npm run dev", "cwd": "/w", "startedAt": NOW}],
                       "backgroundTasks": []});
    let waited = one(&row, Some(&asked), &Opts::default(), &ALL);
    assert_eq!(waited.verdict, Verdict::Wait);
    assert!(waited.waited[0].contains("`npm run dev`") && waited.waited[0].contains("2 subagents"));
    let lost = one(&row, Some(&asked), &Opts { allow_loss: true, ..Opts::default() }, &ALL);
    assert_eq!(lost.verdict, Verdict::Move);
    assert!(lost.lost[0].contains("ends with its agent's process"));
    // Unasked, the row alone says work runs below it.
    let mut bare = chat("b");
    bare["workingBelow"] = json!(true);
    assert_eq!(one(&bare, None, &Opts::default(), &ALL).verdict, Verdict::Wait);
}

#[test]
fn a_loop_timer_holds_until_a_build_carries_it() {
    let mut row = chat("a");
    row["goal"] = json!({"kind": "loop", "timers": [
        {"at": NOW + 90 * MIN, "recurring": false}, {"at": null, "recurring": true}]});
    let held = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(held.verdict, Verdict::Held);
    assert_eq!(held.held.len(), 2);
    assert!(held.held[0].contains("a /loop wakeup in 1h30m"));
    let carried = one(&row, None, &Opts::default(), &ALL);
    assert_eq!(carried.verdict, Verdict::Move);
    assert_eq!(carried.carried.iter().filter(|c| c.contains("registered again there")).count(), 2);
    let lost = one(&row, None, &Opts { allow_loss: true, ..Opts::default() }, &NONE);
    assert_eq!((lost.verdict, lost.lost.len()), (Verdict::Move, 2));
    // A wakeup due within the bound fires here first.
    row["goal"] = json!({"timers": [{"at": NOW + 3 * MIN, "recurring": false}]});
    let soon = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(soon.verdict, Verdict::Wait);
}

#[test]
fn report_links_hold_both_ends_until_a_build_carries_them() {
    let lead = chat("lead");
    let mut lane = chat("lane");
    lane["tags"] = json!({"lane.reportsTo": "lead"});
    let mut child = chat("child");
    child["parent"] = json!("lead");
    let mut gone = chat("gone");
    gone["tags"] = json!({"lane.reportsTo": "lead"});
    gone["status"] = json!("closed");
    let rows = [lead.clone(), lane.clone(), child, gone];
    assert_eq!(reporters(&lead, &rows), ["lane", "child"]);
    let who = reporters(&lead, &rows);
    let held = session(&lead, None, &who, &Opts::default(), &NONE, NOW);
    assert_eq!(held.verdict, Verdict::Held);
    assert!(held.held[0].contains("2 chats report to it (lane, child)"));
    let carried = session(&lead, None, &who, &Opts::default(), &ALL, NOW);
    assert_eq!(carried.verdict, Verdict::Move);
    assert!(carried.carried.iter().any(|c| c.contains("follows by session id")));
    // The lane's own end of the link.
    let own = one(&lane, None, &Opts::default(), &NONE);
    assert_eq!(own.verdict, Verdict::Held);
    assert!(own.held[0].contains("it reports to lead"));
    let lost = one(&lane, None, &Opts { allow_loss: true, ..Opts::default() }, &NONE);
    assert!(lost.lost[0].contains("those reports stop"));
}

#[test]
fn a_running_turn_is_waited_for_or_taken_along_by_a_live_drain() {
    let mut row = chat("a");
    row["status"] = json!("running");
    row["turn"] = json!({"id": "t1"});
    let waited = one(&row, None, &Opts::default(), &NONE);
    assert_eq!(waited.verdict, Verdict::Wait);
    let live = one(&row, None, &Opts { live: true, ..Opts::default() }, &NONE);
    assert_eq!(live.verdict, Verdict::Move);
    assert!(live.carried.iter().any(|c| c.contains("its running turn")));
    // A person's pending answer is waited for even live: no deadline answers for a person.
    row["pendingPermissions"] = json!(1);
    let asked = one(&row, None, &Opts { live: true, ..Opts::default() }, &NONE);
    assert_eq!(asked.verdict, Verdict::Wait);
    assert!(asked.waited[0].contains("a person's answer"));
}

#[test]
fn a_person_s_hold_keeps_a_chat_whatever_was_asked() {
    let mut row = chat("a");
    row["personHold"] = json!(true);
    let all = Opts { live: true, restart_tasks: true, allow_loss: true, ..Opts::default() };
    assert_eq!(one(&row, None, &all, &ALL).verdict, Verdict::Held);
}

#[test]
fn only_this_machine_s_open_chats_are_in_the_plan() {
    let mut peer = chat("peer");
    peer["peer"] = json!("other");
    let mut closed = chat("closed");
    closed["status"] = json!("closed");
    let mut moved = chat("moved");
    moved["movedTo"] = json!({"host": "new"});
    let mut filler = chat("filler");
    filler["tags"] = json!({"filler": "true"});
    let mut asleep = chat("asleep");
    asleep["status"] = json!("idle");
    let rows = [chat("a"), peer, closed, moved, filler, asleep];
    let got = planned(&rows, To::Peer("new".into()), Vec::new(), Opts::default());
    let ids: Vec<&str> = got.sessions.iter().map(|s| s.session_id.as_str()).collect();
    assert_eq!(ids, ["a", "asleep"]);
    assert_eq!(got.closed, 1);
    assert!(got.sessions.iter().all(|s| s.target == "new" && s.verdict == Verdict::Move));
}

#[test]
fn auto_spreads_by_room_and_a_chat_with_no_process_takes_none() {
    let mut asleep = chat("asleep");
    asleep["status"] = json!("idle");
    let rows = [chat("a"), chat("b"), asleep, chat("c")];
    let got = planned(&rows, To::Auto, vec![target("x", 2.0, false)], Opts::default());
    let at: Vec<(&str, &str)> =
        got.sessions.iter().map(|s| (s.session_id.as_str(), s.target.as_str())).collect();
    assert_eq!(at, [("a", "x"), ("b", "x"), ("asleep", "x"), ("c", "")]);
    assert_eq!(got.sessions[3].verdict, Verdict::Held);
    assert!(got.sessions[3].held[0].contains("no machine has room"));
    assert_eq!((got.count(Verdict::Move), got.count(Verdict::Held)), (3, 1));
}

#[test]
fn nothing_is_lost_unless_loss_was_allowed() {
    let (task, asked) = with_task(chat("task"), "make deploy", 3);
    let (timer, timer_asked) = with_task(chat("timer"), "sleep 9000", 1);
    let mut looping = chat("loop");
    looping["goal"] = json!({"timers": [{"at": null, "recurring": true}]});
    let mut lane = chat("lane");
    lane["tags"] = json!({"lane.reportsTo": "task"});
    let mut busy = chat("busy");
    busy["workingBelow"] = json!(true);
    let rows = [task, timer, looping, lane, busy];
    let interrupts: BTreeMap<String, Value> =
        [("task".to_owned(), asked), ("timer".to_owned(), timer_asked)].into();
    for restart_tasks in [false, true] {
        for live in [false, true] {
            let opts = Opts { live, restart_tasks, ..Opts::default() };
            let got = plan(Input {
                host: "old",
                rows: &rows,
                interrupts: &interrupts,
                to: To::Peer("new".into()),
                targets: Vec::new(),
                peer_rearms: true,
                opts,
                carries: NONE,
                now_ms: NOW,
            });
            assert!(got.sessions.iter().all(|s| s.lost.is_empty()), "{:?}", got.lines(false));
            assert!(got.lines(false).iter().all(|l| !l.contains("lost:")));
        }
    }
}

#[test]
fn only_a_plain_sleep_reads_as_a_timer() {
    assert_eq!(sleep_ms("sleep 600"), Some(600_000));
    assert_eq!(sleep_ms(" sleep 10m "), Some(600_000));
    assert_eq!(sleep_ms("sleep 1.5h"), Some(5_400_000));
    assert_eq!(sleep_ms("sleep 30 && echo check the build"), Some(30_000));
    assert_eq!(sleep_ms("sleep 30; echo done"), Some(30_000));
    for no in [
        "sleep 30 && make deploy",
        "sleep 30; echo $(rm -rf x)",
        "sleep 30 | cat",
        "sleep 30 40",
        "sleep",
        "sleep ten",
        "sleep 5w",
        "nohup sleep 30",
        "sleep 30 > out",
    ] {
        assert_eq!(sleep_ms(no), None, "{no}");
    }
}

#[test]
fn the_plan_reads_as_lines_and_json() {
    let (row, asked) = with_task(chat("a"), "cargo build", 2);
    let interrupts: BTreeMap<String, Value> = [("a".to_owned(), asked)].into();
    let got = plan(Input {
        host: "old",
        rows: &[row, chat("b")],
        interrupts: &interrupts,
        to: To::Peer("new".into()),
        targets: Vec::new(),
        peer_rearms: true,
        opts: Opts::default(),
        carries: NONE,
        now_ms: NOW,
    });
    let lines = got.lines(false);
    assert_eq!(lines[0], "old: 2 chats to empty: 1 move now, 1 after a wait, 0 stay");
    assert!(lines.iter().any(|l| l == "  a (a, ready): moves to new after a wait"));
    assert!(lines.iter().any(|l| l.starts_with("    waited for: task `cargo build`")));
    assert!(lines.iter().any(|l| l == "  b (b, ready): would move to new"));
    let v = got.to_json();
    assert_eq!(v["schema"], SCHEMA);
    assert_eq!(
        (v["move"].as_u64(), v["wait"].as_u64(), v["held"].as_u64()),
        (Some(1), Some(1), Some(0))
    );
    assert_eq!(v["mode"], "between-turns");
    assert_eq!(v["sessions"][0]["verdict"], "wait");
}

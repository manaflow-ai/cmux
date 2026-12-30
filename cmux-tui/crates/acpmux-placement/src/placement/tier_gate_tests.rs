use super::*;
use serde_json::json;
use std::sync::Mutex;

const GIB: u64 = 1024;

fn row(id: &str, status: &str, kind: &str, gib: u64, created: u64) -> Value {
    json!({"id": id, "status": status, "origin": {"kind": kind, "label": id},
        "size": {"memory_mb": gib * GIB, "disk_mb": 16 * GIB}, "created_at": created, "desktop": false})
}

fn plan(id: &str) -> Value {
    json!({"plan_id": id, "limits": {}, "usage": {}})
}

/// Answers each read from `answers` in turn, the last one again once they run out.
struct Script(Mutex<Vec<Result<(Value, Value), String>>>);

impl Fleet for Script {
    async fn read(&self) -> Result<(Value, Value), String> {
        let mut a = self.0.lock().unwrap();
        if a.len() > 1 { a.remove(0) } else { a[0].clone() }
    }
}

fn agents(n: usize, gib: u64) -> Vec<Value> {
    (0..n).map(|i| row(&format!("a{i}"), "running", "agent", gib, i as u64)).collect()
}

fn run(fleet: &Script, notes: &mut Vec<String>, wait_max: Duration) -> (Gate, u32) {
    let slept = std::cell::Cell::new(0u32);
    let gate =
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(
            admit(
                fleet,
                "a0",
                None,
                |n| notes.push(n.to_owned()),
                |_| {
                    slept.set(slept.get() + 1);
                    async {}
                },
                (POLL, wait_max),
            ),
        );
    (gate, slept.get())
}

#[test]
fn counts_states_and_the_interactive_machine() {
    let list = json!({"machines": [
        row("me", "running", "person", 64, 0),
        row("a", "starting", "agent", 16, 1),
        row("b", "paused", "agent", 16, 2),
        row("c", "failed", "agent", 16, 3),
        row("d", "pausing", "lane", 8, 4),
    ]});
    let ms = machines_of(&list);
    assert_eq!(ms.len(), 4, "failed machines hold nothing");
    assert_eq!(ms[0].kind, Kind::Interactive);
    assert_eq!(ms[2].state, State::PausedToDisk);
    let u = cmux_tier_caps::usage(USER, &ms);
    assert_eq!(u.active_ram_mb, (64 + 16 + 8) * GIB, "paused-to-disk counts 0 RAM");
    assert_eq!(u.disk_mb, 4 * 16 * GIB, "paused machines still hold disk");
}

#[test]
fn tier_and_request_size() {
    assert_eq!(tier_of(&plan("pro")), Tier::Pro);
    assert_eq!(tier_of(&json!({"plan": {"plan_id": "go"}})), Tier::Plus);
    assert_eq!(tier_of(&json!({})), Tier::Free);
    let ms = machines_of(&json!({"machines": [row("src", "running", "agent", 32, 0)]}));
    assert_eq!(
        request("src", None, Tier::Pro, &ms).ram_mb,
        32 * GIB,
        "a fork is its source's size"
    );
    assert_eq!(request("src", Some(8 * GIB), Tier::Pro, &ms).ram_mb, 8 * GIB, "unless sized");
    assert_eq!(request("gone", None, Tier::Pro, &ms).ram_mb, 4 * GIB);
}

#[test]
fn under_the_cap_the_fork_goes_without_a_note() {
    let fleet = Script(Mutex::new(vec![Ok((plan("go"), json!({"machines": agents(2, 16)})))]));
    let mut notes = Vec::new();
    let (gate, slept) = run(&fleet, &mut notes, WAIT_MAX);
    assert_eq!(gate, Gate::Go(Decision::Admit));
    assert_eq!((slept, notes.len()), (0, 0));
}

#[test]
fn past_the_cap_the_start_waits_says_why_once_then_goes() {
    // Plus: 10 machines at once. Ten running; then one stops.
    let full = Ok((plan("go"), json!({"machines": agents(10, 8)})));
    let room = Ok((plan("go"), json!({"machines": agents(9, 8)})));
    let fleet = Script(Mutex::new(vec![full.clone(), full, room]));
    let mut notes = Vec::new();
    let (gate, slept) = run(&fleet, &mut notes, WAIT_MAX);
    assert!(matches!(gate, Gate::Go(_)), "{gate:?}");
    assert_eq!(slept, 2);
    assert_eq!(notes.len(), 2, "{notes:?}");
    assert!(notes[0].starts_with("[run-vm] waiting for room on the plan: "), "{notes:?}");
    assert!(notes[1].contains("room on the plan after 30 s"), "{notes:?}");
}

#[test]
fn a_start_still_waiting_at_the_bound_runs_here_with_the_reason() {
    let fleet = Script(Mutex::new(vec![Ok((plan("go"), json!({"machines": agents(10, 8)})))]));
    let mut notes = Vec::new();
    let (gate, slept) = run(&fleet, &mut notes, POLL * 3);
    let Gate::Here(why) = gate else { panic!("{gate:?}") };
    assert!(why.starts_with("still waiting after 0 min: "), "{why}");
    assert_eq!((slept, notes.len()), (3, 1));
}

#[test]
fn free_is_refused_at_once_and_a_failed_read_lets_the_start_go() {
    let fleet = Script(Mutex::new(vec![Ok((plan("free"), json!({"machines": []})))]));
    let (gate, slept) = run(&fleet, &mut Vec::new(), WAIT_MAX);
    assert!(matches!(gate, Gate::Here(_)) && slept == 0, "{gate:?}");

    let fleet = Script(Mutex::new(vec![Err("HTTP 503".into())]));
    let mut notes = Vec::new();
    let (gate, _) = run(&fleet, &mut notes, WAIT_MAX);
    assert_eq!(gate, Gate::Go(Decision::Admit));
    assert!(notes[0].contains("HTTP 503"), "{notes:?}");
}

#[test]
fn runaway_fan_out_holds_at_the_cap() {
    // An agent's 50 forks on Plus, one at a time against the machines the last ones left.
    let mut running: Vec<Value> = Vec::new();
    let (mut went, mut here) = (0, 0);
    for i in 0..50u64 {
        let fleet =
            Script(Mutex::new(vec![Ok((plan("go"), json!({"machines": running.clone()})))]));
        match run(&fleet, &mut Vec::new(), Duration::ZERO).0 {
            Gate::Go(_) => {
                went += 1;
                running.push(row(&format!("f{i}"), "running", "agent", 8, i));
            }
            Gate::Here(_) => here += 1,
        }
    }
    assert_eq!((went, here), (10, 40), "Plus holds 10 machines; the rest run here");
}

#[test]
fn usage_view_reads_the_plan_and_machines() {
    let view = usage_view(&plan("max"), &json!({"machines": agents(3, 16)}), false);
    assert_eq!(view["capRamMb"], json!(1024 * GIB));
    assert_eq!(view["enforced"], json!(false));
}

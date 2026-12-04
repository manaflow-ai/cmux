use super::*;
use serde_json::json;

const GIB: u64 = 1024;

fn row(id: &str, title: &str, status: &str, gib: u64, created: u64) -> Value {
    json!({"id": id, "title": title, "status": status, "origin": {"kind": "agent", "label": id},
        "size": {"memory_mb": gib * GIB, "disk_mb": 16 * GIB}, "created_at": created, "desktop": false})
}

fn agents(n: usize, gib: u64) -> Vec<Value> {
    (0..n).map(|i| row(&format!("a{i}"), &format!("vm-{i}"), "running", gib, i as u64)).collect()
}

fn plan(id: &str) -> Value {
    json!({"plan_id": id, "limits": {}, "usage": {}})
}

fn no_hold(_: &str) -> Option<String> {
    None
}

#[test]
fn only_a_to_cloud_ask_is_a_move_and_its_params_read() {
    assert!(asked(&json!({"to": "cloud", "work": "agent"})));
    assert!(!asked(&json!({"work": "agent"})));
    let ask =
        Ask::of(&json!({"to": "cloud", "machine": "machine:m1", "title": " box ", "ramMb": 8192,
        "machines": null}));
    assert_eq!(ask.machine.as_deref(), Some("m1"));
    assert_eq!(ask.title.as_deref(), Some("box"));
    assert_eq!(ask.ram_mb, Some(8192));
    assert_eq!(ask.machines, None);
    assert_eq!(Ask::of(&json!({"machine": ""})).machine, None);
}

#[test]
fn with_no_hold_and_caps_off_the_move_goes_where_it_named() {
    let v = decide(&Ask { machine: Some("m1".into()), ..Ask::default() }, no_hold, false);
    assert_eq!(v["to"], json!("cloud"));
    assert_eq!(v["go"], json!(true));
    assert_eq!(v["pick"], json!("m1"));
    assert_eq!(v["new"], json!(false));
    assert_eq!(v["gate"]["state"], json!("off"));
    assert_eq!(v["refused"], Value::Null);

    let v = decide(&Ask::default(), no_hold, false);
    assert_eq!(
        (v["go"].clone(), v["new"].clone(), v["pick"].clone()),
        (json!(true), json!(true), Value::Null)
    );
}

#[test]
fn a_held_machine_is_refused_by_its_title_or_id() {
    let held =
        |n: &str| (n == "paused-box").then(|| "placement hold allows only mini-2".to_owned());
    let ask =
        Ask { machine: Some("m1".into()), title: Some("paused-box".into()), ..Ask::default() };
    let v = decide(&ask, held, false);
    assert_eq!(v["go"], json!(false));
    assert_eq!(v["pick"], Value::Null);
    let why = v["refused"].as_str().unwrap();
    assert!(why.starts_with("held: paused-box: placement hold"), "{why}");
    assert_eq!(v["why"], v["refused"]);

    let by_id = |n: &str| (n == "m1").then(|| "drained".to_owned());
    assert_eq!(
        decide(&Ask { machine: Some("m1".into()), ..Ask::default() }, by_id, false)["go"],
        json!(false)
    );
}

#[test]
fn caps_on_without_a_plan_or_list_let_the_move_go() {
    let v =
        decide(&Ask { machines: Some(json!({"machines": []})), ..Ask::default() }, no_hold, true);
    assert_eq!(v["go"], json!(true));
    assert_eq!(v["gate"]["state"], json!("unread"));
}

#[test]
fn a_running_machine_adds_no_ram_even_on_a_full_plan() {
    // Plus holds 10 machines at once; ten run, and the move names one of them.
    let ask = Ask {
        machine: Some("a3".into()),
        machines: Some(json!({"machines": agents(10, 8)})),
        plan: Some(plan("go")),
        ..Ask::default()
    };
    let v = decide(&ask, no_hold, true);
    assert_eq!(v["go"], json!(true), "{v}");
    assert_eq!(v["gate"]["state"], json!("running"));
}

#[test]
fn a_new_machine_past_the_cap_is_refused_now_and_goes_under_it() {
    let full = Ask {
        machines: Some(json!({"machines": agents(10, 8)})),
        plan: Some(plan("go")),
        ..Ask::default()
    };
    let v = decide(&full, no_hold, true);
    assert_eq!(v["go"], json!(false), "{v}");
    assert_eq!(v["gate"]["state"], json!("queue"));
    assert!(v["refused"].as_str().unwrap().starts_with("no room on the plan now: "), "{v}");

    let room = Ask {
        machines: Some(json!({"machines": agents(2, 16)})),
        plan: Some(plan("go")),
        ..Ask::default()
    };
    let v = decide(&room, no_hold, true);
    assert_eq!(v["go"], json!(true), "{v}");
    assert_eq!(v["gate"]["state"], json!("admit"));
}

#[test]
fn a_free_plan_never_starts_one_and_says_so() {
    let ask =
        Ask { machines: Some(json!({"machines": []})), plan: Some(plan("free")), ..Ask::default() };
    let v = decide(&ask, no_hold, true);
    assert_eq!(v["go"], json!(false), "{v}");
    assert!(
        v["refused"].as_str().unwrap().starts_with("the plan cannot hold this machine: "),
        "{v}"
    );
}

#[test]
fn a_paused_machine_it_resumes_counts_its_own_size() {
    let mut rows = agents(9, 8);
    rows.push(row("p", "parked", "paused", 8, 99));
    let ask = Ask {
        machine: Some("parked".into()),
        machines: Some(json!({"machines": rows})),
        plan: Some(plan("go")),
        ..Ask::default()
    };
    let v = decide(&ask, no_hold, true);
    assert_eq!(v["gate"]["ramMb"], json!(8 * GIB), "{v}");
    assert_eq!(v["go"], json!(true), "nine run, the tenth fits: {v}");
}

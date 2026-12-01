use super::super::{Carries, Input, Opts, To, plan};
use super::*;

const NOW: u64 = 1_790_000_000_000;

fn chat(id: &str) -> Value {
    json!({"sessionId": id, "name": id, "status": "ready", "updatedAt": NOW, "queued": 0,
           "pendingPermissions": 0, "turn": null, "peer": null, "bgTasksRunning": 0})
}

fn planned(rows: &[Value]) -> Plan {
    plan(Input {
        host: "old",
        rows,
        interrupts: &BTreeMap::new(),
        to: To::Peer("new".into()),
        targets: Vec::new(),
        peer_rearms: true,
        opts: Opts::default(),
        carries: Carries::NONE,
        now_ms: NOW,
    })
}

fn moved(plan: &Plan, id: &str, ms: u64, error: Option<&str>) -> Value {
    let s = plan.sessions.iter().find(|s| s.session_id == id).unwrap().clone();
    receipt(&Done {
        host: "old".into(),
        at_ms: NOW,
        plan: s,
        there: error.is_none().then(|| ("new".to_owned(), id.to_owned())),
        error: error.map(str::to_owned),
        unavailable_ms: ms,
        rearm: None,
        files: Some(json!({"changed": 3, "unpushedCommits": 1})),
        carried_changes: None,
    })
}

#[test]
fn a_pass_moves_the_free_and_the_turn_only_and_plans_the_rest_again() {
    let mut running = chat("running");
    running["status"] = json!("running");
    running["turn"] = json!({"id": "t"});
    let mut asked = chat("asked");
    asked["pendingPermissions"] = json!(1);
    let mut held = chat("held");
    held["personHold"] = json!(true);
    let plan = planned(&[chat("free"), running, asked, held, chat("failed")]);
    let ids = |list: &[&SessionPlan]| list.iter().map(|s| s.session_id.clone()).collect::<Vec<_>>();
    let got = pass(&plan, |id| id == "failed");
    assert_eq!(ids(&got.movers), ["free", "running"]);
    assert_eq!(ids(&got.waiting), ["asked"]);
    assert_eq!(ids(&got.stays), ["held", "failed"]);
}

#[test]
fn the_report_names_what_moved_what_stays_and_what_is_only_here() {
    let before = planned(&[chat("a"), chat("b"), chat("c")]);
    // b failed once and then moved: its last receipt wins. c failed and is still there.
    let receipts = [
        moved(&before, "a", 4_000, None),
        moved(&before, "b", 1_000, Some("the link dropped")),
        moved(&before, "b", 9_000, None),
        moved(&before, "c", 2_000, Some("no room")),
    ];
    let mut closed = chat("old-talk");
    closed["status"] = json!("closed");
    let mut held = chat("d");
    held["personHold"] = json!(true);
    let left = planned(&[chat("c"), held, closed]);
    let failures: BTreeMap<String, String> = [("c".to_owned(), "no room".to_owned())].into();
    let r = report(&Outcome {
        host: "old",
        since_ms: NOW - 60_000,
        at_ms: NOW,
        receipts: &receipts,
        left: Some(&left),
        failures: &failures,
        roles: vec!["ci".into()],
        released: false,
    });
    assert_eq!(r["empty"], false);
    assert_eq!(r["moved"].as_array().unwrap().len(), 2);
    assert_eq!(r["unavailableMs"], json!({"median": 9_000, "max": 9_000, "total": 13_000}));
    assert_eq!(r["uncommitted"], json!({"chats": 2, "files": 6}));
    assert_eq!(r["unpushed"], json!({"chats": 2, "commits": 2}));
    let stays = r["stays"].as_array().unwrap();
    assert_eq!(stays.len(), 2);
    assert!(stays[0]["why"][0].as_str().unwrap().contains("its move failed"));
    assert!(stays[1]["why"][0].as_str().unwrap().contains("a person holds it"));
    let only: Vec<&str> =
        r["onlyHere"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    assert!(only[0].starts_with("1 closed chat"));
    assert!(only[1].contains("roles (ci)"));
    assert!(only[2].contains("were not looked at"));
    let lines = report_lines(&r);
    assert_eq!(lines[0], "old: not empty; 2 chats moved");
    assert!(lines.iter().any(|l| l == "  2 chats still here:"));
    assert!(lines.iter().any(|l| l.contains("its move failed, and it is here as it was: no room")));
    assert!(lines.iter().all(|l| !l.contains("lost")));
}

#[test]
fn an_emptied_machine_reports_empty_and_an_unread_one_does_not() {
    let before = planned(&[chat("a")]);
    let receipts = [moved(&before, "a", 500, None)];
    let none = BTreeMap::new();
    let left = planned(&[]);
    let mut o = Outcome {
        host: "old",
        since_ms: 0,
        at_ms: NOW,
        receipts: &receipts,
        left: Some(&left),
        failures: &none,
        roles: Vec::new(),
        released: false,
    };
    let r = report(&o);
    assert_eq!((r["empty"].as_bool(), r["stays"].as_array().map(Vec::len)), (Some(true), Some(0)));
    assert_eq!(report_lines(&r)[0], "old: empty; 1 chat moved");
    // What is left could not be read: never called empty.
    o.left = None;
    let unread = report(&o);
    assert_eq!(
        (unread["empty"].as_bool(), unread["leftUnread"].as_bool()),
        (Some(false), Some(true))
    );
    assert!(report_lines(&unread)[0].contains("could not be read"));
}

#[test]
fn what_a_move_lost_by_name_is_in_the_report() {
    let mut busy = chat("busy");
    busy["workingBelow"] = json!(true);
    let lose = plan(Input {
        host: "old",
        rows: &[busy],
        interrupts: &BTreeMap::new(),
        to: To::Peer("new".into()),
        targets: Vec::new(),
        peer_rearms: true,
        opts: Opts { allow_loss: true, ..Opts::default() },
        carries: Carries::NONE,
        now_ms: NOW,
    });
    let receipts = [moved(&lose, "busy", 700, None)];
    let none = BTreeMap::new();
    let left = planned(&[]);
    let r = report(&Outcome {
        host: "old",
        since_ms: 0,
        at_ms: NOW,
        receipts: &receipts,
        left: Some(&left),
        failures: &none,
        roles: Vec::new(),
        released: false,
    });
    assert_eq!(r["lost"].as_array().unwrap().len(), 1);
    assert!(
        report_lines(&r)
            .iter()
            .any(|l| l.starts_with("  lost, as named before: busy: work its agent"))
    );
}

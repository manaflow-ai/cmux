//! `dev.faults`: the set and get verbs, which lines are touched, and each fault on the connection's
//! own frame path. The faults are this test thread's own (dev_faults.rs `SHARED`).

use super::super::super::*;
use super::{Faults, INJECTED_CODE, Log, Outcome, is_exempt, roll};
use std::sync::atomic::AtomicU64;
use std::time::{Duration, Instant};

fn writer() -> (MessageWriter, Arc<BoundedOutbound>) {
    let outbound = Arc::new(BoundedOutbound::default());
    (MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None }), outbound)
}

/// One line through the connection's frame path: its reply, or None when none came within
/// `wait` (a queued command answers from the connection's dispatch thread).
fn send_within(mux: &Arc<Mux>, client: u64, line: &Value, wait: Duration) -> Option<Value> {
    let (writer, outbound) = writer();
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let transport = mux.control_clients().transport_of(client).unwrap();
    assert!(handle_connection_frame(
        mux,
        client,
        transport,
        &line.to_string(),
        &writer,
        &scheduler
    ));
    let until = Instant::now() + wait;
    loop {
        if let Some(reply) = outbound.try_pop() {
            return Some(serde_json::from_str(&reply).unwrap());
        }
        if Instant::now() >= until {
            return None;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn send(mux: &Arc<Mux>, client: u64, line: &Value) -> Option<Value> {
    send_within(mux, client, line, Duration::from_secs(10))
}

fn session(name: &str) -> (Arc<Mux>, u64) {
    let mux = Mux::new_for_test(name, crate::SurfaceOptions::default());
    let client = mux.control_clients().register(ClientTransport::Unix, writer().0);
    (mux, client)
}

fn v2_ping(id: &str) -> Value {
    json!({
        "protocol": "cmux.protocol/2", "type": "request", "id": id,
        "operation": "session.ping", "params": {"machine": "current", "session": "current"},
    })
}

#[test]
fn set_reads_its_fields_from_params_or_the_line() {
    let faults = Faults::parse(
        &json!({"cmd": "dev.faults.set", "delay_ms": 300, "fail_pct": 10, "log": "debug"}),
    );
    assert_eq!(faults, Ok(Faults { delay_ms: 300, fail_pct: 10, stall: false, log: Log::Debug }));
    let faults =
        Faults::parse(&json!({"cmd": "dev.faults.set", "params": {"stall": true, "log": null}}));
    assert_eq!(faults, Ok(Faults { stall: true, ..Faults::default() }));
    assert_eq!(Faults::parse(&json!({})), Ok(Faults::default()), "an empty set clears every fault");
    for bad in [
        json!({"delay_ms": 60_001}),
        json!({"delay_ms": -1}),
        json!({"fail_pct": 101}),
        json!({"stall": "yes"}),
        json!({"log": "loud"}),
    ] {
        assert!(Faults::parse(&bad).is_err(), "{bad}");
    }
}

#[test]
fn nothing_set_touches_no_line_and_log_alone_touches_lines_only_at_trace() {
    assert!(!Faults::default().touches_lines());
    assert!(!Faults { log: Log::Debug, ..Faults::default() }.touches_lines());
    assert!(Faults { log: Log::Trace, ..Faults::default() }.touches_lines());
    assert!(Faults { delay_ms: 1, ..Faults::default() }.touches_lines());
}

#[test]
fn the_outcome_follows_the_roll_and_a_stall_wins() {
    let faults = Faults { fail_pct: 25, ..Faults::default() };
    assert_eq!(faults.outcome(0), Outcome::Fail);
    assert_eq!(faults.outcome(24), Outcome::Fail);
    assert_eq!(faults.outcome(25), Outcome::Run);
    assert_eq!(faults.outcome(99), Outcome::Run);
    assert_eq!(Faults { fail_pct: 100, ..Faults::default() }.outcome(99), Outcome::Fail);
    assert_eq!(Faults { fail_pct: 0, ..Faults::default() }.outcome(0), Outcome::Run);
    assert_eq!(
        Faults { stall: true, fail_pct: 100, ..Faults::default() }.outcome(0),
        Outcome::Stall
    );
}

#[test]
fn a_seeded_draw_fails_about_its_share_and_replays() {
    let faults = Faults { fail_pct: 10, ..Faults::default() };
    let draw = |seed: u64| {
        let state = AtomicU64::new(seed);
        (0..10_000).map(|_| roll(&state)).collect::<Vec<_>>()
    };
    let rolls = draw(7);
    assert!(rolls.iter().all(|roll| *roll < 100));
    let failed = rolls.iter().filter(|roll| faults.outcome(**roll) == Outcome::Fail).count();
    assert!((800..=1200).contains(&failed), "10% of 10000 lines, got {failed}");
    assert_eq!(rolls, draw(7), "the same seed draws the same rolls");
    assert_ne!(rolls, draw(8));
}

#[test]
fn the_verbs_that_turn_faults_off_or_swap_the_daemon_are_exempt() {
    for name in
        ["dev.faults.set", "dev.faults.get", "ping", "identify", "shutdown-daemon", "session.ping"]
    {
        assert!(is_exempt(name), "{name}");
    }
    for name in ["list-workspaces", "workspace.list", "send", "server-stats", "other"] {
        assert!(!is_exempt(name), "{name}");
    }
}

#[test]
fn set_then_get_on_the_frame_path_and_a_bad_set_changes_nothing() {
    let (mux, client) = session("dev-faults-verbs");
    let reply = send(&mux, client, &json!({"id": 1, "cmd": "dev.faults.get"})).unwrap();
    assert_eq!(reply["ok"], json!(true), "{reply}");
    assert_eq!(
        reply["data"],
        json!({"delay_ms": 0, "fail_pct": 0, "stall": false, "log": null, "allowed": true})
    );
    let set = json!({"id": 2, "cmd": "dev.faults.set", "delay_ms": 0, "fail_pct": 0, "stall": false, "log": "info"});
    assert_eq!(send(&mux, client, &set).unwrap()["data"]["log"], json!("info"));
    let bad =
        send(&mux, client, &json!({"id": 3, "cmd": "dev.faults.set", "fail_pct": 500})).unwrap();
    assert_eq!(bad["error_code"], json!("dev_faults.bad_request"), "{bad}");
    assert_eq!(bad["id"], json!(3));
    let unknown = send(&mux, client, &json!({"id": 4, "cmd": "dev.faults.reset"})).unwrap();
    assert_eq!(unknown["error_code"], json!("dev_faults.bad_request"), "{unknown}");
    let reply = send(&mux, client, &json!({"id": 5, "cmd": "dev.faults.get"})).unwrap();
    assert_eq!(reply["data"]["log"], json!("info"), "the bad set left the faults as they were");
    send(&mux, client, &json!({"id": 6, "cmd": "dev.faults.set"})).unwrap();
}

#[test]
fn a_failed_line_gets_the_injected_error_in_its_protocol_and_exempt_lines_run() {
    let (mux, client) = session("dev-faults-fail");
    let set =
        send(&mux, client, &json!({"id": 1, "cmd": "dev.faults.set", "fail_pct": 100})).unwrap();
    assert_eq!(set["ok"], json!(true), "{set}");
    let legacy = send(&mux, client, &json!({"id": 2, "cmd": "list-workspaces"})).unwrap();
    assert_eq!(legacy["ok"], json!(false), "{legacy}");
    assert_eq!(legacy["id"], json!(2));
    assert_eq!(legacy["error_code"], json!(INJECTED_CODE));
    let v2 = json!({
        "protocol": "cmux.protocol/2", "type": "request", "id": "dev-faults-v2",
        "operation": "workspace.list",
        "params": {"machine": "current", "session": "current"},
    });
    let v2 = send(&mux, client, &v2).unwrap();
    assert_eq!(v2["id"], json!("dev-faults-v2"), "{v2}");
    assert_eq!(v2["error"]["code"], json!("operation.failed"), "{v2}");
    assert_eq!(v2["error"]["details"]["reason"], json!(INJECTED_CODE), "{v2}");
    // The liveness and identity asks still answer, so the app keeps its daemon and can clear this.
    let ping = send(&mux, client, &json!({"id": 3, "cmd": "ping"})).unwrap();
    assert_eq!(ping["ok"], json!(true), "{ping}");
    let ping = send(&mux, client, &v2_ping("dev-faults-ping")).unwrap();
    assert_eq!(ping["id"], json!("dev-faults-ping"), "{ping}");
    assert!(ping.get("error").is_none_or(Value::is_null), "{ping}");
    send(&mux, client, &json!({"id": 4, "cmd": "dev.faults.set"})).unwrap();
    let healed = send(&mux, client, &json!({"id": 5, "cmd": "list-workspaces"})).unwrap();
    assert_eq!(healed["ok"], json!(true), "{healed}");
}

#[test]
fn a_stalled_line_gets_no_answer_and_the_connection_reads_on() {
    let (mux, client) = session("dev-faults-stall");
    send(&mux, client, &json!({"id": 1, "cmd": "dev.faults.set", "stall": true})).unwrap();
    let stalled = json!({"id": 2, "cmd": "list-workspaces"});
    assert_eq!(send_within(&mux, client, &stalled, Duration::from_millis(300)), None);
    assert_eq!(send(&mux, client, &json!({"id": 3, "cmd": "ping"})).unwrap()["ok"], json!(true));
    send(&mux, client, &json!({"id": 4, "cmd": "dev.faults.set"})).unwrap();
    assert_eq!(
        send(&mux, client, &json!({"id": 5, "cmd": "list-workspaces"})).unwrap()["ok"],
        json!(true)
    );
}

#[test]
fn a_delayed_line_runs_after_its_delay() {
    let (mux, client) = session("dev-faults-delay");
    send(&mux, client, &json!({"id": 1, "cmd": "dev.faults.set", "delay_ms": 150})).unwrap();
    let started = Instant::now();
    let reply = send(&mux, client, &json!({"id": 2, "cmd": "list-workspaces"})).unwrap();
    assert_eq!(reply["ok"], json!(true), "{reply}");
    assert!(started.elapsed() >= Duration::from_millis(150), "{:?}", started.elapsed());
    let started = Instant::now();
    send(&mux, client, &json!({"id": 3, "cmd": "ping"})).unwrap();
    assert!(started.elapsed() < Duration::from_millis(150), "ping is exempt from the delay");
    send(&mux, client, &json!({"id": 4, "cmd": "dev.faults.set"})).unwrap();
}

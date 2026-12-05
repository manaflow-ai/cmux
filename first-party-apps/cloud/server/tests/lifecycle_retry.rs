//! One retry rule for every machine lifecycle call (`ops::lifecycle_retry`):
//! a Pause, a Delete, a Rename and a Resize ride through a failing provider
//! the way a Resume does (`fault_pause_vm_http.rs`), so no client keeps a
//! retry loop of its own. Before this the Mac app asked a pause again itself
//! (three tries, no wait, only on `mutation.indeterminate`) and asked a
//! rename, a resize or a delete exactly once, so a 503 on a Pause reached the
//! person as a failure while the same 503 on a Resume was waited out.
//!
//! Each call, sent once:
//!
//! - through transient refusals (a 503, a 502, an unknown outcome) is asked
//!   again with growing waits and the same idempotency key, and answers the
//!   change once the fault clears;
//! - through a fault that never clears answers inside the 30 s bound, names
//!   its step and stays retryable;
//! - with a final refusal is asked once, answers at once and names its step.
//!
//! The serve loop runs for real (`serve_with`); the platform API is the fake
//! control plane with an `http` fault script, and the loop's timers run on a
//! manual clock, so a run takes milliseconds.

mod attach_common;
mod common;
mod edge_common;
mod serve_common;

use attach_common::{FakeSpawner, FakeTransport, ManualClock, attach};
use cmux_cloud::WireError;
use cmux_cloud::ports::Edge;
use edge_common::{FakeTransfer, FakeTunnel};
use serde_json::{Value, json};
use serve_common::Host;
use std::sync::Arc;
use std::time::Duration;

const MACHINE: &str = "vm_alpha01";
const BOUND: Duration = Duration::from_secs(30);
/// Retries of a fault that never clears: the waits 0.5+1+2+4+8+8 s fit in
/// [`BOUND`], one more 8 s wait does not.
const RETRIES_IN_BOUND: usize = 6;

/// The four calls that had no rule of their own: `(step, op, args)`.
fn calls() -> Vec<(&'static str, &'static str, Value)> {
    vec![
        ("pause", "cloud.machine.pause", json!({ "machine": MACHINE })),
        ("delete", "cloud.machine.delete", json!({ "machine": MACHINE })),
        ("rename", "cloud.machine.rename", json!({ "machine": MACHINE, "name": "build box" })),
        (
            "resize",
            "cloud.machine.resize",
            json!({ "machine": MACHINE, "size": { "cpu": 4, "memory_mb": 8192, "disk_mb": 16384 } }),
        ),
    ]
}

fn host_with_clock() -> (Host, ManualClock) {
    let clock = ManualClock::default();
    let spawner = FakeSpawner::default();
    let attach =
        attach(&spawner, &FakeTransport::default()).with_wait_clock(Arc::new(clock.clone()));
    let edge = Edge::new(Arc::new(FakeTunnel::default()), Box::new(FakeTransfer::default()));
    (Host::start_with(&["vm-lifecycle"], spawner, attach, edge), clock)
}

fn refusal(code: &str, message: &str, retryable: bool) -> WireError {
    WireError { code: code.into(), message: message.into(), retryable, ..Default::default() }
}

fn http_503() -> WireError {
    refusal("cloud.provider.unavailable", "the provider did not answer", true)
}

fn unknown_outcome() -> WireError {
    refusal("mutation.indeterminate", "the call was cut off", true)
}

struct Settled {
    result: Value,
    waits: Vec<Duration>,
}

/// Reads until op `id` answers, firing the loop's timers when it waits: each
/// pause must hold exactly one timer (one parked op).
fn settle(host: &mut Host, clock: &ManualClock, id: &str) -> Settled {
    let mut waits = Vec::new();
    for _ in 0..400 {
        if let Some(line) = host.next_within(Duration::from_millis(50)) {
            if line["type"] == "result" && line["id"] == id {
                assert!(clock.pending_delays().is_empty(), "a timer outlived its op: {line}");
                return Settled { result: line, waits };
            }
            continue;
        }
        let pending = clock.pending_delays();
        if pending.is_empty() {
            continue;
        }
        assert_eq!(pending.len(), 1, "op {id} waits on one timer, not {pending:?}");
        waits.push(pending[0]);
        assert_eq!(clock.fire_all(), 1);
    }
    panic!("op {id} never answered; waits so far {waits:?}");
}

fn send(host: &Host, op: &str, args: &Value, key: &str) {
    host.send(&json!({ "type": "op", "id": "c", "op": op, "args": args, "origin": "user",
        "idempotency_key": key }));
}

/// The waits of `n` retries: 0.5 s, doubling, at most 8 s.
fn backoff(n: usize) -> Vec<Duration> {
    (0..n)
        .map(|i| Duration::from_millis(500 * (1u64 << i.min(4))).min(Duration::from_secs(8)))
        .collect()
}

#[test]
fn every_call_rides_through_transient_refusals_with_one_key() {
    for (step, op, args) in calls() {
        let (mut host, clock) = host_with_clock();
        host.cloud.fault_op(op, [http_503(), unknown_outcome(), http_503()]);
        send(&host, op, &args, "key-1");
        let Settled { result, waits } = settle(&mut host, &clock, "c");
        assert_eq!(result["ok"], true, "{step} recovers once the fault clears: {result}");
        assert_eq!(waits, backoff(3), "{step}: one growing wait per refusal");
        let sent = host.cloud.calls_of(op);
        assert_eq!(sent.len(), 4, "{step}: one try per refusal, then the call");
        assert!(
            sent.iter().all(|c| c.idempotency_key.as_deref() == Some("key-1")),
            "{step}: every try carries the caller's key: {sent:?}"
        );
        match step {
            "delete" => assert_eq!(result["result"]["deleted"], true, "{result}"),
            "pause" => assert_eq!(result["result"]["machine"]["status"], "paused", "{result}"),
            "rename" => assert_eq!(result["result"]["machine"]["name"], "build box", "{result}"),
            _ => assert_eq!(result["result"]["machine"]["size"]["memory_mb"], 8192, "{result}"),
        }
    }
}

#[test]
fn a_fault_that_never_clears_ends_inside_the_bound_and_names_the_step() {
    for (step, op, args) in calls() {
        let (mut host, clock) = host_with_clock();
        host.cloud.fault_op_always(op, http_503());
        send(&host, op, &args, "key-1");
        let Settled { result, waits } = settle(&mut host, &clock, "c");
        assert_eq!(result["ok"], false, "{step}: {result}");
        assert_eq!(waits, backoff(RETRIES_IN_BOUND), "{step}");
        assert!(waits.iter().sum::<Duration>() <= BOUND, "{step}: {waits:?}");
        assert_eq!(host.cloud.calls_of(op).len(), RETRIES_IN_BOUND + 1, "{step}");
        let error = &result["error"];
        assert_eq!(error["step"], step, "the answer names the step: {result}");
        assert_eq!(error["retryable"], true, "asking again may work: {result}");
        let message = error["message"].as_str().expect("message");
        assert!(
            message.contains(&format!("stopped at its {step} step after 7 tries in 23 s")),
            "{step}: {message}"
        );
    }
}

#[test]
fn a_final_refusal_is_asked_once_and_names_the_step() {
    for (step, op, args) in calls() {
        let (mut host, clock) = host_with_clock();
        host.cloud
            .fault_op_always(op, refusal("cloud.machine.not_found", "no such machine", false));
        send(&host, op, &args, "key-1");
        let Settled { result, waits } = settle(&mut host, &clock, "c");
        assert!(waits.is_empty(), "{step}: a final refusal is never waited out: {waits:?}");
        assert_eq!(host.cloud.calls_of(op).len(), 1, "{step}: asked once");
        assert_eq!(result["ok"], false, "{step}: {result}");
        assert_eq!(result["error"]["retryable"], false, "{step}: {result}");
        assert_eq!(result["error"]["step"], step, "{step}: {result}");
        assert_eq!(result["error"]["upstream_code"], "cloud.machine.not_found", "{step}: {result}");
    }
}

#[test]
fn a_refusal_a_person_must_answer_is_never_waited_out() {
    let (mut host, clock) = host_with_clock();
    host.cloud.fault_op_always(
        "cloud.machine.delete",
        refusal("approval.pending", "approve it in your Feed", true),
    );
    send(&host, "cloud.machine.delete", &json!({ "machine": MACHINE }), "key-1");
    let Settled { result, waits } = settle(&mut host, &clock, "c");
    assert!(waits.is_empty(), "an approval is the person's to give: {waits:?}");
    assert_eq!(host.cloud.calls_of("cloud.machine.delete").len(), 1, "{result}");
    assert_eq!(result["ok"], false, "{result}");
}

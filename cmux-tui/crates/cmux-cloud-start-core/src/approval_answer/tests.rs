use super::*;
use serde_json::json;

const REQ: &str = "apr_1";
const OP: &str = "cloud.machine.create";

fn request(steps: Vec<Value>) -> Request {
    Request {
        request: REQ.into(),
        op: OP.into(),
        params: json!({"name": "box", "size": {"cpu": 2}}),
        team: "team_a".into(),
        steps,
        elapsed_ms: 0,
        deadline_ms: None,
    }
}

fn call(next: Next) -> (String, Value) {
    match next {
        Next::Call { path, body, .. } => (path, body),
        Next::Done { outcome } => panic!("expected a call, got {outcome:?}"),
    }
}

fn done(next: Next) -> Outcome {
    match next {
        Next::Done { outcome } => outcome,
        Next::Call { path, body, .. } => panic!("expected done, got {path} {body}"),
    }
}

fn item(team: &str, digest: &str) -> Value {
    json!({"id": "fi_1", "kind": "approve",
        "prompt": {"action": {"type": "tool", "tool": OP, "input": {"approval": {"team": team, "request": REQ, "digest": digest}}}},
        "poster": {"kind": "integration", "scope": format!("system:cloud:{team}")}})
}

fn held(state: &str) -> Value {
    json!({"value": {"op": OP, "state": state, "params": {"size": {"cpu": 2}, "name": "box"}, "digest": "dg_1"}})
}

#[test]
fn the_first_call_is_the_one_call_approve() {
    let (path, body) = call(next(&request(vec![])));
    assert_eq!(path, "v1/ops");
    assert_eq!(
        body,
        json!({"op": "integration.approval.approve", "origin": "user", "idempotency_key": "approve:apr_1",
            "params": {"request": REQ, "op": OP, "params": {"name": "box", "size": {"cpu": 2}}, "team": "team_a"}})
    );
}

#[test]
fn the_one_call_answer_carries_the_machine() {
    let reply = json!({"ok": true, "value": {"request": REQ, "answered": "here", "state": "done",
        "reply": {"ok": true, "value": {"machine": {"id": "vm_1"}}}}});
    assert_eq!(
        done(next(&request(vec![reply]))),
        Outcome::Approved { reply: Some(json!({"machine": {"id": "vm_1"}})) }
    );
}

#[test]
fn a_run_still_going_or_refused_carries_no_reply_so_the_create_is_retried() {
    for value in [
        json!({"request": REQ, "answered": "here", "state": "running"}),
        json!({"request": REQ, "answered": "here", "state": "done", "reply": {"ok": false, "error": {"code": "cloud.quota.exceeded"}}}),
    ] {
        let reply = json!({"ok": true, "value": value});
        assert_eq!(done(next(&request(vec![reply]))), Outcome::Approved { reply: None });
    }
}

#[test]
fn answered_elsewhere_is_answered_with_its_reply() {
    let reply = json!({"ok": true, "value": {"request": REQ, "answered": "elsewhere", "state": "done",
        "reply": {"ok": true, "value": {"machine": {"id": "vm_1"}}}}});
    assert_eq!(
        done(next(&request(vec![reply]))),
        Outcome::AnsweredElsewhere { reply: Some(json!({"machine": {"id": "vm_1"}})) }
    );
}

#[test]
fn a_mismatch_of_the_one_call_is_the_mismatch_with_no_fallback() {
    let reply = json!({"ok": false, "error": {"code": "approval.mismatch", "details": {"reason": "params"}}});
    assert_eq!(done(next(&request(vec![reply]))), Outcome::Mismatch { reason: "params".into() });
    let other = json!({"ok": false, "error": {"code": "feed.closed"}});
    assert_eq!(done(next(&request(vec![other]))), Outcome::Refused { code: "feed.closed".into() });
}

#[test]
fn a_server_without_it_falls_back_to_the_three_calls() {
    for refusal in [
        json!({"ok": false, "error": {"code": "approval.one_call_off"}}),
        json!({"ok": false, "error": {"code": "validation.invalid", "message": "unknown mutation integration.approval.approve"}}),
        json!({"code": "validation.invalid", "message": "unknown mutation integration.approval.approve"}),
    ] {
        let (path, body) = call(next(&request(vec![refusal.clone()])));
        assert_eq!(path, "v1/read");
        assert_eq!(body, json!({"op": "integration.approval.get", "params": {"request": REQ}}));
        let (path, body) = call(next(&request(vec![refusal.clone(), held("pending")])));
        assert_eq!(path, "v1/read");
        assert_eq!(
            body,
            json!({"op": "feed.list", "params": {"state": "open", "type": "request", "kind": "approve", "poster_kind": "integration", "limit": 100}})
        );
        let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
        let (path, body) =
            call(next(&request(vec![refusal.clone(), held("pending"), open.clone()])));
        assert_eq!(path, "v1/ops");
        assert_eq!(
            body,
            json!({"op": "feed.answer", "origin": "user", "idempotency_key": "approve:apr_1",
                "params": {"item": "fi_1", "answer": {"decision": "allow", "scope": "once"}}})
        );
        let answered = json!({"ok": true});
        assert_eq!(
            done(next(&request(vec![refusal, held("pending"), open, answered]))),
            Outcome::Approved { reply: None }
        );
    }
}

#[test]
fn the_fallback_keeps_every_check() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let with = |steps: Vec<Value>| done(next(&request([vec![off.clone()], steps].concat())));
    let mut other_op = held("pending");
    other_op["value"]["op"] = json!("cloud.machine.delete");
    assert_eq!(with(vec![other_op]), Outcome::Mismatch { reason: "op".into() });
    assert_eq!(with(vec![held("done")]), Outcome::Mismatch { reason: "state".into() });
    let mut other_params = held("pending");
    other_params["value"]["params"] = json!({"name": "other"});
    assert_eq!(with(vec![other_params]), Outcome::Mismatch { reason: "params".into() });
    let mut no_digest = held("pending");
    no_digest["value"].as_object_mut().unwrap().remove("digest");
    assert_eq!(with(vec![no_digest]), Outcome::Mismatch { reason: "digest".into() });
    // No open item of the create's team: the closed list decides answered elsewhere or the closed-item mismatch.
    let other_team = json!({"value": {"items": [item("team_b", "dg_1")]}});
    let (_, closed) = call(next(&request(vec![off.clone(), held("pending"), other_team.clone()])));
    assert_eq!(closed["params"]["state"], "closed");
    assert_eq!(closed["params"]["order"], "recent");
    assert_eq!(
        with(vec![held("pending"), other_team.clone(), json!({"value": {"items": []}})]),
        Outcome::Mismatch { reason: CLOSED_ITEM.into() }
    );
    assert_eq!(
        with(vec![
            held("pending"),
            other_team,
            json!({"value": {"items": [item("team_a", "dg_1")]}})
        ]),
        Outcome::AnsweredElsewhere { reply: None }
    );
    let wrong_digest = json!({"value": {"items": [item("team_a", "dg_2")]}});
    assert_eq!(
        with(vec![held("pending"), wrong_digest.clone(), wrong_digest]),
        Outcome::Mismatch { reason: CLOSED_ITEM.into() }
    );
    // A refused read or answer is refused with its code.
    assert_eq!(
        with(vec![json!({"error": {"code": "auth.forbidden"}})]),
        Outcome::Refused { code: "auth.forbidden".into() }
    );
    let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
    assert_eq!(
        with(vec![held("pending"), open, json!({"ok": false, "error": {"code": "feed.closed"}})]),
        Outcome::Refused { code: "feed.closed".into() }
    );
}

#[test]
fn an_empty_team_never_matches_an_item() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let mut r = request(vec![
        off,
        held("pending"),
        json!({"value": {"items": [item("", "dg_1")]}}),
        json!({"value": {"items": []}}),
    ]);
    r.team = String::new();
    assert_eq!(done(next(&r)), Outcome::Mismatch { reason: CLOSED_ITEM.into() });
}

/// Runs one whole answer through `memo` at `now`, the replies in order, as the app does (every reply so far each call).
fn answer_with(memo: &mut Memo, now: u64, replies: &[Value]) -> (Vec<String>, Outcome) {
    let mut steps = Vec::new();
    let mut ops = Vec::new();
    loop {
        match memo.next(&request(steps.clone()), now) {
            Next::Call { body, .. } => {
                ops.push(body["op"].as_str().unwrap_or_default().to_owned());
                steps.push(replies[steps.len()].clone());
            }
            Next::Done { outcome } => return (ops, outcome),
        }
    }
}

#[test]
fn a_team_whose_backend_refused_the_one_call_skips_it_on_the_next_approval() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
    let three = [held("pending"), open, json!({"ok": true})];
    let mut memo = Memo::default();
    // First approval: the one call, refused, then the three calls.
    let first = [vec![off], three.to_vec()].concat();
    let (ops, outcome) = answer_with(&mut memo, 1_000, &first);
    assert_eq!(
        ops,
        ["integration.approval.approve", "integration.approval.get", "feed.list", "feed.answer"]
    );
    assert_eq!(outcome, Outcome::Approved { reply: None });
    // The next one goes straight to the three calls, with every check kept.
    let (ops, outcome) = answer_with(&mut memo, 2_000, &three);
    assert_eq!(ops, ["integration.approval.get", "feed.list", "feed.answer"]);
    assert_eq!(outcome, Outcome::Approved { reply: None });
    let mut other_params = held("pending");
    other_params["value"]["params"] = json!({"name": "other"});
    assert_eq!(
        answer_with(&mut memo, 2_500, &[other_params]).1,
        Outcome::Mismatch { reason: "params".into() }
    );
    // An approval already on the three calls keeps reading its steps as theirs when the team's entry ends meanwhile.
    let r = request(vec![]);
    assert_eq!(call(memo.next(&r, 3_000)).1["op"], "integration.approval.get");
    let late = 1_000 + ONE_CALL_OFF_MS + 1;
    assert_eq!(call(memo.next(&request(vec![held("pending")]), late)).1["op"], "feed.list");
    // Past its bound the team is asked the one call again, so a backend that turned it on is used.
    let (_, body) = call(memo.next(&request(vec![]), late));
    assert_eq!(body["op"], ONE_CALL_OP);
}

#[test]
fn a_backend_with_the_one_call_keeps_it_and_another_team_is_not_skipped() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let ok = json!({"ok": true, "value": {"request": REQ, "answered": "here", "state": "done",
        "reply": {"ok": true, "value": {"machine": {"id": "vm_1"}}}}});
    let mut memo = Memo::default();
    for now in [1, 2] {
        let (ops, outcome) = answer_with(&mut memo, now, std::slice::from_ref(&ok));
        assert_eq!(ops, [ONE_CALL_OP]);
        assert_eq!(outcome, Outcome::Approved { reply: Some(json!({"machine": {"id": "vm_1"}})) });
    }
    // An unknown op (an older backend, or a malformed call) is not remembered: only the flag's own refusal is.
    let invalid = json!({"ok": false, "error": {"code": "validation.invalid"}});
    let _ = memo.next(&request(vec![invalid]), 3);
    assert_eq!(call(memo.next(&request(vec![]), 4)).1["op"], ONE_CALL_OP);
    // team_a's refusal leaves team_b on the one call.
    let _ = memo.next(&request(vec![off]), 5);
    let mut b = request(vec![]);
    b.team = "team_b".into();
    assert_eq!(call(memo.next(&b, 6)).1["op"], ONE_CALL_OP);
    assert_eq!(call(memo.next(&request(vec![]), 6)).1["op"], "integration.approval.get");
}

fn unreachable() -> Value {
    json!({"ok": false, "error": {"code": "owner.unreachable", "message": "Error: Network connection lost.", "retryable": true}})
}

#[test]
fn a_retryable_refusal_sends_the_same_step_again() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
    // The one call, approval.get, feed.list and feed.answer each get their own call again, as an HTTP body or a reply.
    let first = call(next(&request(vec![])));
    assert_eq!(call(next(&request(vec![unreachable()]))), first);
    let get = call(next(&request(vec![off.clone()])));
    assert_eq!(
        call(next(&request(vec![
            off.clone(),
            json!({"code": "owner.unreachable", "message": "x"})
        ]))),
        get
    );
    let list = call(next(&request(vec![off.clone(), held("pending")])));
    assert_eq!(call(next(&request(vec![off.clone(), held("pending"), unreachable()]))), list);
    let answer = call(next(&request(vec![off.clone(), held("pending"), open.clone()])));
    let indeterminate = json!({"ok": false, "error": {"code": "mutation.indeterminate"}});
    assert_eq!(
        call(next(&request(vec![
            off.clone(),
            held("pending"),
            open.clone(),
            indeterminate.clone()
        ]))),
        answer
    );
    // The resent step's reply reads at its place: the resent answer replays and the approval is answered.
    assert_eq!(
        done(next(&request(vec![
            off,
            unreachable(),
            held("pending"),
            open,
            indeterminate,
            json!({"ok": true})
        ]))),
        Outcome::Approved { reply: None }
    );
}

#[test]
fn a_retryable_refusal_is_resent_with_backoff_until_the_deadline() {
    let first = call(next(&request(vec![])));
    let refused = Outcome::Refused { code: "owner.unreachable".into() };
    // An app that sends its deadline (ms from its first ask) and the time spent waits each resend's afterMs.
    let timed = |refusals: usize, elapsed_ms: u64, deadline_ms: u64| {
        let mut r = request(vec![unreachable(); refusals]);
        (r.elapsed_ms, r.deadline_ms) = (elapsed_ms, Some(deadline_ms));
        next(&r)
    };
    let after = |next: Next| match next {
        Next::Call { after_ms, .. } => after_ms,
        Next::Done { outcome } => panic!("expected a resend, got {outcome:?}"),
    };
    // 250 ms, doubled each time, at most 4 s, the same step every time, while the wait ends inside the deadline.
    let waits: Vec<_> = (1..=7).map(|n| after(timed(n, 0, 120_000))).collect();
    let expected: [u64; 7] = [250, 500, 1_000, 2_000, 4_000, 4_000, 4_000];
    assert_eq!(waits, expected.map(Some));
    assert_eq!(call(timed(12, 60_000, 120_000)), first);
    assert_eq!(after(timed(3, 118_000, 120_000)), Some(1_000));
    // A wait that would end past the deadline is not asked: the outcome is the refusal's own code.
    assert_eq!(done(timed(3, 119_000, 120_000)), refused);
    // A clock that stands still still ends: the waits already asked count as time spent (250+500+1000+2000+4000).
    assert_eq!(after(timed(5, 0, 10_000)), Some(4_000));
    assert_eq!(done(timed(6, 0, 10_000)), refused);
    // The app reads the wait as `afterMs`, and sends its clock as `elapsedMs` and `deadlineMs`; a first call has no wait.
    assert_eq!(serde_json::to_value(timed(1, 0, 120_000)).unwrap()["afterMs"], 250);
    assert!(serde_json::to_value(next(&request(vec![]))).unwrap().get("afterMs").is_none());
    let asked = json!({"request": REQ, "op": OP, "params": {}, "team": "t", "steps": [],
        "elapsedMs": 9, "deadlineMs": 120_000});
    let sent: Request = serde_json::from_value(asked).unwrap();
    assert_eq!((sent.elapsed_ms, sent.deadline_ms), (9, Some(120_000)));
    // An app built before the deadline (none sent) cannot wait and asks at most eight times: it gets the resends that
    // fit those asks on the longest path, and ends on the refusal's own code, never `too_many_steps`.
    assert_eq!(call(next(&request(vec![unreachable(); 3]))), first);
    assert_eq!(done(next(&request(vec![unreachable(); 4]))), refused);
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
    let last_step_refused = [vec![off, held("pending"), open], vec![unreachable(); 4]].concat();
    let (ops, outcome) = answer_with(&mut Memo::default(), 0, &last_step_refused);
    assert_eq!(outcome, refused);
    assert!(ops.len() < 8, "{ops:?} and the ask that reads the outcome pass eight asks");
}

#[test]
fn a_refusal_that_is_not_retryable_ends_it_at_once() {
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let forbidden = json!({"code": "auth.forbidden", "message": "no"});
    assert_eq!(
        done(next(&request(vec![off, forbidden]))),
        Outcome::Refused { code: "auth.forbidden".into() }
    );
}

#[test]
fn the_memo_reads_a_resent_one_call_refusal_at_its_place() {
    let mut memo = Memo::default();
    let off = json!({"ok": false, "error": {"code": "approval.one_call_off"}});
    let open = json!({"value": {"items": [item("team_a", "dg_1")]}});
    let (ops, outcome) = answer_with(
        &mut memo,
        0,
        &[unreachable(), off, held("pending"), unreachable(), open.clone(), json!({"ok": true})],
    );
    assert_eq!(
        ops,
        [
            ONE_CALL_OP,
            ONE_CALL_OP,
            "integration.approval.get",
            "feed.list",
            "feed.list",
            "feed.answer"
        ]
    );
    assert_eq!(outcome, Outcome::Approved { reply: None });
    // The one_call_off behind the resend is still remembered: the next approval goes straight to the three calls.
    let (ops, outcome) = answer_with(&mut memo, 1, &[held("pending"), open, json!({"ok": true})]);
    assert_eq!(ops, ["integration.approval.get", "feed.list", "feed.answer"]);
    assert_eq!(outcome, Outcome::Approved { reply: None });
}

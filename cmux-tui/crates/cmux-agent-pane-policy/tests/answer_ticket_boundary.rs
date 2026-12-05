//! Contract tests for the optional Rust boundary, not proof of native host provenance.
#![allow(
    clippy::indexing_slicing,
    reason = "asserts read serde_json Values by key; a missing key reads as null and fails the assert"
)]
use cmux_agent_pane_policy::check::{
    AnswerTicketOrigin, AnswerTicketRequest, AnswerTicketVerifier, GesturePick,
    check_frame_with_answer_tickets,
};
use cmux_agent_pane_policy::gesture::PermissionOptions;
use cmux_agent_pane_policy::{Checked, FrameState, Gesture, PaneSessions, Refusal, check_frame};
use serde_json::{Value, json};

struct HostTicket {
    pick: GesturePick,
    session: String,
    origin: AnswerTicketOrigin,
    valid: bool,
    available: bool,
    attempts: usize,
}
impl AnswerTicketVerifier for HostTicket {
    fn redeem(&mut self, request: AnswerTicketRequest<'_>) -> Option<AnswerTicketOrigin> {
        self.attempts += 1;
        let available = std::mem::replace(&mut self.available, false);
        (available
            && self.valid
            && request.ticket == "native-ticket"
            && request.pick == &self.pick
            && request.session_id == Some(self.session.as_str()))
        .then_some(self.origin)
    }
}
fn answer() -> Value {
    json!({"jsonrpc":"2.0", "id":7, "method":"_acpmux/permission_respond", "params":{
        "sessionId":"own", "permissionId":"p1", "optionId":"yes", "answers":{"choice":"A"},
        "_meta":{"cmuxGesture":"native-ticket"}
    }})
}
fn ticket(frame: &Value, origin: AnswerTicketOrigin) -> HostTicket {
    HostTicket {
        pick: GesturePick::new(frame["method"].as_str(), frame["params"].as_object().unwrap()),
        session: "own".into(),
        origin,
        valid: true,
        available: true,
        attempts: 0,
    }
}
fn with_state(f: impl FnOnce(&FrameState<'_>)) {
    let scope = PaneSessions::new();
    scope.add("own");
    let options = PermissionOptions::new();
    options.observe(json!({"method":"_acpmux/permission_pending", "params":{
        "permissionId":"p1", "request":{
            "options":[{"optionId":"yes", "kind":"allow_once"}, {"optionId":"no", "kind":"reject_once"}],
            "toolCall":{"_meta":{"acpmux":{"question":{"items":[{"id":"choice", "prompt":"Choose"}]}}}}
        }
    }}).as_object().unwrap(), None);
    f(&FrameState {
        is_first: false,
        local_app_token: None,
        mode_fields: None,
        remote_wire: false,
        gesture: Gesture::Key,
        scope: &scope,
        options: &options,
    });
}
fn gesture_refused(checked: Checked) {
    let Checked::Refuse { refused, spend } = checked else { panic!("unverified answer passed") };
    assert_eq!(refused.refusal, Refusal::GestureRequired);
    assert_eq!(spend.as_deref(), Some("native-ticket"));
}

/// cmux#74936: a question's answer is the person's reply to the agent and goes like a Send. A key
/// press (the card's number keys, Return on a row, ⌘↩) or no gesture at all passes it, the host's
/// ticket verifier is never asked, and a ticket that would not redeem refuses nothing.
#[test]
fn a_question_answer_needs_no_click_and_no_verified_ticket() {
    with_state(|state| {
        let frame = answer();
        let Checked::Frame { frame: checked, facts } = check_frame(&frame.to_string(), state)
        else {
            panic!("a question's answer was refused for want of a click")
        };
        assert!(
            facts.question_answer && facts.needs_gesture && !facts.needs_click && !facts.free()
        );
        assert_eq!(facts.redeemed_answer, None);
        assert_eq!(facts.ticket.as_deref(), Some("native-ticket"));
        assert!(checked["params"].get("_meta").is_none());
        assert_eq!(facts.to_json()["question_answer"], true);
        for mismatch in ["none", "approval_or_freshness", "answer", "session", "unknown_ticket"] {
            let mut host = ticket(&frame, AnswerTicketOrigin::QuestionReturn);
            match mismatch {
                "approval_or_freshness" => host.valid = false,
                "answer" => {
                    host.pick.params.as_mut().unwrap().insert("answers".into(), json!("other"));
                }
                "session" => host.session = "other".into(),
                "unknown_ticket" => host.available = false,
                _ => {}
            }
            let Checked::Frame { facts, .. } =
                check_frame_with_answer_tickets(&frame.to_string(), state, &mut host)
            else {
                panic!("{mismatch}: a question's answer was refused")
            };
            assert!(facts.question_answer && !facts.needs_click, "{mismatch}");
            assert_eq!(host.attempts, 0, "{mismatch}: no ticket is redeemed for a question");
        }
    });
}

/// A tool permission's allow keeps the click rule: a key and a raw ticket stay closed, only a
/// verified native click or Return redeems once.
#[test]
fn a_tool_permission_allow_still_needs_a_verified_click() {
    let scope = PaneSessions::new();
    scope.add("own");
    let options = PermissionOptions::new();
    options.observe(json!({"method":"_acpmux/permission_pending", "params":{
        "permissionId":"p2", "request":{
            "options":[{"optionId":"yes", "kind":"allow_once"}, {"optionId":"no", "kind":"reject_once"}],
            "toolCall":{"title":"rm -rf build"}
        }
    }}).as_object().unwrap(), None);
    let state = FrameState {
        is_first: false,
        local_app_token: None,
        mode_fields: None,
        remote_wire: false,
        gesture: Gesture::Key,
        scope: &scope,
        options: &options,
    };
    let frame = json!({"jsonrpc":"2.0", "id":8, "method":"_acpmux/permission_respond", "params":{
        "sessionId":"own", "permissionId":"p2", "optionId":"yes", "_meta":{"cmuxGesture":"native-ticket"}
    }});
    gesture_refused(check_frame(&frame.to_string(), &state));
    let mut host = ticket(&frame, AnswerTicketOrigin::Click);
    let Checked::Frame { facts, .. } =
        check_frame_with_answer_tickets(&frame.to_string(), &state, &mut host)
    else {
        panic!("verified native click refused")
    };
    assert!(!facts.question_answer && facts.needs_click);
    assert_eq!(facts.redeemed_answer, Some(AnswerTicketOrigin::Click));
    gesture_refused(check_frame_with_answer_tickets(&frame.to_string(), &state, &mut host));
}

/// A card the daemon raises for the person alone (a folder trust, a chat move) draws as a question
/// but is no question here: it keeps the click rule, and `answers` to it are refused.
#[test]
fn a_person_card_keeps_the_click_and_takes_no_answers() {
    for card in [json!({"trust": {"cwd": "/w"}}), json!({"moveAsk": {"askId": "m1"}})] {
        let scope = PaneSessions::new();
        scope.add("own");
        let options = PermissionOptions::new();
        let mut acpmux = card.clone();
        acpmux["question"] =
            json!({"harness": "acp", "items": [{"id": "choice", "prompt": "Trust /w?"}]});
        options.observe(json!({"method":"_acpmux/permission_pending", "params":{
            "permissionId":"p3", "request":{
                "options":[{"optionId":"yes", "kind":"allow_once"}, {"optionId":"no", "kind":"reject_once"}],
                "toolCall":{"_meta":{"acpmux": acpmux}}
            }
        }}).as_object().unwrap(), None);
        assert_eq!(options.question_keys("p3"), None, "{card}");
        let state = FrameState {
            is_first: false,
            local_app_token: None,
            mode_fields: None,
            remote_wire: false,
            gesture: Gesture::Key,
            scope: &scope,
            options: &options,
        };
        let pick = json!({"jsonrpc":"2.0", "id":9, "method":"_acpmux/permission_respond", "params":{
            "sessionId":"own", "permissionId":"p3", "optionId":"yes", "_meta":{"cmuxGesture":"native-ticket"}
        }});
        gesture_refused(check_frame(&pick.to_string(), &state));
        let mut forged = pick.clone();
        forged["params"]["answers"] = json!({"choice": "yes"});
        let Checked::Refuse { refused, .. } = check_frame(&forged.to_string(), &state) else {
            panic!("answers to a person card passed: {card}")
        };
        assert_eq!(refused.refusal, Refusal::IntentInvalid, "{card}");
    }
}

#[test]
fn return_is_not_generic_approval_and_denies_do_not_consume_a_ticket() {
    with_state(|state| {
        for option in ["yes", "unknown", "no"] {
            let mut frame = answer();
            frame["params"].as_object_mut().unwrap().remove("answers");
            frame["params"]["optionId"] = json!(option);
            let mut host = ticket(&frame, AnswerTicketOrigin::QuestionReturn);
            let checked = check_frame_with_answer_tickets(&frame.to_string(), state, &mut host);
            if option == "no" {
                let Checked::Frame { facts, .. } = checked else { panic!("deny refused") };
                assert!(!facts.needs_gesture);
                assert_eq!(facts.redeemed_answer, None);
                assert_eq!(host.attempts, 0);
            } else {
                gesture_refused(checked);
            }
        }
    });
}

#[test]
fn structural_refusal_precedes_verifier_and_preserves_spending() {
    with_state(|state| {
        let mut frame = answer();
        let mut host = ticket(&frame, AnswerTicketOrigin::Click);
        frame["params"]["answers"] = json!({"not-the-question":"private answer"});
        let Checked::Refuse { refused, spend } =
            check_frame_with_answer_tickets(&frame.to_string(), state, &mut host)
        else {
            panic!("invalid answer passed")
        };
        assert_eq!(refused.refusal, Refusal::IntentInvalid);
        assert!(refused.cause.is_some());
        assert_eq!(spend.as_deref(), Some("native-ticket"));
        assert_eq!(host.attempts, 0);
    });
}

/// A prompt the next daemon run adopted comes again as `permission_reissued` (a daemon restart while
/// the question waited, cmux#74936's chat): its options and question are known from that record alone.
#[test]
fn a_reissued_question_is_known_from_its_reissue_record() {
    let options = PermissionOptions::new();
    let reissued = json!({"method": "_acpmux/event", "params": {"dir": "mux", "kind": "permission_reissued",
        "sessionId": "own", "msg": {"permissionId": "p4", "request": {
            "options": [{"optionId": "allow_once", "kind": "allow_once"}, {"optionId": "reject_once", "kind": "reject_once"}],
            "toolCall": {"_meta": {"acpmux": {"question": {"items": [{"id": "q0", "prompt": "Which?"}]}}}}}}}});
    options.observe(reissued.as_object().unwrap(), None);
    assert!(options.question_keys("p4").is_some_and(|keys| keys.contains("q0")));
    assert!(options.is_known_allow("p4", "allow_once"));
    assert!(options.is_deny("p4", "reject_once"));
}

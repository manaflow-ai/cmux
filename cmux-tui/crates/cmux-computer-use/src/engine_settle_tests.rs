//! The settle wait and what an action's reply says about its effect:
//! the wait's stops and ceiling, read-backs and confirmation, and when an
//! action counts as no visible change.

use std::sync::atomic::Ordering;

use super::super::*;
use super::{ctx, default_settling_engine, engine, settled, settling_engine};
use crate::desktop::fake::FakeDesktop;

#[test]
fn an_action_returns_the_window_after_it_in_one_reply() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, slept) = settling_engine(d.clone());
    let out = e.call(&ctx(Some("c1")), "click", &json!({"window_id": "1", "element_id": "e1"}));
    assert!(!out.is_error, "{:?}", out.body);
    let state = &out.body["state"];
    // Nothing seen before: the first capture after the floor is new.
    assert_eq!(state["unchanged"], false);
    assert_eq!(state["waited_ms"], 120);
    assert_eq!(state["width"], 1456);
    // The first look at the window: the whole outline, with small ids.
    assert_eq!(
        state["tree"],
        "[1] window \"com.apple.Safari window\"\n  [2] button \"OK\"\nFocus: no element of this window has keyboard focus"
    );
    assert!(out.png_base64.is_some());
    assert_eq!(*slept.0.lock().unwrap(), vec![Duration::from_millis(120)]);
    // The action is recorded without the state: a retry returns it as it was.
    let again = e.call(&ctx(Some("c1")), "click", &json!({"window_id": "1", "element_id": "e1"}));
    assert!(again.body.get("state").is_none() && again.png_base64.is_none());
    assert_eq!(d.events().len(), 1);
}

#[test]
fn the_settle_wait_stops_at_the_first_change() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, slept) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    // The app redraws on the third capture after the agent's screenshot.
    *d.repaint_from.lock().unwrap() = Some((4, 77));
    let out = e.call(&ctx(None), "press_key", &json!({"window_id": "1", "keys": "Return"}));
    let state = &out.body["state"];
    assert_eq!(state["unchanged"], false, "{state}");
    assert_eq!(state["waited_ms"], 320);
    assert_eq!(*d.captures.lock().unwrap(), 4);
    assert_eq!(slept.0.lock().unwrap().len(), 3);
    assert!(out.png_base64.is_some());
}

#[test]
fn the_settle_wait_never_passes_the_ceiling() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, _) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    let out = e.call(&ctx(None), "type_text", &json!({"window_id": "1", "text": "x"}));
    let state = &out.body["state"];
    // Nothing redraws: unchanged at the ceiling, no image (the agent has it).
    assert_eq!(state["unchanged"], true);
    assert_eq!(state["waited_ms"], 1000);
    assert!(out.png_base64.is_none());
    assert_eq!(*d.captures.lock().unwrap(), 1 + 10);
}

/// Leo (ask-cdfac12eab): "why do we ever even wait for screen frames? we
/// shouldnt bother most of the time i think". An app whose accessibility
/// signals are watched and that sent none, with its window unchanged after
/// the floor, returns at the floor after one capture: no frame-by-frame wait
/// to the ceiling.
#[test]
fn a_silent_app_is_not_watched_frame_by_frame() {
    let d = Arc::new(FakeDesktop::standard());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    let (e, slept) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    let out = e.call(&ctx(None), "type_text", &json!({"window_id": "1", "text": "x"}));
    let state = &out.body["state"];
    assert_eq!(state["unchanged"], true, "{state}");
    assert_eq!(state["waited_ms"], 120, "{state}");
    assert_eq!(*d.captures.lock().unwrap(), 1 + 1);
    assert_eq!(*slept.0.lock().unwrap(), vec![Duration::from_millis(120)]);
}

/// An app that signalled a change its window does not show yet is still
/// watched until the change shows (within the ceiling), a signal it sent
/// while the action ran included: the watch counts from before the action.
#[test]
fn a_signalled_change_is_waited_for_until_it_shows() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, _) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    // One signal since the watch started (sent while the key went in); the
    // app redraws on the third capture after the agent's screenshot.
    *d.signals.lock().unwrap() =
        Some(crate::desktop::Signals { in_window: 1, ..Default::default() });
    *d.repaint_from.lock().unwrap() = Some((4, 77));
    let out = e.call(&ctx(None), "press_key", &json!({"window_id": "1", "keys": "Return"}));
    assert_eq!(out.body["state"]["unchanged"], false, "{}", out.body);
    assert_eq!(*d.captures.lock().unwrap(), 1 + 3);
}

/// Quiet accessibility evidence can finish an adaptive settle even when the
/// window's pixels remain unchanged. The last read-back must still agree.
#[test]
fn quiet_semantic_settle_stops_repeated_unchanged_captures() {
    for (watching, peek, final_read, already, waited, outcome) in [
        (true, true, true, false, 120, "confirmed"),
        (true, true, false, false, 120, "uncertain"),
        (true, false, true, false, 1000, "confirmed"),
        (true, true, true, true, 1000, "uncertain"),
        (false, true, true, false, 1000, "confirmed"),
    ] {
        let mut d = FakeDesktop::standard();
        d.scale = 1.0;
        if watching {
            *d.signals.lock().unwrap() = Some(crate::desktop::Signals {
                in_window: 1,
                since_last_ms: Some(QUIET_MS),
                ..Default::default()
            });
        }
        *d.holds_after_step.lock().unwrap() = Some(peek);
        *d.reads_back.lock().unwrap() = Some(final_read);
        *d.already.lock().unwrap() = already;
        let d = Arc::new(d);
        let (e, _) = settling_engine(d.clone());
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        let out = e.call(&ctx(None), "type_text", &json!({"window_id": "1", "text": "x"}));
        assert!(!out.is_error, "{}", out.body);
        assert_eq!(out.body["state"]["unchanged"], true, "{}", out.body);
        assert_eq!(out.body["state"]["waited_ms"], waited, "{}", out.body);
        assert_eq!(out.body["outcome"], outcome, "{}", out.body);
        assert_eq!(*d.captures.lock().unwrap(), if waited == 120 { 2 } else { 11 });
        assert!(out.png_base64.is_none());
        assert_eq!(d.events().len(), 1, "the action is never repeated");
    }
}

/// Bug 5 and the verified results: input the route only delivered, whose
/// effect must show in the window (`shows`), after which nothing changed
/// through a real settle wait (pixels, elements, windows of any process,
/// the pasteboard, the app's accessibility signals) is `no_effect`, with the
/// older `evidence: no_visible_change` and its note (agents reported
/// unchanged state as done, 31 of 70 trials).
#[test]
fn a_delivered_action_with_no_visible_change_says_so() {
    let d = Arc::new(FakeDesktop::standard());
    *d.shows.lock().unwrap() = Some("text".into());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    // Review of 02ca109 (7): no_effect needs a read-back that read the
    // target unchanged.
    *d.reads_back.lock().unwrap() = Some(false);
    let (e, _) = settling_engine(d.clone());
    // The elements' baseline (a look at the tree), then the pixels'.
    assert!(!e.call(&ctx(None), "get_ui_tree", &json!({"window_id": "1"})).is_error);
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert!(!out.is_error, "{:?}", out.body);
    assert_eq!(out.body["state"]["unchanged"], true);
    assert_eq!(out.body["outcome"], "no_effect", "{}", out.body);
    assert_eq!(out.body["evidence"], "no_visible_change", "{}", out.body);
    assert_eq!(*d.responsive_reads.lock().unwrap(), 1);
    assert!(out.body.get("shows").is_none(), "{}", out.body);
    let note = out.body["note"].as_str().unwrap();
    // The app signalled nothing and its window held at the first look: the
    // settle ends there (ask-cdfac12eab), not at the 1 s ceiling.
    assert!(note.contains("no visible change within 120 ms"), "{}", out.body);
    assert!(note.contains("take a screenshot before retrying"), "{}", out.body);
}

/// Review of b4236e6 (3): a screenshot and then the action gives the
/// pixels a baseline but not the elements (the state's first look): an
/// effect in the elements is unknown, so it is never no_effect.
#[test]
fn a_first_look_at_the_elements_is_never_no_effect() {
    let d = Arc::new(FakeDesktop::standard());
    *d.shows.lock().unwrap() = Some("text".into());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    let (e, _) = settling_engine(d);
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert_eq!(out.body["state"]["unchanged"], true, "{}", out.body);
    assert_eq!(out.body["outcome"], "uncertain", "{}", out.body);
    assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
}

/// The truth matrix's FNs: a popover's button and a submenu item acted
/// where the window showed nothing. An effect that may not show (no
/// `shows`), or an app nobody could watch, is never `no_effect`.
#[test]
fn nothing_seen_is_no_effect_only_where_the_effect_must_show() {
    for (shows, listening) in [(None, true), (Some("text"), false)] {
        let d = Arc::new(FakeDesktop::standard());
        *d.shows.lock().unwrap() = shows.map(String::from);
        if listening {
            *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        }
        let (e, _) = settling_engine(d);
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
        assert_eq!(out.body["state"]["unchanged"], true);
        assert_eq!(out.body["outcome"], "uncertain", "{shows:?}: {}", out.body);
        assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
    }
}

/// An app's signal (a value changed in a popover), or a copy to the
/// pasteboard, is a change the window's pixels miss: `uncertain`, saying so,
/// and the signals are in the result.
#[test]
fn a_signal_or_a_copy_outside_the_pixels_is_not_no_effect() {
    for copy in [false, true] {
        let d = Arc::new(FakeDesktop::standard());
        *d.shows.lock().unwrap() = Some("text".into());
        let mut signals = crate::desktop::Signals::default();
        if !copy {
            signals.elsewhere = 1;
            signals.kinds.insert("AXValueChanged".into(), 1);
        }
        *d.signals.lock().unwrap() = Some(signals);
        *d.copies_on_input.lock().unwrap() = copy;
        let (e, _) = settling_engine(d.clone());
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        let out = e.call(&ctx(None), "press_key", &json!({"window_id": "1", "keys": "cmd+c"}));
        assert_eq!(out.body["outcome"], "uncertain", "{}", out.body);
        // The verdict already has positive evidence of a change.
        assert_eq!(*d.responsive_reads.lock().unwrap(), 0);
        let reason = out.body["outcome_reason"].as_str().unwrap();
        if copy {
            assert!(reason.contains("pasteboard"), "{reason}");
        } else {
            assert!(reason.contains("AXValueChanged"), "{reason}");
            assert_eq!(out.body["signals"]["elsewhere"], 1);
        }
    }
}

/// A route that reads the effect back is `confirmed`.
#[test]
fn a_read_back_is_confirmed() {
    let d = Arc::new(FakeDesktop::standard());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    let (e, _) = settling_engine(d.clone());
    let out = e.call(
        &ctx(None),
        "set_value",
        &json!({"window_id": "1", "element_id": "e1", "value": "x"}),
    );
    assert!(!out.is_error, "{}", out.body);
    assert_eq!(out.body["outcome"], "confirmed", "{}", out.body);
    assert_eq!(*d.responsive_reads.lock().unwrap(), 0);
}

/// Typed keys land after they are posted: the route's read-back, done
/// after the settle, confirms them; a read-back that fails confirms
/// nothing (and the request never reaches the result).
#[test]
fn a_read_back_after_the_settle_confirms_typed_keys() {
    for (reads, outcome) in [(true, "confirmed"), (false, "uncertain")] {
        let d = Arc::new(FakeDesktop::standard());
        *d.reads_back.lock().unwrap() = Some(reads);
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        d.repaint_from.lock().unwrap().replace((2, 9));
        let (e, _) = settling_engine(d);
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        let out = e.call(&ctx(None), "type_text", &json!({"window_id": "1", "text": "Zed"}));
        assert_eq!(out.body["outcome"], outcome, "{}", out.body);
        assert!(out.body.get("expect").is_none(), "{}", out.body);
        assert_eq!(out.body["evidence"], if reads { "confirmed" } else { "delivered" });
        assert_eq!(out.body["read_back"], if reads { "text" } else { "failed" });
    }
}

/// Review of b4236e6 (8): every confirmed result is read again after the
/// settle; an effect the app undid is no longer confirmed, and a state that
/// already matched is uncertain, saying so.
#[test]
fn a_confirmed_result_is_read_again_after_the_settle() {
    for (reads, already, outcome, read_back) in [
        (false, false, "uncertain", "failed"),
        (true, true, "uncertain", "already"),
        (true, false, "confirmed", "text"),
    ] {
        let d = Arc::new(FakeDesktop::standard());
        *d.reads_back.lock().unwrap() = Some(reads);
        *d.already.lock().unwrap() = already;
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        let (e, _) = settling_engine(d);
        let out = e.call(
            &ctx(None),
            "set_value",
            &json!({"window_id": "1", "element_id": "e1", "value": "x"}),
        );
        assert_eq!(out.body["outcome"], outcome, "{}", out.body);
        assert_eq!(out.body["read_back"], read_back, "{}", out.body);
        if !reads {
            assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
            assert!(out.body["note"].as_str().unwrap().contains("no longer shows"), "{}", out.body);
        }
    }
}

/// Review of e75f474 (5): a confirmed result that cannot be read again
/// after the settle is delivered, saying so, so it is uncertain.
#[test]
fn a_confirmed_result_that_cannot_be_reread_is_uncertain() {
    for (reread, outcome) in
        [(Some(true), "confirmed"), (None, "uncertain"), (Some(false), "uncertain")]
    {
        let d = Arc::new(FakeDesktop::standard());
        *d.confirms_on_reread.lock().unwrap() = reread;
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        let (e, _) = settling_engine(d);
        let out = e.call(
            &ctx(None),
            "perform_action",
            &json!({"window_id": "1", "element_id": "e1", "action": "press"}),
        );
        assert_eq!(out.body["outcome"], outcome, "{reread:?}: {}", out.body);
        if reread != Some(true) {
            assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
            assert!(
                out.body["note"].as_str().unwrap().contains("after the settle"),
                "{}",
                out.body
            );
        }
    }
}

/// Review of e840a32 (root A, finding 1): a read-back that holds after the
/// settle but states no change (its wanted state held before the action:
/// a stepper asked for the value it had) never confirms, whether the route
/// delivered or confirmed; the result is uncertain, saying so.
#[test]
fn a_read_back_that_states_no_change_never_confirms() {
    for (tool, args) in [
        ("type_text", json!({"window_id": "1", "text": "Zed"})),
        ("set_value", json!({"window_id": "1", "element_id": "e1", "value": "x"})),
        ("perform_action", json!({"window_id": "1", "element_id": "e1", "action": "press"})),
    ] {
        let d = Arc::new(FakeDesktop::standard());
        *d.reads_back.lock().unwrap() = Some(true);
        *d.unchanged.lock().unwrap() = true;
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        let (e, _) = settling_engine(d);
        let out = e.call(&ctx(None), tool, &args);
        assert_eq!(out.body["outcome"], "uncertain", "{tool}: {}", out.body);
        assert_eq!(out.body["evidence"], "delivered", "{tool}: {}", out.body);
        assert_eq!(out.body["read_back"], "already", "{tool}: {}", out.body);
    }
}

/// A set_value whose read-back cannot be read after the settle is never
/// no_effect, even with nothing else changed (a web field that does not
/// answer); one that reads back unchanged, with nothing else changed, is.
#[test]
fn no_effect_needs_the_value_read_back() {
    for (reads, outcome) in [(None, "uncertain"), (Some(false), "no_effect")] {
        let d = Arc::new(FakeDesktop::standard());
        *d.shows.lock().unwrap() = Some("value".into());
        *d.reads_back.lock().unwrap() = Some(true);
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        let (e, _) = settling_engine(d.clone());
        assert!(!e.call(&ctx(None), "get_ui_tree", &json!({"window_id": "1"})).is_error);
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        *d.reads_back.lock().unwrap() = reads;
        *d.reads_back_expect.lock().unwrap() = true;
        let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
        assert_eq!(out.body["outcome"], outcome, "{reads:?}: {}", out.body);
    }
}

/// Review of 02ca109 (2): a batch step's confirmed goes through the one
/// confirm rule (its read-back must show the change) and loses the route's
/// internal keys.
#[test]
fn a_batch_step_goes_through_the_confirm_rule() {
    let d = Arc::new(FakeDesktop::standard());
    *d.confirms_on_reread.lock().unwrap() = None;
    let (e, _) = settling_engine(d);
    let out = e.call(
        &ctx(None),
        "batch",
        &json!({"window_id": "1", "actions": [{"action": "set_value", "element_id": "e1", "value": "x"}]}),
    );
    let step = &out.body["results"][0];
    assert_eq!(step["status"], "done", "{}", out.body);
    assert_eq!(step["evidence"], "delivered", "{}", out.body);
    assert!(step.get("expect").is_none() && step.get("shows").is_none(), "{}", out.body);
}

/// Each acting step settles on its own and is read back after that settle,
/// whatever the batch's `observe` (which only decides the batch's state).
#[test]
fn batch_steps_are_read_back_after_their_own_settle() {
    for observe in [true, false] {
        let d = Arc::new(FakeDesktop::standard());
        let (e, _) = settling_engine(d);
        let out = e.call(
            &ctx(None),
            "batch",
            &json!({"window_id": "1", "observe": observe,
                    "actions": [{"action": "set_value", "element_id": "e1", "value": "x"}]}),
        );
        let step = &out.body["results"][0];
        assert_eq!(step["evidence"], "confirmed", "observe {observe}: {}", out.body);
        assert_eq!(step["outcome"], "confirmed", "observe {observe}: {}", out.body);
        assert!(step.get("expect").is_none(), "{}", out.body);
        assert_eq!(out.body.get("state").is_some(), observe, "{}", out.body);
    }
}

/// Review of d890b98 (1): a later step's effect must not confirm an earlier
/// one. Each step's outcome is decided after its own settle, before the next
/// step runs, so two steps on the same element are each judged on their own.
#[test]
fn a_batch_step_is_not_confirmed_by_a_later_step() {
    let d = Arc::new(FakeDesktop::standard());
    *d.confirms_on_reread.lock().unwrap() = Some(false);
    let (e, _) = settling_engine(d);
    let out = e.call(
        &ctx(None),
        "batch",
        &json!({"window_id": "1", "actions": [
            {"action": "set_value", "element_id": "e1", "value": "x"},
            {"action": "set_value", "element_id": "e1", "value": "y"}
        ]}),
    );
    // The first read back nothing after its own settle: it stays delivered,
    // even though nothing stops a later read from showing a value.
    assert_eq!(out.body["results"][0]["evidence"], "delivered", "{}", out.body);
    assert_eq!(out.body["results"][0]["read_back"], "failed", "{}", out.body);
    assert_eq!(out.body["results"][1]["evidence"], "delivered", "{}", out.body);
}

/// Review of 02ca109 (follow-up): without an adaptive settle (observe false)
/// nothing is confirmed.
#[test]
fn without_a_settle_nothing_is_confirmed() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, _) = settling_engine(d);
    let out = e.call(
        &ctx(None),
        "set_value",
        &json!({"window_id": "1", "element_id": "e1", "value": "x", "observe": false}),
    );
    assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
    assert_ne!(out.body["outcome"], "confirmed", "{}", out.body);
}

/// Review of 02ca109 (7): where an effect must show counts only with a
/// read-back to check it; without one, never no_effect.
#[test]
fn no_effect_needs_a_read_back() {
    let d = Arc::new(FakeDesktop::standard());
    *d.shows.lock().unwrap() = Some("text".into());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    let (e, _) = settling_engine(d);
    assert!(!e.call(&ctx(None), "get_ui_tree", &json!({"window_id": "1"})).is_error);
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert_eq!(out.body["outcome"], "uncertain", "{}", out.body);
}

/// Review of 02ca109 (6): the record written before the outcome never says
/// confirmed.
#[test]
fn the_record_before_the_outcome_is_never_confirmed() {
    let out = ToolOutput::ok(json!({"evidence": "confirmed", "expect": {}, "shows": "value"}));
    let record: Value = serde_json::from_str(&provisional_record(&out)).unwrap();
    let body = &record["body"];
    assert_eq!(body["evidence"], "delivered", "{record}");
    assert_eq!(body["outcome"], "uncertain", "{record}");
    assert!(body.get("expect").is_none() && body.get("shows").is_none(), "{record}");
}

/// Receipts preserve the previous wire format for successful actions,
/// batches, errors and non-object bodies while excluding the large
/// observation and route internals. Provisional receipts remain uncertain.
#[test]
fn retry_receipt_projection_preserves_wire_format() {
    let previous_record = |out: &ToolOutput, provisional: bool| {
        let mut record = out.clone();
        if provisional && record.body.get("evidence") == Some(&json!("confirmed")) {
            set_key(&mut record.body, "evidence", json!("delivered"));
        }
        if provisional && record.body.get("evidence").is_some() {
            set_key(&mut record.body, "outcome", json!("uncertain"));
            set_key(
                &mut record.body,
                "outcome_reason",
                json!("the call was cut off before its outcome was read"),
            );
        }
        if let Some(body) = record.body.as_object_mut() {
            for key in ["state", "shows", "expect"] {
                body.remove(key);
            }
        }
        record.png_base64 = None;
        record.to_json()
    };
    let mut action = ToolOutput::ok(json!({
        "evidence": "confirmed",
        "outcome": "confirmed",
        "state": {"tree": "fixture".repeat(4096)},
        "expect": {"private": "fixture-before"},
        "shows": "value",
        "note": "keep",
    }));
    action.png_base64 = Some("AAAA".repeat(16384));
    let mut batch = ToolOutput::ok(json!({
        "completed": 2,
        "results": [{"status": "done", "outcome": "confirmed"}, {"status": "done"}],
        "state": {"tree": "fixture"},
    }));
    batch.png_base64 = Some("AAAA".into());
    let mut error = ToolOutput::error("fixture_error", "fixture failure");
    set_key(&mut error.body, "state", json!({"tree": "fixture"}));
    for out in [
        action,
        batch,
        error,
        ToolOutput::ok(Value::Null),
        ToolOutput::ok(json!([1, 2])),
        ToolOutput::ok(json!("fixture")),
        ToolOutput::ok(json!({"evidence": null, "outcome": "unknown"})),
    ] {
        for provisional in [false, true] {
            let receipt = if provisional { provisional_record(&out) } else { retry_record(&out) };
            let decoded: Value = serde_json::from_str(&receipt).unwrap();
            assert_eq!(decoded, previous_record(&out, provisional));
            assert!(decoded["png"].is_null());
            assert!(decoded["body"].get("state").is_none());
            assert!(decoded["body"].get("expect").is_none());
            assert!(decoded["body"].get("shows").is_none());
            assert!(ToolOutput::from_json(&decoded).is_some());
        }
    }
}

/// Root B at the engine: a route whose baseline could not be read attaches
/// no read-back, and a confirmed result without one is uncertain.
#[test]
fn a_route_with_no_baseline_is_never_confirmed() {
    let d = Arc::new(FakeDesktop::standard());
    *d.confirms_on_reread.lock().unwrap() = None;
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    let (e, _) = settling_engine(d);
    let out = e.call(
        &ctx(None),
        "perform_action",
        &json!({"window_id": "1", "element_id": "e1", "action": "press"}),
    );
    assert_eq!(out.body["outcome"], "uncertain", "{}", out.body);
    assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
}

/// Review of b4236e6 (10): a stalled app shows nothing because it does
/// nothing; without an answer after the settle, never no_effect.
#[test]
fn a_stalled_app_is_never_no_effect() {
    let d = Arc::new(FakeDesktop::standard());
    *d.shows.lock().unwrap() = Some("text".into());
    *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
    *d.responsive.lock().unwrap() = Some(false);
    let (e, _) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "get_ui_tree", &json!({"window_id": "1"})).is_error);
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert_eq!(out.body["outcome"], "uncertain", "{}", out.body);
    assert!(
        out.body["outcome_reason"].as_str().unwrap().contains("did not answer"),
        "{}",
        out.body
    );
    assert_eq!(*d.responsive_reads.lock().unwrap(), 1);
}

/// Review of b4236e6 (12): a retried call id returns the result without the
/// route's internal keys.
#[test]
fn a_retry_record_has_no_internal_keys() {
    let d = Arc::new(FakeDesktop::standard());
    *d.shows.lock().unwrap() = Some("text".into());
    *d.reads_back.lock().unwrap() = Some(true);
    let e = engine(d, PolicyConfig::default());
    let args = json!({"window_id": "1", "x": 10, "y": 100, "observe": false});
    let first = e.call(&ctx(Some("r1")), "click", &args);
    let again = e.call(&ctx(Some("r1")), "click", &args);
    for out in [&first, &again] {
        assert!(
            out.body.get("shows").is_none() && out.body.get("expect").is_none(),
            "{}",
            out.body
        );
    }
}

/// The settle wait ends at a change only once the app has gone quiet: a
/// signal since the capture before keeps it waiting (within the ceiling),
/// and the changed capture is what comes back.
#[test]
fn the_settle_wait_holds_while_the_app_still_signals() {
    struct Counting(std::sync::atomic::AtomicU32);
    impl Watch for Counting {
        fn signals(&self) -> crate::desktop::Signals {
            // One more signal on each of the first three reads.
            let n = self.0.fetch_add(1, Ordering::SeqCst).min(3);
            crate::desktop::Signals { in_window: n, ..Default::default() }
        }
        fn listening(&self) -> bool {
            true
        }
    }
    let d = Arc::new(FakeDesktop::standard());
    let (e, slept) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    *d.repaint_from.lock().unwrap() = Some((2, 55));
    let counting = Counting(std::sync::atomic::AtomicU32::new(0));
    let mut out = ToolOutput::ok(json!({"evidence": "delivered"}));
    let app = e.app_of(&e.window("1").unwrap());
    let settled = e.attach_state(
        &ctx(None),
        "1",
        &app,
        &mut out,
        SettleMode::Adaptive,
        false,
        Some(&counting),
    );
    // Reads: 0 before, 1 (changed, not quiet), 2 (not quiet), 3, 3 (quiet).
    assert_eq!(out.body["state"]["unchanged"], false, "{}", out.body);
    assert!(out.png_base64.is_some());
    assert_eq!(*d.captures.lock().unwrap(), 1 + 4);
    assert_eq!(settled, Some(420));
    assert_eq!(slept.0.lock().unwrap().len(), 1 + 3);
}

/// Bug 5 review: the openai and anthropic settle modes capture once (at
/// once, or after a fixed delay), which proves nothing: an unchanged window
/// there keeps `delivered`.
#[test]
fn single_capture_settle_modes_never_claim_no_visible_change() {
    for mode in ["openai", "anthropic"] {
        let (d, e, _) = settled(mode);
        *d.shows.lock().unwrap() = Some("text".into());
        *d.signals.lock().unwrap() = Some(crate::desktop::Signals::default());
        assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
        e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
        let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
        assert_eq!(out.body["state"]["unchanged"], true, "{mode}: {}", out.body);
        assert_eq!(out.body["evidence"], "delivered", "{mode}: {}", out.body);
        assert_eq!(out.body["outcome"], "uncertain", "{mode}: {}", out.body);
    }
}

/// Review 2 (8): an action that opened a window of the app (a sheet, a
/// dialog) is not called no_visible_change though the target window's
/// pixels stayed the same.
#[test]
fn a_new_window_of_the_app_is_a_visible_change() {
    let d = Arc::new(FakeDesktop::standard());
    let mut sheet = d.windows.iter().find(|w| w.id == "1").unwrap().clone();
    sheet.id = "77".into();
    sheet.on_screen = true;
    let (e, _) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    *d.opens_on_input.lock().unwrap() = Some(sheet);
    e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert_eq!(out.body["state"]["unchanged"], true, "{}", out.body);
    assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
}

/// Review 4 (7): a window of another process opening over the target (a
/// Save panel served by another process) is a visible change too.
#[test]
fn a_window_of_another_process_over_the_target_is_a_visible_change() {
    let d = Arc::new(FakeDesktop::standard());
    let target = d.windows.iter().find(|w| w.id == "1").unwrap().clone();
    let mut panel = target.clone();
    panel.id = "88".into();
    panel.pid = target.pid + 1000;
    panel.on_screen = true;
    let (e, _) = settling_engine(d.clone());
    assert!(!e.call(&ctx(None), "screenshot", &json!({"window_id": "1"})).is_error);
    *d.opens_on_input.lock().unwrap() = Some(panel);
    e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    let out = e.call(&ctx(None), "click", &json!({"window_id": "1", "x": 10, "y": 100}));
    assert_eq!(out.body["state"]["unchanged"], true, "{}", out.body);
    assert_eq!(out.body["evidence"], "delivered", "{}", out.body);
}

/// A result that reports a menu (a right-click that opened a context menu)
/// is never `no_effect`: the menu is the effect (seen live on macOS 27.0.1:
/// the menu opened, the window's pixels did not change).
#[test]
fn a_result_that_reports_a_menu_is_not_no_visible_change() {
    let facts = crate::outcome::Facts {
        evidence: "delivered".into(),
        shows: Some("value".into()),
        menu: true,
        settled_ms: Some(1000),
        changes: Some(json!({
            "pixels": "same", "elements_read": "all", "added": 0, "changed": 0, "removed": 0,
            "renumbered": 0, "focus_moved": false, "windows_opened": 0, "windows_closed": 0
        })),
        signals: Some(crate::desktop::Signals::default()),
        outside: Some(vec![]),
        already: false,
        responsive: Some(true),
    };
    assert_eq!(crate::outcome::decide(&facts).outcome, crate::outcome::Outcome::Uncertain);
    let plain = crate::outcome::Facts { menu: false, ..facts };
    assert_eq!(crate::outcome::decide(&plain).outcome, crate::outcome::Outcome::NoEffect);
}

/// The rule claims only what the engine saw: a redraw, or no capture before
/// the action to compare with, leaves `delivered`.
#[test]
fn a_redraw_or_no_earlier_capture_keeps_delivered() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, _) = settling_engine(d.clone());
    let first = e.call(&ctx(None), "press_key", &json!({"window_id": "1", "keys": "Return"}));
    assert_eq!(first.body["state"]["unchanged"], false);
    assert_eq!(first.body["evidence"], "delivered");
    *d.repaint_from.lock().unwrap() = Some((*d.captures.lock().unwrap() + 2, 91));
    let out = e.call(&ctx(None), "press_key", &json!({"window_id": "1", "keys": "Return"}));
    assert_eq!(out.body["state"]["unchanged"], false, "{}", out.body);
    assert_eq!(out.body["evidence"], "delivered");
}

#[test]
fn observe_false_skips_the_state() {
    let d = Arc::new(FakeDesktop::standard());
    let (e, slept) = settling_engine(d.clone());
    let out = e.call(
        &ctx(None),
        "click",
        &json!({"window_id": "1", "element_id": "e1", "observe": false}),
    );
    assert!(out.body.get("state").is_none() && out.png_base64.is_none());
    assert!(slept.0.lock().unwrap().is_empty());
    assert_eq!(*d.captures.lock().unwrap(), 0);
}

/// An action that opts out of observation needs neither an overlapping-window
/// baseline nor a post-action overlap comparison. Observed actions still
/// report windows opening over their target.
#[test]
fn only_observed_actions_snapshot_overlapping_windows() {
    for mode in ["openai", "adaptive", "anthropic"] {
        for observe in [true, false] {
            let d = Arc::new(FakeDesktop::standard());
            let (e, _) = default_settling_engine(d.clone());
            let out = e.call(
                &ctx(None),
                "click",
                &json!({
                    "window_id": "1", "element_id": "e1",
                    "settle": mode, "observe": observe
                }),
            );
            assert!(!out.is_error, "{mode}, observe={observe}: {}", out.body);
            assert_eq!(d.events().len(), 1);
            assert_eq!(out.body.get("state").is_some(), observe);
            assert_eq!(*d.overlap_reads.lock().unwrap(), if observe { 2 } else { 0 });
        }
    }
}

#[test]
fn unchanged_screenshot_has_no_image() {
    let d = Arc::new(FakeDesktop::standard());
    let e = engine(d.clone(), PolicyConfig::default());
    let a = e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    assert!(a.png_base64.is_some());
    let b = e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    assert_eq!(b.body["unchanged"], true);
    assert!(b.png_base64.is_none());
    *d.paint.lock().unwrap() = 10;
    let c = e.call(&ctx(None), "screenshot", &json!({"window_id": "1"}));
    assert!(c.png_base64.is_some());
}

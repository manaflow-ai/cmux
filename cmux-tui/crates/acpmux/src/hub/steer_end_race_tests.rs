//! A steer still in setup when another steer finishes the turn must not lose its text.

use super::*;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

async fn codex_session(name: &str, version: &str) -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        // At normal CPU class (`cpu_class.rs`), as in the hermetic integration tests: at
        // background class a loaded fleet Mac did not end the stand-in's steer turn in 20 s.
        "harnesses": {"fake": {
            "argv": ["/usr/bin/env", "FAKE_CODEX_STEER=1", format!("FAKE_AGENT_NAME={name}"),
                     format!("FAKE_AGENT_VERSION={version}"), "python3", fake],
            "env": {"ACPMUX_SESSION_CPU_CLASS": "normal"},
        }},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..Default::default() })
        .await
        .unwrap();
    (hub, session)
}

async fn unsent_steer_after_completion(steer_only: bool) {
    let (hub, session) = codex_session("fake", "0").await;
    let mut events = hub.subscribe();
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type": "text", "text": "original"})], "test", false)
                .await
        })
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == "turn: original" {
                break;
            }
        }
    })
    .await
    .unwrap();
    let old_turn = session.turn().unwrap().turn_id;
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.copy_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let unsent = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt_with(
                &session,
                vec![json!({"type": "text", "text": "deliver this later"})],
                "test",
                true,
                PromptOptions { steer_only, ..Default::default() },
            )
            .await
        })
    };
    tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
    // The fake Codex harness answers only the final steer, which settles the original
    // request through steer_end. The other steer is deterministically still making copies.
    let finishing = hub.prompt(
        &session,
        vec![json!({"type": "text", "text": "finish the original turn"})],
        "test",
        true,
    );
    let finished = tokio::time::timeout(WAIT, finishing).await.unwrap().unwrap();
    assert_eq!(finished["stopReason"], "end_turn");
    let original = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(original["stopReason"], "end_turn");
    assert!(session.turn().is_none());
    release.send(()).unwrap();
    let answer = tokio::time::timeout(WAIT, unsent).await.unwrap().unwrap();
    if steer_only {
        let error = answer.expect_err("an unsent steer-only request cannot claim the old answer");
        assert!(error.message.starts_with(crate::claude_stdio::STEER_NO_TURN));
    } else {
        let answer = answer.unwrap();
        assert_eq!(answer["stopReason"], "end_turn");
        assert_ne!(answer["_meta"]["acpmux"]["turnId"], old_turn);
    }
    let records = hub.events(&session.id, 0, 100_000).unwrap();
    let delivered = records
        .iter()
        .filter(|r| {
            r.dir == "out"
                && r.kind == "session/prompt"
                && r.msg["params"]["prompt"].to_string().contains("deliver this later")
        })
        .count();
    assert_eq!(delivered, usize::from(!steer_only));
    let starts = records.iter().filter(|r| r.kind == "turn_started").count();
    assert_eq!(starts, if steer_only { 1 } else { 2 });
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unsent_steer_gets_its_own_turn_after_another_steer_finishes() {
    unsent_steer_after_completion(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unsent_steer_only_refuses_the_completed_turns_answer() {
    unsent_steer_after_completion(true).await;
}

#[tokio::test]
async fn removing_a_twice_refused_correction_after_send_now_forgets_both_echoes() {
    twice_refused_correction(false).await;
}

#[tokio::test]
async fn editing_a_twice_refused_correction_after_send_now_forgets_both_echoes() {
    twice_refused_correction(true).await;
}

async fn twice_refused_correction(edit: bool) {
    let (hub, session) = codex_session("@agentclientprotocol/codex-acp", "2.4.0").await;
    let mut events = hub.subscribe();
    let send = |text: &'static str, steer: bool| {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type":"text","text":text})], "test", steer).await
        })
    };
    let original = send("slow-stop", false);
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: slow-stop"
        {}
    })
    .await
    .unwrap();
    let correction = send("too late", true);
    let mut queued = async || {
        tokio::time::timeout(WAIT, async {
            loop {
                let e = events.recv().await.unwrap().record;
                if e.kind == "queued" {
                    return e;
                }
            }
        })
        .await
        .unwrap()
    };
    let first = queued().await;
    let action = json!({"op":"send_now","sessionId":session.id,"promptId":first.msg["promptId"]});
    hub.queue_edit(&session, &action, crate::hub::Control::Local, true, None).await.unwrap();
    let second = queued().await;
    assert_ne!(first.msg["turnId"], second.msg["turnId"]);
    assert_ne!(first.msg["fallbackSteerSeq"], second.msg["fallbackSteerSeq"]);
    let id = second.msg["promptId"].as_str().unwrap();
    if edit {
        let change =
            json!({"op":"update","sessionId":session.id,"promptId":id,"text":"revised words"});
        hub.queue_edit(&session, &change, crate::hub::Control::Local, true, None).await.unwrap();
    } else {
        assert!(hub.remove_queued(&session, id));
    }
    let _ = tokio::time::timeout(WAIT, original).await.unwrap().unwrap();
    let _ = tokio::time::timeout(WAIT, correction).await.unwrap().unwrap();
    session.meta.lock().unwrap().agent_behind_seq = Some(0);
    let full = hub.transcript(&session, 65536, "next").unwrap();
    let missed = hub.missed_turns(&session, 65536).unwrap();
    hub.shutdown_all().await;
    for text in [full.as_str(), missed["text"].as_str().unwrap()] {
        assert!(text.contains("slow-stop"), "{text}");
        assert!(!text.contains("too late"), "{text}");
        assert_eq!(text.contains("revised words"), edit, "{text}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn extension_agents_never_get_a_second_prompt_or_own_the_idle_fallback() {
    for (name, version) in [
        ("OpenCode", "2.4.3"),
        ("@agentclientprotocol/codex-acp", "1.10.0"),
        ("@agentclientprotocol/codex-acp", "2.4.0"),
    ] {
        let (hub, session) = codex_session(name, version).await;
        let mut events = hub.subscribe();
        let blocks = |text: &str| vec![json!({"type": "text", "text": text})];
        let running = {
            let (hub, session) = (hub.clone(), session.clone());
            tokio::spawn(async move {
                hub.prompt(&session, blocks("external codex"), "test", false).await
            })
        };
        tokio::time::timeout(WAIT, async {
            loop {
                let event = events.recv().await.unwrap();
                if event.record.msg["params"]["update"]["content"]["text"] == "turn: external codex"
                {
                    break;
                }
            }
        })
        .await
        .unwrap();
        let original = session.turn().unwrap().turn_id;
        for text in ["adjust", "too late"] {
            let opts = PromptOptions { steer_only: true, ..Default::default() };
            let result = tokio::time::timeout(
                WAIT,
                hub.prompt_with(&session, blocks(text), "test", true, opts),
            )
            .await
            .unwrap();
            if version == "1.10.0" {
                assert!(result.unwrap_err().message.starts_with("steer.unavailable"));
            } else if text == "adjust" {
                assert_eq!(result.unwrap()["stopReason"], "steered");
            } else {
                assert!(
                    result.unwrap_err().message.starts_with(crate::claude_stdio::STEER_NO_TURN)
                );
            }
            assert_eq!(session.turn().unwrap().turn_id, original);
        }
        let legacy = version == "1.10.0";
        if legacy {
            hub.cancel(&session).await.unwrap();
        } else {
            // The first turn ends just before promptRequired. The fallback owns a fresh turn.
            let answer = tokio::time::timeout(
                WAIT,
                hub.prompt(&session, blocks("ordinary follow-up"), "test", true),
            )
            .await
            .unwrap()
            .unwrap();
            assert_eq!(answer["stopReason"], "end_turn");
            assert_ne!(answer["_meta"]["acpmux"]["turnId"], original);
        }
        let end = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
        assert_eq!(end["stopReason"], if legacy { "cancelled" } else { "end_turn" });
        let records = hub.events(&session.id, 0, 100_000).unwrap();
        let writes =
            |kind: &str| records.iter().filter(|r| r.dir == "out" && r.kind == kind).count();
        assert_eq!(writes("session/prompt"), if legacy { 1 } else { 2 });
        assert_eq!(writes("_session/steering"), if legacy { 0 } else { 3 });
    }
}

#[tokio::test]
async fn antigravity_stop_after_handoff_survives_the_newer_request_being_dropped() {
    let (_hub, session) = codex_session("fake", "0").await;
    let earlier = HandoffSlot::new(&session, "turn");
    earlier.enter(false, None);
    let newer = HandoffSlot::new(&session, "turn");
    newer.enter(true, None);
    assert!(matches!(
        earlier.finish(&Ok(json!({"stopReason":"end_turn"}))),
        HandoffOutcome::WaitForNewer
    ));
    let stopped = super::super::cancel::forced_answer(false);
    session.steer_end.send_replace(Some(("turn".to_owned(), stopped.clone())));
    // The newer request sees the Stop first, and drops while the earlier waiter is asleep.
    drop(newer);
    assert_eq!(*session.steer_end.borrow(), Some(("turn".to_owned(), stopped)));
}

#[tokio::test]
async fn antigravity_stale_handoff_cannot_overwrite_a_later_turns_stop() {
    let (_hub, session) = codex_session("fake", "0").await;
    let old = HandoffSlot::new(&session, "old");
    old.enter(false, None);
    let next = HandoffSlot::new(&session, "next");
    next.enter(false, None);
    let stopped = super::super::cancel::forced_answer(false);
    session.steer_end.send_replace(Some(("next".to_owned(), stopped.clone())));
    old.publish(json!({"stopReason":"end_turn"}));
    assert_eq!(*session.steer_end.borrow(), Some(("next".to_owned(), stopped)));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn external_codex_refusal_after_stop_does_not_start_a_fallback_turn() {
    let (hub, session) = codex_session("@agentclientprotocol/codex-acp", "2.4.0").await;
    let mut events = hub.subscribe();
    let send = |text: &'static str, steer: bool| {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type":"text","text": text})], "test", steer).await
        })
    };
    let running = send("external codex", false);
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == "turn: external codex" {
                break;
            }
        }
    })
    .await
    .unwrap();
    let correction = send("reject after stop", true);
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == "waiting for stop" {
                break;
            }
        }
    })
    .await
    .unwrap();
    hub.cancel(&session).await.unwrap();
    let corrected = tokio::time::timeout(WAIT, correction).await.unwrap().unwrap();
    let original = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(original["stopReason"], "cancelled");
    let records = hub.events(&session.id, 0, 100_000).unwrap();
    assert_eq!(records.iter().filter(|r| r.kind == "turn_started").count(), 1);
    assert!(records.iter().any(|r| r.kind == "steer_withdrawn"));
    assert!(corrected.is_err() || corrected.unwrap()["stopReason"] == "cancelled");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn opencode_acknowledging_after_prompt_completion_does_not_confirm_consumption() {
    let (hub, session) = codex_session("OpenCode", "2.4.3").await;
    let mut events = hub.subscribe();
    let prompt = |text: &str| vec![json!({"type":"text", "text": text})];
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(
            async move { hub.prompt(&session, prompt("external codex"), "test", false).await },
        )
    };
    tokio::time::timeout(WAIT, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.msg["params"]["update"]["content"]["text"] == "turn: external codex" {
                break;
            }
        }
    })
    .await
    .unwrap();
    let opts = PromptOptions { steer_only: true, ..Default::default() };
    let got = tokio::time::timeout(
        WAIT,
        hub.prompt_with(&session, prompt("late injection"), "test", true, opts),
    )
    .await
    .unwrap();
    assert!(got.unwrap_err().message.starts_with("steer.receipt_unknown"));
    tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    let records = hub.events(&session.id, 0, 1_000_000).unwrap();
    assert!(!records.iter().any(|e| matches!(e.kind.as_str(), "steer_read" | "queued")));
    assert_eq!(records.iter().filter(|e| e.dir == "out" && e.kind == "session/prompt").count(), 1);
}

#[tokio::test]
async fn an_unsent_person_steer_does_not_inherit_the_prior_text_yield() {
    yielded_steer(false, false, false).await;
}

#[tokio::test]
async fn a_hard_stop_during_fallback_admission_retires_the_unsent_steer() {
    yielded_steer(true, false, false).await;
}

#[tokio::test]
async fn a_successful_yield_reply_protects_the_next_steer_before_the_tap_catches_up() {
    yielded_steer(false, true, false).await;
}

#[tokio::test]
async fn a_yield_first_enqueues_the_correction_without_sending_a_stale_frame() {
    yielded_steer(false, false, true).await;
}

#[tokio::test]
async fn a_web_send_now_cannot_shed_the_devices_asking_mode_check() {
    yielded_steer_with_origin(false, false, true, false, false).await;
}

async fn yielded_steer(stop_at_admission: bool, delayed_tap: bool, yield_first: bool) {
    yielded_steer_with_origin(stop_at_admission, delayed_tap, yield_first, true, false).await;
}

#[tokio::test]
async fn stopping_an_unrelated_turn_preserves_a_steer_at_admission_and_before_refusal() {
    for at_admission in [true, false] {
        yielded_steer_with_origin(at_admission, false, false, true, true).await;
    }
}

#[tokio::test]
async fn stopping_an_unrelated_turn_inside_dispatch_keeps_the_direct_fallback() {
    yielded_steer_during_setup(false, false, false, true, true, true, None).await;
}

async fn yielded_steer_with_origin(
    stop_at_admission: bool,
    delayed_tap: bool,
    yield_first: bool,
    local_click: bool,
    stop_other: bool,
) {
    yielded_steer_during_setup(
        stop_at_admission,
        delayed_tap,
        yield_first,
        local_click,
        stop_other,
        false,
        None,
    )
    .await;
}

#[tokio::test]
async fn removing_a_live_fallback_retires_the_steer_echo_in_both_replays() {
    yielded_steer_during_setup(false, true, false, true, false, false, Some("remove")).await;
}

#[tokio::test]
async fn editing_a_live_fallback_retires_the_steer_echo_in_both_replays() {
    yielded_steer_during_setup(false, true, false, true, false, false, Some("update")).await;
}

async fn yielded_steer_during_setup(
    stop_at_admission: bool,
    delayed_tap: bool,
    yield_first: bool,
    local_click: bool,
    stop_other: bool,
    inside: bool,
    queue_action: Option<&str>,
) {
    use crate::hub::stop_cause::{StopCause, note_interrupt};
    let (hub, session) = codex_session("fake", "0").await;
    let mut events = hub.subscribe();
    let send = |text: &'static str, steer: bool| {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type":"text","text": text})], "test", steer).await
        })
    };
    let running = send("external codex", false);
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: external codex"
        {}
    })
    .await
    .unwrap();
    let old = session.turn().unwrap().turn_id;
    let mut release = None;
    let pending = if yield_first {
        let claim = session.delivery_gate(&old).try_write_owned().unwrap();
        let pending = send("ordinary follow-up", true);
        Hub::confirm_text_yield(&session, &old, true).unwrap();
        drop(claim);
        tokio::time::timeout(WAIT, async {
            while session.queue.lock().unwrap().is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("steer was not queued during the yield");
        let frames = hub.events(&session.id, 0, 100_000).unwrap();
        assert!(
            !frames
                .iter()
                .any(|r| r.dir == "out" && r.msg.to_string().contains("ordinary follow-up"))
        );
        let (prompt_id, queued_turn) = {
            let q = session.queue.lock().unwrap();
            let row = q.iter().next().unwrap();
            (row.prompt_id.clone(), row.turn_id.clone())
        };
        let before = session.cancels.load(std::sync::atomic::Ordering::SeqCst);
        let following = send("second queued correction", true);
        tokio::time::timeout(WAIT, async {
            while session.queue.lock().unwrap().len() < 2 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let edit = json!({"op":"send_now","sessionId":session.id,"promptId":prompt_id});
        // This fixture deliberately advertises the Codex family, where
        // Web writes are refused. Test both that refusal and a Local
        // follow-up that must run exactly once.
        let click = if local_click { crate::hub::Control::Local } else { crate::hub::Control::Web };
        let reply = hub.queue_edit(&session, &edit, click, true, None).await.unwrap();
        assert_eq!(reply["sent"], "next", "Send now must not dequeue while yielding");
        let rows = session.queue();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].turn_id, queued_turn);
        assert_eq!(rows[0].prompt_id, prompt_id);
        assert!(rows[0].sent_now && !rows[0].steer);
        assert_eq!(rows[0].run.control, click);
        assert!(rows[0].run.trust_gate);
        assert!(hub.remove_queued(&session, &rows[1].prompt_id));
        let _ = tokio::time::timeout(WAIT, following).await.unwrap();
        // Nonsteering agents must likewise avoid the hard Stop.
        session.steering.store(false, std::sync::atomic::Ordering::SeqCst);
        let next = json!({"op":"steer","sessionId":session.id,"promptId":prompt_id});
        let reply =
            hub.queue_edit(&session, &next, crate::hub::Control::Local, false, None).await.unwrap();
        assert_eq!(reply["sent"], "next");
        assert_eq!(session.queue()[0].turn_id, queued_turn);
        session.steering.store(true, std::sync::atomic::Ordering::SeqCst);
        assert_eq!(
            session.cancels.load(std::sync::atomic::Ordering::SeqCst),
            before,
            "Send now escalated to a Stop"
        );
        assert!(!session.clicked_steer(&prompt_id), "stale Send now");
        pending
    } else {
        let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
        let (resume, release_rx) = tokio::sync::oneshot::channel();
        *hub.copy_seam.lock().unwrap() = Some((arrived_tx, release_rx));
        let pending = send("ordinary follow-up", true);
        tokio::time::timeout(WAIT, arrived).await.unwrap().unwrap();
        // Even with no frame written yet the correction has been
        // acknowledged. A real host yield at this seam must be refused.
        assert!(session.delivery_gate(&old).try_write_owned().is_err());
        release = Some(resume);
        pending
    };
    // Inject a receipt from an older controller for the remaining
    // tests. A delayed receipt must preserve the original admission.
    if delayed_tap {
        // No durable interrupt event has reached this daemon yet. Only
        // the successful return from the host can protect the correction.
        assert!(Hub::confirm_text_yield(&session, &old, false).is_err());
        assert!(!crate::hub::stop_cause::yielded(&session, &old));
        Hub::confirm_text_yield(&session, &old, true).unwrap();
        release.take().unwrap().send(()).unwrap();
        tokio::time::timeout(WAIT, async {
            while session.queue.lock().unwrap().is_empty() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("steer was not queued while the tap was delayed");
        if let Some(action) = queue_action {
            let id = session.queue()[0].prompt_id.clone();
            if action == "remove" {
                assert!(hub.remove_queued(&session, &id));
            } else {
                let edit = json!({"op":"update","sessionId":session.id,"promptId":id,"text":"keep these new words"});
                hub.queue_edit(&session, &edit, crate::hub::Control::Local, true, None)
                    .await
                    .unwrap();
                assert_eq!(session.queue()[0].run.blocks[0]["text"], "keep these new words");
            }
        }
    }
    note_interrupt(&session, &old, StopCause::TextYield);
    let child = session.child.lock().await.clone().unwrap();
    child
        .notify(
            crate::rpc::method::SESSION_CANCEL,
            json!({"sessionId":session.meta().agent_session_id}),
        )
        .await
        .unwrap();
    let outcome = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(outcome["stopReason"], "cancelled");
    if stop_at_admission {
        let (inside, entered) = tokio::sync::oneshot::channel();
        let (resume, gate) = tokio::sync::oneshot::channel();
        *hub.prompt_admission_seam.lock().unwrap() = Some((inside, gate));
        release.take().unwrap().send(()).unwrap();
        tokio::time::timeout(WAIT, entered).await.unwrap().unwrap();
        if stop_other {
            session.record_cancel(Some("later-turn"));
        } else {
            hub.cancel(&session).await.unwrap();
        }
        resume.send(()).unwrap();
        let answer = tokio::time::timeout(WAIT, pending).await.unwrap().unwrap();
        hub.shutdown_all().await;
        if stop_other {
            assert_eq!(answer.unwrap()["stopReason"], "end_turn");
        } else {
            assert!(answer.is_err(), "the correction ran after Stop: {answer:?}");
        }
        return;
    }
    if inside {
        // A different turn can complete between the initial epoch
        // snapshot and the claim. Pause just before taking the lock.
        let guard = session.turn_lock.lock().await;
        release.take().unwrap().send(()).unwrap();
        tokio::time::timeout(WAIT, async {
            while session.queued() == 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("setup never reached the direct claim");
        session.record_cancel(Some("later-turn"));
        drop(guard);
    } else if stop_other {
        session.record_cancel(Some("later-turn"));
    }
    if let Some(release) = release {
        release.send(()).unwrap();
    }
    let answer = tokio::time::timeout(WAIT, pending).await.unwrap().unwrap();
    let frames = hub.events(&session.id, 0, 100_000).unwrap();
    if let Some(action) = queue_action {
        let _ = answer.unwrap();
        session.meta.lock().unwrap().agent_behind_seq = Some(0);
        let full = hub.transcript(&session, 65_536, "next").unwrap();
        let missed = hub.missed_turns(&session, 65_536).unwrap();
        hub.shutdown_all().await;
        for text in [full.as_str(), missed["text"].as_str().unwrap()] {
            assert!(text.contains("external codex"), "{text}");
            assert!(!text.contains("ordinary follow-up"), "{action}: {text}");
            assert_eq!(text.contains("keep these new words"), action == "update", "{text}");
        }
        return;
    }
    hub.shutdown_all().await;
    if !local_click {
        let err = answer.expect_err("a device cannot write here");
        assert!(err.message.contains("does not ask before it acts"), "{err:?}");
    } else {
        assert_eq!(answer.unwrap()["stopReason"], "end_turn");
    }
    assert_eq!(
        frames
            .iter()
            .filter(|r| r.dir == "out"
                && r.kind == "session/prompt"
                && r.msg["params"]["prompt"].to_string().contains("ordinary follow-up"))
            .count(),
        usize::from(local_click)
    );
}

#[tokio::test]
async fn a_refused_yield_restores_the_waiting_correction_on_the_same_live_turn() {
    let (hub, session) = codex_session("fake", "0").await;
    let mut events = hub.subscribe();
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(&session, vec![json!({"type":"text","text":"original"})], "test", false)
                .await
        })
    };
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: original"
        {}
    })
    .await
    .unwrap();
    let original = session.turn().unwrap().turn_id;
    let claim = session.delivery_gate(&original).try_write_owned().unwrap();
    let correction = hub.prompt(
        &session,
        vec![json!({"type":"text","text":"finish the original turn"})],
        "test",
        true,
    );
    tokio::pin!(correction);
    tokio::select! {
        biased;
        done=&mut correction=>panic!("correction resolved before the verdict: {done:?}"),
        ()=tokio::task::yield_now()=>{}
    }
    assert!(Hub::confirm_text_yield(&session, &original, false).is_err());
    drop(claim);
    assert_eq!(
        tokio::time::timeout(WAIT, correction).await.unwrap().unwrap()["stopReason"],
        "end_turn"
    );
    assert_eq!(
        tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap()["stopReason"],
        "end_turn"
    );
    let events = hub.events(&session.id, 0, 100_000).unwrap();
    hub.shutdown_all().await;
    assert_eq!(events.iter().filter(|r| r.kind == "turn_started").count(), 1);
    assert!(!events.iter().any(|r| r.kind == "session/cancel"));
    assert_eq!(
        events
            .iter()
            .filter(|r| r.dir == "out"
                && r.kind == "session/prompt"
                && r.msg["params"]["prompt"].to_string().contains("finish the original turn"))
            .count(),
        1
    );
}

#[tokio::test]
async fn a_yield_first_claim_is_exclusive_only_for_the_same_turn() {
    let (hub, session) = codex_session("codex-acp", "1.10.0").await;
    let hold = session.delivery_gate("T").try_write_owned().unwrap();
    assert!(session.begin_correction("T").is_none());
    assert!(session.begin_correction("other").is_some());
    drop(hold);
    let claim = session.begin_correction("T").unwrap();
    assert!(session.begin_correction("T").is_some());
    assert!(session.delivery_gate("T").try_write_owned().is_err());
    drop(claim);
    assert!(session.delivery_gate("T").try_write_owned().is_ok());
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_targeted_stop_before_direct_fallback_outlives_the_prompt_ledger() {
    stop_during_fallback(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_targeted_stop_between_refusal_and_fallback_survives_replay() {
    stop_during_fallback(true).await;
}

async fn stop_during_fallback(during_admission: bool) {
    let (hub, session) = codex_session("@agentclientprotocol/codex-acp", "2.4.0").await;
    let mut events = hub.subscribe();
    let blocks = |text: &str| vec![json!({"type":"text","text":text})];
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(
            async move { hub.prompt(&session, blocks("external codex"), "test", false).await },
        )
    };
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: external codex"
        {}
    })
    .await
    .unwrap();
    let epoch = session.cancels.load(std::sync::atomic::Ordering::SeqCst);
    let correction = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            let opts = PromptOptions { prompt_id: Some("only-this".into()), ..Default::default() };
            hub.prompt_with(&session, blocks("reject after stop"), "test", true, opts).await
        })
    };
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "waiting for stop"
        {}
    })
    .await
    .unwrap();
    let (inside, entered) = tokio::sync::oneshot::channel();
    let (resume, gate) = tokio::sync::oneshot::channel();
    if during_admission {
        *hub.prompt_admission_seam.lock().unwrap() = Some((inside, gate));
    } else {
        hub.stop_cancelled_prompt(&session, "only-this").await;
    }
    let child = session.child.lock().await.clone().unwrap();
    child
        .notify("_test/finish_before_refusal", json!({"sessionId":session.meta().agent_session_id}))
        .await
        .unwrap();
    if during_admission {
        tokio::time::timeout(WAIT, entered).await.unwrap().unwrap();
        hub.stop_cancelled_prompt(&session, "only-this").await;
        resume.send(()).unwrap();
    }
    let answer = tokio::time::timeout(WAIT, correction).await.unwrap().unwrap();
    let original = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(original["stopReason"], "end_turn");
    assert_eq!(session.cancels.load(std::sync::atomic::Ordering::SeqCst), epoch);
    assert_eq!(answer.unwrap_err().data.unwrap()["reason"], "stopped");
    session.prompts.lock().unwrap().clear();
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    let kinds: Vec<_> =
        rows.iter().filter(|r| r.msg["promptId"] == "only-this").map(|r| r.kind.as_str()).collect();
    assert_eq!(kinds.iter().filter(|&&k| k == "steer_withdrawn").count(), 1, "events: {kinds:?}");
    assert_eq!(rows.iter().filter(|r| r.kind == "turn_started").count(), 1);
    let status = tokio::time::timeout(WAIT, hub.prompt_outcome(&session, "only-this"))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(status["_meta"]["acpmux"]["status"], "withdrawn");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_targeted_stop_before_dispatch_does_not_reach_the_parent_turn() {
    let (hub, session) = codex_session("@agentclientprotocol/codex-acp", "2.4.0").await;
    let mut events = hub.subscribe();
    let blocks = |text: &str| vec![json!({"type":"text","text":text})];
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(
            async move { hub.prompt(&session, blocks("external codex"), "test", false).await },
        )
    };
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: external codex"
        {}
    })
    .await
    .unwrap();
    let opts = {
        let (hub, session) = (hub.clone(), session.clone());
        PromptOptions {
            prompt_id: Some("only-this".into()),
            on_accepted: Some(Box::new(move |v| {
                assert_eq!(v["steer"], true);
                assert_eq!(hub.stop_prompt_retry(&session, "only-this").unwrap(), None);
            })),
            ..Default::default()
        }
    };
    let answer = tokio::time::timeout(
        WAIT,
        hub.prompt_with(&session, blocks("ordinary follow-up"), "test", true, opts),
    )
    .await
    .unwrap();
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    assert!(!rows.iter().any(|r| r.kind == "_session/steering"));
    assert_eq!(answer.unwrap_err().data.unwrap()["reason"], "stopped");
    assert_eq!(
        rows.iter()
            .filter(|r| r.kind == "steer_withdrawn" && r.msg["promptId"] == "only-this")
            .count(),
        1
    );
    assert!(!running.is_finished());
    hub.cancel(&session).await.unwrap();
    let original = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(original["stopReason"], "cancelled");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_targeted_stop_during_the_fallback_probe_preserves_the_parent_turn() {
    let (hub, session) = codex_session("@agentclientprotocol/codex-acp", "2.4.0").await;
    let mut events = hub.subscribe();
    let blocks = |text: &str| vec![json!({"type":"text","text":text})];
    let running = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(
            async move { hub.prompt(&session, blocks("external codex"), "test", false).await },
        )
    };
    tokio::time::timeout(WAIT, async {
        while events.recv().await.unwrap().record.msg["params"]["update"]["content"]["text"]
            != "turn: external codex"
        {}
    })
    .await
    .unwrap();

    // A refused Send now enters prompt admission again with its original
    // turn identity. Stop the correction while the liveness probe is pending.
    let parent = session.turn().unwrap().turn_id;
    let epoch = session.cancels.load(std::sync::atomic::Ordering::SeqCst);
    let admission = crate::hub::prompt_admission::Admission::for_steer(&session, epoch, &parent);
    let probe = session.child.lock().await;
    let fallback = {
        let (hub, session) = (hub.clone(), session.clone());
        let opts = PromptOptions {
            prompt_id: Some("only-this".into()),
            admission: Some(admission.clone()),
            interrupt: true,
            interrupt_turn: Some(parent.clone()),
            ..Default::default()
        };
        tokio::spawn(async move {
            hub.prompt_with(&session, blocks("replacement"), "test", false, opts).await
        })
    };
    tokio::time::timeout(WAIT, async {
        while !matches!(admission.stage_now(), crate::hub::prompt_admission::Stage::Setup("agent"))
        {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    hub.stop_cancelled_prompt(&session, "only-this").await;
    drop(probe);
    let answer = tokio::time::timeout(WAIT, fallback).await.unwrap().unwrap();
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    assert!(!rows.iter().any(|r| r.kind == "queued" && r.msg["promptId"] == "only-this"));
    assert_eq!(answer.unwrap_err().data.unwrap()["reason"], "stopped");
    // A stale dispatch after its queued replacement has gone must not
    // retarget the running turn, even without a cancellation tombstone.
    hub.cancel_turn_for_replacement(&session, &parent, "gone").await;
    assert_eq!(session.cancels.load(std::sync::atomic::Ordering::SeqCst), epoch);
    assert_eq!(session.turn().unwrap().turn_id, parent);
    assert_eq!(session.queued.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert!(!running.is_finished());
    hub.cancel(&session).await.unwrap();
    let original = tokio::time::timeout(WAIT, running).await.unwrap().unwrap().unwrap();
    assert_eq!(original["stopReason"], "cancelled");
}

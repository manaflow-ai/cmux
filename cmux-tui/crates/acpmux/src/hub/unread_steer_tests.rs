use super::*;

#[test]
fn only_a_steer_with_a_fallback_runs_next() {
    assert!(runs_next(&json!({"text": "a tell", "steer": true, "client": "acpmux"})));
    assert!(!runs_next(&json!({"text": "x", "steer": true, "steerOnly": true})));
    assert!(!runs_next(&json!({"text": "x", "steer": true, "client": "workflow"})));
    let cap = json!({"kind": super::super::turn_cap::NOTICE_KIND});
    assert!(!runs_next(&json!({"text": "x", "steer": true, "_meta": {"provenance": cap}})));
    let inbox = json!({"kind": super::super::inbox::NOTICE_KIND});
    assert!(!runs_next(&json!({"text": "x", "steer": true, "_meta": {"provenance": inbox}})));
}

/// A hub whose chat logged one steer, `p-1`, into turn `t-1`.
fn hub_with_a_steer() -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "s-1", "name": "s-1",
        "harness": "claude", "family": "claude", "cwd": "/nonexistent", "status": "running",
        "createdAt": 1, "updatedAt": 1});
    let session = hub.insert_test_session(serde_json::from_value(meta).unwrap());
    hub.save_meta(&session);
    let steer = json!({"text": "a tell", "steer": true, "client": "acpmux", "promptId": "p-1",
        "turnId": "t-1", "control": "local", "trustGate": false});
    hub.append(&session, "mux", "user_message", steer);
    (hub, session)
}

/// The `queued` records of steer `p-1`.
fn queued(hub: &Hub, session: &Session) -> usize {
    let records = hub.events(&session.id, 0, 1_000_000).unwrap();
    let own = |r: &&EventRecord| r.kind == "queued" && r.msg["promptId"] == "p-1";
    records.iter().filter(own).count()
}

/// A shutdown or an update cancels the hub's scope while the watch of a recovered steer's
/// answer waits: it writes nothing (the steer is not half put back), the recovered turn's
/// wait sees the answer gone, and the next daemon, which finds the answer in the host's log,
/// puts the steer back once.
#[tokio::test]
async fn a_cancelled_watch_leaves_the_steer_for_the_next_daemon() {
    let (hub, session) = hub_with_a_steer();
    let (agent, answer) = tokio::sync::oneshot::channel();
    let watched = hub.unread_steer_runs_next(&session, Some("p-1".into()), answer, false, None);
    hub.scope.token().cancel();
    assert!(watched.await.is_err(), "the cancelled watch still passed an answer on");
    let unread = Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN));
    let _ = agent.send(unread);
    tokio::task::yield_now().await;
    assert_eq!(queued(&hub, &session), 0, "the cancelled watch put the steer back");

    let logged = json!({"jsonrpc": "2.0", "id": 7,
        "error": {"code": -32602, "message": crate::claude_stdio::STEER_NO_TURN}});
    hub.steer_answered_unread(&session, Some("p-1"), &logged, false);
    assert_eq!(queued(&hub, &session), 1, "the logged answer did not put the steer back");
    hub.steer_answered_unread(&session, Some("p-1"), &logged, false);
    assert_eq!(queued(&hub, &session), 1, "the steer was put back twice");
    let steered = json!({"jsonrpc": "2.0", "id": 8, "result": {"stopReason": "steered"}});
    hub.steer_answered_unread(&session, Some("p-1"), &steered, false);
    assert_eq!(queued(&hub, &session), 1);
}

#[tokio::test]
async fn a_text_interrupt_requeues_a_refused_steer_once_after_recovery() {
    for logged in [false, true] {
        for (cause, yielded, stop, expected) in [
            ("requested", true, None, 1),
            ("requested", true, Some("t-1"), 0),
            ("requested", true, Some("t-other"), 1),
            ("person", true, None, 0),
            ("requested", false, None, 0),
            ("agent", false, None, 0),
        ] {
            let (hub, session) = hub_with_a_steer();
            let (agent, answer) = tokio::sync::oneshot::channel();
            let watched = (!logged).then(|| {
                hub.unread_steer_runs_next(&session, Some("p-1".into()), answer, true, None)
            });
            if let Some(id) = stop {
                hub.append(&session, "mux", "stopping", json!({"turnId":id}));
            }
            hub.append(
                &session,
                "mux",
                "turn_result",
                json!({"turnId":"t-1","stopReason":"cancelled","status":"cancelled",
                       "stopCause":cause,"textYield":yielded}),
            );
            let result = json!({"outcome":"promptRequired"});
            if let Some(watched) = watched {
                agent.send(Ok(result.clone())).unwrap();
                assert!(watched.await.unwrap().is_err());
            }
            let log = json!({"jsonrpc":"2.0","id":7,"result":result});
            for _ in 0..2 {
                hub.steer_answered_unread(&session, Some("p-1"), &log, true);
                assert_eq!(queued(&hub, &session), expected, "{logged} {cause} {yielded}");
            }
        }
    }
}

#[tokio::test]
async fn codex_recovery_restores_a_logged_prompt_required_once() {
    let (hub, session) = hub_with_a_steer();
    let logged = json!({"jsonrpc":"2.0","id":7,"result":{"outcome":"promptRequired"}});
    for _ in 0..2 {
        hub.steer_answered_unread(&session, Some("p-1"), &logged, true);
    }
    assert_eq!(queued(&hub, &session), 1);
}

#[tokio::test]
async fn codex_recovery_does_not_end_the_turn_on_a_late_receipt() {
    for (outcome, retry) in [("promptRequired", true), ("injected", false)] {
        let (hub, session) = hub_with_a_steer();
        let (agent, answer) = tokio::sync::oneshot::channel();
        let watched = hub.unread_steer_runs_next(&session, Some("p-1".into()), answer, true, None);
        agent.send(Ok(json!({"outcome":outcome}))).unwrap();
        let result = watched.await.unwrap();
        assert_eq!(queued(&hub, &session), usize::from(retry));
        if retry {
            assert!(result.is_err());
        } else {
            assert_eq!(result.unwrap()["stopReason"], "steered");
        }
    }
}

#[tokio::test]
async fn codex_recovery_never_runs_a_refused_steer_after_stop() {
    let (hub, session) = hub_with_a_steer();
    let (agent, answer) = tokio::sync::oneshot::channel();
    let watched = hub.unread_steer_runs_next(&session, Some("p-1".into()), answer, true, None);
    session.cancels.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    agent.send(Ok(json!({"outcome":"promptRequired"}))).unwrap();
    assert!(watched.await.unwrap().is_err());
    assert_eq!(queued(&hub, &session), 0, "Stop must not start the rejected input again");
}

#[tokio::test]
async fn codex_recovery_keeps_an_unread_agent_message_held_on_stop() {
    for codex in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"text":"agent task","steer":true,
            "promptId":"p-1","turnId":"t-1","control":"local","trustGate":false,
            "_meta":{"provenance":{"kind":"session_message","from":"other"}}}),
        );
        let (agent, answer) = tokio::sync::oneshot::channel();
        let watched = hub.unread_steer_runs_next(&session, Some("p-1".into()), answer, codex, None);
        hub.hold_agent_messages(&session, "t-1");
        session.cancels.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let refusal = if codex {
            Ok(json!({"outcome":"promptRequired"}))
        } else {
            Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN))
        };
        agent.send(refusal).unwrap();
        assert!(watched.await.unwrap().is_err());
        assert_eq!(queued(&hub, &session), 1);
        // Give a restored task time to reach preflight. The missing
        // work directory must not discard a paused message before Resume.
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        let queue = session.queue();
        assert!(
            queue.iter().any(|q| q.prompt_id == "p-1" && q.held),
            "codex={codex} held={:?} epoch={} events={:?}",
            queue.iter().map(|q| (&q.prompt_id, q.held)).collect::<Vec<_>>(),
            session.stop_hold.load(std::sync::atomic::Ordering::SeqCst),
            hub.events(&session.id, 0, 1000)
                .unwrap()
                .iter()
                .map(|e| (&e.kind, &e.msg))
                .collect::<Vec<_>>()
        );
        if codex {
            assert!(hub.resume_queue(&session));
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                loop {
                    let records = hub.events(&session.id, 0, 1_000_000).unwrap();
                    if records.iter().any(|e| e.kind == "prompt_refused") {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            })
            .await
            .expect("Resume must wake preflight, which reports the missing directory");
        } else {
            assert!(hub.remove_queued(&session, "p-1"));
            assert!(!hub.resume_queue(&session));
            tokio::task::yield_now().await;
            let records = hub.events(&session.id, 0, 1_000_000).unwrap();
            assert!(!records.iter().any(|e| e.kind == "prompt_refused"));
        }
        assert!(!session.queue().iter().any(|q| q.prompt_id == "p-1"));
    }
}

#[tokio::test]
async fn a_live_restore_checks_the_stop_hold_even_when_the_scan_saw_no_pause() {
    let (hub, session) = hub_with_a_steer();
    hub.append(
        &session,
        "mux",
        "queued",
        json!({"promptId":"p-1", "turnId":"t-new", "text":"task",
        "control":"local", "fromAgent":"other", "trustGate":false,
        "_meta":{"provenance":{"kind":"session_message","from":"other"}}}),
    );
    hub.hold_agent_messages(&session, "t-1");
    hub.restore_queue_only(&session, Some("p-1"));
    assert!(session.queue().iter().any(|q| q.prompt_id == "p-1" && q.held));
    let records = hub.events(&session.id, 0, 1_000_000).unwrap();
    assert!(records.iter().any(|e| e.kind == "queue_paused" && e.msg["held"] == json!(["p-1"])));
}

#[tokio::test]
async fn a_text_interrupt_honors_stop_while_ending_and_after_the_result() {
    for timing in ["ending", "after", "unrelated"] {
        let (hub, session) = hub_with_a_steer();
        let marker = |turn: &str| {
            hub.set_ending_for_test(&session, Some(turn));
            hub.stop_auto_resume(&session);
            hub.set_ending_for_test(&session, None);
        };
        if timing == "ending" {
            marker("t-1");
        } else if timing == "unrelated" {
            marker("older");
        }
        hub.append(
            &session,
            "mux",
            "turn_result",
            json!({"turnId":"t-1","stopReason":"cancelled","status":"cancelled",
                   "stopCause":"requested","textYield":true}),
        );
        if timing == "after" {
            let _ = hub.cancel(&session).await;
        }
        // Adoption has only the journal, not the old cancel epoch.
        let log = json!({"jsonrpc":"2.0","id":7,"result":{"outcome":"promptRequired"}});
        for _ in 0..2 {
            hub.steer_answered_unread(&session, Some("p-1"), &log, true);
            assert_eq!(queued(&hub, &session), usize::from(timing == "unrelated"), "{timing}");
        }
    }
}

#[tokio::test]
async fn a_person_stop_while_rebuilding_an_unread_correction_wins() {
    for epoch in [Some(0), None] {
        let (hub, session) = hub_with_a_steer();
        hub.requeue_unread_steer(&session, "p-1", epoch, None, |e, id| {
            let copy = hub.queued_copy_of(&session, e, id).unwrap();
            // Stop has fenced the turn after the scan, before the queued record.
            session.cancels.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            hub.stop_auto_resume(&session);
            Ok(copy)
        });
        assert_eq!(queued(&hub, &session), 0, "refusal with epoch {epoch:?}");
        assert!(hub.events(&session.id, 0, 1_000_000).unwrap().iter().any(|e| {
            e.kind == "steer_withdrawn"
                && e.msg.get("promptId").and_then(Value::as_str) == Some("p-1")
        }));
    }
}

#[tokio::test]
async fn a_logged_refusal_cannot_repeat_a_live_correction_while_rebuilding() {
    let (hub, session) = hub_with_a_steer();
    hub.requeue_unread_steer(&session, "p-1", None, None, |e, id| {
        let copy = hub.queued_copy_of(&session, e, id).unwrap();
        let log = json!({"jsonrpc":"2.0","id":7,"result":{"outcome":"promptRequired"}});
        hub.steer_answered_unread(&session, Some("p-1"), &log, true);
        Ok(copy)
    });
    assert_eq!(queued(&hub, &session), 1);
}

#[tokio::test]
async fn an_unread_scan_cannot_skip_a_reserved_but_unpublished_stop_boundary() {
    use std::sync::atomic::Ordering::SeqCst;
    let (hub, session) = hub_with_a_steer();
    // Simulate the interval between the append reserving N and the store
    // making that record visible. Scan must wait for this append.
    let order = session.append_lock.lock().unwrap();
    let reserved = session.seq.fetch_add(1, SeqCst) + 1;
    let other = session.clone();
    let (tx, started) = std::sync::mpsc::channel();
    let (sent, rx) = std::sync::mpsc::channel();
    let task = std::thread::spawn(move || {
        tx.send(()).unwrap();
        sent.send(hub.steer_scan_boundary(&other)).unwrap();
    });
    let bound = std::time::Duration::from_secs(10);
    started.recv_timeout(bound).expect("the scan thread starts");
    let early = rx.recv_timeout(std::time::Duration::from_millis(150));
    drop(order);
    assert!(early.is_err(), "used an unpublished append: {early:?}");
    assert_eq!(rx.recv_timeout(bound).expect("the scan ends once the append is out"), reserved);
    task.join().unwrap();
}

#[tokio::test]
async fn a_send_now_on_a_restored_agent_steer_can_be_stopped_again() {
    let (hub, session) = hub_with_a_steer();
    hub.append(
        &session,
        "mux",
        "queued",
        json!({"promptId":"p-1", "turnId":"t-new", "text":"task",
        "control":"local", "fromAgent":"other", "trustGate":false,
        "_meta":{"provenance":{"kind":"session_message","from":"other"}}}),
    );
    hub.hold_agent_messages(&session, "t-1");
    hub.restore_queue_only(&session, Some("p-1"));
    let q = session.queue().into_iter().find(|q| q.prompt_id == "p-1").unwrap();
    assert!(q.held && q.goes_in_by_itself());
    // send_queued_now sets steer on a held agent message for a live
    // turn, and wakes the waiter without resuming the rest of the queue.
    session.queue.lock().unwrap().iter_mut().find(|q| q.prompt_id == "p-1").unwrap().steer = true;
    session.steer_now.lock().unwrap().step.insert("p-1".into());
    let ready = tokio::time::timeout(
        std::time::Duration::from_millis(150),
        hub.restored_ready(&session, &q),
    )
    .await;
    assert_eq!(ready.ok(), Some(true));
    hub.hold_agent_messages(&session, "t-2");
    assert!(session.queue().iter().any(|q| q.prompt_id == "p-1" && q.held && !q.steer));
    // The waiter selected Steer before Stop, but now has to claim
    // the queued row under the same lock that Stop used to hold it.
    let stale = session.steer_now.lock().unwrap().step.contains("p-1");
    let claimed = hub.take_queued(&session, "p-1", "t-new").is_ok_and(|r| r.is_some());
    assert!(!claimed && !stale, "dequeued after Stop={claimed}, click still armed={stale}");
}

#[tokio::test]
async fn a_targeted_steer_stop_cannot_withdraw_its_sibling_on_adoption() {
    for legacy in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.append(&session,"mux","user_message",json!({"text":"cancel this", "steer":true,"client":"cli","promptId":"p-2","turnId":"t-1","control":"local"}));
        if legacy {
            hub.append(
                &session,
                "mux",
                "turn_stop_requested",
                json!({"turnId":"t-1","promptId":"p-2"}),
            );
        } else {
            hub.stop_cancelled_prompt(&session, "p-2").await;
            assert!(!hub.stopped_for_test(&session, "t-1"), "the parent turn was stopped");
        }
        let log =
            json!({"id":39,"error":{"message":crate::claude_stdio::STEER_NO_TURN,"code":-32602}});
        hub.steer_answered_unread(&session, Some("p-2"), &log, false);
        hub.steer_answered_unread(&session, Some("p-1"), &log, false);
        let records = hub.events(&session.id, 0, 1_000_000).unwrap();
        assert_eq!(
            records.iter().filter(|r| r.kind == "queued" && r.msg["promptId"] == "p-2").count(),
            0
        );
        assert_eq!(queued(&hub, &session), 1);
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn two_refused_native_steers_keep_acceptance_order_across_restart() {
    for order in [["p-1", "p-2"], ["p-2", "p-1"]] {
        let (hub, session) = hub_with_a_steer();
        hub.append(&session,"mux","user_message",json!({"text":"second","steer":true,"client":"cli","promptId":"p-2","turnId":"t-1","control":"local"}));
        hub.append(&session, "mux", "turn_result", json!({"turnId":"t-1","stopReason":"end_turn"}));
        for name in order {
            let log = json!({"id":if name=="p-1"{9}else{10},"error":{"message":crate::claude_stdio::STEER_NO_TURN,"code":-32602}});
            hub.steer_answered_unread(&session, Some(name), &log, false);
        }
        let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
        assert_eq!(ids, ["p-1", "p-2"]);
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn a_late_refusal_keeps_acceptance_order_even_before_an_order_record() {
    for (order, explicit) in
        [(["p-1", "p-2"], false), (["p-2", "p-1"], false), (["p-2", "p-1"], true)]
    {
        let (hub, session) = hub_with_a_steer();
        for (n, id) in order.iter().enumerate() {
            let seq = if *id == "p-1" { 1 } else { 2 };
            hub.append(&session,"mux","queued",json!({"promptId":id,"turnId":format!("new-{id}"),"text":id,"restored":"unstarted","recoveredSteerSeq":seq,"control":"local"}));
            if n == 0 {
                hub.append(&session, "mux", "queue_order", json!({"order":[id]}));
            }
        }
        if explicit {
            hub.append(&session, "mux", "queue_order", json!({"order":["p-2","p-1"]}));
        }
        hub.restore_queue(&session);
        let ids: Vec<_> = session.queue().iter().map(|row| row.prompt_id.clone()).collect();
        assert_eq!(ids, if explicit { ["p-2", "p-1"] } else { ["p-1", "p-2"] });
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn a_late_refusal_keeps_explicit_moves_ahead_of_an_earlier_recovery() {
    for restart in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.append(
            &session,
            "mux",
            "queued",
            json!({"promptId":"q","turnId":"t-q","text":"ordinary","control":"local"}),
        );
        hub.append(&session,"mux","queued",json!({"promptId":"a","turnId":"t-a","text":"first","control":"local","restored":"unstarted","recoveredSteerSeq":11}));
        hub.append(&session, "mux", "queue_order", json!({"order":["q","a"]}));
        if !restart {
            hub.restore_queue(&session);
            let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
            assert_eq!(ids, ["q", "a"]);
        }
        hub.append(&session,"mux","queued",json!({"promptId":"b","turnId":"t-b","text":"second","control":"local","restored":"unstarted","recoveredSteerSeq":12}));
        if restart {
            hub.restore_queue(&session)
        } else {
            hub.restore_queue_only(&session, Some("b"))
        }
        let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
        assert_eq!(ids, ["q", "a", "b"], "restart={restart}");
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn a_late_refusal_ignores_a_recovery_that_was_withdrawn() {
    for restart in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.append(
            &session,
            "mux",
            "queued",
            json!({"promptId":"q","turnId":"t-q","text":"ordinary","control":"local"}),
        );
        hub.append(&session,"mux","queued",json!({"promptId":"a","turnId":"t-a","text":"first","control":"local","restored":"unstarted","recoveredSteerSeq":11}));
        hub.append(&session, "mux", "queue_order", json!({"order":["q","a"]}));
        hub.append(
            &session,
            "mux",
            "queue_removed",
            json!({"turnId":"t-a","promptId":"a","reason":"removed"}),
        );
        if !restart {
            hub.restore_queue(&session);
            let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
            assert_eq!(ids, ["q"]);
        }
        hub.append(&session,"mux","queued",json!({"promptId":"b","turnId":"t-b","text":"second","control":"local","restored":"unstarted","recoveredSteerSeq":12}));
        if restart {
            hub.restore_queue(&session)
        } else {
            hub.restore_queue_only(&session, Some("b"))
        }
        let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
        assert_eq!(ids, ["b", "q"], "restart={restart}");
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn a_late_refusal_uses_the_next_live_slot_when_the_preceding_one_is_gone() {
    for restart in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.append(
            &session,
            "mux",
            "queued",
            json!({"promptId":"q","turnId":"t-q","text":"ordinary","control":"local"}),
        );
        hub.append(&session,"mux","queued",json!({"promptId":"a","turnId":"t-a","text":"first","control":"local","restored":"unstarted","recoveredSteerSeq":11}));
        hub.append(&session,"mux","queued",json!({"promptId":"c","turnId":"t-c","text":"third","control":"local","restored":"unstarted","recoveredSteerSeq":13}));
        hub.append(&session, "mux", "queue_order", json!({"order":["a","q","c"]}));
        hub.append(
            &session,
            "mux",
            "queue_removed",
            json!({"turnId":"t-a","promptId":"a","reason":"removed"}),
        );
        if !restart {
            hub.restore_queue(&session);
            let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
            assert_eq!(ids, ["q", "c"]);
        }
        hub.append(&session,"mux","queued",json!({"promptId":"b","turnId":"t-b","text":"second","control":"local","restored":"unstarted","recoveredSteerSeq":12}));
        if restart {
            hub.restore_queue(&session)
        } else {
            hub.restore_queue_only(&session, Some("b"))
        }
        let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
        assert_eq!(ids, ["q", "b", "c"], "restart={restart}");
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn stopping_a_subsequent_turn_during_rebuild_keeps_the_earlier_correction() {
    let (hub, session) = hub_with_a_steer();
    hub.append(&session, "mux", "turn_result", json!({"turnId":"t-1","stopReason":"end_turn"}));
    hub.append(&session, "mux", "turn_started", json!({"turnId":"t-2","promptId":"other"}));
    hub.requeue_unread_steer(&session, "p-1", Some(0), None, |e, id| {
        let copy = hub.queued_copy_of(&session, e, id).unwrap();
        session.record_cancel(Some("t-2"));
        hub.append(&session, "mux", "stopping", json!({"turnId":"t-2"}));
        Ok(copy)
    });
    assert_eq!(queued(&hub, &session), 1);
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_recovery_omitted_by_a_concurrent_order_joins_its_visible_sibling() {
    let (hub, session) = hub_with_a_steer();
    hub.append(
        &session,
        "mux",
        "queued",
        json!({"promptId":"q","turnId":"t-q","text":"ordinary","control":"local"}),
    );
    for (id, seq) in [("b", 12), ("a", 11)] {
        hub.append(&session,"mux","queued",json!({"promptId":id,"turnId":format!("t-{id}"),"text":id,"control":"local","restored":"unstarted","recoveredSteerSeq":seq}));
    }
    hub.append(&session, "mux", "queue_order", json!({"order":["q","b"]}));
    hub.restore_queue(&session);
    let ids: Vec<_> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
    assert_eq!(ids, ["q", "a", "b"]);
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_public_steers_late_answer_cannot_settle_a_new_message_with_the_same_id() {
    for private in [false, true] {
        let (hub, session) = hub_with_a_steer();
        let (tx, rx) = tokio::sync::oneshot::channel();
        let watcher = hub.unread_steer_runs_next(&session, Some("p-1".into()), rx, true, None);
        hub.append(&session, "mux", "steer_read", json!({"promptId":"p-1","turnId":"t-1"}));
        let mut next = json!({"text":"different command","steer":true,"client":"acpmux","promptId":"p-1",
         "turnId":"t-2","control":"local","trustGate":false});
        if private {
            next["hiddenContext"] = json!(true);
        }
        hub.append(&session, "mux", "user_message", next);
        tx.send(Ok(json!({"outcome":"promptRequired"}))).unwrap();
        let _ = watcher.await;
        let rows = hub.events(&session.id, 0, 100).unwrap();
        assert!(
            !rows.iter().any(|e| matches!(
                e.kind.as_str(),
                "queued" | "prompt_refused" | "steer_withdrawn"
            )),
            "private={private}: {rows:?}"
        );
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn a_prompt_cancel_during_rebuild_records_one_terminal_withdrawal() {
    for other_receiver in [false, true] {
        let (hub, session) = hub_with_a_steer();
        hub.requeue_unread_steer(&session, "p-1", None, None, |e, id| {
            let copy = hub.queued_copy_of(&session, e, id).unwrap();
            hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":"p-1"}));
            if other_receiver {
                let log = json!({"jsonrpc":"2.0","id":7,"result":{"outcome":"promptRequired"}});
                hub.steer_answered_unread(&session, Some("p-1"), &log, true);
            }
            Ok(copy)
        });
        assert_eq!(queued(&hub, &session), 0);
        let events = hub.events(&session.id, 0, 1_000_000).unwrap();
        assert_eq!(
            events
                .iter()
                .filter(|r| r.kind == "steer_withdrawn" && r.msg["promptId"] == "p-1")
                .count(),
            1
        );
    }
}

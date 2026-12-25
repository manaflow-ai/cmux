use super::*;

#[test]
fn only_an_answer_that_carried_starts_a_turn() {
    let carried_answer = Ok(json!({
        "stopReason": "end_turn",
        "_meta": {"claude": {"subtype": "success", "carried": {"seq": 2, "promptIds": ["p-a", "p-b"]}}},
    }));
    let want = Carried { seq: 2, prompt_ids: vec!["p-a".into(), "p-b".into()] };
    assert_eq!(carried(&carried_answer), Some(want));
    // Claude's turn that ended with nothing unread, and codex-acp's answers, carry nothing.
    let plain = Ok(json!({"stopReason": "end_turn", "_meta": {"claude": {"subtype": "success"}}}));
    assert_eq!(carried(&plain), None);
    assert_eq!(carried(&Ok(json!({"stopReason": "end_turn"}))), None);
    assert_eq!(carried(&Err(RpcError::internal("agent process closed"))), None);
}

/// A Stop captures the turn, then waits for the writer: if that turn carried on meanwhile,
/// the Stop is for the turn its agent runs now, never for one that started on its own.
#[tokio::test]
async fn a_stop_that_saw_the_turn_before_a_carry_stops_the_carried_turn() {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    let set = |t: Option<TurnInfo>| *s.turn.lock().unwrap_or_else(|e| e.into_inner()) = t;
    let one = TurnInfo::prompted("test", "work", "t-1", "p-1", Control::Local);
    set(Some(one.clone()));
    let on = |t: &TurnInfo| Hub::carried_on(&s, t).map(|t| t.turn_id);
    assert_eq!(on(&one).as_deref(), Some("t-1"));
    let two = hub.carried_turn(&s, Some(&one), &Carried { seq: 1, prompt_ids: vec![] }).0;
    set(Some(two.clone()));
    let three = hub.carried_turn(&s, Some(&two), &Carried { seq: 2, prompt_ids: vec![] }).0;
    set(Some(three.clone()));
    assert_eq!(on(&one), Some(three.turn_id.clone()), "carried on twice");
    assert_eq!(on(&two), Some(three.turn_id.clone()));
    // A queued prompt's turn started on its own: not the work that Stop saw.
    set(Some(TurnInfo::prompted("test", "next", "t-queued", "p-q", Control::Local)));
    assert_eq!(on(&one), None);
    set(None);
    assert_eq!(on(&one), None);
}

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    (hub, s)
}

#[tokio::test]
async fn a_carried_turn_waits_for_its_own_end_before_turning_unread() {
    let (hub, s) = chat().await;
    s.subagents.lock().unwrap().annotate_live(
        &mut json!({"sessionId": s.id, "update": {
            "sessionUpdate": "subagent_spawned", "subagentSessionId": "background",
            "background": true
        }}),
        true,
    );
    hub.refresh_work_below(&s);
    hub.mark_unread_unless_work_below(&s);
    assert!(!s.meta().unread, "the previous turn still has background work");

    let from = TurnInfo::prompted("test", "work", "t-1", "p-1", Control::Local);
    let carried = Carried { seq: 1, prompt_ids: vec![] };
    let (next, continues) = hub.carried_turn(&s, Some(&from), &carried);
    *s.turn.lock().unwrap() = Some(next.clone());
    hub.begin_carried(&s, &from.turn_id, &next, &carried, &continues);
    hub.end_background_subagents(&s);
    assert!(!s.meta().unread, "the carried turn is still running");

    hub.mark_unread_unless_work_below(&s);
    assert!(s.meta().unread, "the carried turn's own end earns its unread dot");
}

/// A steer still waits on a turn many carries back (one steer read per carried turn): its
/// forced Stop still reaches it (`succeeds`), past the successions kept with none waiting.
#[tokio::test]
async fn a_waiting_steer_keeps_its_turns_succession_past_many_carries() {
    let (hub, s) = chat().await;
    s.steer_now.lock().unwrap().waiting.insert("p-old".into(), None);
    let first = TurnInfo::prompted("test", "work", "t-0", "p-0", Control::Local);
    let mut turn = first.clone();
    for seq in 0..(SUCCESSORS_KEPT as u64 + 10) {
        turn = hub.carried_turn(&s, Some(&turn), &Carried { seq, prompt_ids: vec![] }).0;
    }
    assert!(Hub::succeeds(&s, "t-0", &turn.turn_id), "the succession was dropped");
    // Answered: the old successions go.
    let mut now = s.steer_now.lock().unwrap();
    now.waiting.clear();
    trim_successors(&mut now.successors);
    drop(now);
    assert!(!Hub::succeeds(&s, "t-0", &turn.turn_id));
}

/// A Stop of a turn that carried on holds for the carried turn: a connection error there is
/// not continued (`auto_resume.rs`).
#[tokio::test]
async fn a_stop_holds_across_a_carry() {
    let (hub, s) = chat().await;
    let one = TurnInfo::prompted("test", "work", "t-1", "p-1", Control::Local);
    *s.turn.lock().unwrap() = Some(one.clone());
    hub.stop_auto_resume(&s);
    let two = hub.carried_turn(&s, Some(&one), &Carried { seq: 1, prompt_ids: vec![] }).0;
    hub.take_turn(&s, "t-1", Some(two.clone()));
    hub.schedule_auto_resume(&s, "t-1", None);
    assert!(hub.stopped_for_test(&s, &two.turn_id), "the Stop did not hold for the next turn");
}

/// A restart reads a carried turn from its record with the line it showed (`prompt_line.rs`),
/// never the envelope of the message it carried; an older record without one, its client's.
#[tokio::test]
async fn a_carried_turns_record_keeps_the_line_it_showed() {
    let (hub, _) = chat().await;
    let envelope = "[cmux agent message] from coord-deputy (acp:abc)\nMessage id: m1\n---\nMerged #1\n--- end of message m1 ---";
    let mut t = TurnInfo::prompted("cmux", envelope, "t-2", "p-2", Control::Local);
    t.show("coord-deputy: Merged #1");
    let next = NextTurn {
        carried: Carried { seq: 1, prompt_ids: vec!["p-2".into()] },
        next: t,
        continues: Continues::default(),
    };
    let back = NextTurn::from_record(&next.record(Control::Local, Value::Null), &hub, 0).unwrap();
    assert_eq!(back.next.masked_preview, "coord-deputy: Merged #1");
    let old = json!({"turnId": "t-3", "promptId": "p-3", "prompt": "[coord] Fix it", "client": "acpmux-cli#1", "seq": 2});
    assert_eq!(NextTurn::from_record(&old, &hub, 0).unwrap().next.masked_preview, "coord: Fix it");
}

#[tokio::test]
async fn trigger_quiet_carry_preserves_verified_origin_across_restart() {
    let (hub, session) = chat().await;
    let mut from = TurnInfo::prompted("trigger", "work", "t-1", "delivery", Control::Local);
    from.trigger = true;
    let carried = Carried { seq: 1, prompt_ids: vec![] };
    let (next, continues) = hub.carried_turn(&session, Some(&from), &carried);
    assert!(next.trigger);
    assert!(continues.trigger);
    let record = NextTurn { carried, next, continues }.record(Control::Local, Value::Null);
    let restored = NextTurn::from_record(&record, &hub, 0).unwrap();
    assert!(restored.next.trigger);
    assert!(restored.continues.trigger);
    let old = json!({"turnId":"old", "promptId":"p", "seq":1});
    assert!(!NextTurn::from_record(&old, &hub, 0).unwrap().next.trigger);
}

/// A carried turn whose steers were all lane reports runs on reports only: it reports
/// nothing upward (`lane_reports.rs`), as a prompt's turn on reports does. One with any
/// other steer, or with none named, does.
#[tokio::test]
async fn a_carried_turn_on_lane_reports_only_reports_nothing_upward() {
    let (hub, s) = chat().await;
    let sent = |reports| SteerSent {
        client: "test".into(),
        text: "steer".into(),
        line: "steer".into(),
        control: Control::Local,
        needs_withdrawal: false,
        continues: Continues { reports, ..Continues::default() },
        device: None,
    };
    {
        let mut now = s.steer_now.lock().unwrap();
        now.sent.insert("p-r1".into(), sent(true));
        now.sent.insert("p-r2".into(), sent(true));
        now.sent.insert("p-task".into(), sent(false));
    }
    let mut from = TurnInfo::prompted("test", "work", "t-0", "p-0", Control::Local);
    let cases: [(&[&str], bool); 3] =
        [(&["p-r1", "p-r2"], true), (&["p-r1", "p-task"], false), (&[], false)];
    for (seq, (ids, want)) in cases.into_iter().enumerate() {
        let prompt_ids = ids.iter().map(|p| p.to_string()).collect();
        let carried = Carried { seq: seq as u64, prompt_ids };
        let (next, continues) = hub.carried_turn(&s, Some(&from), &carried);
        *s.turn.lock().unwrap() = Some(next.clone());
        hub.begin_carried(&s, &from.turn_id, &next, &carried, &continues);
        let turn = s.meta().turn_count;
        assert_eq!(hub.lane_turn_reports_only(&s.id, turn), want, "{ids:?}");
        from = next;
    }
}

/// A carried turn on a steer a subagent of the lane's parent sent reports to that subagent
/// (`lane_report_subagents.rs`), as a turn its prompt starts does. W5-M, 2026-11-08: a
/// subagent's `send --no-wait` steered into the lane's running turn, Claude Code carried it
/// into a turn of its own, and that turn's report went to the lead's chat.
#[tokio::test]
async fn a_carried_turn_on_a_subagents_steer_reports_to_that_subagent() {
    let (hub, lane) = chat().await;
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let parent = hub.new_session(req).await.unwrap();
    hub.lane_link(&parent.id, &lane.id, true);
    let sub = json!({"id": "a6555c4b0123", "type": "general-purpose"});
    let asked = json!({"kind": "session_message", "from": parent.id, "fromSubagent": sub.clone()});
    let sent = |asked| SteerSent {
        client: "test".into(),
        text: "steer".into(),
        line: "steer".into(),
        control: Control::Local,
        needs_withdrawal: false,
        continues: Continues { asked, ..Continues::default() },
        device: None,
    };
    {
        let mut now = lane.steer_now.lock().unwrap();
        now.sent.insert("p-sub".into(), sent(Some(asked)));
        now.sent.insert("p-person".into(), sent(None));
    }
    let mut from = TurnInfo::prompted("test", "work", "t-0", "p-0", Control::Local);
    let cases: [(&[&str], Option<&Value>); 3] =
        [(&["p-sub"], Some(&sub)), (&["p-sub", "p-person"], Some(&sub)), (&[], None)];
    for (seq, (ids, want)) in cases.into_iter().enumerate() {
        let prompt_ids = ids.iter().map(|p| p.to_string()).collect();
        let carried = Carried { seq: seq as u64, prompt_ids };
        let (next, continues) = hub.carried_turn(&lane, Some(&from), &carried);
        *lane.turn.lock().unwrap() = Some(next.clone());
        hub.begin_carried(&lane, &from.turn_id, &next, &carried, &continues);
        let turn = lane.meta().turn_count;
        assert_eq!(hub.lane_turn_subagent(&lane.id, turn).as_ref(), want, "{ids:?}");
        from = next;
    }
}

/// The agent's own next turn after the phone's turn stays the phone's only when every steer
/// it carries is the phone's too. Another client's steer, checked against an earlier turn
/// and read only now, makes it no one device's (post-merge review of cmux#43251, follow-up 1).
#[tokio::test]
async fn a_carried_turn_with_another_clients_steer_is_no_one_devices() {
    let (hub, s) = chat().await;
    let sent = |device: Option<&str>| SteerSent {
        client: "test".into(),
        text: "steer".into(),
        line: "steer".into(),
        control: Control::Web,
        needs_withdrawal: false,
        continues: Continues::default(),
        device: device.map(str::to_owned),
    };
    {
        let mut now = s.steer_now.lock().unwrap();
        now.sent.insert("p-phone".into(), sent(Some("phone-1")));
        now.sent.insert("p-dashboard".into(), sent(None));
    }
    let mut from = TurnInfo::prompted("phone", "work", "t-0", "p-0", Control::Web);
    from.device = Some("phone-1".into());
    let cases: [(&[&str], Option<&str>); 3] = [
        (&[], Some("phone-1")),
        (&["p-phone"], Some("phone-1")),
        (&["p-phone", "p-dashboard"], None),
    ];
    for (seq, (ids, want)) in cases.into_iter().enumerate() {
        let prompt_ids = ids.iter().map(|p| p.to_string()).collect();
        let carried = Carried { seq: seq as u64, prompt_ids };
        let (next, _) = hub.carried_turn(&s, Some(&from), &carried);
        assert_eq!(next.device.as_deref(), want, "{ids:?}");
    }
}

#[test]
fn a_steer_read_after_a_carry_names_it() {
    let read_after = Ok(json!({"stopReason": "steered", "_meta": {"claude": {"carried": 3}}}));
    assert_eq!(steer_carry(&read_after), Some(3));
    assert_eq!(steer_carry(&Ok(json!({"stopReason": "steered"}))), None);
    // codex-acp answers a steer with the turn's end.
    assert_eq!(steer_carry(&Ok(json!({"stopReason": "end_turn"}))), None);
}

/// The agent's own next turn on a steer the phone sent as the app (a Local one), or after that
/// phone's own turn, is that phone's (`TurnInfo::device`): it starts only while the phone's Full
/// access holds (`start_carried`, `Hub::phone_as_app_ended`). The person's alone is no device's.
#[tokio::test]
async fn a_carried_turn_on_the_phone_as_the_apps_steer_holds_to_its_full_access() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let sent = |device: Option<&str>| SteerSent {
        client: "test".into(),
        text: "steer".into(),
        line: "steer".into(),
        control: Control::Local,
        needs_withdrawal: false,
        continues: Continues::default(),
        device: device.map(str::to_owned),
    };
    {
        let mut now = s.steer_now.lock().unwrap();
        now.sent.insert("p-phone".into(), sent(Some(&phone.id)));
        now.sent.insert("p-person".into(), sent(None));
    }
    let person = TurnInfo::prompted("person", "work", "t-0", "p-0", Control::Local);
    let mut phones = TurnInfo::prompted("phone", "work", "t-1", "p-1", Control::Local);
    phones.device = Some(phone.id.clone());
    let cases: [(&TurnInfo, &[&str], bool); 5] = [
        (&person, &[], false),
        (&person, &["p-person"], false),
        (&person, &["p-phone"], true),
        (&person, &["p-person", "p-phone"], true),
        (&phones, &[], true),
    ];
    for (seq, (from, ids, theirs)) in cases.into_iter().enumerate() {
        let prompt_ids = ids.iter().map(|p| p.to_string()).collect();
        let carried = Carried { seq: seq as u64, prompt_ids };
        let (next, _) = hub.carried_turn(&s, Some(from), &carried);
        let want = theirs.then_some(phone.id.as_str());
        assert_eq!(next.device.as_deref(), want, "{} {ids:?}", from.turn_id);
        assert!(hub.phone_as_app_ended(next.control, next.device.as_deref()).is_none());
    }
    hub.pairing.set_full_access(&phone.id, false).unwrap();
    let ended = hub.phone_as_app_ended(Control::Local, Some(&phone.id));
    let reason = ended.and_then(|e| e.data).map(|d| d["reason"].clone());
    assert_eq!(reason, Some(json!("remote.full_access_ended")));
}

/// A restart reads a carried turn's sender as of the `turn_result` that named it (`hosts.rs`
/// `carry_next`): the phone removed and paired again under its name before that keeps its turn,
/// as the app while its Full access holds; removed after it, it no longer does.
#[tokio::test]
async fn a_carried_turn_of_a_phone_paired_again_keeps_it_across_a_restart() {
    let (hub, _) = chat().await;
    let (old, _) = hub.pairing.issue_phone("phone").unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    hub.pairing.revoke(&old.id).unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let mut t = TurnInfo::prompted("phone", "work", "t-2", "p-2", Control::Local);
    t.device = Some(phone.id.clone());
    let carried = Carried { seq: 1, prompt_ids: vec![] };
    let next = NextTurn { carried, next: t, continues: Continues::default() };
    let record = next.record(Control::Local, hub.recorded_device(Control::Local, Some(&phone.id)));
    let logged = crate::store::now_ms();
    let back = NextTurn::from_record(&record, &hub, logged).unwrap();
    assert_eq!(back.next.device.as_deref(), Some(phone.id.as_str()), "{record}");
    assert!(hub.phone_as_app_ended(Control::Local, back.next.device.as_deref()).is_none());
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    hub.pairing.revoke(&phone.id).unwrap();
    drop(hub.pairing.issue_phone("phone").unwrap());
    let back = NextTurn::from_record(&record, &hub, logged).unwrap();
    assert!(hub.phone_as_app_ended(Control::Local, back.next.device.as_deref()).is_some());
}

/// Who a Local carried turn runs for when its lines came from more than one sender: a line whose
/// phone's Full access ended makes it that phone's, so it is cancelled, whatever line comes
/// first; the person's own lines never take the device of the phone's turn they follow.
#[tokio::test]
async fn a_carried_turn_of_mixed_senders_is_never_the_wrong_ones() {
    let (hub, s) = chat().await;
    let (kept, _) = hub.pairing.issue_phone("phone-kept").unwrap();
    let (ended, _) = hub.pairing.issue_phone("phone-ended").unwrap();
    hub.pairing.set_full_access(&ended.id, false).unwrap();
    let sent = |device: Option<&str>| SteerSent {
        client: "test".into(),
        text: "steer".into(),
        line: "steer".into(),
        control: Control::Local,
        needs_withdrawal: false,
        continues: Continues::default(),
        device: device.map(str::to_owned),
    };
    {
        let mut now = s.steer_now.lock().unwrap();
        now.sent.insert("p-kept".into(), sent(Some(&kept.id)));
        now.sent.insert("p-ended".into(), sent(Some(&ended.id)));
        now.sent.insert("p-person".into(), sent(None));
    }
    let mut phones = TurnInfo::prompted("phone", "work", "t-0", "p-0", Control::Local);
    phones.device = Some(kept.id.clone());
    let cases: [(&[&str], Option<&str>); 4] = [
        (&["p-kept", "p-ended"], Some(&ended.id)),
        (&["p-ended", "p-kept"], Some(&ended.id)),
        // The person's own line after the phone's turn: the Mac app's, not the phone's.
        (&["p-person"], None),
        (&[], Some(&kept.id)),
    ];
    for (seq, (ids, want)) in cases.into_iter().enumerate() {
        let prompt_ids = ids.iter().map(|p| p.to_string()).collect();
        let carried = Carried { seq: seq as u64, prompt_ids };
        let (next, _) = hub.carried_turn(&s, Some(&phones), &carried);
        assert_eq!(next.device.as_deref(), want, "{ids:?}");
    }
}

/// An ordinary Stop follows a carry. A recovered, prompt-specific
/// request from an earlier client owns no steer in the successor.
#[tokio::test]
async fn a_recovered_stop_cannot_follow_a_carry_at_the_writer() {
    let (hub, s) = chat().await;
    let one = TurnInfo::prompted("test", "work", "t-recover", "p-recover", Control::Local);
    *s.turn.lock().unwrap() = Some(one.clone());
    let (arrived_tx, arrived) = tokio::sync::oneshot::channel();
    let (release, release_rx) = tokio::sync::oneshot::channel();
    *hub.cancel_write_seam.lock().unwrap() = Some((arrived_tx, release_rx));
    let stop = {
        let (hub, s) = (hub.clone(), s.clone());
        tokio::spawn(async move {
            hub.conditional_cancel(
                &s,
                &json!({"_meta":{"acpmux":{"ifRunningPromptId":"p-recover"}}}),
            )
            .await
        })
    };
    tokio::time::timeout(std::time::Duration::from_secs(5), arrived).await.unwrap().unwrap();
    let two =
        hub.carried_turn(&s, Some(&one), &Carried { seq: 1, prompt_ids: vec!["p-other".into()] }).0;
    assert_eq!(two.prompt_id, "p-other");
    hub.take_turn(&s, &one.turn_id, Some(two.clone()));
    assert_eq!(Hub::carried_on(&s, &one).unwrap().turn_id, two.turn_id);
    release.send(()).unwrap();
    stop.await.unwrap().unwrap();
    assert!(s.cancel_delivered.lock().unwrap().is_none(), "delivered to another prompt");
    assert!(!s.marked_stopping(&two.turn_id), "scheduled an escalation for another prompt");
    assert!(!s.marked_stopping(&one.turn_id));
    assert_eq!(s.turn().unwrap().prompt_id, "p-other");
}

#[tokio::test]
async fn a_recovered_stop_is_retryable_while_a_steer_can_carry() {
    let (hub, s) = chat().await;
    let turn = TurnInfo::prompted("test", "work", "t", "p", Control::Local);
    *s.turn.lock().unwrap() = Some(turn);
    let params = json!({"_meta":{"acpmux":{"ifRunningPromptId":"p"}}});
    let epoch = s.cancels.load(std::sync::atomic::Ordering::SeqCst);
    s.steer_now.lock().unwrap().waiting.insert("pending".into(), None);
    assert_eq!(hub.conditional_cancel(&s, &params).await.unwrap_err().code, -32030);
    assert!(!s.marked_stopping("t"));
    assert!(!s.cancelled_since(epoch, Some("t")));
    assert!(!hub.prompt_is_stopped(&s, "p").unwrap());
    s.steer_now.lock().unwrap().waiting.clear();
    hub.conditional_cancel(&s, &params).await.unwrap();
    assert!(s.marked_stopping("t") && !s.marked_stopping("next"));
    assert!(s.cancelled_since(epoch, Some("t")) && !s.cancelled_since(epoch, Some("next")));
    hub.conditional_cancel(&s, &params).await.unwrap();
    assert_eq!(s.cancels.load(std::sync::atomic::Ordering::SeqCst), epoch + 1);
}

#[tokio::test]
async fn a_recovered_stop_fences_a_prompt_between_its_last_epoch_check_and_the_writer() {
    let (hub, s) = chat().await;
    let (shown, showing) = tokio::sync::oneshot::channel();
    let (release, released) = tokio::sync::oneshot::channel();
    *hub.family_write_seam.lock().unwrap() = Some((shown, released));
    let pending = tokio::spawn({
        let (hub, s) = (hub.clone(), s.clone());
        async move {
            hub.prompt(
                &s,
                vec![json!({"type":"text","text":"never send this prompt"})],
                "test",
                false,
            )
            .await
        }
    });
    tokio::time::timeout(std::time::Duration::from_secs(10), showing).await.unwrap().unwrap();
    let turn = s.turn().unwrap();
    assert_eq!(s.unwritten_prompt.lock().unwrap().as_ref(), Some(&(turn.turn_id.clone(), false)));
    let params = json!({"_meta":{"acpmux":{"ifRunningPromptId":turn.prompt_id}}});
    hub.conditional_cancel(&s, &params).await.unwrap();
    release.send(()).unwrap();
    let result = pending.await.unwrap();
    let sent: Vec<_> = hub
        .events(&s.id, 0, 200)
        .unwrap()
        .into_iter()
        .filter(|e| e.dir == "out" && (e.kind == "session/prompt" || e.kind == "session/cancel"))
        .map(|e| e.kind)
        .collect();
    assert!(sent.is_empty(), "{sent:?} {result:?}");
    assert!(result.is_err() || result.unwrap()["stopReason"] == "cancelled");
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_recovered_stop_waits_for_the_carried_turn_to_be_durable() {
    let (hub, s) = chat().await;
    let first = TurnInfo::prompted("test", "work", "A", "original", Control::Local);
    *s.turn.lock().unwrap() = Some(first.clone());
    let (next, continues) =
        hub.carried_turn(&s, Some(&first), &Carried { seq: 3, prompt_ids: vec!["next".into()] });
    hub.take_turn(&s, &first.turn_id, Some(next.clone()));
    let params = json!({"_meta":{"acpmux":{"ifRunningPromptId":"next"}}});
    assert_eq!(hub.conditional_cancel(&s, &params).await.unwrap_err().code, -32030);
    assert!(!hub.prompt_is_stopped(&s, "next").unwrap());
    hub.begin_carried(
        &s,
        &first.turn_id,
        &next,
        &Carried { seq: 3, prompt_ids: vec!["next".into()] },
        &continues,
    );
    hub.conditional_cancel(&s, &params).await.unwrap();
    assert!(hub.prompt_is_stopped(&s, "next").unwrap());
}

#[tokio::test]
async fn a_recovered_stop_waits_for_the_ordinary_turn_to_be_durable() {
    let (hub, s) = chat().await;
    *s.unwritten_prompt.lock().unwrap() = Some(("t".into(), false));
    *s.turn.lock().unwrap() = Some(TurnInfo::prompted("test", "work", "t", "p", Control::Local));
    let params = json!({"_meta":{"acpmux":{"ifRunningPromptId":"p"}}});
    assert_eq!(hub.conditional_cancel(&s, &params).await.unwrap_err().code, -32030);
    assert!(!s.marked_stopping("t"));
    assert!(!hub.prompt_is_stopped(&s, "p").unwrap());
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_recovered_stop_cannot_settle_a_resumed_claude_before_the_synthetic_prompt() {
    let (hub, s) = chat().await;
    *s.unwritten_prompt.lock().unwrap() = Some(("t".into(), false));
    *s.turn.lock().unwrap() = Some(TurnInfo::prompted("test", "work", "t", "p", Control::Local));
    let seq = hub.append(&s, "mux", "turn_started", json!({"turnId":"t","promptId":"p"})).seq;
    s.publish_started_prompt("t", seq, true);
    hub.conditional_cancel(&s, &json!({"_meta":{"acpmux":{"ifRunningPromptId":"p"}}}))
        .await
        .unwrap();
    let records = hub.events(&s.id, 0, 200).unwrap();
    let stop = records.iter().find(|e| e.kind == "stopping").unwrap();
    assert_eq!(stop.msg["fencedBeforeSend"], false);
    assert!(s.unwritten_prompt.lock().unwrap().is_none());
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_recovered_stop_does_not_let_a_targeted_steer_pass_the_first_prompt() {
    let (hub, s) = chat().await;
    let mut turn = TurnInfo::prompted("test", "work", "t", "p", Control::Local);
    turn.turn_seq = 3;
    *s.unwritten_prompt.lock().unwrap() = Some(("t".into(), false));
    *s.turn.lock().unwrap() = Some(turn);
    let params =
        json!({"_meta":{"acpmux":{"ifRunningPromptId":"p","steer":true,"steerOnly":true}}});
    assert!(s.guarded_steer(&params).is_err());
    *s.unwritten_prompt.lock().unwrap() = None;
    assert_eq!(s.guarded_steer(&params).unwrap().as_deref(), Some("t"));
    s.steer_now.lock().unwrap().adopted_steer =
        Some(("t".into(), std::collections::HashSet::from(["1".to_string()])));
    assert!(s.guarded_steer(&params).is_err());
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_recovered_stop_does_not_hold_shutdown_for_an_answered_prompt() {
    let (hub, s) = chat().await;
    let child = hub.child_for(&s).await.unwrap();
    *s.turn.lock().unwrap() = Some(TurnInfo::prompted("test", "work", "t", "p", Control::Local));
    hub.resume_prompt_stop(&s, &child, "t", false, false);
    assert!(s.recovered_stop("t"));
    tokio::task::yield_now().await;
    hub.take_turn(&s, "t", None).unwrap();
    let report = hub.scope.close(std::time::Duration::from_millis(500)).await;
    assert!(report.joined(), "{report}");
    hub.shutdown_all().await;
}

fn stopped_inbound() -> (Arc<Hub>, Arc<Session>) {
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    let s = hub.insert_test_session(
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "s0", "name": "stopped", "harness": "claude",
            "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 2
        }))
        .unwrap(),
    );
    *s.turn.lock().unwrap() = Some(TurnInfo::prompted("test", "work", "t", "p", Control::Local));
    drop(s.replay_stopped_turn("t".to_owned(), false));
    (hub, s)
}

#[tokio::test]
async fn a_full_stop_barrier_keeps_its_owner_through_shutdown() {
    let (hub, s) = stopped_inbound();
    let tx = s.inbound_tx();
    for _ in 0..tx.max_capacity() {
        let (done, _) = tokio::sync::oneshot::channel();
        tx.try_send(crate::agent::Inbound::Barrier(done)).unwrap();
    }
    s.take_answered_turn(&hub.scope, "t", None).unwrap();
    assert_eq!(s.inbound_request_turn().as_deref(), Some("t"));
    let report = hub.scope.close(std::time::Duration::from_millis(500)).await;
    assert!(report.joined(), "{report}");
    // A queued request drained ahead of shutdown still belongs to t.
    assert_eq!(s.inbound_request_turn().as_deref(), Some("t"));
    assert_eq!(s.inbound_request_turn().as_deref(), Some("t"));
}

#[tokio::test]
async fn a_stop_barrier_releases_after_ack_and_replay_releases_on_drop() {
    let (hub, s) = stopped_inbound();
    let mut rx = s.inbound_rx().lock().await.take().unwrap();
    let next = TurnInfo::prompted("test", "work", "next", "q", Control::Local);
    s.take_answered_turn(&hub.scope, "t", Some(next)).unwrap();
    assert_eq!(s.inbound_request_turn().as_deref(), Some("t"));
    let Some(crate::agent::Inbound::Barrier(done)) = rx.recv().await else {
        panic!("expected barrier")
    };
    done.send(()).unwrap();
    for _ in 0..2 {
        assert_eq!(s.inbound_request_turn().as_deref(), Some("next"));
    }
    let replay = s.replay_stopped_turn("old".to_owned(), false);
    assert_eq!(s.inbound_request_turn().as_deref(), Some("old"));
    drop(replay);
    assert_eq!(s.inbound_request_turn().as_deref(), Some("next"));
}

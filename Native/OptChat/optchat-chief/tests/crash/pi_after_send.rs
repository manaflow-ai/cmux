//! A Pi turn whose tools were already run when Chief restarted.
use super::*;

#[test]
fn a_pi_progress_line_before_a_tool_cannot_become_its_answer_or_replay_the_tool() {
    let h = pi_tool_recovery(false);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(!sends[0].1.contains("Checking now."));
}

#[test]
fn a_pi_tool_on_a_previous_page_cannot_be_replayed_after_an_empty_clean_end() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.drain(3..5);
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(h.brain.state().resumes.is_empty());
}

#[test]
fn a_pi_answer_after_a_sent_progress_report_reaches_the_person_once() {
    let h = pi_tool_recovery(true);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert_eq!(sends[0].1, "Published ticket 216");
}

#[test]
fn a_pi_post_tool_error_without_retry_is_a_final_failure() {
    let h = pi_failure_events(true, 0, false);
    let posts = h.owner.lock().unwrap().sends();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "{posts:?}"
    );
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(posts[0].1.contains("quota exhausted"), "{posts:?}");
}

#[test]
fn a_pi_final_after_progress_retries_only_a_refused_delivery() {
    let h = pi_post_send(true, "refused");
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 2, "{sends:?}");
    assert_eq!(sends[1].1, "Published ticket 216");
    assert_eq!(owner.messages.len(), 2, "{sends:?}");
    assert_eq!(owner.messages.last().unwrap().client_msg_id, sends[1].0);
}

#[test]
fn a_pi_final_after_progress_never_moves_to_a_replacement_home() {
    let h = pi_post_send(true, "changed");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_final_after_progress_respects_a_retracted_request() {
    let h = pi_post_send(true, "retracted");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_send_flushed_while_the_orphan_is_busy_keeps_the_later_answer() {
    let h = pi_post_send(true, "queued");
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(owner.messages.len(), 3, "{sends:?}");
    assert_eq!(sends[0].1, "Looking now");
    assert_eq!(sends[1].1, "Published ticket 216");
}

#[test]
fn a_pi_error_after_a_sent_progress_post_reaches_the_person() {
    let h = pi_post_send(true, "error");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(posts[0].1.contains("quota exhausted"), "{posts:?}");
}

#[test]
fn a_pi_result_after_a_token_cut_cannot_execute_the_tool_twice() {
    let h = pi_post_send(true, "tokens");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(posts[0].1.contains("output limit"), "{posts:?}");
}

#[test]
fn a_pi_result_keeps_provider_details_out_of_home() {
    let h = pi_post_send(false, "internal");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert!(
        posts[0].1.contains("Check any work already done"),
        "{posts:?}"
    );
    assert!(!posts[0].1.contains("private payload"), "{posts:?}");
}

#[test]
fn a_pi_result_ready_before_home_respects_offline_retraction() {
    let h = pi_post_send(true, "early_retracted");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_threaded_progress_post_cannot_hide_an_already_completed_answer() {
    let h = pi_post_send(true, "threaded");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert_eq!(posts[0].1, "Looking now");
    assert_eq!(posts[1].1, "Published ticket 216");
}

#[test]
fn a_pi_threaded_progress_post_cannot_consume_a_refused_answer() {
    let h = pi_post_send(true, "threaded_refused");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 3, "{posts:?}");
    assert_eq!(posts[2].1, "Published ticket 216");
    assert_eq!(h.owner.lock().unwrap().messages.len(), 3, "{posts:?}");
}

#[test]
fn a_pi_post_from_an_older_turn_cannot_release_the_current_turn() {
    let h = pi_post_send(true, "unrelated");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert_eq!(posts[1].1, "Published ticket 216");
}

#[test]
fn a_pi_retry_recovers_its_own_answer_despite_an_old_queued_final() {
    let h = pi_post_send(true, "reopened");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert_eq!(posts[1].1, "Published ticket 216");
}

fn pi_tool_recovery(sent: bool) -> Harness {
    pi_post_send(sent, "same")
}

fn pi_post_send(sent: bool, route: &str) -> Harness {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_start_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    if sent {
        // A separate send during the turn has settled the watchdog.
        let file = StateFile::new(&home.join("host.json")).attach(open_chat(&home.join("chat")));
        let mut state = file.load();
        assert_eq!(state.turn.as_ref().unwrap().answers, ["msg_1"]);
        if route == "older_retraction" {
            state.awaiting.clear();
            state.open_answers.push("msg_1".into());
        } else if route.starts_with("own_final") || route.starts_with("own_warning") {
            let turn = &state.turn.as_ref().unwrap().key;
            let retry = route == "own_warning_retry_refused";
            let id = if retry {
                format!("delivery-{turn}")
            } else {
                turn.clone()
            };
            let body = if route.starts_with("own_final") {
                "Published ticket 216"
            } else {
                optchat_chief::acpmux::UNCONFIRMED
            };
            let mut op = json!({"kind":"message.send","client_msg_id":id,"parts":[{"type":"text","text":body}],"answers":["msg_1"],"answers_pending":["msg_1"]});
            if retry {
                op["answers_pending"] = json!([]);
            }
            state.outbox.push(
                serde_json::from_value(json!({
                    "conversation":state.conversation, "idempotency_key":id,"op":op,
                    "coverage":if retry {serde_json::Value::Null} else {json!({"seen":[]})},"attempted":retry||route=="own_warning_attempted"
                }))
                .unwrap(),
            );
        } else if matches!(route, "queued" | "unrelated" | "reopened")
            || route.starts_with("threaded")
        {
            let id = format!(
                "send-{}-{}-0000000000000001",
                state.conversation.as_ref().unwrap(),
                if matches!(route, "unrelated" | "reopened") {
                    "old-turn"
                } else {
                    &state.turn.as_ref().unwrap().key
                }
            );
            let mut op = json!({"kind":"message.send","client_msg_id":id,"parts":[{"type":"text","text":"Looking now"}]});
            let mut reopened = Vec::new();
            if route == "reopened" {
                op["answers"] = json!(["msg_1"]);
                reopened.push("msg_1");
            }
            if route.starts_with("threaded") {
                op["reply_to"] = json!({"message_id":"msg_1","part_index":0});
                op["thread_root"] = json!("msg_1");
            }
            let coverage = if route == "threaded_echo" {
                op["parts"][0]["text"] = json!("Published ticket 216");
                json!({"seen":["msg_1"],"progress_turn":state.turn.as_ref().unwrap().key})
            } else {
                serde_json::Value::Null
            };
            state.outbox.push(
                serde_json::from_value(json!({
                    "conversation":state.conversation, "idempotency_key":id,"op":op,"reopened":reopened,"coverage":coverage
                }))
                .unwrap(),
            );
        } else {
            if route == "tool_echo" {
                state.turn.as_mut().unwrap().tool_reply = Some(optchat_chief::state::ToolReply {
                    conversation: state.conversation.clone().unwrap(),
                    answers: vec!["msg_1".into()],
                    text: "Published ticket 216".into(),
                });
            }
            state
                .turn
                .as_mut()
                .unwrap()
                .sent_progress
                .insert("msg_1".into(), 1);
            state.awaiting.clear();
        }
        if route.starts_with("own_final") {
            // A still-running child keeps the CLI open even after Home accepted the text.
            state.open_answers.push("msg_1".into());
        }
        assert_eq!(
            !state.open_answers.is_empty(),
            route == "older_retraction" || route.starts_with("own_final")
        );
        file.save(&state).unwrap();
    }
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    if route.starts_with("untrusted") {
        h.agents.inner.lock().unwrap().session_harness = Some("unknown-harness".into());
    }
    if route.starts_with("untrusted_missing") {
        h.chat
            .put_state(&[(
                "fold-pi-failure/s1".into(),
                Some("answer:Published ticket 216".into()),
            )])
            .unwrap();
        h.agents.inner.lock().unwrap().events_error = Some("events: no session matches s1".into());
    }
    let mut events = pi_receipts();
    let talk = |text: &str| {
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        )
    };
    events.drain(3..5);
    events.insert(1, talk("Checking now."));
    if route == "older_retraction" {
        let mut owner = h.owner.lock().unwrap();
        owner.messages[0].retracted_at = Some("now".into());
        owner
            .messages
            .extend((2..=515).map(|seq| message(seq, "agent_mux", "activity")));
    }
    if matches!(route, "early_retracted" | "own_warning_early_retracted") {
        h.owner.lock().unwrap().messages[0].retracted_at = Some("now".into());
    }
    if route == "tokens" {
        events.pop();
        events.push(json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"max_tokens"}}));
    } else if route == "internal" {
        events.pop();
        events.push(json!({"dir":"mux","kind":"turn_error","msg":{"error":"agent failed: private payload and stderr"}}));
    } else if route == "error" {
        events.pop();
        events.push(json!({"dir":"mux","kind":"turn_error","msg":{"error":"quota exhausted, reset in 10 minutes"}}));
    } else if sent {
        events.insert(4, talk("Published ticket 216"));
    }
    if matches!(route, "threaded_refused" | "own_warning_retry_refused") {
        h.owner.lock().unwrap().rejects.push_back(None);
    }
    if route.ends_with("refused") {
        h.owner
            .lock()
            .unwrap()
            .rejects
            .push_back(Some("agent_budget".into()));
    }
    if matches!(
        route,
        "changed"
            | "retracted"
            | "queued"
            | "unrelated"
            | "own_final_flushed"
            | "own_warning_flushed"
            | "own_warning_flushed_deleted"
            | "own_warning_flushed_refusal"
    ) {
        {
            let mut o = h.owner.lock().unwrap();
            if route == "changed" {
                o.summary.as_mut().unwrap().id = "conv_replacement".into();
                o.messages.clear();
            } else if route == "retracted" {
                o.messages[0].retracted_at = Some("now".into());
            }
        }
        if route == "own_warning_flushed_refusal" {
            h.owner
                .lock()
                .unwrap()
                .rejects
                .push_back(Some("agent_budget".into()));
        }
        h.agents.inner.lock().unwrap().conditional_busy = true;
        h.agents.set_events("s1", events[..4].to_vec());
        h.connect();
        if route == "own_final_flushed" {
            let posts = h.owner.lock().unwrap().sends();
            assert_eq!(posts.len(), 1);
            assert_eq!(posts[0].1, "Published ticket 216");
            assert!(h.brain.state().outbox.is_empty());
        }
        if route.starts_with("own_warning_flushed") {
            // The orphan remains deliberately busy until the disconnect.
            // The owner has synchronously handled the send at connect.
            let mut o = h.owner.lock().unwrap();
            assert_eq!(o.sends().len(), 1);
            assert_eq!(o.sends()[0].1, optchat_chief::acpmux::UNCONFIRMED);
            if route == "own_warning_flushed_deleted" {
                o.messages[0].retracted_at = Some("now".into());
            }
        }
        if route == "unrelated" {
            assert_eq!(h.brain.awaiting_replies().len(), 1);
        }
        h.agents.inner.lock().unwrap().conditional_busy = false;
        h.brain.step(optchat_chief::brain::Input::from(
            optchat_chief::acpmux::AgentEvent::Down,
        ));
    }
    h.agents.set_events("s1", events);
    if route == "untrusted_missing_low_info" {
        h.agents.inner.lock().unwrap().session_state_seq = 0;
        let prior = serde_json::from_value(json!({
            "sessionId":"s1","name":"old","harness":"claude","status":"idle","stateSeq":40
        }))
        .unwrap();
        h.connect_with(vec![prior]);
    } else if route == "untrusted_missing_before_up" {
        use optchat_chief::{acpmux::AgentEvent, brain::Input};
        let info = |profile: &str, status: &str, seq| {
            serde_json::from_value(json!({
                "sessionId":"s1","name":"old","harness":profile,"status":status,"stateSeq":seq
            }))
            .unwrap()
        };
        {
            let mut peer = h.agents.inner.lock().unwrap();
            peer.session_status.insert("s1".into(), "running".into());
            peer.session_harness = Some("claude".into());
            peer.events_error = None;
        }
        h.connect_with(vec![info("claude", "running", 0)]);
        assert_eq!(h.brain.state().orphans.len(), 1);
        h.brain.step(Input::from(AgentEvent::Down));
        {
            let mut peer = h.agents.inner.lock().unwrap();
            peer.events_error = Some("events: no session matches s1".into());
            peer.specs.clear();
        }
        h.brain.step(Input::from(AgentEvent::SessionChanged(info(
            "claude", "idle", 1,
        ))));
        h.brain.step(Input::from(AgentEvent::Up(vec![info(
            "unknown-harness",
            "idle",
            2,
        )])));
    } else if route == "untrusted_missing_probe" {
        use optchat_chief::{acpmux::AgentEvent, brain::Input};
        {
            let mut peer = h.agents.inner.lock().unwrap();
            peer.session_state_seq = 3;
            peer.delay_recovery_catalog = true;
        }
        let known = |seq| {
            serde_json::from_value(json!({
                "sessionId":"s1","name":"old","harness":"claude","status":"idle","stateSeq":seq
            }))
            .unwrap()
        };
        h.connect_with(vec![known(1)]);
        assert_eq!(h.brain.state().orphans.len(), 1);
        assert_eq!(
            h.chat.state("fold-pending-profile/s1").unwrap().as_deref(),
            Some("unknown-harness")
        );
        {
            let mut peer = h.agents.inner.lock().unwrap();
            peer.specs.clear();
            peer.delay_recovery_catalog = false;
        }
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(known(2))));
        h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    } else if route.starts_with("untrusted_missing_") {
        h.agents.inner.lock().unwrap().specs.clear();
        use optchat_chief::{acpmux::AgentEvent, brain::Input};
        let summary = |harness: &str, rev: u64| {
            serde_json::from_value(
            json!({"sessionId":"s1","name":"old","harness":harness,"status":"idle","stateSeq":rev}),
        ).unwrap()
        };
        let unknown = "unknown-harness";
        if route == "untrusted_missing_list" {
            h.connect_with(vec![summary(unknown, 0)]);
        } else {
            let (seen, listed) = match route.strip_prefix("untrusted_missing_").unwrap() {
                "older" => ((unknown, 2), Some(("claude", 1))),
                "supersedes" => ((unknown, 2), Some(("claude", 3))),
                "unsequenced" => ((unknown, 0), Some(("claude", 0))),
                "initial" => (("claude", 0), Some((unknown, 1))),
                "late" | "late_zero" => ((unknown, 2), None),
                "update" => ((unknown, 0), None),
                other => panic!("unexpected reconnect case {other}"),
            };
            h.brain.step(Input::from(AgentEvent::SessionChanged(summary(
                seen.0, seen.1,
            ))));
            if let Some((profile, seq)) = listed {
                h.connect_with(vec![summary(profile, seq)]);
            } else {
                if route.contains("_late") {
                    let revision = u64::from(route.ends_with("_late"));
                    h.brain.step(Input::from(AgentEvent::SessionChanged(summary(
                        "claude", revision,
                    ))));
                }
                h.connect();
            }
        }
    } else {
        h.connect();
    }
    if route.ends_with("refused") {
        // The agent gap may still be holding the second post. Drive
        // delivery to the owner's refusal before the watchdog deadline.
        h.settle_posts();
        let awaiting = h.brain.awaiting_replies();
        assert_eq!(awaiting.len(), 1, "{awaiting:?}");
        assert_eq!(
            awaiting[0].final_notice.as_deref(),
            Some("Published ticket 216")
        );
        assert!(awaiting[0].due_ms.is_some());
        assert!(h.brain.state().outbox.is_empty());
        h.brain.fire_reply_checks_at(u64::MAX / 2);
    }
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    assert!(h.brain.state().resumes.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
    h
}

#[test]
fn a_pi_child_answer_respects_a_retraction_before_the_newest_page() {
    let h = pi_post_send(true, "older_retraction");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_pi_live_final_pending_child_does_not_receive_the_same_final_again() {
    let h = pi_post_send(true, "own_final");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].1, "Published ticket 216");
}

#[test]
fn an_unconfirmed_parent_warning_cannot_replace_the_actual_pi_answer() {
    for route in [
        "own_warning",
        "own_warning_attempted",
        "own_warning_refused",
    ] {
        let h = pi_post_send(true, route);
        let posts = h.owner.lock().unwrap().sends();
        let accepted = serde_json::to_string(&h.owner.lock().unwrap().messages).unwrap();
        assert_eq!(
            accepted.matches("Published ticket 216").count(),
            1,
            "{route}: {posts:?}"
        );
        if route == "own_warning" {
            assert_eq!(posts.len(), 1, "{posts:?}");
        }
        assert_eq!(posts.last().unwrap().1, "Published ticket 216");
    }
}

#[test]
fn a_pi_warning_flushed_before_the_orphan_was_idle_does_not_suppress_its_answer() {
    let h = pi_post_send(true, "own_warning_flushed");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert_eq!(posts.last().unwrap().1, "Published ticket 216");
}

#[test]
fn a_pi_warning_refused_before_the_orphan_was_idle_does_not_replace_its_answer() {
    let h = pi_post_send(true, "own_warning_flushed_refusal");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert_eq!(posts.last().unwrap().1, "Published ticket 216");
}

#[test]
fn a_pi_warning_retraction_before_or_after_the_post_stops_the_answer() {
    for route in ["own_warning_early_retracted", "own_warning_flushed_deleted"] {
        let h = pi_post_send(true, route);
        let posts = h.owner.lock().unwrap().sends();
        assert!(
            !posts.iter().any(|p| p.1 == "Published ticket 216"),
            "{route} {posts:?}"
        );
        if route == "own_warning_early_retracted" {
            assert!(posts.is_empty(), "{posts:?}")
        }
    }
}

#[test]
fn a_pi_warning_retry_without_children_cannot_settle_the_recovered_final() {
    let h = pi_post_send(true, "own_warning_retry_refused");
    let owner = h.owner.lock().unwrap();
    let posts = owner.sends();
    assert_eq!(posts.len(), 3, "{posts:?}");
    assert!(posts[0].0.starts_with("delivery-"));
    assert_eq!(posts[0].1, optchat_chief::acpmux::UNCONFIRMED);
    assert_eq!(posts[1].1, "Published ticket 216");
    assert_eq!(posts[2].1, "Published ticket 216");
    assert_eq!(
        serde_json::to_string(&owner.messages)
            .unwrap()
            .matches("Published ticket 216")
            .count(),
        1
    );
}

#[test]
fn a_pi_warning_does_not_release_a_saved_reply_from_a_refused_harness() {
    let h = pi_post_send(true, "untrusted");
    let owner = h.owner.lock().unwrap();
    let messages = serde_json::to_string(&owner.messages).unwrap();
    assert!(!messages.contains("Published ticket 216"));
    assert!(h.brain.state().resumes.is_empty());
}

#[test]
fn a_pi_live_final_pending_child_already_accepted_before_the_next_adoption_stays_sent() {
    let h = pi_post_send(true, "own_final_flushed");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].1, "Published ticket 216");
}

#[test]
fn a_pi_result_cannot_skip_the_observed_harness_when_history_disappears() {
    check_observed("untrusted_missing");
}

#[test]
fn a_pi_result_cannot_skip_the_orphans_reconnect_profile() {
    check_observed("untrusted_missing_list");
}

#[test]
fn a_pi_result_cannot_skip_the_orphans_changed_profile() {
    check_observed("untrusted_missing_update");
}

fn check_observed(route: &str) {
    let h = pi_post_send(true, route);
    let messages = serde_json::to_string(&h.owner.lock().unwrap().messages).unwrap();
    assert!(!messages.contains("Published ticket 216"), "{messages}");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].0, "pi-result-s1");
    let reason = optchat_chief::harness_gate::admit_profile(&catalog(), "unknown-harness")
        .err()
        .expect("unknown harness must be refused");
    assert_eq!(posts[0].1, optchat_chief::harness_gate::refusal(&reason));
}

#[test]
fn a_pi_result_cannot_skip_a_newer_change_during_the_reconnect_list() {
    check_observed("untrusted_missing_older");
}

#[test]
fn a_pi_result_cannot_skip_a_change_during_an_unsequenced_list() {
    check_observed("untrusted_missing_unsequenced");
}

#[test]
fn a_pi_result_cannot_skip_a_newer_change_for_a_delayed_change() {
    check_observed("untrusted_missing_late");
}

#[test]
fn a_pi_result_accepts_a_newer_profile_in_the_watch_list() {
    let h = pi_post_send(true, "untrusted_missing_supersedes");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].1, "Published ticket 216");
}

#[test]
fn a_pi_result_cannot_skip_an_initial_zero_revision_before_a_newer_list() {
    check_observed("untrusted_missing_initial");
}

#[test]
fn a_pi_result_cannot_skip_a_newer_change_for_a_delayed_zero_revision() {
    check_observed("untrusted_missing_late_zero");
}

#[test]
fn a_pi_result_cannot_skip_an_info_probe_for_an_older_delayed_change() {
    check_observed("untrusted_missing_probe");
}

#[test]
fn a_pi_result_cannot_ignore_the_replacement_daemons_initial_revision() {
    check_observed("untrusted_missing_low_info");
}

#[test]
fn a_pi_result_cannot_skip_a_reconnect_list_after_an_early_idle_change() {
    check_observed("untrusted_missing_before_up");
}

#[test]
fn a_tool_echo_after_recovering_a_completed_pi_tool_stays_single() {
    let h = pi_post_send(true, "tool_echo");
    let owner = h.owner.lock().unwrap();
    assert!(owner.sends().is_empty(), "{:?}", owner.sends());
}

#[test]
fn a_tool_echo_after_recovering_a_queued_pi_tool_stays_single() {
    let h = pi_post_send(true, "threaded_echo");
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(sends[0].0.starts_with("send-"));
    assert_eq!(sends[0].1, "Published ticket 216");
}

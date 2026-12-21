//! A Claude Bash process may outlive its prompt without any
//! background_turn until Claude reads its completion.
use super::*;
use optchat_chief::brain::{EngineRequest, ReactionFields};
use optchat_chief::state::{PendingTurn, StateFile};

fn process_from(origin: &str, state: &str) -> Value {
    serde_json::json!({"dir":"mux","kind":"process_update",
        "msg":{"process":{"origin":origin,"harness":"claude",
        "toolCallId":"build","id":"s1/b1","taskId":"b1","state":state}}})
}

fn start_build(keep: bool, announced: bool) -> Harness {
    start_job(keep, announced, "background")
}

fn start_job(keep: bool, announced: bool, origin: &'static str) -> Harness {
    let script: Script = Box::new(move |turn, blocks| {
        let mut events = default_script()(turn, blocks);
        if turn == 0 && announced {
            events.insert(events.len() - 1, process_from(origin, "running"));
        }
        events
    });
    let dir = tempfile::tempdir().unwrap();
    let s = Settings {
        keep_turn_session: keep,
        engine_file: Some(dir.path().join("engine.json")),
        ..settings(dir.path())
    };
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::configured(dir, script, owner, s, Arc::new(|_: &str| {}));
    h.agents.inner.lock().unwrap().system_prompts = true;
    fill(&h.chat, 120);
    h.connect();
    h.say(
        "user_local",
        "Run the build in the background and report its result.",
    );
    h.settle_posts();

    let observed = h.agents.inner.lock().unwrap().events["s1"]
        .iter()
        .any(|e| e.kind == "process_update");
    assert_eq!(observed, announced);
    h.agents.inner.lock().unwrap().conditional_busy = true;
    h
}

fn switch_model(h: &mut Harness) {
    let (reply, result) = std::sync::mpsc::channel();
    h.brain.step(Input::Engine {
        request: EngineRequest::Set {
            harness: None,
            model: Some("claude-other-model".into()),
            effort: None,
            speed: None,
            compactor_speed: None,
            compactor_harness: None,
            compactor_model: None,
            turn_routing: None,
            reactions: Box::new(ReactionFields::default()),
        },
        reply,
    });
    assert!(result.recv().unwrap()["error"].is_null());
}

fn restart(h: Harness) -> Harness {
    restart_at(h, false)
}

fn restart_at(h: Harness, idle: bool) -> Harness {
    let mut h = reopen(h, idle);
    h.connect();
    h.settle();
    h
}

fn reopen(h: Harness, idle: bool) -> Harness {
    let already_dequeued = h.agents.inner.lock().unwrap().already_dequeued;
    let specs = h.agents.inner.lock().unwrap().specs.clone();
    let events = h.agents.inner.lock().unwrap().events.clone();
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    chat.shutdown();
    drop(chat);
    let s = Settings {
        keep_turn_session: true,
        engine_file: Some(dir.path().join("engine.json")),
        ..settings(dir.path())
    };
    let h = Harness::configured(dir, default_script(), owner, s, Arc::new(|_: &str| {}));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.system_prompts = true;
        inner.events = events;
        inner.specs = specs;
        inner.already_dequeued = already_dequeued;
        inner.conditional_busy = !idle;
        if idle {
            inner.turn_over.insert("s1".into());
        }
    }

    h
}

fn finish(h: &mut Harness) {
    finish_from(h, "background");
}

fn finish_from(h: &mut Harness, origin: &str) {
    // Claude journals the notification and process exit before it starts
    // the report. Reconnect inside this gap, when the daemon is idle.
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{
            "tool_use_id":"build","task_id":"b1","status":"completed"}}),
            process_from(origin, "exited"),
        ],
    );
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Down));
    h.connect();
    h.settle();
    assert!(
        h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .all(|id| id != "s1"),
        "the shell finished before its report began"
    );
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    report(
        h,
        "task_notification",
        serde_json::json!({"kind":"shell","origin":"build","status":"completed"}),
        "Build 865 finished.",
    );
    report_ended(h);
    reported(h, "Build 865 finished.");
    let deadline = std::time::Instant::now() + WAIT;
    while h.brain.state().moved_reports.contains_key("s1") {
        assert!(
            std::time::Instant::now() < deadline,
            "did not retire the idle session"
        );
        tick(h);
    }
    report_ended(h);
    h.settle_posts();
    assert_eq!(posted(h, "Build 865 finished."), 1);

    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_model_switch_preserves_a_background_process_before_its_first_report() {
    switch_during_build(false);
}

#[test]
fn a_restart_after_a_model_switch_does_not_forget_the_previous_models_build() {
    switch_during_build(true);
}

fn switch_during_build(reboot: bool) {
    let mut h = start_build(true, true);
    switch_model(&mut h);
    h.say("user_local", "Separate question for the new model.");
    h.settle();
    {
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.prompt_sessions, ["s1", "s2"]);
        assert!(
            inner.ended.is_empty(),
            "a model switch killed the build: {:?}",
            inner.calls
        );
        assert!(inner.cancels.is_empty());
    }
    assert!(h.brain.state().moved_reports.contains_key("s1"));

    if reboot {
        h = restart(h);
        assert!(h.brain.state().moved_reports.contains_key("s1"));
        assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    }
    finish(&mut h);
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s2"));
}

#[test]
fn an_uncached_foreground_turn_also_keeps_its_background_build_alive() {
    let mut h = start_build(false, true);
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "disabled reuse killed an active background job"
    );
    finish(&mut h);
}

#[test]
fn a_same_model_prompt_does_not_adopt_a_pending_background_build() {
    let mut h = start_build(true, true);
    h.say("user_local", "Unrelated foreground question.");
    h.settle();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s2"]);
    finish(&mut h);
}

#[test]
fn a_restart_while_the_replacement_is_being_logged_preserves_the_saved_cursor() {
    // A host from before detached processes were tracked has a kept
    // cursor. Reproduce the durable image at brain:after-turn-log.
    let mut h = start_build(true, false);
    switch_model(&mut h);
    let file = StateFile::new(&h.dir.path().join("host.json")).attach(h.chat.clone());
    let mut state = file.load();
    assert_eq!(state.kept_session.as_deref(), Some("s1"));
    assert!(state.kept_turn.is_some());
    let first = h.chat.status().messages;
    h.chat.append(Kind::User, "Separate question.").unwrap();
    state.turn = Some(PendingTurn {
        key: "turn:optchat:new".to_owned(),
        session: "s2".to_owned(),
        first_id: Some(first),
        conversation: state.conversation.clone(),
        seqs: vec![Some(state.logged_seq + 1)],
        ..Default::default()
    });
    file.save(&state).unwrap();
    drop(file);
    h = restart(h);
    assert!(
        !h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .any(|id| id == "s1"),
        "unconditional cleanup on recovery"
    );
    assert!(
        h.brain.state().moved_reports.contains_key("s1"),
        "forgot the saved cursor"
    );
    finish(&mut h);
}

#[test]
fn pending_build_reports_do_not_wait_for_a_replacement_harness_to_start() {
    let mut h = start_build(true, false);
    switch_model(&mut h);
    h.agents.inner.lock().unwrap().hold_starts = true;
    h.say("user_local", "Separate question for a slow new model.");
    let limit = std::time::Instant::now() + Duration::from_secs(4);
    while !h.brain.state().moved_reports.contains_key("s1") {
        assert!(std::time::Instant::now() < limit, "no reader");
        tick(&mut h);
    }
    report(
        &h,
        "task_notification",
        Value::Null,
        "Earlier work finished.",
    );
    report_ended(&mut h);
    while posted(&h, "Earlier work finished.") == 0 && std::time::Instant::now() < limit {
        tick(&mut h);
    }
    let delivered = posted(&h, "Earlier work finished.");
    let before_stop = h.agents.inner.lock().unwrap().calls.clone();
    h.agents.inner.lock().unwrap().conditional_busy = false;
    let (reply, _rx) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    h.settle();
    assert_eq!(
        delivered, 1,
        "a blocked replacement delayed the earlier reply"
    );
    let changed = before_stop
        .iter()
        .any(|c| c == "end s1" || c == "prompt s2");
    assert!(!changed, "{before_stop:?}");
    assert_eq!(posted(&h, "Earlier work finished."), 1);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["s1"]);
}

#[test]
fn a_background_report_cannot_follow_an_owner_into_a_second_conversation() {
    let mut h = start_build(true, false);
    h.add_side("conv_other", "user_local");
    let q = h.post_side("conv_other", "user_local", "Separate group question.");
    h.wake(&[("conv_other", q.seq)]);
    h.settle();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s2"]);
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    finish(&mut h);
    let side = h.side_sends("conv_other");
    assert!(!side.iter().any(|(_, text)| text.contains("Build 865")));
}

#[test]
fn a_missed_background_start_before_reuse_gets_its_own_follower() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    h.agents.inner.lock().unwrap().conditional_busy = true;
    h.agents.append_events("s1", vec![
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"late","trigger":"task_notification"}}),
        update("agent_message_chunk", serde_json::json!({"content":{"type":"text","text":"The earlier result."}})),
    ]);
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s2"]);
    assert_eq!(posted(&h, "answer 1"), 1);
    assert_eq!(posted(&h, "The earlier result."), 0);
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.agents.append_events("s1", vec![
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"late","trigger":"task_notification","quiet":false,"reason":"result"}}),
    ]);
    report_ended(&mut h);
    reported(&mut h, "The earlier result.");
    h.settle_posts();
    assert_eq!(posted(&h, "answer 1"), 1);
    assert_eq!(posted(&h, "The earlier result."), 1);
}

#[test]
fn a_shell_moved_automatically_by_claude_keeps_its_background_result() {
    for keep in [false, true] {
        let mut h = start_job(keep, true, "auto_backgrounded");
        assert!(
            h.agents.inner.lock().unwrap().ended.is_empty(),
            "killed an automatically backgrounded shell"
        );
        assert!(h.brain.state().moved_reports.contains_key("s1"));
        finish_from(&mut h, "auto_backgrounded");
    }
}

#[test]
fn a_restart_after_the_gap_fold_keeps_its_unpublished_report() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    let before = h.brain.state().kept_turn.as_ref().unwrap().after;
    report(
        &h,
        "task_notification",
        Value::Null,
        "Recorded before the crash.",
    );
    let through = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.say("user_local", "two");
    let mut withheld = false;
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        assert!(std::time::Instant::now() < deadline, "no handoff");
        let input = h.rx.recv_timeout(WAIT).unwrap();
        match input {
            Input::BetweenPrompts {
                completed: Some(_), ..
            } => withheld = true,
            Input::TurnEnded { .. } if withheld => break,
            _ if withheld => {}
            _ => h.brain.step(input),
        }
    }
    assert!(optchat_chief::state::folded(&h.chat, "s1") >= through);
    assert_eq!(posted(&h, "Recorded before the crash."), 0);
    h = restart_at(h, true);
    reported(&mut h, "Recorded before the crash.");
    report_ended(&mut h);
    h.settle_posts();
    assert_eq!(posted(&h, "Recorded before the crash."), 1);
    let key = format!("turn:optchat:background:s1:{before}");
    let owner = h.owner.lock().unwrap();
    let seen = owner.ops.iter().any(|(saved, op)| {
        saved == &key && matches!(op,Op::MessageSend{client_msg_id,..} if client_msg_id == &key)
    });
    assert!(seen, "missing stable delivery {key}");
}

#[test]
fn a_partial_ordinary_turn_must_not_become_the_next_persons_answer() {
    for status in ["running", "idle"] {
        let mut h = harness(default_script());
        h.connect();
        h.say("user_local", "one");
        h.settle_posts();
        h.agents.append_events("s1",vec![
            serde_json::json!({"dir":"mux","kind":"user_message","msg":{"text":"From another agent: an older request."}}),
            serde_json::json!({"dir":"mux","kind":"turn_started","msg":{}}),
        ]);
        {
            let mut inner = h.agents.inner.lock().unwrap();
            inner.session_status.insert("s1".into(), status.into());
            inner.conditional_busy = true;
        }
        h.say("user_local", "What did I ask you to do?");
        h.settle_posts();
        assert_eq!(
            h.agents.inner.lock().unwrap().prompt_sessions,
            ["s1", "s2"],
            "{status}"
        );
        assert_eq!(posted(&h, "answer 1"), 1);
        h.agents.append_events("s1",vec![
            update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"This belongs to the other agent."}})),
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}})
        ]);
        h.agents.inner.lock().unwrap().conditional_busy = false;
        report_ended(&mut h);
        h.settle_posts();
        assert_eq!(posted(&h, "This belongs to the other agent."), 0);
        assert_eq!(posted(&h, "answer 1"), 1);
    }
}

#[test]
fn a_failed_replacement_does_not_retire_the_independent_reader() {
    missed_start_before_replacement(false);
}

#[test]
fn stopping_a_replacement_does_not_retire_the_independent_reader() {
    missed_start_before_replacement(true);
}

fn missed_start_before_replacement(stop: bool) {
    let mut h = start_build(true, false);
    h.agents
        .append_events("s1", vec![process_from("background", "running")]);
    if stop {
        h.agents.inner.lock().unwrap().hold_starts = true;
    } else {
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_errors_once
            .push_back("session/new: a permanent configuration error".into());
    }
    h.say("user_local", "Separate question");
    if stop {
        let limit = std::time::Instant::now() + Duration::from_secs(4);
        while !h.brain.state().moved_reports.contains_key("s1") {
            assert!(std::time::Instant::now() < limit, "no independent reader");
            tick(&mut h);
        }
        let (reply, _) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        h.settle();
        h.agents.inner.lock().unwrap().hold_starts = false;
    } else {
        h.settle_posts();
    }
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    assert!(h.brain.state().kept_session.is_none());
    assert!(h.brain.state().kept_turn.is_none());
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1"]);
    h.say("user_local", "Third question");
    h.settle_posts();
    assert!(
        !h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .any(|s| s == "s1"),
        "the abandoned prompt killed the live reader"
    );
    assert_eq!(posted(&h, "answer 1"), 1);
    finish(&mut h);
}

#[test]
fn a_racing_background_turn_before_the_prompt_id_posts_separately() {
    race_before_prompt(true, Some("other"));
}

#[test]
fn a_racing_agent_turn_before_the_prompt_id_cannot_answer_the_owner() {
    race_before_prompt(false, Some("other"));
}

#[test]
fn a_racing_unkeyed_agent_before_the_prompt_id_cannot_answer_the_owner() {
    race_before_prompt(false, None);
}

fn race_harness(background: bool, other: Option<&'static str>) -> Harness {
    race_with_process(background, other, false)
}

fn race_with_process(background: bool, other: Option<&'static str>, moved: bool) -> Harness {
    let agents = Arc::new(std::sync::OnceLock::<std::sync::Weak<FakeAgents>>::new());
    let ids = agents.clone();
    let script: Script = Box::new(move |turn, blocks| {
        let mut answer = default_script()(turn, blocks);
        if turn != 1 {
            return answer;
        }
        let key = ids
            .get()
            .unwrap()
            .upgrade()
            .unwrap()
            .inner
            .lock()
            .unwrap()
            .prompt_ids[1]
            .clone();
        answer[0]["msg"] = serde_json::json!({"promptId":key,"turnId":"new"});
        let text = update(
            "agent_message_chunk",
            serde_json::json!({"content":{"type":"text","text":"Earlier report."}}),
        );
        let mut earlier = if background {
            vec![
                serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"late","trigger":"task_notification"}}),
                text,
                serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"late","trigger":"task_notification","quiet":false,"reason":"result"}}),
            ]
        } else {
            vec![
                serde_json::json!({"dir":"mux","kind":"user_message","msg":{"promptId":other,"turnId":"earlier","text":"Other agent"}}),
                serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":other,"turnId":"earlier"}}),
                text,
                serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"earlier"}}),
            ]
        };
        if moved {
            let mut process = vec![
                process_from("background", "running"),
                serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{
                    "tool_use_id":"build","task_id":"b1","status":"completed"}}),
                process_from("background", "exited"),
            ];
            process.extend(earlier);
            earlier = process;
        }
        earlier.extend(answer);
        earlier
    });
    let mut h = harness(script);
    assert!(agents.set(Arc::downgrade(&h.agents)).is_ok());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    h
}

fn race_before_prompt(background: bool, other: Option<&'static str>) {
    let mut h = race_harness(background, other);
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s1"]);
    assert_eq!(posted(&h, "answer 1"), 1, "lost the current answer");
    assert_eq!(
        posted(&h, "Earlier report."),
        usize::from(background),
        "misattributed an earlier turn"
    );
    assert_eq!(posted(&h, "answer 0"), 1);
}

#[test]
fn a_racing_report_arrives_before_the_foreground_is_stopped() {
    let mut h = race_harness(true, None);
    h.agents.hold(true);
    h.say("user_local", "two");
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while posted(&h, "Earlier report.") == 0 && std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    let before = posted(&h, "Earlier report.");
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(before, 1, "report waited for the foreground");
    assert_eq!(posted(&h, "Earlier report."), 1);
}

#[test]
fn a_racing_report_survives_an_update_after_the_page_commit() {
    let mut h = race_harness(true, None);
    h.say("user_local", "two");
    let mut withheld = false;
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        match input {
            Input::TurnEnded { .. } => break,
            Input::BetweenPrompts {
                completed: Some(_), ..
            } => withheld = true,
            _ if withheld => {}
            _ => h.brain.step(input),
        }
    }
    assert!(
        optchat_chief::state::folded(&h.chat, "s1")
            >= h.agents.inner.lock().unwrap().events["s1"]
                .last()
                .unwrap()
                .seq
    );
    h = restart_at(h, true);
    reported(&mut h, "Earlier report.");
    h.settle_posts();
    assert_eq!(posted(&h, "Earlier report."), 1);
}

#[test]
fn a_racing_report_never_rewinds_the_next_foreground_history() {
    let mut h = race_harness(true, None);
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(posted(&h, "Earlier report."), 1);
    h.say("user_local", "three");
    h.settle_posts();
    assert_eq!(posted(&h, "Earlier report."), 1);
    let duplicates = h
        .log()
        .into_iter()
        .filter(|(_, text)| text.contains("answer 1") && text.contains("was not posted"))
        .collect::<Vec<_>>();
    assert!(
        duplicates.is_empty(),
        "mislabelled a posted reply: {duplicates:?}"
    );
    assert_eq!(posted(&h, "answer 2"), 1);
}

#[test]
fn a_catalog_refusal_does_not_kill_a_live_earlier_build() {
    let mut h = start_build(true, false);
    h.agents
        .append_events("s1", vec![process_from("background", "running")]);
    h.agents.inner.lock().unwrap().catalog = Some(acpx_catalog());
    h.say("user_local", "two");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1"]);
    h.agents.inner.lock().unwrap().catalog = None;
    h.say("user_local", "three");
    h.settle_posts();
    assert!(
        !h.agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .any(|s| s == "s1"),
        "catalog refusal killed build"
    );
    finish(&mut h);
}

fn queued_reuse() -> Harness {
    queued_with_limit(None)
}

fn queued_with_limit(limit: Option<Duration>) -> Harness {
    queued_with_predecessor(limit, true)
}

fn queued_with_predecessor(limit: Option<Duration>, with_older: bool) -> Harness {
    queued_at_handoff(limit, with_older, false)
}

fn queued_at_handoff(limit: Option<Duration>, with_older: bool, hold_progress: bool) -> Harness {
    let script: Script = Box::new(move |turn, blocks| {
        if turn == 1 {
            if !with_older {
                return Vec::new();
            }
            vec![
                serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"other","turnId":"older"}}),
            ]
        } else {
            default_script()(turn, blocks)
        }
    });
    let mut h = if let Some(limit) = limit {
        let dir = tempfile::tempdir().unwrap();
        let config = Settings {
            turn_limit: Some(limit),
            keep_turn_session: true,
            ..settings(dir.path())
        };
        let owner = Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Default::default()
        }));
        let h = Harness::configured(dir, script, owner, config, Arc::new(|_| {}));
        h.agents.inner.lock().unwrap().system_prompts = true;
        fill(&h.chat, 120);
        h
    } else {
        harness(script)
    };
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    h.agents.hold(true);
    h.agents.inner.lock().unwrap().steering = true;
    h.say("user_local", "two");
    if hold_progress {
        loop {
            let input = h.rx.recv_timeout(WAIT).unwrap();
            if matches!(input, Input::TurnProgress { .. }) {
                break;
            }
            h.brain.step(input);
        }
        h.agents.wait_prompts(2);
        assert!(h.brain.state().turn.as_ref().unwrap().session_id.is_none());
        return h;
    }
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().prompt_sessions.len() < 2
        || h.brain
            .state()
            .turn
            .as_ref()
            .is_none_or(|t| t.session_id.is_none())
    {
        assert!(std::time::Instant::now() < deadline, "no pending prompt");
        tick(&mut h);
    }
    h
}

#[test]
fn a_queued_reuse_cannot_steer_another_agents_prompt() {
    steer_queued_reuse(false, false);
}

#[test]
fn a_queued_reuse_rechecks_a_late_start_without_a_notification() {
    steer_queued_reuse(true, false);
}

#[test]
fn a_late_correction_before_a_silent_start_reaches_our_prompt() {
    steer_queued_reuse(true, true);
}

fn steer_queued_reuse(late: bool, before_start: bool) {
    let mut h = queued_reuse();
    if late {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            tick(&mut h);
        }
    }
    if !late || before_start {
        h.say("user_local", "correction for two");
    }
    let deadline = std::time::Instant::now() + Duration::from_millis(250);
    while std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    let before = h.agents.inner.lock().unwrap().steers.clone();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}})]);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    if late && !before_start {
        h.say("user_local", "correction for two");
    }
    while h.agents.inner.lock().unwrap().steers.is_empty() && std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    let after = h.agents.inner.lock().unwrap().steers.clone();
    h.agents
        .append_events("s1", default_script()(1, &[]).into_iter().skip(1).collect());
    h.agents.hold(false);
    h.settle_posts();
    assert!(before.is_empty(), "steered old agent: {before:?}");
    assert_eq!(
        after.len(),
        1,
        "the correction must reach the new prompt once"
    );
}

#[test]
fn a_queued_reuse_stop_withdraws_only_our_prompt() {
    stop_queued(false);
}

#[test]
fn a_queued_reuse_stop_across_restart_withdraws_only_our_prompt() {
    stop_queued(true);
}

fn stop_queued(restarting: bool) {
    stop_queued_with_build(restarting, false);
}

#[test]
fn a_gap_process_stop_during_restart_keeps_the_running_build() {
    stop_queued_with_build(true, true);
}

#[test]
fn a_gap_process_stop_before_restart_keeps_the_running_build() {
    stop_queued_with_build(false, true);
}

fn stop_queued_with_build(restarting: bool, build: bool) {
    stop_queued_history(restarting, build, false);
}

#[test]
fn a_gap_process_stop_before_replay_survives_unavailable_tail() {
    stop_queued_history(false, true, true);
}

fn stop_queued_history(restarting: bool, build: bool, fail_read: bool) {
    stop_queued_at(queued_reuse(), restarting, build, fail_read, false);
}

#[test]
fn a_gap_process_daemon_exit_before_progress_keeps_the_old_build_recipient() {
    stop_queued_at(queued_at_handoff(None, true, true), true, true, false, true);
}

#[test]
fn a_gap_process_daemon_exit_after_progress_keeps_the_old_build_recipient() {
    stop_queued_at(queued_reuse(), true, true, false, true);
}

fn stop_queued_at(
    mut h: Harness,
    restarting: bool,
    build: bool,
    fail_read: bool,
    daemon_exit: bool,
) {
    if fail_read {
        h.agents.inner.lock().unwrap().events_error = Some("journal link dropped".into());
    }
    if build {
        h.agents
            .append_events("s1", vec![process_from("background", "running")]);
    }
    // The older task is still active. Atomic close-if-idle must
    // reject during this interval and succeed once it finishes.
    h.agents.inner.lock().unwrap().conditional_busy = true;
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    if daemon_exit {
        use optchat_chief::acpmux::AgentEvent;
        h.brain.step(Input::from(AgentEvent::Down));
        h.brain.step(Input::from(AgentEvent::Ended));
        assert!(h.brain.fatal().is_some());
        assert!(h.brain.state().turn.is_none());
    }
    if restarting {
        h.agents.hold(false);
        h = restart(h);
    }
    if fail_read {
        loop {
            let input = h.rx.recv_timeout(WAIT).unwrap();
            if matches!(
                &input,
                Input::BetweenPrompts {
                    completed: None,
                    ..
                }
            ) {
                h.agents.inner.lock().unwrap().events_error = None;
                h.brain.step(input);
                break;
            }
            h.brain.step(input);
        }
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while std::time::Instant::now() < deadline {
        tick(&mut h);
        let agent = h.agents.inner.lock().unwrap();
        if !agent.cancels.is_empty() || !agent.removed_queued.is_empty() {
            break;
        }
    }
    h.agents.hold(false);
    h.settle();
    let deadline = std::time::Instant::now() + Duration::from_millis(300);
    while std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    {
        let agent = h.agents.inner.lock().unwrap();
        assert!(
            agent.cancels.is_empty(),
            "canceled another agent: {:?}",
            agent.cancels
        );
        assert!(
            !agent.ended.iter().any(|id| id == "s1"),
            "killed the shared session"
        );
        assert_eq!(agent.removed_queued, [("s1".to_owned(), key)]);
    }
    h.agents.append_events(
        "s1",
        vec![serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}})],
    );
    if build {
        check_report_cause(&mut h, "one", "two", Some("build"));
        return;
    }
    h.agents.inner.lock().unwrap().conditional_busy = false;
    let deadline = std::time::Instant::now() + Duration::from_secs(6);
    while !h
        .agents
        .inner
        .lock()
        .unwrap()
        .ended
        .iter()
        .any(|id| id == "s1")
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the old session never retired"
        );
        tick(&mut h);
    }
}

#[test]
fn a_queued_reuse_does_not_charge_other_permission_denials_to_the_owner() {
    use optchat_chief::acpmux::AgentEvent;
    use serde_json::json;
    let mut h = queued_reuse();
    for id in 1..=4 {
        h.brain.step(Input::from(AgentEvent::Permission {
            seq: 0,
            session_id: "s1".into(),
            permission_id: format!("other-{id}"),
            request: json!({"toolCall":{"title":"Bash","toolCallId":format!("t-{id}"),
             "_meta":{"claude":{"tool":"Bash"}},"rawInput":{"command":"echo other"}},
              "options":[{"optionId":"reject","name":"Reject","kind":"reject_once"}]}),
        }));
    }
    let deadline = std::time::Instant::now() + Duration::from_millis(400);
    while std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events(
        "s1",
        vec![
            json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
            json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        ],
    );
    h.agents
        .append_events("s1", default_script()(1, &[]).into_iter().skip(1).collect());
    h.agents.hold(false);
    h.settle_posts();
    let agent = h.agents.inner.lock().unwrap();
    assert!(agent.cancels.is_empty() && agent.removed_queued.is_empty());
    drop(agent);
    assert_eq!(posted(&h, "answer 1"), 1);
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s1", "s1"]);
}

#[test]
fn a_racing_report_posted_before_admission_is_not_reposted_after_restart() {
    restart_after_report(false);
}
#[test]
fn a_late_stop_does_not_rewind_a_report_after_restart() {
    restart_after_report(true);
}
fn restart_after_report(stop: bool) {
    cut_after_report(stop, false);
}

#[test]
fn a_gap_process_restart_after_admission_never_reposts_the_completed_report() {
    cut_after_report(false, true);
}

fn cut_after_report(stop: bool, admitted: bool) {
    let mut h = race_with_process(true, None, admitted);
    h.agents.append_events(
        "s1",
        vec![serde_json::json!({"dir":"mux","kind":"notice","msg":{}})],
    );
    h.say("user_local", "two");
    let mut posted_gap = false;
    loop {
        let input = h.rx.recv_timeout(WAIT).unwrap();
        match input {
            Input::TurnEnded { .. } => break,
            gap @ Input::BetweenPrompts {
                completed: Some(_), ..
            } => {
                h.brain.step(gap);
                posted_gap = true;
            }
            _ if posted_gap && !admitted => {}
            _ => h.brain.step(input),
        }
    }
    assert!(posted_gap);
    if admitted {
        assert!(h.brain.state().earlier_work.contains_key("s1"));
        assert!(!h.brain.state().pending_reuse.contains_key("s1"));
    }
    reported(&mut h, "Earlier report.");
    if stop {
        h.agents.inner.lock().unwrap().already_dequeued = true;
        let (reply, _) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
    }
    h = restart_at(h, true);
    h.settle_posts();
    assert_eq!(posted(&h, "Earlier report."), 1);
}

#[test]
fn a_handoff_preserves_the_report_recipient_for_an_explicit_send() {
    let mut h = start_build(true, false);
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s.contains("Run the build") && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    h.agents
        .append_events("s1", vec![process_from("background", "running")]);
    h.say("user_local", "Separate question");
    h.settle();
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    observed_bracket(&mut h, "s1", "started", "Build completed.");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || {
        caller.send(SendCall {
            text: Some("Build completed.".into()),
            reply_to: Some(line),
            ..Default::default()
        })
    });
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    assert!(sent.is_ok(), "{sent:?}");
    reported(&mut h, "Build completed.");
}

#[test]
fn a_queued_reuse_with_a_deadline_does_not_leave_the_request_queued() {
    let mut h = queued_with_limit(Some(Duration::from_millis(750)));
    h.agents.inner.lock().unwrap().conditional_busy = true;
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while std::time::Instant::now() < deadline
        && h.agents.inner.lock().unwrap().removed_queued.is_empty()
    {
        tick(&mut h);
    }
    h.agents.hold(false);
    let agent = h.agents.inner.lock().unwrap();
    assert!(agent.cancels.is_empty(), "stopped somebody else's task");
    assert!(
        agent.removed_queued.contains(&("s1".to_string(), key)),
        "the queued request outlived its deadline"
    );
}

#[test]
fn a_queued_reuse_stop_recovers_when_dequeue_won_after_a_keyless_update() {
    let mut h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.inner.lock().unwrap().already_dequeued = true;
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    h.agents.append_events("s1",vec![
       serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
       serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"active"}}),
    ]);
    h.agents.hold(false);
    h = restart_at(h, true);
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["s1"]);
}

fn check_report_address(h: &mut Harness, expected: &str, other: &str) {
    check_report_cause(h, expected, other, None);
}

fn check_report_cause(h: &mut Harness, expected: &str, other: &str, origin: Option<&str>) {
    let line = |target: &str| {
        h.log()
            .iter()
            .enumerate()
            .find(|(i, (_, s))| s == target && h.chat.logged_key(*i as u64).is_some())
            .unwrap()
            .0 as u64
    };
    let dest = line(expected);
    let wrong = line(other);
    if let Some(tool) = origin {
        h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":if tool=="agent-old" {"subagent"}else{"shell"},"status":"completed","origin":tool}}})]);
        let seq = h.agents.inner.lock().unwrap().events["s1"]
            .last()
            .unwrap()
            .seq;
        h.brain.step(Input::from(
            optchat_chief::acpmux::AgentEvent::BackgroundTurn {
                session_id: "s1".into(),
                seq,
                state: "started".into(),
                origin: Some(tool.to_owned()),
            },
        ));
    } else {
        observed_bracket(h, "s1", "started", "Finished correctly.");
    }
    let caller = spawner(h).for_turn_session("s1").unwrap();
    let (denied, sent) = run(h, move || {
        let deliver = |line, text: &str| {
            caller.send(SendCall {
                text: Some(text.into()),
                reply_to: Some(line),
                ..Default::default()
            })
        };
        (
            deliver(wrong, "Wrong recipient."),
            deliver(dest, "Finished correctly."),
        )
    });
    observed_bracket(h, "s1", "ended", "NO_REPLY");
    assert!(
        denied.is_err() && sent.is_ok(),
        "wrong={denied:?} right={sent:?}"
    );
    reported(h, "Finished correctly.");
    assert_eq!(posted(h, "Wrong recipient."), 0);
}
#[test]
fn a_late_receipt_lost_at_restart_still_routes_the_new_background_task() {
    let mut h = later_task_only();
    check_report_address(&mut h, "two", "one");
}

fn later_task_only() -> Harness {
    let h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        process_from("background","running"),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}})
    ]);
    h.agents.hold(false);
    restart_at(h, true)
}
#[test]
fn a_late_queued_deadline_leaves_an_earlier_task_with_the_original_question() {
    let mut h = queued_with_limit(Some(Duration::from_millis(750)));
    h.agents.inner.lock().unwrap().conditional_busy = true;
    h.agents
        .append_events("s1", vec![process_from("background", "running")]);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while std::time::Instant::now() < deadline
        && h.agents.inner.lock().unwrap().removed_queued.is_empty()
    {
        tick(&mut h);
    }
    h.agents.hold(false);
    h.settle();
    assert!(!h.agents.inner.lock().unwrap().removed_queued.is_empty());
    check_report_address(&mut h, "one", "two");
}

#[test]
fn a_message_after_the_models_own_stop_gets_its_own_reply() {
    let mut h = harness(endless_first_turn());
    running(&mut h, "one");
    h.agents.inner.lock().unwrap().steering = true;
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            text: Some("Started.".into()),
            ..Default::default()
        })
    })
    .expect("send");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    // The owner can submit while the adapter is winding down and
    // acknowledges steers, even though the tool said it was done.
    h.say("user_local", "two");
    let deadline = std::time::Instant::now() + Duration::from_millis(350);
    while std::time::Instant::now() < deadline {
        tick(&mut h);
    }
    let steers = h.agents.inner.lock().unwrap().steers.clone();
    release_after_cancel(&mut h);
    h.settle_posts();
    assert!(steers.is_empty(), "steered into a stopped turn: {steers:?}");
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions.len(), 2);
    assert_eq!(posted(&h, "answer 1"), 1);
    assert_eq!(posted(&h, "Started."), 1);
}

fn process_before_next_start(restart: bool) -> Harness {
    earlier_tasks(restart, None)
}

fn earlier_tasks(restart: bool, extra: Option<Value>) -> Harness {
    earlier_tasks_and_report(restart, extra, None)
}

fn earlier_tasks_and_report(restart: bool, extra: Option<Value>, report: Option<Value>) -> Harness {
    gap_tasks(restart, extra, report, Vec::new(), true)
}

fn gap_tasks(
    restart: bool,
    extra: Option<Value>,
    report: Option<Value>,
    between: Vec<Value>,
    build: bool,
) -> Harness {
    let mut h = queued_reuse();
    let mut new_process = process_from("background", "running");
    new_process["msg"]["process"]["toolCallId"] = serde_json::json!("fresh");
    new_process["msg"]["process"]["taskId"] = serde_json::json!("b2");
    new_process["msg"]["process"]["id"] = serde_json::json!("s1/b2");
    if let Some(extra) = extra {
        h.agents.append_events("s1", vec![extra]);
    }
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Other progress 267."}})),
        if build {process_from("background","running")}else{serde_json::json!({"dir":"mux","kind":"notice","msg":{}})},
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
    ]);
    if !between.is_empty() {
        h.agents.append_events("s1", between);
    }
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        update("tool_call",serde_json::json!({"toolCallId":"fresh","title":"Bash","rawInput":{"command":"echo 267"},"_meta":{"claude":{"tool":"Bash"}}})),
        new_process,
        update("tool_call_update",serde_json::json!({"toolCallId":"fresh","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Juniper tool result 267"}}]})),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"New answer 267."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}})
    ]);
    if let Some(report) = report {
        h.agents.append_events("s1", vec![report]);
    }
    h.agents.hold(false);
    if restart {
        h = restart_at(h, true);
    } else {
        h.settle_posts();
    }
    h
}
#[test]
fn a_gap_process_reports_to_its_question_when_the_next_prompt_has_finished() {
    let mut h = process_before_next_start(false);
    check_report_cause(&mut h, "one", "two", Some("build"));
}
#[test]
fn a_gap_process_retains_its_question_when_the_next_receipt_was_lost() {
    let mut h = process_before_next_start(true);
    check_report_cause(&mut h, "one", "two", Some("build"));
}
#[test]
fn a_gap_process_does_not_hide_the_admitted_tool_after_a_restart() {
    let h = process_before_next_start(true);
    let log = h.log();
    let unique = log
        .iter()
        .filter(|(_, s)| s.contains("Juniper tool result 267"))
        .count();
    assert_eq!(unique, 1, "lost or replayed tool result");
    assert!(logged(&h, "talk", "Other progress 267.").is_empty());
    let logged_progress = log
        .iter()
        .any(|(k, s)| k == "note" && s.contains("Other progress 267."));
    assert!(logged_progress);
}

#[test]
fn a_gap_process_can_coexist_with_a_new_background_task() {
    let mut h = process_before_next_start(true);
    check_report_cause(&mut h, "two", "one", Some("fresh"));
}

#[test]
fn a_gap_process_cannot_guess_the_reply_to_after_losing_its_cause() {
    let mut h = process_before_next_start(true);
    observed_bracket(&mut h, "s1", "started", "Ambiguous.");
    for target in ["two", "one"] {
        let line = h
            .log()
            .iter()
            .enumerate()
            .find(|(i, (_, s))| s == target && h.chat.logged_key(*i as u64).is_some())
            .unwrap()
            .0 as u64;
        let caller = spawner(&h).for_turn_session("s1").unwrap();
        let sent = run(&mut h, move || caller.reply(line, "Ambiguous."));
        assert!(sent.is_err(), "guessed {target}: {sent:?}");
    }
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    assert_eq!(posted(&h, "Ambiguous."), 0);
}

#[test]
fn a_gap_process_journal_restores_the_recipient_inside_an_open_report() {
    let h = process_before_next_start(true);
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"build"}}})]);
    let mut h = restart_at(h, false);
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "one" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    run(&mut h, move || caller.reply(line, "Delayed.")).unwrap();
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    reported(&mut h, "Delayed.");
}

#[test]
fn a_gap_process_recovery_does_not_relog_our_own_queued_message() {
    let h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"user_message","msg":{"promptId":"other","text":"Visible intervening context 167"}}),
        serde_json::json!({"dir":"mux","kind":"user_message","msg":{"promptId":key,"text":"Chief own queued prompt 167"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Finished."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}})
    ]);
    let h = restart_at(h, true);
    let logged_context = h
        .log()
        .iter()
        .any(|(_, s)| s.contains("Visible intervening context 167"));
    assert!(logged_context);
    let echoed_prompt = h
        .log()
        .iter()
        .any(|(_, s)| s.contains("Chief own queued prompt 167"));
    assert!(!echoed_prompt);
}

#[test]
fn a_gap_process_preserves_the_admitted_prefix_after_the_second_receipt() {
    recovered_prefix(false)
}

#[test]
fn a_gap_process_preserves_the_admitted_prefix_through_a_carry() {
    recovered_prefix(true)
}

fn recovered_prefix(carry: bool) {
    let h = admitted_prompt();
    if carry {
        let correction = format!(
            "optchat-steer:{}:7",
            h.brain.state().turn.as_ref().unwrap().key
        );
        h.agents.append_events("s1",vec![
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
            serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","stopReason":"end_turn","status":"completed","carriedTo":{"turnId":"next","promptId":correction,"promptIds":[correction]}}}),
            serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":correction,"turnId":"next","carried":{"fromTurnId":"new","promptIds":[correction]}}})
        ]);
    }
    h.agents.append_events("s1",vec![
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"and the second half."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":if carry {"next"}else{"new"},"stopReason":"end_turn"}})
    ]);
    let mut h = restart_at(h, true);
    h.settle_posts();
    const JOINED: &str = "The first half and the second half.";
    // Host recovery adopts the old turn into memory and runs one
    // continuation (E23). Check what that model actually read, then
    // check the delivery of its own answer to the original question.
    // A carried turn has its own answer. Fragments of the same
    // turn instead must be joined at their original whitespace.
    let expected = if carry {
        vec!["The first half", "and the second half."]
    } else {
        vec![JOINED]
    };
    let received: Vec<_> = h
        .log()
        .into_iter()
        .filter(|(kind, text)| kind == "talk" && text.contains("half"))
        .map(|(_, t)| t)
        .collect();
    assert_eq!(received, expected);
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 1);
    let request = texts(&inner.prompts[0]).join("\n");
    let mut rest = request.as_str();
    for part in expected {
        assert_eq!(
            request.matches(part).count(),
            1,
            "{}",
            request
                .lines()
                .filter(|s| s.contains("half"))
                .collect::<Vec<_>>()
                .join(" ")
        );
        rest = rest.split_once(part).expect("answer fragments in order").1;
    }
    drop(inner);
    let owner = h.owner.lock().unwrap();
    let two = owner
        .messages
        .iter()
        .find(|m| {
            m.parts
                .iter()
                .any(|part| matches!(part,Part::Text{text,..} if text=="two"))
        })
        .unwrap();
    let replies: Vec<_> = owner
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::MessageSend { answers, parts, .. } if answers.contains(&two.id) => Some(parts),
            _ => None,
        })
        .collect();
    assert_eq!(replies.len(), 1);
    let has_answer = replies[0]
        .iter()
        .any(|part| matches!(part,Part::Text{text,..} if text=="answer 0"));
    assert!(has_answer);
}

#[test]
fn a_gap_process_and_an_earlier_background_agent_retain_the_original_question() {
    let agent = serde_json::json!({"dir":"in","kind":"claude.system.task_started","msg":{
        "tool_use_id":"agent-old","task_id":"old","task_type":"local_agent","is_backgrounded":true
    }});
    let mut h = earlier_tasks(false, Some(agent));
    check_report_cause(&mut h, "one", "two", Some("agent-old"));
}

#[test]
fn a_gap_process_and_an_earlier_background_agent_retain_the_recipient_after_restart() {
    let agent = serde_json::json!({"dir":"in","kind":"claude.system.task_updated","msg":{
        "tool_use_id":"agent-old","task_id":"old","patch":{"is_backgrounded":true}
    }});
    let mut h = earlier_tasks(true, Some(agent));
    check_report_cause(&mut h, "one", "two", Some("agent-old"));
}

#[test]
fn a_gap_process_agent_alone_preserves_its_original_question() {
    only_earlier_agent(false);
}

#[test]
fn a_gap_process_agent_alone_keeps_its_question_after_restart() {
    only_earlier_agent(true);
}

fn only_earlier_agent(restart: bool) {
    agent_moved(restart, false)
}

#[test]
fn a_gap_process_claude_agent_moves_by_task_id_alone() {
    agent_moved(false, true)
}

#[test]
fn a_gap_process_claude_agent_moves_by_task_id_across_restart() {
    agent_moved(true, true)
}

fn agent_moved(restart: bool, by_task: bool) {
    let mut h = old_agent(restart, by_task);
    check_report_cause(&mut h, "one", "two", Some("agent-old"));
}

fn old_agent(restart: bool, by_task: bool) -> Harness {
    let mut h = queued_reuse();
    h.agents.inner.lock().unwrap().conditional_busy = true;
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"in","kind":"claude.system.task_started","msg":{"task_type":"local_agent","tool_use_id":"agent-old","task_id":"old","is_backgrounded":!by_task}}),
    ]);
    if by_task {
        h.agents.append_events("s1",vec![
            serde_json::json!({"dir":"in","kind":"claude.system.task_updated","msg":{"task_id":"old","patch":{"is_backgrounded":true}}}),
        ]);
    }
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"No new commands."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}})
    ]);
    h.agents.hold(false);
    if restart {
        h = restart_at(h, false);
    } else {
        h.settle_posts();
    }
    h
}

#[test]
fn a_gap_process_notification_with_only_a_task_id_keeps_its_origin() {
    let h = old_agent(true, true);
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"old","status":"completed"}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"subagent","status":"completed"}}})
    ]);
    let mut h = restart_at(h, false);
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let line = |target: &str| {
        h.log()
            .iter()
            .enumerate()
            .find(|(i, (_, s))| s == target && h.chat.logged_key(*i as u64).is_some())
            .unwrap()
            .0 as u64
    };
    let (one, two) = (line("one"), line("two"));
    let (bad, good) = run(&mut h, move || {
        (
            caller.reply(two, "Wrong task."),
            caller.reply(one, "Finished correctly."),
        )
    });
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    assert!(bad.is_err() && good.is_ok(), "bad={bad:?} good={good:?}");
    reported(&mut h, "Finished correctly.");
    assert_eq!(posted(&h, "Wrong task."), 0);
}

#[test]
fn a_gap_process_unknown_origin_cannot_select_the_new_question() {
    let mut h = process_before_next_start(false);
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"subagent","status":"completed","origin":"unknown-agent"}}})]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            seq,
            state: "started".into(),
            origin: Some("unknown-agent".to_owned()),
        },
    ));
    let wrong = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "two" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(wrong, "No such origin."));
    assert!(sent.is_err(), "{sent:?}");
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    assert_eq!(posted(&h, "No such origin."), 0);
}

fn admitted_prompt() -> Harness {
    admitted_with_build(true)
}

fn admitted_with_build(earlier: bool) -> Harness {
    let mut h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let mut events = vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        update(
            "agent_message_chunk",
            serde_json::json!({"content":{"type":"text","text":"The first half "}}),
        ),
    ];
    events.insert(
        if earlier { 0 } else { 2 },
        process_from("background", "running"),
    );
    h.agents.append_events("s1", events);
    let deadline = std::time::Instant::now() + WAIT;
    while !h.brain.state().earlier_work.contains_key("s1")
        || h.brain.state().pending_reuse.contains_key("s1")
    {
        assert!(std::time::Instant::now() < deadline, "admission missing");
        tick(&mut h);
    }
    h
}

#[test]
fn a_gap_process_new_task_replies_before_the_first_clean_checkpoint() {
    let report = serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"fresh"}}});
    let mut h = earlier_tasks_and_report(true, None, Some(report));
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "two" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    run(&mut h, move || caller.reply(line, "Current result.")).unwrap();
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    reported(&mut h, "Current result.");
}

fn followed_by_other(h: Harness) -> Harness {
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"unrelated"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Unrelated draft."}})),
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"foreign","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}})
    ]);
    let mut h = reopen(h, false);
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.connect();
    assert!(!h.agents.inner.lock().unwrap().history_reads.is_empty());
    h
}

#[test]
fn a_gap_process_stop_after_admission_never_stops_the_next_prompt() {
    let mut h = followed_by_other(admitted_prompt());
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    next_untouched(&mut h);
}

#[test]
fn a_gap_process_correction_after_admission_never_interrupts_the_next_prompt() {
    let mut h = followed_by_other(admitted_prompt());
    h.say("user_local", "correction");
    next_untouched(&mut h);
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().prompt_sessions.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "correction did not start"
        );
        tick(&mut h);
    }
    next_untouched(&mut h);
}

fn next_untouched(h: &mut Harness) {
    let deadline = std::time::Instant::now() + WAIT;
    while h.brain.state().orphans.iter().any(|o| o.session == "s1") {
        assert!(
            std::time::Instant::now() < deadline,
            "still blocked on another prompt"
        );
        tick(h);
    }
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        inner.cancels.is_empty() && inner.ended.is_empty(),
        "cancel={:?} end={:?}",
        inner.cancels,
        inner.ended
    );
    assert!(!inner.prompt_sessions.iter().any(|id| id == "s1"));
    assert!(
        inner.responses.is_empty(),
        "denied a permission on another prompt: {:?}",
        inner.responses
    );
    drop(inner);
    assert_eq!(posted(h, "Unrelated draft."), 0);
    assert!(!h.log().iter().any(|(_, s)| s.contains("Unrelated draft.")));
}

#[test]
fn a_gap_process_passive_recovery_never_interrupts_the_next_prompt() {
    let h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        process_from("background", "running"),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"owner"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"owner","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"unrelated"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Unrelated draft."}}))
    ]);
    let mut h = reopen(h, false);
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.connect();
    let inner = h.agents.inner.lock().unwrap();
    assert!(!inner.history_reads.is_empty());
    assert!(inner.cancels.is_empty() && inner.ended.is_empty());
    assert!(inner.prompts.is_empty());
    assert!(h.brain.state().orphans.iter().any(|o| o.session == "s1"));
    drop(inner);
    assert_eq!(posted(&h, "Unrelated draft."), 0);
}

#[test]
fn a_gap_process_a_different_prompts_tool_cannot_reply_to_our_question() {
    unrelated_report(process_before_next_start(true))
}

#[test]
fn a_gap_process_a_foreign_task_cannot_reply_to_the_only_pending_question() {
    unrelated_report(later_task_only())
}

fn unrelated_report(mut h: Harness) {
    let mut third = process_from("background", "running");
    third["msg"]["process"]["toolCallId"] = serde_json::json!("third");
    third["msg"]["process"]["taskId"] = serde_json::json!("b3");
    third["msg"]["process"]["id"] = serde_json::json!("s1/b3");
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"unrelated","turnId":"t3"}}),
        third,
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"t3"}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"third"}}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended"}})
    ]);
    h = restart_at(h, false);
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"third"}}})]);
    h = restart_at(h, false);
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "two" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || {
        caller.reply(line, "Unrelated background reply.")
    });
    assert!(sent.is_err(), "{sent:?}");
    observed_bracket(&mut h, "s1", "ended", "Unrelated final report.");
    h.settle_posts();
    assert_eq!(posted(&h, "Unrelated background reply."), 0);
    assert_eq!(posted(&h, "Unrelated final report."), 0);
}

#[test]
fn a_gap_process_stopping_the_new_turn_keeps_the_older_task_followed() {
    let mut h = reopen(admitted_prompt(), false);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.conditional_busy = true;
        inner.retained_work = true;
    }
    h.connect();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    let deadline = std::time::Instant::now() + WAIT;
    while !h.brain.state().moved_reports.contains_key("s1") {
        assert!(
            std::time::Instant::now() < deadline,
            "stopped foreground left no report reader"
        );
        tick(&mut h);
    }
    check_report_cause(&mut h, "one", "two", Some("build"));
}

#[test]
fn a_gap_process_foreign_approval_must_not_keep_the_reader_retrying() {
    let h = later_task_only();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"unrelated"}}),
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"not-ours","request":{"options":[{"kind":"reject_once","optionId":"decline"}]}}})
    ]);
    let last = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    let mut h = restart_at(h, false);
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        let reader = serde_json::to_value(&h.brain.state().moved_reports["s1"]).unwrap();
        if reader["after"].as_u64().is_some_and(|at| at >= last) {
            assert!(
                reader["asks_after"].is_null(),
                "foreign permission retained: {reader}"
            );
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "follow cursor did not pass foreign request {reader}"
        );
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().responses.is_empty());
}

#[test]
fn a_gap_process_an_unidentified_live_turn_cannot_claim_the_lone_task() {
    let mut h = later_task_only();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"unrelated"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"unrelated"}})
    ]);
    observed_bracket(&mut h, "s1", "started", "Other report");
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "two" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(line, "Unidentified report."));
    assert!(sent.is_err(), "{sent:?}");
    observed_bracket(&mut h, "s1", "ended", "Unidentified completion.");
    h.settle_posts();
    assert_eq!(posted(&h, "Unidentified report."), 0);
    assert_eq!(posted(&h, "Unidentified completion."), 0);
}

#[test]
fn a_gap_process_live_permission_of_the_next_prompt_must_not_be_refused() {
    let mut h = followed_by_other(admitted_prompt());
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Permission {
            session_id: "s1".into(),
            seq,
            permission_id: "foreign".into(),
            request: serde_json::json!({"options":[{"kind":"reject_once","optionId":"decline"}]}),
        }));
    // Permission handling is synchronous. The unrelated turn stays live.
    assert!(
        h.agents.inner.lock().unwrap().responses.is_empty(),
        "an unowned live approval got a reply"
    );
}

#[test]
fn a_gap_process_unrelated_report_cannot_consume_the_delayed_exit() {
    let h = later_task_only();
    h.agents.append_events("s1",vec![
        process_from("background","exited"),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"other","turnId":"t3"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"t3"}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Someone else's result."}})),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended"}})
    ]);
    let mut h = restart_at(h, true);
    assert_eq!(posted(&h, "Someone else's result."), 0);
    let reader = serde_json::to_value(h.brain.state().moved_reports.get("s1")).unwrap();
    assert_eq!(reader["pending"], serde_json::json!(["build"]), "{reader}");
    check_report_cause(&mut h, "two", "one", Some("build"));
}

#[test]
fn a_gap_process_already_idle_after_stop_still_delivers_the_earlier_report() {
    let mut h = reopen(admitted_prompt(), false);
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.connect();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"cancelled"}}),
        process_from("background","exited"),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"build"}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Earlier report before Stop."}})),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended"}})
    ]);
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    h.settle_posts();
    assert_eq!(
        posted(&h, "Earlier report before Stop."),
        1,
        "earlier report was lost"
    );
}

#[test]
fn a_gap_process_a_carry_after_receipt_inherits_the_current_tool() {
    let h = admitted_with_build(false);
    let mut fresh = process_from("background", "running");
    fresh["msg"]["process"]["toolCallId"] = serde_json::json!("fresh");
    fresh["msg"]["process"]["taskId"] = serde_json::json!("b2");
    fresh["msg"]["process"]["id"] = serde_json::json!("s1/b2");
    let correction = format!(
        "optchat-steer:{}:7",
        h.brain.state().turn.as_ref().unwrap().key
    );
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","status":"completed","carriedTo":{"turnId":"next","promptId":correction,"promptIds":[correction]}}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":correction,"turnId":"next","carried":{"fromTurnId":"new","promptIds":[correction]}}}),
        fresh,
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"next","stopReason":"end_turn"}})
    ]);
    let mut h = restart_at(h, true);
    check_report_cause(&mut h, "two", "one", Some("fresh"));
}

#[test]
fn a_gap_process_live_owner_stop_does_not_kill_the_earlier_build() {
    let mut h = admitted_prompt();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    release_after_cancel(&mut h);
    h.settle_posts();
    assert!(
        h.agents.inner.lock().unwrap().ended.is_empty(),
        "older build was killed"
    );
    assert!(h.brain.state().moved_reports.contains_key("s1"));
    check_report_cause(&mut h, "one", "two", Some("build"));
}

#[test]
fn a_gap_process_unbound_failure_cannot_borrow_the_only_named_task() {
    let h = old_agent(true, true);
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"t3"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"t3"}}),
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"old","status":"completed"}}),
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"unbound","status":"failed"}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"unknown","status":"failed","weight":"failure"}}})
    ]);
    let mut h = restart_at(h, false);
    let line = h
        .log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == "one" && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64;
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(line, "Foreign failure."));
    assert!(
        sent.is_err(),
        "mixed result attached to a named task: {sent:?}"
    );
    observed_bracket(&mut h, "s1", "ended", "Foreign failure.");
    h.settle_posts();
    assert_eq!(posted(&h, "Foreign failure."), 0);
}

#[test]
fn a_gap_process_failure_outranks_an_unbound_success_in_either_order() {
    for reverse in [false, true] {
        let h = old_agent(true, true);
        let mut items = vec![
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"old","status":"failed"}}),
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"unbound","status":"completed"}}),
        ];
        if reverse {
            items.reverse();
        }
        items.push(serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"unknown","status":"failed","weight":"failure"}}}));
        h.agents.append_events("s1", items);
        let mut h = restart_at(h, false);
        let caller = spawner(&h).for_turn_session("s1").unwrap();
        let one = question(&h, "one");
        let two = question(&h, "two");
        let (bad, good) = run(&mut h, move || {
            (
                caller.reply(two, "Wrong task."),
                caller.reply(one, "Known failure."),
            )
        });
        assert!(
            bad.is_err() && good.is_ok(),
            "reverse={reverse} bad={bad:?} good={good:?}"
        );
        observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
        reported(&mut h, "Known failure.");
        assert_eq!(posted(&h, "Wrong task."), 0);
    }
}

fn question(h: &Harness, text: &str) -> u64 {
    h.log()
        .iter()
        .enumerate()
        .find(|(i, (_, s))| s == text && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64
}

#[test]
fn a_gap_process_missing_origin_cannot_bypass_saved_foreign_evidence() {
    let h = later_task_only();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"b1","status":"completed"}}),
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"unbound","status":"failed"}}),
        serde_json::json!({"dir":"in","kind":"claude.system.init","msg":{}})
    ]);
    let last = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    let mut h = restart_at(h, false);
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        let r = serde_json::to_value(&h.brain.state().moved_reports["s1"]).unwrap();
        if r["after"] == last {
            assert_eq!(r["unbound_notification"], true, "{r}");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{r}");
        tick(&mut h);
    }
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"unknown","status":"failed","weight":"failure"}}})]);
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            seq: last + 1,
            state: "started".into(),
            origin: None,
        },
    ));
    let line = question(&h, "two");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(line, "Unrelated failure."));
    assert!(
        sent.is_err(),
        "unbound task used a contiguous start: {sent:?}"
    );
    observed_bracket(&mut h, "s1", "ended", "Unrelated failure.");
    h.settle_posts();
    assert_eq!(posted(&h, "Unrelated failure."), 0);
}

fn live_card(h: &mut Harness, id: &str) {
    let request = serde_json::json!({"options":[{"kind":"reject_once","optionId":"decline"}]});
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":id,"request":request}})]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert("s1".into(), "waiting".into());
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Permission {
            session_id: "s1".into(),
            seq,
            permission_id: id.into(),
            request,
        }));
}

#[test]
fn a_gap_process_recovered_foreground_never_answers_a_foreign_background_card() {
    let mut h = reopen(admitted_prompt(), false);
    h.connect();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"subagent","status":"completed","origin":"unknown-agent"}}})
    ]);
    live_card(&mut h, "other");
    assert!(
        h.agents.inner.lock().unwrap().responses.is_empty(),
        "foreign report permission was answered"
    );
}

#[test]
fn a_gap_process_stopped_foreground_declines_its_own_late_card() {
    let mut h = reopen(admitted_prompt(), false);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.conditional_busy = true;
        inner.retained_work = false;
        inner
            .cancel_errors_once
            .push_back("a permission is pending".into());
    }
    h.connect();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    live_card(&mut h, "ours");
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().responses.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "stopped foreground stuck behind its own approval"
        );
        tick(&mut h);
    }
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(
        inner.responses,
        vec![("s1".into(), "ours".into(), Some("decline".into()))]
    );
}

#[test]
fn a_gap_process_stop_between_receipts_keeps_the_admission_boundary() {
    let h = queued_reuse();
    h.agents.inner.lock().unwrap().already_dequeued = true;
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        process_from("background","running"),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"unrelated"}})
    ]);
    assert!(h.brain.state().pending_reuse.contains_key("s1"));
    let mut h = reopen(h, false);
    h.agents.inner.lock().unwrap().conditional_busy = true;
    h.connect();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    let deadline = std::time::Instant::now() + WAIT;
    while !h.brain.state().moved_reports.contains_key("s1") {
        assert!(
            std::time::Instant::now() < deadline,
            "no reader after admission"
        );
        tick(&mut h);
    }
    live_card(&mut h, "foreign");
    assert!(
        h.agents.inner.lock().unwrap().responses.is_empty(),
        "lost the scoped reader"
    );
    h.agents.append_events(
        "s1",
        vec![serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"unrelated"}})],
    );
    check_report_cause(&mut h, "one", "two", Some("build"));
}

fn third_prompt(h: &Harness) {
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"another","turnId":"third"}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Unrelated draft."}}))
    ]);
}

#[test]
fn a_gap_process_live_stop_uses_the_admitted_prompt_even_after_its_worker_lags() {
    let mut h = admitted_prompt();
    let prompt = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    third_prompt(&h);
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        {
            let inner = h.agents.inner.lock().unwrap();
            assert!(inner.cancels.is_empty(), "stopped a third prompt");
            if !inner.exact_stops.is_empty() {
                let only_target_stopped = inner
                    .exact_stops
                    .iter()
                    .all(|(s, p)| s == "s1" && p == &prompt);
                assert!(only_target_stopped);
                break;
            }
        }
        assert!(std::time::Instant::now() < deadline);
        tick(&mut h);
    }
    h.agents.hold(false);
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    let published_foreign_draft = h
        .log()
        .iter()
        .any(|(_, text)| text.contains("Unrelated draft."));
    assert!(!published_foreign_draft);
}

fn live_memory(h: &mut Harness, id: &str) {
    let request = serde_json::json!({"toolCall":{"title":"mcp__optchat__zoom"},"options":[{"kind":"allow_once","optionId":"see"},{"kind":"reject_once","optionId":"decline"}]});
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":id,"request":request}})]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.brain
        .step(Input::from(optchat_chief::acpmux::AgentEvent::Permission {
            session_id: "s1".into(),
            seq,
            permission_id: id.into(),
            request,
        }));
}

#[test]
fn a_gap_process_live_admitted_memory_request_must_be_from_our_prompt() {
    let mut h = admitted_prompt();
    live_memory(&mut h, "ours");
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().responses.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "never answered our own ask"
        );
        tick(&mut h);
    }
    third_prompt(&h);
    live_memory(&mut h, "other");
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        [(
            "s1".to_string(),
            "ours".to_string(),
            Some("see".to_string())
        )]
    );
    let published_foreign_draft = h
        .log()
        .iter()
        .any(|(_, text)| text.contains("Unrelated draft."));
    assert!(!published_foreign_draft);
}

#[test]
fn a_gap_process_live_foreign_approval_never_counts_toward_the_owners_stop() {
    let mut h = admitted_prompt();
    third_prompt(&h);
    for i in 1..=4 {
        live_card(&mut h, &format!("other-{i}"));
    }
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(inner.responses.is_empty(), "{:?}", inner.responses);
    assert!(inner.cancels.is_empty());
}

#[test]
fn a_gap_process_stop_without_an_earlier_task_does_not_purge_a_later_prompt() {
    let mut h = admitted_with_build(false);
    third_prompt(&h);
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(inner.cancels.is_empty());
    assert!(
        inner.ended.is_empty(),
        "purged a later prompt: {:?}",
        inner.ended
    );
}

#[test]
fn a_gap_process_steer_cannot_bleed_into_an_unrelated_prompt() {
    let mut h = admitted_prompt();
    third_prompt(&h);
    h.say("user_local", "correction for two only");
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        !inner.steers.iter().any(|(s, _)| s == "s1"),
        "steered an unrelated third prompt"
    );
    assert!(!inner.ended.iter().any(|s| s == "s1"));
    assert!(inner.prompt_sessions.len() >= 3, "lost the correction");
}

#[test]
fn a_gap_process_stop_follows_a_proven_claude_carry() {
    let mut h = admitted_prompt();
    h.say("user_local", "correction for two");
    let deadline = std::time::Instant::now() + WAIT;
    while h.agents.inner.lock().unwrap().steer_ids.is_empty() {
        assert!(std::time::Instant::now() < deadline, "steer not admitted");
        tick(&mut h);
    }
    let id = h.agents.inner.lock().unwrap().steer_ids[0].0.clone();
    h.agents.push_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","status":"completed","carriedTo":{"turnId":"next","promptId":id,"promptIds":[id]}}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":id,"turnId":"next","carried":{"fromTurnId":"new","promptIds":[id]}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Carried answer."}}))
    ]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .is_some_and(|turn| turn.after < seq)
    {
        assert!(std::time::Instant::now() < deadline, "carry not folded");
        tick(&mut h);
    }
    assert!(h.brain.state().turn.is_some());
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    while h.agents.inner.lock().unwrap().exact_stops.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no exact stop");
        tick(&mut h);
    }
    let stops = h.agents.inner.lock().unwrap().exact_stops.clone();
    h.agents.hold(false);
    assert!(
        stops.iter().any(|(s, p)| s == "s1" && p == &id),
        "missed the active carried prompt {stops:?}"
    );
}

#[test]
fn a_gap_process_success_outranks_unbound_interim_in_either_order() {
    for reverse in [false, true] {
        let h = old_agent(true, true);
        let mut items = vec![
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"old","status":"completed"}}),
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"unbound","interim":true,"status":"completed"}}),
        ];
        if reverse {
            items.reverse();
        }
        items.push(serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"unknown","status":"completed","weight":"result"}}}));
        h.agents.append_events("s1", items);
        let mut h = restart_at(h, false);
        let caller = spawner(&h).for_turn_session("s1").unwrap();
        let one = question(&h, "one");
        let two = question(&h, "two");
        let (bad, good) = run(&mut h, move || {
            (
                caller.reply(two, "Wrong task."),
                caller.reply(one, "Known completion."),
            )
        });
        assert!(
            bad.is_err() && good.is_ok(),
            "reverse={reverse} bad={bad:?} good={good:?}"
        );
        observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
        reported(&mut h, "Known completion.");
        assert_eq!(posted(&h, "Wrong task."), 0);
    }
}

#[test]
fn a_gap_process_reused_turn_tools_need_a_current_foreground_prompt() {
    for changed in [false, true] {
        let mut h = admitted_with_build(false);
        let caller = spawner(&h).for_turn_session("s1").unwrap();
        let two = question(&h, "two");
        if changed {
            third_prompt(&h);
        }
        let sent = run(&mut h, move || caller.reply(two, "Test draft."));
        h.agents.hold(false);
        assert_eq!(sent.is_err(), changed, "changed={changed} sent={sent:?}");
    }
}

#[test]
fn a_gap_process_reviewing_a_live_ask_preserves_the_next_asks_delivery_grace() {
    let mut h = admitted_prompt();
    let request = serde_json::json!({"toolCall":{"title":"mcp__optchat__zoom"},"options":[{"kind":"allow_once","optionId":"see"},{"kind":"reject_once","optionId":"decline"}]});
    let asks = ["a", "b"];
    h.agents.append_events("s1",asks.iter().map(|id|serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":id,"request":request}})).collect());
    let last = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    let start = std::time::Instant::now();
    for (i, id) in asks.into_iter().enumerate() {
        h.brain
            .step(Input::from(optchat_chief::acpmux::AgentEvent::Permission {
                session_id: "s1".into(),
                seq: last - 1 + i as u64,
                permission_id: id.into(),
                request: request.clone(),
            }));
        while h.agents.inner.lock().unwrap().responses.len() <= i {
            assert!(start.elapsed() < WAIT, "request {i} stuck");
            tick(&mut h);
        }
        if i == 0 {
            assert!(
                start.elapsed() < std::time::Duration::from_secs(1),
                "missed live delivery"
            );
        }
    }
    h.agents.hold(false);
    let responses = h.agents.inner.lock().unwrap().responses.clone();
    for id in asks {
        assert!(
            responses.contains(&("s1".to_string(), id.to_string(), Some("see".to_string()))),
            "{responses:?}"
        );
    }
}

#[test]
fn a_gap_process_owner_stop_after_restart_follows_only_our_active_carry() {
    for ours in [false, true] {
        let h = admitted_prompt();
        let key = h.brain.state().turn.as_ref().unwrap().key.clone();
        let id = format!("optchat-steer:{key}:921");
        let from = if ours { "new" } else { "foreign" };
        h.agents.append_events("s1",vec![
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
            serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","status":"completed","carriedTo":{"turnId":"next","promptId":id,"promptIds":[id]}}}),
            serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":id,"turnId":"next","carried":{"fromTurnId":from,"promptIds":[id]}}}),
            update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Carried answer."}}))
        ]);
        let mut h = reopen(h, false);
        h.agents.inner.lock().unwrap().retained_work = true;
        h.connect();
        let (reply, _) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        let deadline = std::time::Instant::now() + WAIT;
        while h.agents.inner.lock().unwrap().exact_stops.is_empty()
            && !h.brain.state().orphans.is_empty()
            && std::time::Instant::now() < deadline
        {
            tick(&mut h);
        }
        let stops = h.agents.inner.lock().unwrap().exact_stops.clone();
        assert_eq!(
            stops.iter().any(|(s, p)| s == "s1" && p == &id),
            ours,
            "id={id} stops={stops:?}"
        );
        let ended_session = h
            .agents
            .inner
            .lock()
            .unwrap()
            .ended
            .iter()
            .any(|s| s == "s1");
        assert!(!ended_session);
    }
}

#[test]
fn a_gap_process_an_unbound_interim_has_no_question_of_its_own() {
    let h = later_task_only();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":"unbound","status":"completed","interim":true}}),
        serde_json::json!({"dir":"in","kind":"claude.system.init","msg":{}})
    ]);
    let last = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    let mut h = restart_at(h, false);
    let deadline = std::time::Instant::now() + WAIT;
    loop {
        let r = serde_json::to_value(&h.brain.state().moved_reports["s1"]).unwrap();
        if r["after"] == last {
            assert_eq!(r["unbound_notification"], true, "{r}");
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{r}");
        tick(&mut h);
    }
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"unknown","status":"interim","weight":"silent"}}})]);
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            seq: last + 1,
            state: "started".into(),
            origin: None,
        },
    ));
    let line = question(&h, "two");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(line, "Unrelated failure."));
    assert!(
        sent.is_err(),
        "unbound task used a contiguous start: {sent:?}"
    );
    observed_bracket(&mut h, "s1", "ended", "Unrelated failure.");
    h.settle_posts();
    assert_eq!(posted(&h, "Unrelated failure."), 0);
}

#[test]
fn a_gap_process_late_permission_after_replacement_is_not_ours() {
    let mut h = queued_reuse();
    let id = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":id,"turnId":"new"}})
    ]);
    let deadline = std::time::Instant::now() + WAIT;
    while !h.brain.state().earlier_work.contains_key("s1") {
        assert!(std::time::Instant::now() < deadline, "no admission");
        tick(&mut h);
    }
    third_prompt(&h);
    h.agents.hold(false);
    h.settle_posts();
    assert!(!h.brain.state().moved_reports.contains_key("s1"));
    live_card(&mut h, "foreign-late");
    for _ in 0..3 {
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().responses.is_empty());
}

#[test]
fn a_gap_process_a_foreign_carry_cannot_borrow_the_foregrounds_permissions() {
    let mut h = admitted_prompt();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","status":"completed","carriedTo":{"turnId":"next","promptId":"p-other","promptIds":["p-other"]}}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"p-other","turnId":"next","carried":{"fromTurnId":"new","promptIds":["p-other"]}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"Unrelated foreign carry."}}))
    ]);
    live_memory(&mut h, "foreign");
    let deadline = std::time::Instant::now() + Duration::from_millis(800);
    while h.brain.state().turn.is_some()
        && h.agents.inner.lock().unwrap().responses.is_empty()
        && std::time::Instant::now() < deadline
    {
        tick(&mut h);
        if h.log()
            .iter()
            .any(|(_, s)| s.contains("Unrelated foreign carry."))
        {
            break;
        }
    }
    h.agents.hold(false);
    h.settle_posts();
    let responses = h.agents.inner.lock().unwrap().responses.clone();
    assert!(responses.is_empty(), "{responses:?}");
    let published_foreign_carry = h
        .log()
        .iter()
        .any(|(_, s)| s.contains("Unrelated foreign carry."));
    assert!(!published_foreign_carry);
}

#[test]
fn a_gap_process_reconnect_refuses_only_the_admitted_prompts_card() {
    let mut h = queued_reuse();
    let id = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let ask = serde_json::json!({"options":[{"kind":"reject_once","optionId":"decline"}]});
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"old","request":ask}}),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":id,"turnId":"new"}}),
        serde_json::json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"ours","request":ask}})
    ]);
    let deadline = std::time::Instant::now() + WAIT;
    while !h.brain.state().earlier_work.contains_key("s1") {
        assert!(std::time::Instant::now() < deadline, "no admission");
        tick(&mut h);
    }
    let mut h = reopen(h, false);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert("s1".into(), "waiting".into());
    h.connect();
    let (reply, _) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    while h.agents.inner.lock().unwrap().responses.is_empty() {
        assert!(
            std::time::Instant::now() < deadline,
            "own request not declined"
        );
        tick(&mut h);
    }
    assert_eq!(
        h.agents.inner.lock().unwrap().responses,
        vec![("s1".into(), "ours".into(), Some("decline".into()))]
    );
}

#[test]
fn a_gap_process_an_admitted_timeout_issues_an_exact_stop() {
    let mut h = queued_with_limit(Some(Duration::from_millis(750)));
    h.agents.inner.lock().unwrap().conditional_busy = true;
    let id = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":id,"turnId":"new"}})
    ]);
    let deadline = std::time::Instant::now() + WAIT;
    while h.brain.state().turn.is_some()
        && h.agents.inner.lock().unwrap().exact_stops.is_empty()
        && std::time::Instant::now() < deadline
    {
        tick(&mut h);
    }
    h.agents.hold(false);
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        inner.exact_stops.contains(&("s1".to_string(), id))
            || h.brain
                .state()
                .orphans
                .iter()
                .any(|o| o.session == "s1" && o.owner_stopped),
        "no stop or saved stop: {:?}",
        inner.exact_stops
    );
}

#[test]
fn a_gap_process_replay_of_a_foreign_carry_omits_its_transcript() {
    let h = admitted_prompt();
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_result","msg":{"turnId":"new","stopReason":"end_turn","status":"completed","carriedTo":{"turnId":"next","promptId":"queued","promptIds":["queued"]}}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"queued","turnId":"next","carried":{"fromTurnId":"new","promptIds":["queued"]}}}),
        update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"An unrelated continuation."}})),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"next","stopReason":"end_turn"}})
    ]);
    let mut h = restart_at(h, true);
    h.settle_posts();
    let published_continuation = h
        .log()
        .iter()
        .any(|(_, s)| s.contains("An unrelated continuation."));
    assert!(!published_continuation);
}

#[test]
fn a_gap_process_an_idle_kept_session_cannot_refuse_a_later_prompts_card() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s1"));
    third_prompt(&h);
    live_card(&mut h, "foreign-kept");
    for _ in 0..3 {
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().responses.is_empty());
}

#[test]
fn a_gap_process_a_first_moved_report_never_answers_a_later_sessions_card() {
    for restart in [false, true] {
        let mut h = start_build(false, true);
        assert!(h.brain.state().moved_reports.contains_key("s1"));
        third_prompt(&h);
        if restart {
            h = restart_at(h, false);
        }
        live_card(&mut h, "foreign-late");
        for _ in 0..3 {
            tick(&mut h);
        }
        assert!(
            h.agents.inner.lock().unwrap().responses.is_empty(),
            "restarted={restart}"
        );
    }
}

fn foreign_kept() -> Harness {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    assert_eq!(h.brain.state().kept_session.as_deref(), Some("s1"));
    third_prompt(&h);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert("s1".into(), "running".into());
    h
}

#[test]
fn a_gap_process_a_replaced_kept_session_never_answers_a_later_card() {
    let mut h = foreign_kept();
    h.say("user_local", "two");
    h.settle_posts();
    live_card(&mut h, "foreign-replaced");
    for _ in 0..3 {
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().responses.is_empty());
}

#[test]
fn a_gap_process_a_foreign_kept_bracket_cannot_open_the_reply_gate() {
    let mut h = foreign_kept();
    observed_bracket(&mut h, "s1", "started", "foreign");
    let one = question(&h, "one");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(one, "Foreign post."));
    assert!(sent.is_err(), "{sent:?}");
    observed_bracket(&mut h, "s1", "ended", "Different final.");
    h.settle_posts();
    assert_eq!(posted(&h, "Foreign post."), 0);
    assert_eq!(posted(&h, "Different final."), 0);
}

#[test]
fn a_gap_process_a_long_kept_journal_still_accepts_its_real_report() {
    let mut h = harness(default_script());
    h.connect();
    h.say("user_local", "one");
    h.settle_posts();
    h.agents.append_events(
        "s1",
        vec![serde_json::json!({"dir":"mux","kind":"notice","msg":{}}); 256],
    );
    observed_bracket(&mut h, "s1", "started", "legitimate");
    let one = question(&h, "one");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(one, "Build passed."));
    assert!(sent.is_ok(), "{sent:?}");
    observed_bracket(&mut h, "s1", "ended", "NO_REPLY");
    reported(&mut h, "Build passed.");
}

#[test]
fn a_gap_process_dequeue_cannot_borrow_a_new_callers_tools() {
    dequeue_with_report(false);
}
#[test]
fn a_gap_process_dequeue_after_a_report_cannot_borrow_a_new_callers_tools() {
    dequeue_with_report(true);
}
fn dequeue_with_report(report: bool) {
    let mut h = queued_with_limit(Some(Duration::from_millis(750)));
    h.agents.inner.lock().unwrap().conditional_busy = true;
    let mut other = process_from("background", "running");
    other["msg"]["process"]["toolCallId"] = serde_json::json!("third");
    other["msg"]["process"]["id"] = serde_json::json!("s1/b3");
    other["msg"]["process"]["taskId"] = serde_json::json!("b3");
    h.agents.append_events(
        "s1",
        vec![
            process_from("background", "running"),
            serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older"}}),
        ],
    );
    if report {
        h.agents.append_events("s1",vec![
            serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"late","trigger":"task_notification","cause":{"kind":"shell","origin":"build","status":"completed"}}}),
            update("agent_message_chunk",serde_json::json!({"content":{"type":"text","text":"First report 341."}})),
            serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"late","trigger":"task_notification","quiet":false,"reason":"result"}}),
        ]);
    }
    h.agents.append_events("s1",vec![
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"later","promptId":"unrelated"}}),
        other
    ]);
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while std::time::Instant::now() < deadline
        && h.agents.inner.lock().unwrap().removed_queued.is_empty()
    {
        tick(&mut h);
    }
    h.agents.hold(false);
    h.settle();
    if report {
        assert_eq!(posted(&h, "First report 341."), 1);
    }
    assert!(!h.agents.inner.lock().unwrap().removed_queued.is_empty());
    h.agents.append_events("s1",vec![serde_json::json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"third"}}})]);
    let seq = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq;
    h.brain.step(Input::from(
        optchat_chief::acpmux::AgentEvent::BackgroundTurn {
            session_id: "s1".into(),
            seq,
            state: "started".into(),
            origin: Some("third".into()),
        },
    ));
    let one = question(&h, "one");
    let caller = spawner(&h).for_turn_session("s1").unwrap();
    let sent = run(&mut h, move || caller.reply(one, "Wrong caller."));
    assert!(sent.is_err(), "{sent:?}");
    live_card(&mut h, "third-card");
    for _ in 0..5 {
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().responses.is_empty());
    observed_bracket(&mut h, "s1", "ended", "Wrong final.");
    h.settle_posts();
    assert_eq!(posted(&h, "Wrong final."), 0);
}

#[test]
fn a_gap_process_foreign_report_during_admission_is_never_ours() {
    foreign_report_at_admission(false);
}
#[test]
fn a_gap_process_foreign_report_during_admission_is_never_ours_after_restart() {
    foreign_report_at_admission(true);
}
fn foreign_report_at_admission(restart: bool) {
    foreign_report_gap(restart, true);
}

#[test]
fn a_gap_process_foreign_report_during_admission_when_the_cursor_missed_its_start() {
    foreign_report_gap(false, false);
}

fn foreign_report_gap(restart: bool, build: bool) {
    use serde_json::json;
    let mut other = process_from("background", "running");
    other["msg"]["process"]["toolCallId"] = json!("third");
    other["msg"]["process"]["id"] = json!("s1/b3");
    other["msg"]["process"]["taskId"] = json!("b3");
    let mut h = gap_tasks(
        restart,
        None,
        None,
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"later","promptId":"unrelated"}}),
            other,
            json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"later","stopReason":"end_turn"}}),
            if build {
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"third"}}})
            } else {
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"scheduled"}})
            },
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"Third party report 307."}}),
            ),
            json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","reason":"result","quiet":false}}),
        ],
        build,
    );
    h.settle_posts();
    assert_eq!(
        posted(&h, "Third party report 307."),
        0,
        "log={:?}",
        h.log().iter().rev().take(5).collect::<Vec<_>>()
    );
    if restart {
        // As in recovered_prefix, a continuation reads the recovered answer
        // and owns the only final delivery to the original question.
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.prompts.len(), 1);
        let carried = texts(&inner.prompts[0]).join("\n");
        assert_eq!(carried.matches("New answer 267.").count(), 1, "{carried}");
        assert!(!carried.contains("Third party report 307."), "{carried}");
        drop(inner);
        let owner = h.owner.lock().unwrap();
        let question = owner
            .messages
            .iter()
            .find(|m| {
                m.parts
                    .iter()
                    .any(|part| matches!(part,Part::Text{text,..} if text=="two"))
            })
            .unwrap();
        let replies: Vec<_> = owner
            .ops
            .iter()
            .filter_map(|(_, op)| match op {
                Op::MessageSend { answers, parts, .. } if answers.contains(&question.id) => {
                    Some(parts)
                }
                _ => None,
            })
            .collect();
        assert_eq!(replies.len(), 1);
        assert!(matches!(replies[0].as_slice(),[Part::Text{text,..}] if text=="answer 0"));
    } else {
        assert_eq!(posted(&h, "New answer 267."), 1);
    }
    if build {
        check_report_cause(&mut h, "one", "two", Some("build"));
    } else {
        check_report_cause(&mut h, "two", "one", Some("fresh"));
    }
}

#[test]
fn a_gap_process_dequeue_after_a_crash_respects_the_withdrawal_receipt() {
    dequeue_with_receipt(true);
}
#[test]
fn a_gap_process_dequeue_live_respects_the_withdrawal_receipt() {
    dequeue_with_receipt(false);
}
fn dequeue_with_receipt(crash: bool) {
    use serde_json::json;
    let mut h = queued_with_predecessor(None, false);
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let mut third = process_from("background", "running");
    third["msg"]["process"]["toolCallId"] = json!("third");
    h.agents.append_events("s1",vec![
        json!({"dir":"mux","kind":"queued","msg":{"promptId":key}}),
        json!({"dir":"mux","kind":"queue_removed","msg":{"promptId":key}}),
        json!({"dir":"mux","kind":"turn_started","msg":{"turnId":"later","promptId":"unrelated"}}),
        third,
        json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"later","stopReason":"end_turn"}}),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","trigger":"task_notification","cause":{"kind":"shell","status":"completed","origin":"third"}}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"After removal 341."}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","reason":"result","quiet":false}})
    ]);
    let mut h = if crash {
        let (reply, _) = std::sync::mpsc::channel();
        h.brain.step(Input::Stop { reply });
        h.agents.hold(false);
        restart_at(h, true)
    } else {
        h.agents.inner.lock().unwrap().answer = Some(
            json!({"stopReason":"cancelled","_meta":{"acpmux":{"promptId":key,"turnId":"withdrawn","withdrawn":true}}}),
        );
        h.agents.hold(false);
        h
    };
    h.settle_posts();
    assert_eq!(posted(&h, "After removal 341."), 0);
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
}

#[test]
fn a_partial_gap_page_keeps_pre_admission_text_exactly_once() {
    for extra in 0..=3 {
        lose_gap_page(extra, GapCut::Lost);
    }
}

enum GapCut {
    Lost,
    Live,
    Slice,
    Exit,
}

#[test]
fn a_partial_gap_page_survives_live_foreground_progress() {
    lose_gap_page(0, GapCut::Live);
}

#[test]
fn a_partial_gap_page_survives_a_yield_without_rereading() {
    lose_gap_page(0, GapCut::Slice);
}

#[test]
fn a_partial_gap_page_suppresses_repeated_terminal_receipts() {
    lose_gap_page(0, GapCut::Exit);
}

fn lose_gap_page(extra: u64, kind: GapCut) {
    use serde_json::json;
    let mut h = queued_reuse();
    let key = h.agents.inner.lock().unwrap().prompt_ids[1].clone();
    let chunk = |text: &str| {
        update(
            "agent_message_chunk",
            serde_json::json!({"content":{"type":"text","text":text}}),
        )
    };
    let mut prefix = vec![
        chunk("Closed earlier update."),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"older","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"user_message","msg":{"promptId":"unrelated","text":"Look at the other list."}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"unrelated","turnId":"earlier"}}),
    ];
    let exit = update(
        "tool_call_update",
        json!({"toolCallId":"job","status":"completed","rawOutput":{"exit_code":0},"_meta":{"terminal_output":{"terminal_id":"job","data":"signed receipt 832"}}}),
    );
    if matches!(kind, GapCut::Exit) {
        prefix.push(update(
            "tool_call",
            json!({"toolCallId":"job","title":"Bash","rawInput":{"command":"report"}}),
        ));
        prefix.push(exit.clone());
    } else {
        prefix.push(chunk("Apricot prefix "));
    }
    if matches!(kind, GapCut::Live) {
        h.agents.push_events("s1", prefix);
    } else {
        h.agents.append_events("s1", prefix);
    }
    let cut = h.agents.inner.lock().unwrap().events["s1"]
        .last()
        .unwrap()
        .seq
        + extra;
    if matches!(kind, GapCut::Live) {
        let deadline = std::time::Instant::now() + WAIT;
        while optchat_chief::state::folded(&h.chat, "s1") < cut {
            assert!(std::time::Instant::now() < deadline, "worker missed gap");
            tick(&mut h);
        }
    }
    h.agents.hold(false);
    let mut h = reopen(h, true);
    let mut tail = vec![];
    if matches!(kind, GapCut::Exit) {
        tail.push(exit);
        tail.push(chunk("Apricot prefix "));
    }
    tail.extend([
        chunk("fig suffix."),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"earlier","stopReason":"end_turn"}}),
        serde_json::json!({"dir":"mux","kind":"turn_started","msg":{"promptId":key,"turnId":"new"}}),
        chunk("New answer 508."),
        serde_json::json!({"dir":"mux","kind":"turn_end","msg":{"turnId":"new","stopReason":"end_turn"}})
    ]);
    h.agents.append_events("s1", tail);
    match kind {
        GapCut::Lost | GapCut::Exit => {
            h.agents.inner.lock().unwrap().fail_fold_after = Some(cut);
            h.connect();
            assert_eq!(optchat_chief::state::folded(&h.chat, "s1"), cut);
            assert_eq!(posted(&h, "Apricot prefix"), 0);
            h = restart_at(h, true);
        }
        GapCut::Slice => {
            h.agents.inner.lock().unwrap().yield_fold_after = Some(cut);
            h.connect();
            assert!(h.agents.inner.lock().unwrap().saved_fold.is_some());
            let deadline = std::time::Instant::now() + Duration::from_secs(6);
            while h.agents.inner.lock().unwrap().saved_fold.is_some() || !h.brain.is_idle() {
                assert!(
                    std::time::Instant::now() < deadline,
                    "the same RPC did not resume"
                );
                tick(&mut h);
            }
            assert!(h.agents.inner.lock().unwrap().saved_fold.is_none());
        }
        GapCut::Live => {
            h.connect();
            h.settle();
        }
    }
    let log = h.log();
    if matches!(kind, GapCut::Exit) {
        assert_eq!(
            log.iter()
                .filter(|(k, t)| k == "echo" && t.contains("signed receipt 832"))
                .count(),
            1,
            "{:?}",
            log.iter().rev().take(9).collect::<Vec<_>>()
        );
    }
    for expected in ["Closed earlier update.", "Apricot prefix fig suffix."] {
        let count = log
            .iter()
            .filter(|(k, t)| k == "note" && t.contains("[between turns]") && t.contains(expected))
            .count();
        assert_eq!(
            count,
            1,
            "{expected}: {:?}",
            log.iter().rev().take(10).collect::<Vec<_>>()
        );
    }
    // As with the intact replay, the continuation reads the admitted
    // answer once and owns the only delivery to the question.
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 1);
    let view = texts(&inner.prompts[0]).join("\n");
    assert_eq!(view.matches("New answer 508.").count(), 1, "{view}");
    drop(inner);
    let owner = h.owner.lock().unwrap();
    let question = owner
        .messages
        .iter()
        .find(|m| {
            m.parts
                .iter()
                .any(|p| matches!(p, Part::Text{text,..} if text=="two"))
        })
        .unwrap();
    let mut replies = owner.ops.iter().filter_map(|(_, op)| match op {
        Op::MessageSend { answers, parts, .. } if answers.contains(&question.id) => Some(parts),
        _ => None,
    });
    assert!(
        matches!(replies.next().map(|parts|parts.as_slice()),Some([Part::Text{text,..}]) if text=="answer 0")
    );
    assert!(replies.next().is_none());
    drop(owner);
    assert_eq!(posted(&h, "Apricot prefix"), 0);
    assert_eq!(posted(&h, "fig suffix"), 0);
}

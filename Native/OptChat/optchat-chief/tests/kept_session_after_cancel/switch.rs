//! A Claude Bash process may outlive its prompt without any
//! background_turn until Claude reads its completion.
use super::*;
use optchat_chief::brain::{EngineRequest, ReactionFields};
use optchat_chief::state::{PendingTurn, StateFile};

fn process(state: &str) -> Value {
    serde_json::json!({"dir":"mux","kind":"process_update",
        "msg":{"process":{"origin":"background","harness":"claude",
        "toolCallId":"build","id":"s1/b1","taskId":"b1","state":state}}})
}

fn start_build(keep: bool, announced: bool) -> Harness {
    let script: Script = Box::new(move |turn, blocks| {
        let mut events = default_script()(turn, blocks);
        if turn == 0 && announced {
            events.insert(events.len() - 1, process("running"));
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
    let mut h = Harness::configured(dir, default_script(), owner, s, Arc::new(|_: &str| {}));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.system_prompts = true;
        inner.events = events;
        inner.specs = specs;
        inner.conditional_busy = true;
    }

    h.connect();
    h.settle();
    h
}

fn finish(h: &mut Harness) {
    // Claude journals the notification and process exit before it starts
    // the report. Reconnect inside this gap, when the daemon is idle.
    h.agents.append_events(
        "s1",
        vec![
            serde_json::json!({"dir":"in","kind":"claude.system.task_notification","msg":{
            "tool_use_id":"build","task_id":"b1","status":"completed"}}),
            process("exited"),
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
    assert!(
        !before_stop
            .iter()
            .any(|c| c == "end s1" || c == "prompt s2")
    );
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
    assert!(
        !h.side_sends("conv_other")
            .iter()
            .any(|(_, text)| text.contains("Build 865"))
    );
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

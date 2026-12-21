//! A person's message sent while the Chief's turn runs (user 2026-10-21:
//! "we need to immediately interrupt and steer", "no fake messages"). It is
//! steered into the running turn at once; when the turn cannot take it now,
//! or has not read it by the steer deadline, the turn is interrupted and the
//! next one starts with it, but a running tool call is never killed for it
//! (issue 74440): an unread steer waits for the call's end, where Claude
//! Code reads it, and a refused one stops the turn once the call ended. The
//! host never posts a message of its own about it (the old front desk
//! receipt "Got it. The Chief is busy with a turn ... reads your message
//! next.").

mod common;
use common::*;

#[path = "mid_turn_message/relay.rs"]
mod relay;

use std::time::Duration;

use optchat_chief::voice;

/// Turn 0 sits in a long tool call (no result, no turn end yet), as Claude
/// Code does in a long `sleep` or build; later turns run the default.
fn long_tool_script() -> Script {
    let rest = default_script();
    Box::new(move |turn, blocks| {
        if turn > 0 {
            return rest(turn, blocks);
        }
        vec![
            serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "tool_call",
                serde_json::json!({"toolCallId": "t0", "title": "Bash", "rawInput": {"command": "sleep 600"}, "_meta": {"claude": {"tool": "Bash"}}}),
            ),
        ]
    })
}

/// A turn is running for `text`, held at the fake agent, and the brain knows
/// its session. The turn thread reports the session (`Input::TurnProgress`)
/// on the brain's channel, which can still be unread when the prompt reaches
/// the fake agent; a message said before the brain steps it waits in the
/// queue (`try_steer` needs the session) until something steps the brain,
/// and `wait_steers` alone never does: it timed out after 30 s.
fn running(h: &mut Harness, text: &str) {
    h.agents.hold(true);
    h.connect();
    h.say("user_local", text);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_ref())
        .is_none()
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the turn's session never reached the brain"
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        }
    }
}

/// Fires every timer that is due within `within`.
fn pass(h: &mut Harness, within: Duration) {
    let until = std::time::Instant::now() + within;
    while let Some(at) = h.brain.next_timer().filter(|at| *at <= until) {
        std::thread::sleep(at.saturating_duration_since(std::time::Instant::now()));
        h.brain.on_timer();
    }
    std::thread::sleep(until.saturating_duration_since(std::time::Instant::now()));
}

/// Everything the host posted that is not the Chief's own words.
fn host_posts(h: &Harness) -> Vec<(String, String)> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .filter(|(key, text)| voice::of(key).is_some() || text.contains("busy with a turn"))
        .collect()
}

/// The text of every block of prompt `n`.
fn prompt_text(h: &Harness, n: usize) -> String {
    serde_json::to_string(&h.agents.inner.lock().unwrap().prompts[n]).unwrap()
}

/// Steps one input if one comes soon, and fires due timers.
fn tick(h: &mut Harness) {
    if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
        h.brain.step(input);
    }
    if h.brain
        .next_timer()
        .is_some_and(|at| at <= std::time::Instant::now())
    {
        h.brain.on_timer();
    }
}

/// Steps the brain until the fake agent saw `n` cancels.
fn until_cancels(h: &mut Harness, n: usize) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().cancels.len() < n {
        assert!(std::time::Instant::now() < deadline, "no cancel {n}");
        tick(h);
    }
}

/// Steps the brain until the fake agent saw `n` prompts.
fn until_prompts(h: &mut Harness, n: usize) {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().prompts.len() < n {
        assert!(std::time::Instant::now() < deadline, "no prompt {n}");
        tick(h);
    }
}

#[test]
fn mid_turn_a_message_that_waits_on_a_running_turn_posts_nothing_from_the_host() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().steering = true;
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "fix the sidebar");
    h.say("user_local", "hello?");
    h.say("user_local", "are you there?");
    pass(&mut h, Duration::from_millis(200));
    assert!(host_posts(&h).is_empty(), "{:?}", host_posts(&h));
}

#[test]
fn mid_turn_a_steer_the_turn_reads_in_time_keeps_the_turn() {
    let mut h = Harness::new(default_script());
    h.agents.inner.lock().unwrap().steering = true;
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "fix the sidebar");
    h.say("user_local", "and the composer");
    h.agents.wait_steers(1);
    pass(&mut h, Duration::from_millis(200));
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    assert!(host_posts(&h).is_empty(), "{:?}", host_posts(&h));
}

/// Turn 0's long tool call (`t0`) ends: its result, then (`end`) its reply
/// and turn end.
fn end_long_tool(h: &Harness, end: bool) {
    let mut events = vec![update(
        "tool_call_update",
        serde_json::json!({"toolCallId": "t0", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "done"}}]}),
    )];
    if end {
        events.push(update(
            "agent_message_chunk",
            serde_json::json!({"content": {"type": "text", "text": "The build is done."}}),
        ));
        events.push(serde_json::json!({"dir": "mux", "kind": "turn_end", "msg": {}}));
    }
    h.agents.push_events("s1", events);
}

#[test]
fn mid_turn_a_steer_left_unread_while_a_tool_runs_waits_for_the_tool_and_never_kills_it() {
    let mut h = Harness::new(long_tool_script());
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        // Claude Code is in a long tool call: it reads the steer only when
        // the call (here: the turn) ends, and the call cannot move to the
        // background.
        inner.steer_at_end = true;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "run the long build");
    h.say("user_local", "and then the composer");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().backgrounded.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no background move");
        tick(&mut h);
    }
    // Many deadlines pass while the call runs: nothing cuts it.
    for _ in 0..15 {
        tick(&mut h);
    }
    {
        let inner = h.agents.inner.lock().unwrap();
        assert!(
            inner.cancels.is_empty(),
            "the running tool call was cut: {:?}",
            inner.cancels
        );
        assert!(inner.withdrawn.is_empty(), "the steer was taken back");
    }
    // The call ends; Claude Code reads the message and the turn goes on.
    end_long_tool(&h, true);
    h.agents.hold(false);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !h
        .log()
        .iter()
        .any(|(k, t)| k == "user" && t.contains("and then the composer"))
    {
        assert!(
            std::time::Instant::now() < deadline,
            "the message was never read"
        );
        tick(&mut h);
    }
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(inner.cancels.is_empty(), "{:?}", inner.cancels);
    assert!(
        h.log().iter().any(|(k, t)| k == "echo" && t == "done"),
        "the tool call's result is logged: {:?}",
        h.log()
    );
    drop(inner);
    assert!(host_posts(&h).is_empty(), "{:?}", host_posts(&h));
}

#[test]
fn mid_turn_a_steer_left_unread_in_a_long_think_interrupts_and_the_next_turn_takes_it() {
    long_think_withdrawal(false);
}

#[test]
fn a_confirmed_claude_withdrawal_clears_the_saved_delivery_marker_before_cancel() {
    long_think_withdrawal(true);
}

fn long_think_withdrawal(withdraws: bool) {
    // A turn that thinks with no tool call running: the unread message
    // stops it at once.
    let mut h = Harness::new(Box::new({
        let rest = default_script();
        move |turn, blocks| {
            if turn > 0 {
                return rest(turn, blocks);
            }
            vec![serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}})]
        }
    }));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = true;
        inner.withdraws = withdraws;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "fix the sidebar");
    h.say("user_local", "stop, do the composer first");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while h.agents.inner.lock().unwrap().steers.is_empty() {
        assert!(std::time::Instant::now() < deadline, "no steer");
        tick(&mut h);
    }
    if withdraws {
        let saved = || {
            optchat_chief::state::StateFile::new(&h.dir.path().join("host.json"))
                .attach(h.chat.clone())
                .load()
                .turn
                .unwrap()
                .pending_steer
        };
        assert!(!saved().is_empty());
    }
    until_cancels(&mut h, 1);
    if withdraws {
        let saved = optchat_chief::state::StateFile::new(&h.dir.path().join("host.json"))
            .attach(h.chat.clone())
            .load();
        assert!(saved.turn.unwrap().pending_steer.is_empty());
    }
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    assert!(
        prompt_text(&h, 1).contains("stop, do the composer first"),
        "{}",
        prompt_text(&h, 1)
    );
    h.settle_posts();
    assert!(host_posts(&h).is_empty(), "{:?}", host_posts(&h));
}

#[test]
fn mid_turn_a_turn_that_cannot_be_steered_stops_once_its_running_tool_ends() {
    let mut h = Harness::new(long_tool_script());
    // acpmux refuses the steer (steer.unavailable).
    h.agents.inner.lock().unwrap().steering = false;
    running(&mut h, "fix the sidebar");
    h.say("user_local", "wait, wrong repo");
    for _ in 0..15 {
        tick(&mut h);
    }
    assert!(
        h.agents.inner.lock().unwrap().cancels.is_empty(),
        "the running tool call was cut"
    );
    end_long_tool(&h, false);
    until_cancels(&mut h, 1);
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    assert!(
        prompt_text(&h, 1).contains("wait, wrong repo"),
        "{}",
        prompt_text(&h, 1)
    );
    assert!(
        h.log().iter().any(|(k, t)| k == "echo" && t == "done"),
        "the tool call ran to its end: {:?}",
        h.log()
    );
    h.settle_posts();
    assert!(host_posts(&h).is_empty(), "{:?}", host_posts(&h));
}

#[test]
fn refused_steer_carries_the_finished_terminal_output_to_the_next_prompt_once() {
    let mut h = Harness::new(long_tool_script());
    h.agents.inner.lock().unwrap().steering = false;
    running(&mut h, "collect the receipt once");
    h.say("user_local", "report the result without rerunning it");
    for _ in 0..15 {
        tick(&mut h);
    }
    assert!(h.agents.inner.lock().unwrap().cancels.is_empty());
    h.agents.push_events(
        "s1",
        vec![
            update(
                "tool_call_update",
                serde_json::json!({"toolCallId":"t0","status":"in_progress",
                    "_meta":{"terminal_output":{"terminal_id":"t0","data":"PINE-7628"}}}),
            ),
            update(
                "tool_call_update",
                serde_json::json!({"toolCallId":"t0","status":"completed",
                    "rawOutput":{"exit_code":0},"_meta":{"terminal_exit":{"terminal_id":"t0","exit_code":0}}}),
            ),
        ],
    );
    until_cancels(&mut h, 1);
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    let prompt = prompt_text(&h, 1);
    assert!(prompt.contains("report the result without rerunning it"));
    assert_eq!(prompt.matches("PINE-7628").count(), 1, "{prompt}");
    assert_eq!(
        h.log()
            .iter()
            .filter(|(k, t)| k == "echo" && t == "PINE-7628")
            .count(),
        1
    );
    h.settle_posts();
}

fn family_harness(name: &str, family: &str) -> Harness {
    use optchat_chief::acpmux::Family;
    use std::sync::{Arc, Mutex};
    let dir = tempfile::tempdir().unwrap();
    let mut config = settings(dir.path());
    config.harness = name.into();
    config
        .families
        .insert(config.harness.clone(), Family::from_name(family));
    config.other_preset = Some("optchat-chief-other-1a2b3c4d".into());
    config.codex_preset = Some("optchat-chief-codex-1a2b3c4d".into());
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    // Hold the first turn open until its prompt is answered. A pre-recorded
    // turn_end would win the race with a cancel before the fake even read it.
    let base = default_script();
    let script: Script = Box::new(move |turn, blocks| {
        let mut events = base(turn, blocks);
        if turn == 0 {
            events.pop();
        }
        events
    });
    let h = Harness::configured(
        dir,
        script,
        owner,
        config,
        Arc::new(|line| eprintln!("{line}")),
    );
    let mut inner = h.agents.inner.lock().unwrap();
    inner.system_prompts = true;
    let kind = if family == "claude" {
        "claude-stdio"
    } else {
        "acp"
    };
    inner.catalog = Some(serde_json::json!({
        "defaultHarness": name, "harnesses": {
            (name): {"kind": kind, "family": family, "argv": [format!("/usr/bin/{name}")]}
        }
    }));
    drop(inner);
    h
}

fn codex_harness() -> Harness {
    family_harness("codex-acp", "codex")
}

#[test]
fn codex_a_written_steer_is_not_delivered_until_acknowledged() {
    let mut h = codex_harness();
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = true;
    }
    running(&mut h, "original");
    h.say("user_local", "pending correction");
    h.agents.wait_steers(1);
    let received = h
        .log()
        .iter()
        .any(|(_, line)| line.contains("pending correction"));
    assert!(
        !received,
        "a transport write is not a steering acknowledgement"
    );
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(
        h.log()
            .iter()
            .filter(|(k, t)| k == "user" && t.contains("pending correction"))
            .count(),
        1
    );
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn codex_a_refused_steer_and_a_second_correction_keep_their_order() {
    let mut h = codex_harness();
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_refused = true;
    }
    running(&mut h, "original");
    h.say("user_local", "correction one");
    h.say("user_local", "correction two");
    until_cancels(&mut h, 1);
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.steers.len(), 1);
    assert_eq!(inner.prompts.len(), 2);
    let text = serde_json::to_string(&inner.prompts[1]).unwrap();
    assert!(text.find("correction one").unwrap() < text.find("correction two").unwrap());
    drop(inner);
    for line in ["correction one", "correction two"] {
        assert_eq!(
            h.log()
                .iter()
                .filter(|(k, t)| k == "user" && t.contains(line))
                .count(),
            1
        );
    }
    assert!(host_posts(&h).is_empty());
}

#[test]
fn codex_explicit_stop_owns_an_unacknowledged_steer() {
    let mut h = codex_harness();
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = true;
        inner.steer_refused = true;
    }
    running(&mut h, "original");
    h.say("user_local", "please check this");
    h.agents.wait_steers(1);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn family_followups_use_the_running_turn_only_when_the_adapter_accepts_them() {
    for (name, can_steer) in [
        ("antigravity", true),
        ("opencode", true),
        ("gemini", false),
        ("pi", false),
    ] {
        let mut h = family_harness(name, name);
        h.agents.inner.lock().unwrap().steering = can_steer;
        running(&mut h, "original");
        h.say("user_local", "include the correction");
        if can_steer {
            h.agents.wait_steers(1);
        } else {
            until_cancels(&mut h, 1);
        }
        h.agents.hold(false);
        h.settle_posts();
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.prompts.len(), if can_steer { 1 } else { 2 }, "{name}");
        assert_eq!(inner.cancels.is_empty(), can_steer, "{name}");
        drop(inner);
        assert_eq!(
            h.log()
                .iter()
                .filter(|(k, t)| k == "user" && t.contains("include the correction"))
                .count(),
            1,
            "{name}"
        );
        assert!(host_posts(&h).is_empty(), "{name}");
    }
}

fn codex_waiting_for_receipt(refused: bool) -> (Harness, cmux_conversation::Message) {
    pending_receipt("codex-acp", "codex", refused)
}

fn pending_receipt(
    name: &str,
    family: &str,
    refused: bool,
) -> (Harness, cmux_conversation::Message) {
    let mut h = family_harness(name, family);
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = true;
        inner.steer_refused = refused;
    }
    running(&mut h, "original");
    let correction = h.say("user_local", "old correction");
    h.agents.wait_steers(1);
    (h, correction)
}

#[test]
fn end_only_receipts_do_not_delay_the_next_correction() {
    for name in ["antigravity", "opencode", "pi"] {
        let (mut h, first) = pending_receipt(name, name, false);
        let second = h.say("user_local", "second correction");
        let count = h.agents.inner.lock().unwrap().steers.len();
        assert_eq!(
            count, 2,
            "{name}: second correction must reach the running tool boundary"
        );
        let pending = &h.brain.state().turn.as_ref().unwrap().pending_steer;
        assert_eq!(
            pending,
            &[
                (first.seq, first.id.clone()),
                (second.seq, second.id.clone())
            ]
        );
        assert!(!h.log().iter().any(|(_, t)| t.contains("correction")));
        h.agents.hold(false);
        // Both delivery receipts come at turn end. The last waiter can wake first.
        let mut receipts = vec![];
        while receipts.len() < 2 {
            match h.rx.recv_timeout(WAIT).unwrap() {
                optchat_chief::brain::Input::Steered { id, result } => receipts.push((id, result)),
                other => h.brain.step(other),
            }
        }
        receipts.sort_by_key(|(id, _)| std::cmp::Reverse(*id));
        for (id, result) in receipts {
            h.brain
                .step(optchat_chief::brain::Input::Steered { id, result });
        }
        h.settle_posts();
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
        let log: Vec<_> = h
            .log()
            .into_iter()
            .filter(|(k, t)| k == "user" && t.contains("correction"))
            .map(|(_, t)| t)
            .collect();
        assert_eq!(log.len(), 2, "{name}: {log:?}");
        assert!(log[0].contains("old correction") && log[1].contains("second correction"));
        assert!(h.brain.awaiting_replies().is_empty());
    }
}

#[test]
fn refused_end_only_corrections_are_requeued_in_input_order() {
    let (mut h, _) = pending_receipt("opencode", "opencode", true);
    h.say("user_local", "second correction");
    let count = h.agents.inner.lock().unwrap().steers.len();
    assert_eq!(count, 2);
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    let next = serde_json::to_string(&inner.prompts[1]).unwrap();
    assert!(next.find("old correction").unwrap() < next.find("second correction").unwrap());
}

#[test]
fn codex_pending_stop_covers_already_queued_followups_only() {
    let (mut h, _) = codex_waiting_for_receipt(true);
    let second = h.say("user_local", "second correction");
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.owner.lock().unwrap().sends().is_empty());
    assert!(h.brain.state().awaiting.is_empty());
    let stopped = h.brain.state().stopped_reply.as_ref().unwrap();
    assert!(stopped.messages.iter().any(|m| m.id == second.id));
    assert_eq!(
        h.log()
            .iter()
            .filter(|(_, t)| t.contains("second correction"))
            .count(),
        1
    );
    h.say("user_local", "after Stop");
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    let next = serde_json::to_string(&inner.prompts[1]).unwrap();
    assert!(next.contains("after Stop"));
}

fn update_correction(h: &mut Harness, mut correction: cmux_conversation::Message, deleted: bool) {
    if deleted {
        correction.retracted_at = Some("2026-12-17T00:00:00.000Z".into());
        correction.parts.clear();
    } else {
        correction.edited_at = Some("2026-12-17T00:00:00.000Z".into());
        correction.parts = message(correction.seq, "user_local", "new correction").parts;
    }
    *h.owner
        .lock()
        .unwrap()
        .messages
        .iter_mut()
        .find(|m| m.id == correction.id)
        .unwrap() = correction.clone();
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::MessageUpdated {
                message: correction,
            },
        },
    ));
}

#[test]
fn codex_pending_deleted_input_is_neither_replayed_nor_retained() {
    for refused in [true, false] {
        let (mut h, correction) = codex_waiting_for_receipt(refused);
        update_correction(&mut h, correction, true);
        let pending = h.brain.state().turn.as_ref().unwrap();
        assert_eq!(pending.conversation.as_deref(), Some(CONV));
        assert!(pending.pending_steer.is_empty());
        assert!(
            optchat_chief::state::StateFile::new(&h.dir.path().join("host.json"))
                .attach(h.chat.clone())
                .load()
                .turn
                .unwrap()
                .pending_steer
                .is_empty()
        );
        h.agents.hold(false);
        h.settle_posts();
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
        assert!(!h.log().iter().any(|(_, t)| t.contains("old correction")));
    }
}

#[test]
fn codex_pending_refusal_replays_the_latest_edit_once() {
    let (mut h, correction) = codex_waiting_for_receipt(true);
    update_correction(&mut h, correction, false);
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    let text = serde_json::to_string(&inner.prompts[1]).unwrap();
    assert!(text.contains("new correction") && !text.contains("old correction"));
    drop(inner);
    assert_eq!(
        h.log()
            .iter()
            .filter(|(_, t)| t.contains("new correction"))
            .count(),
        1
    );
}

#[test]
fn codex_pending_input_holds_the_cursor_across_a_nonwaking_post() {
    let (mut h, correction) = codex_waiting_for_receipt(false);
    h.say(
        optchat_chief::chief_profile::DEFAULT_CHIEF,
        "a reply to the first question",
    );
    let cursor = h.brain.state().logged_seq;
    h.agents.hold(false);
    h.settle_posts();
    assert!(
        cursor < correction.seq,
        "{cursor} passed the pending correction"
    );
    assert!(h.brain.state().logged_seq >= correction.seq);
}

#[test]
fn pending_owner_stop_ignores_delayed_refusals_on_every_family() {
    for (harness, family) in [
        ("claude", "claude"),
        ("antigravity", "antigravity"),
        ("opencode", "opencode"),
        ("gemini", "gemini"),
        ("pi", "pi"),
        ("codex", "codex"),
    ] {
        let mut h = family_harness(harness, family);
        {
            let mut inner = h.agents.inner.lock().unwrap();
            inner.steering = true;
            inner.steer_at_end = true;
            inner.steer_refused = true;
        }
        running(&mut h, "original");
        h.say("user_local", "waiting correction");
        h.agents.wait_steers(1);
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain.step(optchat_chief::brain::Input::Stop { reply });
        assert_eq!(answer.try_recv().unwrap()["stopped"], true, "{family}");
        h.agents.hold(false);
        // Deliver the actual refusal after the worker has ended.
        let mut refusal = None;
        let mut ended = false;
        while refusal.is_none() || !ended {
            match h.rx.recv_timeout(WAIT).unwrap() {
                event @ optchat_chief::brain::Input::Steered { .. } => refusal = Some(event),
                event @ optchat_chief::brain::Input::TurnEnded { .. } => {
                    ended = true;
                    h.brain.step(event);
                }
                other => h.brain.step(other),
            }
        }
        h.brain.step(refusal.unwrap());
        h.settle_posts();
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1, "{family}");
        assert!(h.owner.lock().unwrap().sends().is_empty(), "{family}");
        assert_eq!(
            h.log()
                .iter()
                .filter(|(_, t)| t.contains("waiting correction"))
                .count(),
            1,
            "{family}"
        );
    }
}

/// Drive the exact order that loses answer IDs: the original turn returns
/// before the receipt for the correction it already consumed.
#[test]
fn codex_receipt_after_completion_still_answers_the_correction() {
    receipt_after_turn("codex-acp", "codex", false);
}

#[test]
fn delayed_claude_receipt_answers_the_correction() {
    receipt_after_turn("claude", "claude", false);
}

#[test]
fn delayed_refusal_does_not_credit_the_old_answer() {
    for family in ["pi", "gemini", "opencode", "antigravity"] {
        receipt_after_turn(family, family, true);
    }
}

fn receipt_after_turn(name: &str, family: &str, refused: bool) {
    use optchat_chief::brain::Input;
    let (mut h, correction) = pending_receipt(name, family, refused);
    h.agents.hold(false);
    let mut receipt = None;
    let mut ended = false;
    while receipt.is_none() || !ended {
        match h.rx.recv_timeout(WAIT).unwrap() {
            input @ Input::Steered { .. } => receipt = Some(input),
            input @ Input::TurnEnded { .. } => {
                h.brain.step(input);
                ended = true;
            }
            other => h.brain.step(other),
        }
    }
    if refused {
        assert!(
            !h.brain
                .state()
                .turn
                .as_ref()
                .is_some_and(|t| t.answers.contains(&correction.id)),
            "{family}"
        );
        assert!(!h.owner.lock().unwrap().ops.iter().any(|(_,op)|matches!(op,cmux_conversation::Op::MessageSend { answers, .. } if answers.contains(&correction.id))),"{family}");
    }
    h.brain.step(receipt.unwrap());
    h.settle_posts();
    assert!(h.brain.awaiting_replies().is_empty());
    assert!(h.owner.lock().unwrap().ops.iter().any(|(_, op)| {
        matches!(op, cmux_conversation::Op::MessageSend { answers, .. } if answers.contains(&correction.id))
    }));
    assert_eq!(
        h.agents.inner.lock().unwrap().prompts.len(),
        if refused { 2 } else { 1 },
        "{family}"
    );
    let credits=h.owner.lock().unwrap().ops.iter().filter(|(_,op)|matches!(op,cmux_conversation::Op::MessageSend { answers, .. } if answers.contains(&correction.id))).count();
    assert_eq!(credits, 1, "{family}");
}

#[test]
fn codex_receipt_timeout_does_not_repeat_a_possibly_executed_instruction() {
    let (mut h, _) = codex_waiting_for_receipt(false);
    h.brain.step(optchat_chief::brain::Input::Steered {
        id: 1,
        result: Err("steer: steer.receipt_unknown: codex-acp did not acknowledge steering".into()),
    });
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    assert!(h.brain.awaiting_replies().is_empty());
    let owner = h.owner.lock().unwrap();
    assert!(owner.sends().iter().any(|(_, t)| t.contains("confirm")));
}

#[test]
fn pending_stop_is_durable_before_the_cancelled_turn_finishes() {
    use optchat_chief::{
        brain::{Brain, Input},
        state::StateFile,
    };
    let (mut h, _) = codex_waiting_for_receipt(false);
    // Simulate losing the first host before its cancel is answered.
    // Otherwise that host and the restored one can both end the same
    // session while this test is measuring the restored host alone.
    h.agents.inner.lock().unwrap().ignore_cancels = usize::MAX;
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.agents.wait_cancels(1);
    let (tx, _rx) = std::sync::mpsc::channel();
    // The old turn worker can finish its own end_session at any
    // point. Give the restarted host a new connection with the same
    // session and history. Only its calls prove Stop survived restart.
    let reconnected = FakeAgents::new(default_script());
    {
        let original = h.agents.inner.lock().unwrap();
        let mut peer = reconnected.inner.lock().unwrap();
        peer.specs.clone_from(&original.specs);
        peer.events.clone_from(&original.events);
    }
    let mut restored = Brain::new(
        h.chat.clone(),
        reconnected.clone(),
        settings(h.dir.path()),
        StateFile::new(&h.dir.path().join("host.json")),
        tx,
        std::sync::Arc::new(|_| {}),
    );
    let session = h
        .brain
        .state()
        .turn
        .as_ref()
        .unwrap()
        .session_id
        .clone()
        .unwrap();
    let orphans = &restored.state().orphans;
    assert!(orphans.iter().any(|o| o.session == session));
    {
        let mut inner = reconnected.inner.lock().unwrap();
        inner.ignore_cancels = usize::MAX;
        inner
            .session_status
            .insert(session.clone(), "running".into());
        assert!(inner.ended.is_empty(), "cancel has not completed");
    }
    restored.step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
        Vec::new(),
    )));
    // The host is ignoring cancels. Re-deliver the durable stop, but
    // never purge a running journal before its last events can arrive.
    {
        let mut a = reconnected.inner.lock().unwrap();
        assert_eq!(a.cancels, std::slice::from_ref(&session));
        assert!(a.ended.is_empty());
        let orphans = &restored.state().orphans;
        let stopped = orphans
            .iter()
            .any(|o| o.session == session && o.owner_stopped);
        assert!(stopped, "the reconnect lost Stop for {session}");
        a.session_status.insert(session.clone(), "idle".into());
    }
    restored.step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
        Vec::new(),
    )));
    h.agents.hold(false);
    let peer = reconnected.inner.lock().unwrap();
    // Each reconnect re-delivers the durable Stop before reading status.
    // Only the second reconnect can confirm idle and close the journal.
    assert_eq!(peer.cancels, [session.clone(), session.clone()]);
    assert!(
        peer.prompts.is_empty(),
        "a stopped request must never replay"
    );
    assert_eq!(
        peer.ended,
        [session],
        "a confirmed Stop must survive a reconnect"
    );
    assert!(restored.state().orphans.is_empty());
    assert!(restored.state().resumes.is_empty());
    assert!(restored.awaiting_replies().is_empty());
    assert_eq!(
        restored
            .state()
            .stopped_reply
            .as_ref()
            .unwrap()
            .messages
            .len(),
        2
    );
}

#[test]
fn stop_and_restart_preserve_an_earlier_restricted_message_once() {
    use cmux_conversation::Change;
    use optchat_chief::{
        brain::{Brain, Input},
        daemon::DaemonEvent,
        state::StateFile,
    };
    let (mut h, _) = codex_waiting_for_receipt(false);
    let agent =
        cmux_conversation::agent_sender::AgentSender::new("lane-a", Some("question"), Some("t1"))
            .unwrap();
    let restricted = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", &agent.labelled("a separate question"));
        m.client_msg_id = agent.client_msg_id("n1");
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: restricted.clone(),
        },
    }));
    let later = h.say("user_local", "discard this correction");
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    assert!(h.brain.state().logged_seq < restricted.seq);
    let (tx, rx) = std::sync::mpsc::channel();
    let mut config = settings(h.dir.path());
    config.harness = "codex-acp".into();
    config.codex_preset = Some("optchat-chief-codex-1a2b3c4d".into());
    config
        .families
        .insert(config.harness.clone(), optchat_chief::acpmux::Family::Codex);
    h.brain = Brain::new(
        h.chat.clone(),
        h.agents.clone(),
        config,
        StateFile::new(&h.dir.path().join("host.json")),
        tx.clone(),
        std::sync::Arc::new(|line| eprintln!("{line}")),
    );
    h.tx = tx;
    h.rx = rx;
    h.agents.hold(false);
    assert!(
        h.brain.state().logged_seq < restricted.seq,
        "restart jumped over a queued message"
    );
    h.connect();
    h.settle_posts();
    assert!(h.brain.state().logged_seq >= later.seq);
    assert!(h.brain.state().logged_ahead.is_empty());
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    assert_eq!(inner.specs.last().unwrap().policy, "ask");
    assert_eq!(h.brain.state().last_answers, [restricted.id]);
}

#[test]
fn pending_success_on_stale_text_forwards_the_latest_edit() {
    let (mut h, correction) = codex_waiting_for_receipt(false);
    update_correction(&mut h, correction, false);
    h.brain.step(optchat_chief::brain::Input::Steered {
        id: 1,
        result: Ok(()),
    });
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    let writes = serde_json::to_string(&inner.steers).unwrap();
    assert!(writes.contains("new correction"), "{writes}");
    assert_eq!(writes.matches("new correction").count(), 1);
}

#[test]
fn pending_timeout_unblocks_the_next_queued_correction() {
    let (mut h, _) = codex_waiting_for_receipt(false);
    h.say("user_local", "later correction");
    h.brain.step(optchat_chief::brain::Input::Steered {
        id: 1,
        result: Err("steer.receipt_unknown".into()),
    });
    let count = h.agents.inner.lock().unwrap().steers.len();
    h.agents.hold(false);
    assert_eq!(count, 2);
}

#[test]
fn restart_preserves_unconfirmed_delivery_without_answering_later_messages() {
    use optchat_chief::{brain::Brain, state::StateFile};
    let (mut h, correction) = codex_waiting_for_receipt(false);
    let next = h.say("user_local", "a later request");
    let (tx, _rx) = std::sync::mpsc::channel();
    let restored = Brain::new(
        h.chat.clone(),
        h.agents.clone(),
        settings(h.dir.path()),
        StateFile::new(&h.dir.path().join("host.json")),
        tx,
        std::sync::Arc::new(|_| {}),
    );
    h.agents.hold(false);
    assert_eq!(restored.state().logged_seq, correction.seq);
    assert!(restored.state().logged_seq < next.seq);
    assert!(restored.state().outbox.iter().any(|entry| matches!(&entry.op,
        cmux_conversation::Op::MessageSend {answers,..} if answers==std::slice::from_ref(&correction.id))));
    for resume in &restored.state().resumes {
        for message in &resume.messages {
            assert!(!message.contains("old correction"));
        }
    }
}

#[test]
fn restart_during_a_receipt_gap_replays_only_the_proven_refusal() {
    use optchat_chief::{
        brain::{Brain, Input},
        state::StateFile,
    };
    for id in [1, 2] {
        let (mut h, first) = pending_receipt("opencode", "opencode", false);
        let second = h.say("user_local", "later correction");
        let (refused, unknown) = if id == 1 {
            (first, second)
        } else {
            (second, first)
        };
        h.brain.step(Input::Steered {
            id,
            result: Err("steer refused".into()),
        });
        let (tx, _rx) = std::sync::mpsc::channel();
        let restored = Brain::new(
            h.chat.clone(),
            h.agents.clone(),
            settings(h.dir.path()),
            StateFile::new(&h.dir.path().join("host.json")),
            tx,
            std::sync::Arc::new(|_| {}),
        );
        h.agents.hold(false);
        let state = restored.state();
        assert!(state.logged_seq < refused.seq);
        assert!(state.awaiting.iter().any(|m| m.id == refused.id));
        assert!(!state.awaiting.iter().any(|m| m.id == unknown.id));
        assert!(state.outbox.iter().any(|entry| matches!(&entry.op,
            cmux_conversation::Op::MessageSend { answers, .. } if answers == std::slice::from_ref(&unknown.id))));
    }
}

#[test]
fn restart_during_a_receipt_gap_resumes_only_the_confirmed_correction() {
    use optchat_chief::{
        brain::{Brain, Input},
        state::StateFile,
    };
    for id in [1, 2] {
        let (mut h, first) = pending_receipt("pi", "pi", false);
        let second = h.say("user_local", "later correction");
        let (confirmed, unknown, wanted, missing) = if id == 1 {
            (first, second, "old correction", "later correction")
        } else {
            (second, first, "later correction", "old correction")
        };
        h.brain.step(Input::Steered { id, result: Ok(()) });
        let (tx, _rx) = std::sync::mpsc::channel();
        let mut restored = Brain::new(
            h.chat.clone(),
            h.agents.clone(),
            settings(h.dir.path()),
            StateFile::new(&h.dir.path().join("host.json")),
            tx,
            std::sync::Arc::new(|_| {}),
        );
        h.agents.hold(false);
        let state = restored.state();
        let cut = state.resumes[0].messages.join("\n");
        assert_eq!(cut.matches(wanted).count(), 1, "{cut}");
        assert!(!cut.contains(missing));
        assert!(state.awaiting.iter().any(|m| m.id == confirmed.id));
        assert!(!state.awaiting.iter().any(|m| m.id == unknown.id));
        assert!(state.outbox.iter().any(|entry| matches!(&entry.op,
            cmux_conversation::Op::MessageSend {answers,..} if answers==std::slice::from_ref(&unknown.id))));
        assert_eq!(
            h.log()
                .iter()
                .filter(|(k, t)| k == "user" && t.contains(wanted))
                .count(),
            1
        );
        let session = state.orphans[0].session.clone();
        h.agents
            .inner
            .lock()
            .unwrap()
            .session_status
            .insert(session.clone(), "running".into());
        restored.step(Input::from(optchat_chief::acpmux::AgentEvent::Up(
            Vec::new(),
        )));
        assert_eq!(restored.state().orphans.len(), 1);
        let (reply, answer) = std::sync::mpsc::channel();
        restored.step(Input::Stop { reply });
        assert_eq!(answer.try_recv().unwrap()["stopped"], true);
        assert!(
            restored
                .state()
                .awaiting
                .iter()
                .all(|m| m.id != confirmed.id),
            "watchdog retained stopped correction"
        );
        assert!(!restored.state().carry_answers.contains(&confirmed.id));
        restored.fire_reply_checks_at(u64::MAX / 2);
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    }
}

#[test]
fn a_later_receipt_does_not_skip_a_refusal_or_credit_a_lost_delivery() {
    use optchat_chief::brain::Input;
    for (reason, finished_first) in [
        ("steer refused", false),
        ("steer refused", true),
        ("steer.receipt_unknown", false),
    ] {
        let (mut h, first) = pending_receipt("antigravity", "antigravity", false);
        if finished_first {
            // Model completed while its interrupt was in flight.
            h.agents.inner.lock().unwrap().ignore_cancels = 1;
        }
        let later = h.say("user_local", "second correction");
        h.brain.step(Input::Steered {
            id: 2,
            result: Ok(()),
        });
        assert!(h.brain.state().logged_seq < first.seq);
        h.brain.step(Input::Steered {
            id: 1,
            result: Err(reason.into()),
        });
        if reason == "steer refused" {
            assert!(h.brain.state().logged_seq < first.seq);
            assert_eq!(
                h.brain.state().logged_ahead.get(&later.seq),
                Some(&later.id)
            );
            h.agents.wait_cancels(1);
        }
        h.agents.hold(false);
        h.settle_posts();
        assert!(h.brain.state().logged_seq >= later.seq);
        assert!(h.brain.state().logged_ahead.is_empty());
        let inner = h.agents.inner.lock().unwrap();
        if reason == "steer refused" {
            assert_eq!(inner.prompts.len(), 2);
            // The refused steer superseded the turn. Its unanswered
            // original and already-read correction are carried forward.
            let ids = &h.brain.state().last_answers;
            assert_eq!(ids, &["msg_1".to_string(), first.id, later.id]);
            let text = serde_json::to_string(&inner.prompts[1]).unwrap();
            assert!(text.contains("earlier correction was delayed"));
            assert!(text.contains("Use the recorded tool results"));
            assert_eq!(text.matches("old correction").count(), 1);
            assert_eq!(text.matches("second correction").count(), 1);
        } else {
            assert_eq!(inner.prompts.len(), 1);
            assert!(h.brain.state().last_answers.contains(&later.id));
            assert!(!h.brain.state().last_answers.contains(&first.id));
        }
    }
}

#[test]
fn lost_receipt_after_a_turn_end_has_a_bounded_wait() {
    use optchat_chief::brain::Input;
    let (mut h, _) = pending_receipt("gemini", "gemini", false);
    h.agents.hold(false);
    loop {
        match h.rx.recv_timeout(WAIT).unwrap() {
            Input::Steered { .. } => {}
            input @ Input::TurnEnded { .. } => {
                h.brain.step(input);
                break;
            }
            other => h.brain.step(other),
        }
    }
    assert!(h.brain.state().turn.is_some());
    let end = std::time::Instant::now() + Duration::from_secs(6);
    while h.brain.state().turn.is_some() {
        let at = h.brain.next_timer().unwrap();
        assert!(at <= end);
        std::thread::sleep(at.saturating_duration_since(std::time::Instant::now()));
        h.brain.on_timer();
    }
    h.settle_posts();
    assert!(h.brain.awaiting_replies().is_empty());
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn an_unexpected_codex_cancellation_explains_how_to_resume_without_replaying() {
    let mut h = codex_harness();
    h.agents.inner.lock().unwrap().answer = Some(serde_json::json!({"stopReason":"cancelled"}));
    h.connect();
    h.say("user_local", "check the sidebar");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
    let posted = h
        .owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .map(|(_, text)| text)
        .collect::<Vec<_>>()
        .join("\n");
    assert!(posted.contains("interrupted"), "{posted}");
    assert!(posted.contains("continue"), "{posted}");
    assert!(
        !posted.contains("turn failed on") && !posted.contains("stopped early"),
        "{posted}"
    );
    h.say("user_local", "continue");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
}

#[test]
fn restart_threads_the_resumed_answer_under_the_last_confirmed_correction() {
    use optchat_chief::{
        brain::{Brain, Input},
        state::StateFile,
    };
    let (mut h, missing) = pending_receipt("pi", "pi", false);
    let later = h.say("user_local", "use the later instruction");
    h.agents.wait_steers(2);
    h.brain.step(Input::Steered {
        id: 2,
        result: Ok(()),
    });
    let (tx, rx) = std::sync::mpsc::channel();
    let peer = FakeAgents::new(default_script());
    let restored = Brain::new(
        h.chat.clone(),
        peer.clone(),
        settings(h.dir.path()),
        StateFile::new(&h.dir.path().join("host.json")),
        tx.clone(),
        std::sync::Arc::new(|_| {}),
    );
    h.agents.hold(false);
    h.agents = peer;
    h.brain = restored;
    h.tx = tx;
    h.rx = rx;
    h.brain.set_setting("replies.thread", "always").unwrap();
    h.connect();
    h.settle_posts();
    assert_eq!(
        h.brain.state().last_answers,
        ["msg_1".to_owned(), later.id.clone()]
    );
    let owner = h.owner.lock().unwrap();
    assert!(owner.ops.iter().any(|(_, op)| {
        matches!(op, cmux_conversation::Op::MessageSend { answers, reply_to: Some(target), .. }
            if !answers.contains(&missing.id) && answers.contains(&later.id)
            && target.message_id == later.id)
    }));
}

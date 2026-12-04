//! Send now into a Claude chat's running turn (Leo, 2026-10-20): Claude Code reads a steer when
//! its current step ends, and Send now stops that step so it reads the message at once. The
//! stopped step ends the turn, `cancelled`, and the message runs as a turn of its own (Leo,
//! 2026-11-03: "idk why we're getting into these weird thinking states"). fake_claude.py's "long-step" is one
//! step that runs until the interrupt, with Claude Code's order of lines. Tests by steer-default
//! (cmux/steer-now, ad34433a).

use super::*;

async fn claude_hub() -> (Arc<Hub>, TestClient, String) {
    claude_hub_with(&[]).await
}

/// `claude_hub` with more environment for fake_claude.py (`FAKE_CLAUDE_SKILLS`: it lists its
/// slash commands, `/compact` among them).
async fn claude_hub_with(extra: &[(&str, &str)]) -> (Arc<Hub>, TestClient, String) {
    let fake_claude = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
    let home = std::env::temp_dir().join(format!("steer-now-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&home).unwrap();
    let mut env =
        BTreeMap::from([("CLAUDE_CONFIG_DIR".to_owned(), home.to_string_lossy().into_owned())]);
    env.extend(extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
    let profile = HarnessProfile {
        kind: acpmux::config::HarnessKind::ClaudeStdio,
        argv: vec!["python3".into(), fake_claude.into()],
        env,
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("claude".to_owned(), profile)]),
        default_harness: Some("claude".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    // The queue path before the inbox (`hub/inbox.rs`), which these tests cover.
    cfg.agent_inbox = Some(false);
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let mut c = connect(&hub).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    (hub, c, id)
}

fn prompt(id: &str, prompt_id: &str, text: &str, steer: bool) -> Value {
    json!({"sessionId": id, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": prompt_id, "steer": steer}}})
}

fn said(seen: &[(String, Value)], text: &str) -> bool {
    seen.iter().any(|(m, p)| m == method::SESSION_UPDATE && p["update"]["content"]["text"] == text)
}

/// The turn Send now stopped ended `cancelled`, carrying `prompt_ids`, and the agent reads them
/// in the turn after it, in one input: returns what it read ("read: ...").
async fn ended_and_carried(c: &mut TestClient, turn: i64, prompt_ids: Value) -> String {
    let (answer, seen) = c.response(turn).await;
    let answer = answer.unwrap();
    assert_eq!(answer["stopReason"], "cancelled", "the stopped turn ran on: {answer}");
    assert_eq!(answer["_meta"]["claude"]["carried"]["promptIds"], prompt_ids, "{answer}");
    let reads: Vec<String> = seen
        .iter()
        .filter(|(m, _)| m == method::SESSION_UPDATE)
        .filter_map(|(_, p)| p["update"]["content"]["text"].as_str())
        .filter(|t| t.starts_with("read: "))
        .map(str::to_owned)
        .collect();
    assert!(reads.len() <= 1, "one input, not one per message: {reads:#?}");
    let read = match reads.into_iter().next() {
        Some(read) => read,
        None => {
            let is_read = |p: &Value| {
                p["update"]["content"]["text"].as_str().is_some_and(|t| t.starts_with("read: "))
            };
            let p = c.wait_for(method::SESSION_UPDATE, is_read).await;
            p["update"]["content"]["text"].as_str().unwrap().to_owned()
        }
    };
    // An agent's send-now steer that stopped the step ends with acpmux's note that no one stopped
    // it (#63480), so the model reads the interrupt as a delivery, not a person's "STOP and wait for
    // the user". The reading is what comes before it; the person's own Send now carries no note
    // (`persons_sent_now_read`).
    match read.split_once(STEP_STOPPED_NOTE_START) {
        Some((read, note)) => {
            assert!(note.contains("not anyone stopping you"), "{note}");
            format!("{read}{STEP_STOPPED_NOTE_START}")
        }
        None => read,
    }
}

/// The reading the person's own Send now gave: their words alone. The step-stopped note (#63480)
/// says no one asked the agent to stop, which is untrue when the person did; it goes only on an
/// agent's or acpmux's send-now (`claude_stdio::PERSON_STEER_NOW`). Panics when the note is there.
fn persons_sent_now_read(read: String) -> String {
    assert!(
        !read.ends_with(STEP_STOPPED_NOTE_START),
        "the person's Send now carries the step-stopped note: {read}"
    );
    read
}

/// The start of the note a steer that stopped the step ends with (`claude_stdio::steer_batch::STEP_STOPPED_NOTE`).
const STEP_STOPPED_NOTE_START: &str = "[acpmux] The interruption just before this message";

/// Starts the long step from the session's own connection; returns the turn prompt's request id.
async fn long_step(c: &mut TestClient, id: &str) -> i64 {
    let turn = c.send(method::SESSION_PROMPT, prompt(id, "p-turn", "long-step", false)).await;
    c.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "stepping").await;
    turn
}

/// `_acpmux/queue_edit` `send_now` from another client (the pane's button).
async fn send_now(hub: &Arc<Hub>, id: &str, prompt_id: &str) -> Value {
    let mut e = connect(hub).await;
    e.request(
        "_acpmux/queue_edit",
        json!({"sessionId": id, "promptId": prompt_id, "op": "send_now"}),
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn send_now_for_a_waiting_steer_ends_the_turn_and_the_steer_runs_next() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    a.send(method::SESSION_PROMPT, prompt(&id, "p-steer", "PINEAPPLE", true)).await;
    let accepted = a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-steer").await;
    assert_eq!(accepted["steer"], true, "{accepted}");

    let sent = send_now(&hub, &id, "p-steer").await;
    assert_eq!((sent["ok"].clone(), sent["sent"].clone()), (json!(true), json!("now")), "{sent}");
    let read = ended_and_carried(&mut c, turn, json!(["p-steer"])).await;
    assert_eq!(read, "read: PINEAPPLE");
}

/// The agent read the steer: the log says so with its promptId (`steer_read`), so a chat drops
/// the X on its row at once. Without it, a chat learned of the read only from the agent's next
/// words, and an X clicked meanwhile was refused with nothing to say why (Leo, 2026-11-06: "I
/// can't ... cancel and edit these messages. Why?").
#[tokio::test]
async fn a_steer_the_agent_read_is_logged_read_and_cannot_be_taken_back() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    a.send(method::SESSION_PROMPT, prompt(&id, "p-steer", "PINEAPPLE", true)).await;
    a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-steer").await;
    send_now(&hub, &id, "p-steer").await;
    assert_eq!(ended_and_carried(&mut c, turn, json!(["p-steer"])).await, "read: PINEAPPLE");

    let mut logged = false;
    for _ in 0..100 {
        let page = c
            .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 0, "limit": 5000}))
            .await
            .unwrap();
        logged = page["events"].as_array().unwrap().iter().any(|r| {
            r["kind"] == "steer_read"
                && r["msg"]["promptId"] == "p-steer"
                && r["msg"]["turnId"].is_string()
        });
        if logged {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(logged, "no steer_read record for the steer the agent read");
    let mut e = connect(&hub).await;
    let edit = json!({"sessionId": id, "promptId": "p-steer", "op": "withdraw"});
    assert_eq!(e.request("_acpmux/queue_edit", edit).await.unwrap()["ok"], false);
}

#[tokio::test]
async fn send_now_for_a_queued_prompt_steers_it_in_at_once() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    a.send(method::SESSION_PROMPT, prompt(&id, "p-queued", "MANGO", false)).await;
    let accepted = a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-queued").await;
    assert_eq!(accepted["queued"], true, "{accepted}");

    let sent = send_now(&hub, &id, "p-queued").await;
    assert_eq!(sent["sent"], "steer", "{sent}");
    let read = persons_sent_now_read(ended_and_carried(&mut c, turn, json!(["p-queued"])).await);
    assert_eq!(read, "read: MANGO");
}

/// Send now on a queued `/compact` (one of the agent's own commands) stops the running turn and
/// runs it as a turn of its own, so Claude Code compacts at once. Steered in, it read "/compact"
/// as words and thought about them (Leo, 2026-11-03: "this should have just started compacting").
#[tokio::test]
async fn send_now_for_a_queued_command_interrupts_and_runs_it_as_its_own_turn() {
    let (hub, mut c, id) = claude_hub_with(&[("FAKE_CLAUDE_SKILLS", "1")]).await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    let queued = a.send(method::SESSION_PROMPT, prompt(&id, "p-compact", "/compact", false)).await;
    let accepted = a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-compact").await;
    assert_eq!(accepted["queued"], true, "{accepted}");

    let sent = send_now(&hub, &id, "p-compact").await;
    assert_eq!(
        (sent["ok"].clone(), sent["sent"].clone()),
        (json!(true), json!("interrupt")),
        "{sent}"
    );
    let (answer, _) = c.response(turn).await;
    assert_eq!(answer.unwrap()["stopReason"], "cancelled");
    let running = |p: &Value| {
        p["update"]["sessionUpdate"] == "compaction" && p["update"]["state"] == "running"
    };
    c.wait_for(method::SESSION_UPDATE, running).await;
    let (answer, seen) = a.response(queued).await;
    assert_eq!(answer.unwrap()["stopReason"], "end_turn");
    assert!(!said(&seen, "read: /compact"), "the agent read /compact as words: {seen:#?}");
}

/// Stop stays a Stop: the steer it finds unread is read, and its turn ends stopped.
#[tokio::test]
async fn stop_with_a_steer_waiting_still_ends_the_turn_stopped() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    a.send(method::SESSION_PROMPT, prompt(&id, "p-steer", "PINEAPPLE", true)).await;
    a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-steer").await;
    c.send(method::SESSION_CANCEL, json!({"sessionId": id})).await;
    let (answer, _) = c.response(turn).await;
    assert_eq!(answer.unwrap()["stopReason"], "cancelled");
}

/// The X on a steer Claude Code has not read (Leo, 2026-10-21: "THERE'S A CANCEL AND EDIT BY
/// CLICKING THE X BUTTON ON THE SENT MESSAGES TO CLAUDE"): `withdraw` drops it from Claude Code's
/// queue, its prompt answers `withdrawn`, the log says so (`steer_withdrawn`), and the agent never
/// reads it.
#[tokio::test]
async fn withdraw_takes_back_a_steer_the_agent_has_not_read() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    let steer = a.send(method::SESSION_PROMPT, prompt(&id, "p-steer", "PINEAPPLE", true)).await;
    a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-steer").await;

    let mut e = connect(&hub).await;
    let edit = json!({"sessionId": id, "promptId": "p-steer", "op": "withdraw"});
    let took = e.request("_acpmux/queue_edit", edit.clone()).await.unwrap();
    assert_eq!(took["ok"], true, "{took}");
    let (answer, _) = a.response(steer).await;
    assert_eq!(answer.unwrap()["stopReason"], "withdrawn");
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 0, "limit": 5000}))
        .await
        .unwrap();
    let records = page["events"].as_array().unwrap();
    assert!(
        records.iter().any(|r| r["kind"] == "steer_withdrawn" && r["msg"]["promptId"] == "p-steer"),
        "{page}"
    );
    // Taken back already: a second X takes nothing.
    let again = e.request("_acpmux/queue_edit", edit).await.unwrap();
    assert_eq!(again["ok"], false, "{again}");

    c.send(method::SESSION_CANCEL, json!({"sessionId": id})).await;
    let (_, seen) = c.response(turn).await;
    assert!(!said(&seen, "read: PINEAPPLE"), "the agent read the withdrawn steer: {seen:?}");
}

/// A send-now whose turn ended before the agent took it runs next (`steer_end.rs`), but it stops
/// only the turn it was aimed at. A turn that began meanwhile, such as another agent's queued
/// message, runs on (Leo, 2026-10-21: "me sending that ... might have accidentally swallowed up
/// a queued message").
#[tokio::test]
async fn a_send_now_that_missed_its_turn_does_not_stop_the_turn_after_it() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let session = hub.resolve(&id).unwrap();
    let running = session.turn().expect("the long step runs").turn_id;
    // The fallback's options: a send-now aimed at a turn that has ended.
    let opts = acpmux::hub::PromptOptions {
        prompt_id: Some("p-late".into()),
        interrupt: true,
        interrupt_turn: Some("t-ended".into()),
        ..Default::default()
    };
    let late = tokio::spawn({
        let (hub, session) = (hub.clone(), session.clone());
        async move {
            let blocks = vec![json!({"type": "text", "text": "LATE"})];
            hub.prompt_with(&session, blocks, "pane", false, opts).await
        }
    });
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(
        session.turn().map(|t| t.turn_id),
        Some(running),
        "the send-now stopped a turn it was not aimed at"
    );
    // It still goes next: Stop ends the long step, and LATE runs.
    c.send(method::SESSION_CANCEL, json!({"sessionId": id})).await;
    let (answer, _) = c.response(turn).await;
    assert_eq!(answer.unwrap()["stopReason"], "cancelled");
    let late = tokio::time::timeout(Duration::from_secs(20), late).await.unwrap().unwrap();
    assert!(late.is_ok(), "the send-now never ran: {late:?}");
}

/// In a chat several people share (`author.rs`), only the person who sent a steer takes it back:
/// another person, or the owner, gets `queue.not_author`, and the steer stays.
#[tokio::test]
async fn only_the_sender_takes_back_a_persons_steer() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let ana = json!({"id": "tailnet:ana@example.com", "name": "Ana"});
    let mut a = connect(&hub).await;
    let mut steer = prompt(&id, "p-steer", "PINEAPPLE", true);
    steer["_meta"]["acpmux"]["author"] = ana.clone();
    let steered = a.send(method::SESSION_PROMPT, steer).await;
    a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-steer").await;

    let mut e = connect(&hub).await;
    let withdraw = |author: Option<&Value>| {
        let mut p = json!({"sessionId": id, "promptId": "p-steer", "op": "withdraw"});
        if let Some(author) = author {
            p["_meta"] = json!({"acpmux": {"author": author}});
        }
        p
    };
    for other in [Some(json!({"id": "user_bo", "name": "Bo"})), None] {
        let refused = e.request("_acpmux/queue_edit", withdraw(other.as_ref())).await;
        assert!(
            refused.as_ref().is_err_and(|m| m.starts_with("queue.not_author")),
            "{other:?}: {refused:?}"
        );
    }
    let took = e.request("_acpmux/queue_edit", withdraw(Some(&ana))).await.unwrap();
    assert_eq!(took["ok"], true, "{took}");
    let (answer, _) = a.response(steered).await;
    assert_eq!(answer.unwrap()["stopReason"], "withdrawn");
    c.send(method::SESSION_CANCEL, json!({"sessionId": id})).await;
    let (_, seen) = c.response(turn).await;
    assert!(!said(&seen, "read: PINEAPPLE"), "the agent read the withdrawn steer: {seen:?}");
}

/// A steer that asks to be read now when it is sent (`_meta.acpmux.steerNow`): the Chief's tell
/// (Lawrence, 2026-10-26: a Chief message lands in the agent's chat "with interrupt by default").
/// It stops the agent's current step as the pane's Send now does, without a second request: the
/// turn ends there and the steer runs as the next. A steer without it still waits for the step (the tests above).
#[tokio::test]
async fn a_steer_sent_with_steer_now_stops_the_step_at_once() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut a = connect(&hub).await;
    let mut steer = prompt(&id, "p-now", "PINEAPPLE", true);
    steer["_meta"]["acpmux"]["steerNow"] = json!(true);
    a.send(method::SESSION_PROMPT, steer).await;
    let accepted = a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-now").await;
    assert_eq!(accepted["steer"], true, "{accepted}");
    // The long step runs until it is stopped: without steerNow the turn never ends.
    let carried = ended_and_carried(&mut c, turn, json!(["p-now"]));
    let ended = tokio::time::timeout(std::time::Duration::from_secs(20), carried).await;
    let read = ended.expect("steerNow did not stop the step: the turn still runs");
    assert_eq!(persons_sent_now_read(read), "read: PINEAPPLE");
}

/// Ten other sessions' messages sent while the step runs go in as one (Leo, 2026-10-27: "i also
/// feel like there should be better batching for messages from other sessions so you can get to
/// things faster/more efficiently"): the agent reads one message holding all ten, each whole,
/// under its sender, oldest first (claude_stdio `steer_batch.rs`). Each send is still its own
/// prompt: recorded, accepted as a steer, and answered `steered`.
#[tokio::test]
async fn ten_agent_messages_during_a_long_step_arrive_as_one_input() {
    let (hub, mut c, id) = claude_hub().await;
    let turn = long_step(&mut c, &id).await;
    let mut senders = Vec::new();
    for i in 1..=10 {
        let mut a = connect(&hub).await;
        let pid = format!("p-agent-{i}");
        let mut p = prompt(&id, &pid, &format!("MSG-{i:02} from the lane"), true);
        p["_meta"]["acpmux"]["fromAgent"] = json!(format!("lane-{}", (i - 1) % 3));
        let request = a.send(method::SESSION_PROMPT, p).await;
        let accepted = a.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == pid).await;
        assert_eq!(accepted["steer"], true, "{accepted}");
        senders.push((a, request));
    }
    // The last message reached Claude Code's stdin (in the one line, once its drops are answered).
    let stdin = |e: &acpmux::store::EventRecord| {
        e.kind == "claude.stdin" && e.msg.to_string().contains("MSG-10")
    };
    let mut tries = 0;
    while !hub.events(&id, 0, 10_000).unwrap().iter().any(stdin) && tries < 200 {
        tries += 1;
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    send_now(&hub, &id, "p-agent-10").await;
    let ids: Vec<String> = (1..=10).map(|i| format!("p-agent-{i}")).collect();
    let read = ended_and_carried(&mut c, turn, json!(ids)).await;
    let read = read.as_str();
    assert!(
        read.starts_with("read: 10 messages from 3 sessions arrived during this step."),
        "{read}"
    );
    let mut at = 0;
    for i in 1..=10 {
        let sender = format!("lane-{}", (i - 1) % 3);
        for want in
            [format!("[message {i} of 10] from {sender}\n"), format!("MSG-{i:02} from the lane")]
        {
            let found = read[at..].find(&want);
            at += found.unwrap_or_else(|| panic!("{want:?} missing or out of order: {read}"))
                + want.len();
        }
    }
    let records = hub.events(&id, 0, 10_000).unwrap();
    for (i, (mut a, request)) in senders.into_iter().enumerate() {
        let pid = format!("p-agent-{}", i + 1);
        let (answer, _) = a.response(request).await;
        assert_eq!(answer.unwrap()["stopReason"], "steered", "{pid}");
        let recorded =
            records.iter().filter(|e| e.kind == "user_message" && e.msg["promptId"] == pid);
        assert_eq!(recorded.count(), 1, "{pid} is not its own record");
    }
}

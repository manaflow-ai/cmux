//! The update that has records name their sender (`phone_sender.rs`) reads what a daemon before
//! it wrote exactly as that daemon did: a one-time migration. One log of a Mac that paired two
//! phones, written before the update, is restored as a restart restores it; then a rate limit's
//! reset, a continuation that ends well and the person's Retry are driven. Nothing is refused or
//! lost; everything runs with the authority the daemon before gave it: a queued prompt, an
//! unread steer and its copy, a carried turn and a continuation as the Mac app's, a Retry for the
//! device it recorded, so the Retry of a phone whose Full access is off is refused, as is one
//! whose credential this daemon does not know; a Web turn's continuation for no machine, though
//! its turn named one (the owner's phone); and the continuation folded at the reset goes into a
//! prompt that runs. A Web turn a restart adopts goes on for no machine too (`durable_agents`
//! `adopted_overload.rs`).
//!
//! The first test passes at the commit this branch is based on, with its API: the daemon before.
//! The second is this update's: the refusal of that unknown credential's Retry says why.

use super::*;
use std::time::Duration;

fn words(id: &str) -> String {
    format!("words-{id}")
}

/// A prompt's record as the daemon before the update wrote it: no `phoneAsApp`. An agent's came
/// over the unix socket, as its provenance says.
fn old_record(id: &str, agent: bool, extra: Value) -> Value {
    let text = words(id);
    let mut record = json!({"text": text, "client": "test", "promptId": id,
        "turnId": format!("t-{id}"), "prompt": [{"type": "text", "text": text}],
        "control": "local", "trustGate": false});
    if let (Some(fields), Some(more)) = (record.as_object_mut(), extra.as_object()) {
        fields.extend(more.clone());
    }
    if !agent {
        return record;
    }
    record["fromAgent"] = json!("lane");
    let named = crate::prompt_provenance::named_sender("lane", "chat");
    let provenance = crate::prompt_provenance::observed(named, "unix");
    crate::prompt_provenance::marked(record, Some(&provenance))
}

/// A failed Local turn `cut` of the person's prompt, as the daemon before logged it.
fn failed(hub: &Hub, s: &Session, cut: &str, error: &str) {
    hub.append(s, "mux", "user_message", old_record(cut, false, json!({})));
    let started = json!({"turnId": format!("t-{cut}"), "promptId": cut, "control": "local",
        "trustGate": false});
    hub.append(s, "mux", "turn_started", started);
    let result = json!({"turnId": format!("t-{cut}"), "promptId": cut, "status": "failed",
        "errorText": error});
    hub.append_unknown_outcome(s, result);
}

/// The person's prompt `id`, queued behind failed turn `cut` and held by it (`queue_paused`),
/// and the continuation of `cut` scheduled for `next_at` for `reason`.
fn held_behind(hub: &Hub, s: &Session, cut: &str, id: &str, reason: &str, next_at: u64) {
    hub.append(s, "mux", "queued", old_record(id, false, json!({})));
    let paused = json!({"turnId": format!("t-{cut}"), "held": [id], "retrying": []});
    hub.append(s, "mux", "queue_paused", paused);
    let scheduled = json!({"turnId": format!("t-{cut}"), "promptId": cut, "attempt": 1, "of": 4,
        "reason": reason, "nextAt": next_at});
    hub.append(s, "mux", "auto_resume_scheduled", scheduled);
}

/// What refused or took a prompt out of the queue.
fn refusals(hub: &Hub, s: &Session) -> Vec<Value> {
    let events = hub.events(&s.id, 0, 10_000).unwrap();
    let refused = |e: &&crate::store::EventRecord| {
        e.kind == "prompt_refused" || (e.kind == "queue_removed" && !e.msg["reason"].is_null())
    };
    events.iter().filter(refused).map(|e| e.msg.clone()).collect()
}

/// Whether `id`'s words reached the agent within fifteen seconds.
async fn ran(hub: &Hub, s: &Session, id: &str) -> bool {
    let echo = format!("echo: {}", words(id));
    for _ in 0..750 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        if events.iter().any(|e| e.msg.to_string().contains(&echo)) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

/// Whether a turn of a prompt whose id starts with `id` (an attempt `id~resume-n`) completed in
/// `s` within fifteen seconds.
async fn completed(hub: &Hub, s: &Session, id: &str) -> bool {
    for _ in 0..750 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        let done = |e: &crate::store::EventRecord| {
            let ours = e.msg["promptId"].as_str().is_some_and(|p| p.starts_with(id));
            e.kind == "turn_result" && ours && e.msg["status"] == "completed"
        };
        if events.iter().any(done) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

/// Whether `s` logged a record naming `reason` within fifteen seconds.
async fn names(hub: &Hub, s: &Session, reason: &str) -> bool {
    for _ in 0..750 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        if events.iter().any(|e| e.msg.to_string().contains(reason)) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

/// The authority each restored queued prompt of `s` runs with, by id: (id, control, device,
/// held).
fn restored(s: &Session) -> Vec<(String, Control, Option<String>, bool)> {
    let queue = s.queue();
    let row = |q: &QueuedPrompt| {
        (q.prompt_id.clone(), q.run.control, q.run.full_access_device.clone(), q.held)
    };
    let mut rows: Vec<_> = queue.iter().map(row).collect();
    rows.sort_by(|a, b| a.0.cmp(&b.0));
    rows
}

#[tokio::test]
async fn a_log_written_before_the_update_restores_as_the_daemon_before_read_it() {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    // Web turns run in the folder: a Web root, in an asking mode.
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap();
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake",
        "webRoots": [root], "webAskingModes": {"fake": ["normal", "strict"]}});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let mut chats = Vec::new();
    for _ in 0..9 {
        let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
        chats.push(hub.new_session(req).await.unwrap());
    }
    let [queue, carry, rate, cont, retry, on, off, web, old] =
        <[Arc<Session>; 9]>::try_from(chats).unwrap_or_else(|_| panic!("nine chats"));
    // A Mac that paired two phones; one's Full access is off now.
    let (phone_on, _) = hub.pairing.issue_phone("phone-on").unwrap();
    let (phone_off, _) = hub.pairing.issue_phone("phone-off").unwrap();
    drop(hub.pairing.set_full_access(&phone_off.id, false).unwrap());

    // The log, as the daemon before the update wrote it.
    // The person's queued prompt, an agent's message, a direct prompt whose turn never started,
    // an unread steer, and an unread steer whose copy was queued before the update.
    hub.append(&queue, "mux", "queued", old_record("person", false, json!({})));
    hub.append(&queue, "mux", "queued", old_record("agent", true, json!({})));
    hub.append(&queue, "mux", "user_message", old_record("unstarted", true, json!({})));
    hub.append(&queue, "mux", "user_message", old_record("steer", false, json!({"steer": true})));
    let copied = old_record("copied", false, json!({"steer": true}));
    hub.append(&queue, "mux", "user_message", copied);
    let copy = old_record("copied", false, json!({"turnId": "t-copy", "restored": "unstarted"}));
    hub.append(&queue, "mux", "queued", copy);
    // A carried turn, open when the daemon stopped: Claude Code read the steer after the turn
    // it went into ended.
    hub.append(&carry, "mux", "user_message", old_record("lead", false, json!({})));
    let lead =
        json!({"turnId": "t-lead", "promptId": "lead", "control": "local", "trustGate": false});
    hub.append(&carry, "mux", "turn_started", lead);
    let steer = old_record("carried", false, json!({"turnId": "t-lead", "steer": true}));
    hub.append(&carry, "mux", "user_message", steer);
    let done = json!({"turnId": "t-lead", "promptId": "lead", "status": "completed"});
    hub.append(&carry, "mux", "turn_result", done);
    let carried = json!({"turnId": "t-carried", "promptId": "carried", "control": "local",
        "trustGate": false, "carried": {"fromTurnId": "t-lead", "promptIds": ["carried"]}});
    hub.append(&carry, "mux", "turn_started", carried);
    // A turn failed on the account's rate limit, held until its reset, the person's prompt
    // held behind it and its continuation waiting for the reset.
    let limit =
        "API Error: Request rejected (429) · This request would exceed your account's rate limit";
    let reset = crate::hub::now_ms() + 2_000;
    failed(&hub, &rate, "rcut", limit);
    let hold = json!({"turnId": "t-rcut", "until": reset, "strikes": 1});
    hub.append(&rate, "mux", "rate_limit_held", hold);
    held_behind(&hub, &rate, "rcut", "rperson", "rate_limit", reset);
    // A cut turn whose continuation is due, the person's prompt held behind it.
    failed(&hub, &cont, "ccut", "stream disconnected");
    held_behind(&hub, &cont, "ccut", "cperson", "transport", crate::hub::now_ms());
    // A cut turn whose continuation waits long, for the person's Retry.
    failed(&hub, &retry, "tcut", "stream disconnected");
    held_behind(&hub, &retry, "tcut", "tperson", "transport", crate::hub::now_ms() + 600_000);
    // A Retry of each phone that waited at the update (`auto_resume_manual`).
    for (s, phone) in [(&on, &phone_on), (&off, &phone_off)] {
        failed(&hub, s, "mcut", "stream disconnected");
        let manual = json!({"turnId": "t-mcut", "promptId": "mcut",
            "manualPromptId": "mcut~resume-1", "error": "stream disconnected",
            "control": "local", "trustGate": false, "person": true, "fullAccessDevice": phone.id});
        hub.append(s, "mux", "auto_resume_manual", manual);
    }
    // A phone's Retry under a credential the Mac app replaced before the update: unknown here.
    failed(&hub, &old, "mcut", "stream disconnected");
    let manual = json!({"turnId": "t-mcut", "promptId": "mcut", "manualPromptId": "mcut~resume-1",
        "error": "stream disconnected", "control": "local", "trustGate": false, "person": true,
        "fullAccessDevice": "dv-replaced-before-the-update"});
    hub.append(&old, "mux", "auto_resume_manual", manual);
    // A Web turn of the owner's phone with Full access, open when the daemon stopped.
    hub.append(&web, "mux", "user_message", old_record("wlead", false, json!({"control": "web"})));
    let wlead = json!({"turnId": "t-wlead", "promptId": "wlead", "control": "web",
        "trustGate": true, "device": phone_on.id});
    hub.append(&web, "mux", "turn_started", wlead);

    // The restart into the update: the open carried turn is settled and continued, each queue
    // restored, every chat's policy held again (with what an ended phone sent), queues resumed.
    let continued = hub.log_restart_continuation(&carry, "t-carried").expect("continued");
    let wcontinued = hub.log_restart_continuation(&web, "t-wlead").expect("continued");
    for (s, turn, prompt) in [(&carry, "t-carried", "carried"), (&web, "t-wlead", "wlead")] {
        let unknown = json!({"turnId": turn, "promptId": prompt, "status": "failed",
            "detail": "outcome_unknown",
            "errorText": "the daemon restarted before this turn settled"});
        hub.append_unknown_outcome(s, unknown);
    }
    let all = [&queue, &carry, &rate, &cont, &retry, &on, &off, &web, &old].map(|s| (*s).clone());
    for s in &all {
        hub.restore_queue(s);
    }
    let _ = hub.hold_policies_again().await;
    // The authority each restored prompt runs with: the Mac app's, as before; held as before.
    let mac = |id: &str, held: bool| (id.to_owned(), Control::Local, None, held);
    let ids = ["agent", "copied", "person", "unstarted"];
    assert_eq!(restored(&queue), ids.map(|id| mac(id, false)), "the queue");
    assert_eq!(restored(&carry), [mac(&continued, false)], "the carried turn's continuation");
    assert_eq!(restored(&rate), [mac("rperson", true)], "held behind the rate limit");
    assert_eq!(restored(&cont), [mac("cperson", true)], "held behind the cut turn");
    assert_eq!(restored(&retry), [mac("tperson", true)], "held behind the cut turn");
    let none = (wcontinued.clone(), Control::Web, None, false);
    assert_eq!(restored(&web), [none], "the Web turn's continuation names no machine");
    hub.resume_restored(&all);
    let unread = json!({"error": {"message": crate::claude_stdio::STEER_NO_TURN}});
    hub.steer_answered_unread(&queue, Some("steer"), &unread, false);
    hub.steer_answered_unread(&queue, Some("copied"), &unread, false);

    // The person's Retry of the cut turn.
    let by = crate::hub::auto_resume::retry_turn::RetryBy {
        control: Control::Local,
        trust_gate: false,
        full_access_device: None,
        from: None,
        person: true,
    };
    hub.retry(&retry, None, by).await.unwrap();

    for id in ["person", "agent", "unstarted", "steer", "copied"] {
        assert!(ran(&hub, &queue, id).await, "{id} did not run");
    }
    let copies = hub.events(&queue.id, 0, 10_000).unwrap();
    let steer_copies = copies.iter().filter(|e| {
        e.kind == "queued" && matches!(e.msg["promptId"].as_str(), Some("steer" | "copied"))
    });
    assert_eq!(steer_copies.count(), 2, "an unread steer ran twice, or not at all");
    assert!(completed(&hub, &carry, &continued).await, "the carried turn did not go on");
    // At the rate limit's reset the continuation folds into the held prompt, which runs.
    assert!(ran(&hub, &rate, "rperson").await, "the person's prompt did not run at the reset");
    let messages = hub.events(&rate.id, 0, 10_000).unwrap();
    let folded = messages
        .iter()
        .find(|e| e.kind == "user_message" && e.msg.to_string().contains(&words("rperson")));
    let folded = folded.expect("the prompt that ran at the reset").msg.to_string();
    assert!(folded.contains("HTTP 429"), "the continuation's words went elsewhere: {folded}");
    assert!(ran(&hub, &cont, "cperson").await, "the continuation's success did not run it");
    assert!(ran(&hub, &retry, "tperson").await, "the Retry's success did not run it");
    assert!(completed(&hub, &on, "mcut").await, "the Retry of the phone that is on did not run");
    assert!(names(&hub, &off, "remote.full_access_ended").await, "the off phone's Retry ran");
    assert!(!completed(&hub, &off, "mcut").await, "the off phone's Retry ran as the Mac app");
    assert!(names(&hub, &old, "remote.full_access_ended").await, "the unknown Retry ran");
    assert!(!completed(&hub, &old, "mcut").await, "the unknown Retry ran as the Mac app");
    assert!(completed(&hub, &web, &wcontinued).await, "the Web turn did not go on");
    for s in [&queue, &carry, &rate, &cont, &retry, &on, &web] {
        assert_eq!(refusals(&hub, s), Vec::<Value>::new(), "{}", s.id);
        assert!(s.queue().is_empty(), "{}: {:?}", s.id, restored(s));
    }
    hub.shutdown_all().await;
}

/// Review of #77642 at 1810c8a7, F4: a phone's Retry recorded before the update names its
/// credential, which the Mac app replaces at each launch and reconnect, and this daemon's map of
/// replaced credentials starts empty. One this daemon does not know is refused as before, saying
/// it is from before the update, not that the phone reconnected too many times. One it knows,
/// whose Full access is off, still says that.
#[tokio::test]
async fn a_retry_from_before_the_update_whose_credential_is_unknown_says_so() {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let (phone_off, _) = hub.pairing.issue_phone("phone-off").unwrap();
    drop(hub.pairing.set_full_access(&phone_off.id, false).unwrap());
    let mut chats = Vec::new();
    for device in ["dv-replaced-before-the-update", phone_off.id.as_str()] {
        let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
        let s = hub.new_session(req).await.unwrap();
        failed(&hub, &s, "mcut", "stream disconnected");
        let manual = json!({"turnId": "t-mcut", "promptId": "mcut",
            "manualPromptId": "mcut~resume-1", "error": "stream disconnected",
            "control": "local", "trustGate": false, "person": true, "fullAccessDevice": device});
        hub.append(&s, "mux", "auto_resume_manual", manual);
        hub.restore_queue(&s);
        chats.push(s);
    }
    hub.resume_restored(&chats);
    // What each record of the refusal said.
    let said = |s: &Session| {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        let all = events.iter().map(|e| e.msg.to_string());
        all.filter(|m| m.contains("remote.full_access_ended")).collect::<Vec<_>>()
    };
    for (s, copy) in chats.iter().zip(["from before the update", "turned off on the Mac"]) {
        assert!(names(&hub, s, "remote.full_access_ended").await, "{copy}: it ran");
        let refusals = said(s);
        assert!(refusals.iter().any(|m| m.contains(copy)), "{copy}: {refusals:?}");
    }
    let unknown = said(&chats[0]);
    assert!(!unknown.iter().any(|m| m.contains("reconnected")), "{unknown:?}");
    hub.shutdown_all().await;
}

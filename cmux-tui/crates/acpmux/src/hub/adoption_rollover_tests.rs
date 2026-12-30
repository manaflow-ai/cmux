//! An adopted Claude chat whose transcript is past the size bound continues on a copy as its
//! agent starts (`transcript_rollover.rs` `rollover_at_start`), so its id changes before the
//! check that the agent resumed the asked conversation (`check_resumed`). The chat's own record
//! of that copy is what tells it from a fresh conversation posing as the adopted one; a start
//! that fails takes its unused copy with it, and the first id still opens the chat.

use super::super::surgery::transcript_rollover::KIND;
use super::super::{Hub, Session};
use super::store_families;
use crate::adopt::{AdoptRequest, IfLive};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// The conversation an adopt asks for, the copy its start made, and two ids nothing vouches for.
const ASKED: &str = "0199a1b2-0000-7000-8000-00000000a5ed";
const MADE: &str = "0199a1b2-0000-7000-8000-0000000c0de1";
const FRESH: &str = "0199a1b2-0000-7000-8000-000000f4e5b0";
const OTHER: &str = "0199a1b2-0000-7000-8000-0000000074e4";

fn home(name: &str) -> PathBuf {
    let home =
        std::env::temp_dir().join(format!("acpmux-adopt-rollover-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("projects/p")).unwrap();
    home
}

fn hub(home: &Path) -> Arc<Hub> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {
            "claude": {"kind": "claude-stdio", "argv": ["claude"],
                       "env": {"CLAUDE_CONFIG_DIR": home}},
            "codex": {"argv": ["codex-acp"]},
        },
        "defaultHarness": "claude", "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = crate::store::open(&cfg.store, home).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_harness_homes(crate::adopt::HarnessHomes {
        claude: home.to_owned(),
        codex: home.join("no-codex"),
        antigravity: home.join("antigravity"),
        antigravity_desktop: home.join("antigravity-desktop"),
    });
    hub
}

/// A chat of the hub's that adopted conversation `native`, as creation holds it before its
/// agent starts.
fn chat(hub: &Arc<Hub>, id: &str, native: &str) -> Arc<Session> {
    let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "claude", "family": "claude", "cwd": "/", "status": "idle",
        "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    meta.set_agent_session_id(Some(native.to_owned()), "claude");
    let session = hub.make_session(meta.clone());
    hub.store.save(&meta).unwrap();
    hub.sessions.lock().unwrap().insert(meta.id.clone(), session.clone());
    session
}

fn transcript(home: &Path, id: &str) -> PathBuf {
    home.join(format!("projects/p/{id}.jsonl"))
}

/// What `rollover_at_start` does to a chat on `from`: the copy beside the original, the switch
/// to its id, and the chat's record of both. Returns the original and the copy.
fn roll(hub: &Hub, session: &Session, home: &Path, from: &str, to: &str) -> (PathBuf, PathBuf) {
    let (original, continuation) = (transcript(home, from), transcript(home, to));
    if !original.exists() {
        std::fs::write(&original, "the whole conversation\n").unwrap();
    }
    std::fs::write(&continuation, "its newest part\n").unwrap();
    hub.surgery_switch(session, Some(to.to_owned()), from, "claude");
    hub.append(session, "mux", KIND, record(&original, &continuation, from, to));
    (original, continuation)
}

/// The record of a rollover at start, as `rollover_at_start` writes it.
fn record(original: &Path, continuation: &Path, from: &str, to: &str) -> serde_json::Value {
    json!({
        "applied": true,
        "at": "start",
        "agentSessionId": to,
        "previousAgentSessionId": from,
        "original": original.display().to_string(),
        "continuation": continuation.display().to_string(),
        "bytesBefore": std::fs::metadata(original).unwrap().len(),
        "bytesAfter": std::fs::metadata(continuation).unwrap().len(),
        "records": 1,
        "bound": 1,
    })
}

fn asked() -> AdoptRequest {
    AdoptRequest {
        harness: Some("claude".into()),
        agent_session_id: ASKED.into(),
        if_live: IfLive::default(),
        cwd_map: Vec::new(),
        watch: false,
        ends_terminal: None,
    }
}

fn held(hub: &Hub, session: &Session) -> bool {
    hub.sessions.lock().unwrap().contains_key(&session.id)
}

/// The check's refusal of `session`, which removes the chat.
async fn refused(hub: &Arc<Hub>, session: &Arc<Session>) -> String {
    let error = hub.check_resumed(session, &asked(), "claude").await.expect_err("refused").message;
    assert!(error.contains("could not resume"), "{error}");
    assert!(!held(hub, session), "a refused chat is removed");
    error
}

/// Red on the base: any id but the asked one failed the check, the continuation acpmux itself
/// made included, so a transcript past the size bound could not be opened at all.
#[tokio::test]
async fn a_chat_on_the_continuation_it_recorded_for_the_asked_conversation_resumed_it() {
    let home = home("continued");
    let hub = hub(&home);
    let session = chat(&hub, "continued", ASKED);
    let (original, continuation) = roll(&hub, &session, &home, ASKED, MADE);

    let checked = hub.check_resumed(&session, &asked(), "claude").await;
    assert!(checked.is_ok(), "{:?}", checked.err().map(|e| e.message));
    assert!(held(&hub, &session), "the chat stays");
    assert!(original.exists() && continuation.exists());
    let _ = std::fs::remove_dir_all(home);
}

/// The check still catches a fresh conversation posing as the adopted one: an id the chat
/// never recorded as the asked conversation's continuation is refused.
#[tokio::test]
async fn a_chat_on_an_id_with_no_record_of_a_continuation_is_refused() {
    let home = home("fresh");
    let hub = hub(&home);
    let session = chat(&hub, "fresh", ASKED);
    hub.surgery_switch(&session, Some(FRESH.to_owned()), ASKED, "claude");
    refused(&hub, &session).await;
    let _ = std::fs::remove_dir_all(home);
}

/// A continuation of another conversation does not vouch for the asked one, and neither does
/// a rollover that was not applied.
#[tokio::test]
async fn a_record_of_another_conversations_continuation_does_not_vouch_for_the_asked_one() {
    let home = home("other");
    let hub = hub(&home);
    let session = chat(&hub, "other", ASKED);
    hub.surgery_switch(&session, Some(OTHER.to_owned()), ASKED, "claude");
    roll(&hub, &session, &home, OTHER, MADE);
    refused(&hub, &session).await;

    let session = chat(&hub, "skipped", ASKED);
    hub.surgery_switch(&session, Some(MADE.to_owned()), ASKED, "claude");
    hub.append(&session, "mux", KIND, json!({"applied": false, "reason": "no compaction"}));
    refused(&hub, &session).await;
    let _ = std::fs::remove_dir_all(home);
}

/// A chat that left the continuation for an id nothing vouches for is refused too, and its
/// start's unused copy goes with it: the original stays as it was.
///
/// Red on the base: each refused try left its copy in Claude's project folder.
#[tokio::test]
async fn a_refused_resume_removes_the_continuation_its_start_made_and_keeps_the_original() {
    let home = home("posing");
    let hub = hub(&home);
    let session = chat(&hub, "posing", ASKED);
    let (original, continuation) = roll(&hub, &session, &home, ASKED, MADE);
    hub.surgery_switch(&session, Some(FRESH.to_owned()), MADE, "claude");

    refused(&hub, &session).await;
    assert!(!continuation.exists(), "the start's unused copy is removed");
    assert_eq!(std::fs::read_to_string(&original).unwrap(), "the whole conversation\n");
    let _ = std::fs::remove_dir_all(home);
}

/// Red on the base: a start that failed after the rollover (the agent did not spawn, or did
/// not initialize) removed the chat and left the copy.
#[tokio::test]
async fn a_failed_creation_removes_the_continuation_its_start_made_and_keeps_the_original() {
    let home = home("failed");
    let hub = hub(&home);
    let session = chat(&hub, "failed", ASKED);
    let created = session.stops.load(Ordering::SeqCst);
    let (original, continuation) = roll(&hub, &session, &home, ASKED, MADE);

    hub.discard_failed_creation(&session, created).await;
    assert!(!held(&hub, &session));
    assert!(!continuation.exists(), "the start's unused copy is removed");
    assert_eq!(std::fs::read_to_string(&original).unwrap(), "the whole conversation\n");
    let _ = std::fs::remove_dir_all(home);
}

/// Only an unused copy goes: one the agent wrote to holds what the original does not, and one
/// another chat runs on is that chat's conversation.
#[tokio::test]
async fn a_failed_creation_keeps_a_continuation_that_was_written_to_or_that_a_chat_runs_on() {
    let home = home("kept");
    let hub = hub(&home);
    let session = chat(&hub, "written", ASKED);
    let created = session.stops.load(Ordering::SeqCst);
    let (_, continuation) = roll(&hub, &session, &home, ASKED, MADE);
    let mut text = std::fs::read_to_string(&continuation).unwrap();
    text.push_str("a record the agent added\n");
    std::fs::write(&continuation, &text).unwrap();
    hub.discard_failed_creation(&session, created).await;
    assert_eq!(std::fs::read_to_string(&continuation).unwrap(), text);

    let session = chat(&hub, "shared", ASKED);
    let created = session.stops.load(Ordering::SeqCst);
    let (_, continuation) = roll(&hub, &session, &home, ASKED, OTHER);
    let _runs_on_it = chat(&hub, "runs-on-it", OTHER);
    hub.discard_failed_creation(&session, created).await;
    assert!(continuation.exists(), "another chat's conversation is never removed");
    let _ = std::fs::remove_dir_all(home);
}

/// Closing a chat for good is not a failed start: its conversation files stay, as before.
#[tokio::test]
async fn closing_a_chat_for_good_keeps_its_continuation() {
    let home = home("closed");
    let hub = hub(&home);
    let session = chat(&hub, "closed", ASKED);
    let (original, continuation) = roll(&hub, &session, &home, ASKED, MADE);

    hub.kill(&session, true).await.unwrap();
    assert!(!held(&hub, &session));
    assert!(original.exists() && continuation.exists());
    let _ = std::fs::remove_dir_all(home);
}

/// Red on the base: only the id a chat runs on now found it, so opening the first id of a chat
/// that continued on a copy made a second chat, which resumed the same transcript and copied it
/// again.
#[tokio::test]
async fn the_first_id_of_a_chat_that_continued_on_a_copy_still_opens_that_chat() {
    let home = home("again");
    let hub = hub(&home);
    let session = chat(&hub, "again", ASKED);
    let _never_on_it = chat(&hub, "another", OTHER);
    roll(&hub, &session, &home, ASKED, MADE);
    let stores = store_families(&hub.config.try_read().unwrap());
    let id = |s: Option<Arc<Session>>| s.map(|s| s.id.clone());

    assert_eq!(id(hub.adopted_session(&stores, "claude", MADE)), Some("again".into()));
    assert_eq!(id(hub.adopted_session(&stores, "claude", ASKED)), Some("again".into()));
    // Another store's conversation of the same id is not this chat's, and an id no chat
    // recorded opens none.
    assert_eq!(id(hub.adopted_session(&stores, "codex", ASKED)), None);
    assert_eq!(id(hub.adopted_session(&stores, "claude", FRESH)), None);
    let _ = std::fs::remove_dir_all(home);
}

/// The chat an earlier id opens is a Claude chat still on a conversation: one that has none
/// now starts a fresh one, so the id is free to open as a chat of its own.
#[tokio::test]
async fn an_id_a_chat_left_opens_it_only_while_it_runs_on_a_conversation() {
    let home = home("left");
    let hub = hub(&home);
    let session = chat(&hub, "left", ASKED);
    roll(&hub, &session, &home, ASKED, MADE);
    let stores = store_families(&hub.config.try_read().unwrap());
    let open = |id: &str| {
        super::adopted_or_continued_in(&hub.sessions.lock().unwrap(), &stores, "claude", id)
            .map(|s| s.id.clone())
    };
    assert_eq!(open(ASKED), Some("left".into()));

    hub.surgery_switch(&session, None, MADE, "claude");
    assert_eq!(open(ASKED), None);
    assert_eq!(open(MADE), None);
    let _ = std::fs::remove_dir_all(home);
}

//! A message a bridged chat's rate-limit hold keeps goes at the reset only while its sender's
//! rules still let it go (`bridge_hold.rs`): one the phone served as the app sent, once that
//! phone's Full access ended, is refused, at the reset or as soon as the person turns it off.

use super::super::tests::{fake_claude_answering, rate_limited_line, scratch};
use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::{Control, PromptOptions};
use crate::store::{MemoryStore, Watching};
use std::sync::atomic::{AtomicUsize, Ordering};

type Got = Arc<Mutex<Vec<String>>>;

/// A desktop chat whose app's turn the rate limit cut, so it is held; the app's inbox count, what
/// it got, and the phone served as the app (Full access on).
async fn held_chat(tag: &str) -> (Arc<Hub>, Arc<Session>, Arc<AtomicUsize>, Got, String) {
    crate::claude_peers::TEST_ENABLED.store(true, Ordering::SeqCst);
    TEST_MIN_HOLD_MS.store(600_000, Ordering::SeqCst);
    let config = scratch(tag);
    let transcript = config.join("sid-held.jsonl");
    std::fs::write(&transcript, "").unwrap();
    let answers = |n: usize| match n {
        0 => rate_limited_line(),
        _ => json!({"type": "assistant", "message": {"role": "assistant",
            "stop_reason": "end_turn", "content": [{"type": "text", "text": "DONE"}]}}),
    };
    let (inbox, got) = fake_claude_answering(&config, "sid-held", transcript.clone(), answers);
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(MemoryStore::default()));
    hub.set_surge_inbox(Some(true));
    hub.harness_homes.lock().unwrap().claude = config.clone();
    let req = crate::hub::NewRequest { cwd: Some(config.clone()), ..Default::default() };
    let session = hub.new_session(req).await.unwrap();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.agent_session_id = Some("sid-held".into());
        let tag = crate::store::Tag { value: "claude".into(), expires_at: None };
        meta.tags.insert("bridge".into(), tag);
        meta.watching = Some(Watching {
            family: "claude".into(),
            file: transcript,
            offset: 0,
            codex_items: false,
            open: None,
            ..Default::default()
        });
    }
    hub.save_meta(&session);
    hub.start_watch(&session);
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let cut = send(&hub, &session, "p-cut", "first report", None);
    cut.await.unwrap().unwrap();
    assert!(held_until(&session.id).is_some(), "the chat is held");
    (hub, session, inbox, got, phone.id)
}

type Sent = tokio::task::JoinHandle<Result<Value, crate::rpc::RpcError>>;

/// Message `text` as `id`: an agent's (`phone: None`), or one the phone served as the app sent
/// (a Local prompt that names it).
fn send(hub: &Arc<Hub>, session: &Arc<Session>, id: &str, text: &str, phone: Option<&str>) -> Sent {
    let (hub, session) = (hub.clone(), session.clone());
    let opts = PromptOptions {
        prompt_id: Some(id.into()),
        agent: phone.is_none().then(|| "lane-7".into()),
        control: Control::Local,
        full_access_device: phone.map(str::to_owned),
        ..Default::default()
    };
    let blocks = vec![json!({"type": "text", "text": text})];
    tokio::spawn(async move { hub.prompt_with(&session, blocks, "test", false, opts).await })
}

/// Until `prompt_id` is held, or 20 s.
async fn held(session: &Session, prompt_id: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while !holds().get(&session.id).is_some_and(|h| h.held.iter().any(|p| p.prompt_id == prompt_id))
    {
        assert!(std::time::Instant::now() < deadline, "{prompt_id} is held within 20 s");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// The reason the chat's log refused `prompt_id` for, once it did.
async fn refused(hub: &Hub, session: &Session, prompt_id: &str) -> String {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let events = hub.store.events(&session.id, 0, usize::MAX).unwrap();
        let refusal =
            events.iter().find(|e| e.kind == "prompt_refused" && e.msg["promptId"] == prompt_id);
        if let Some(e) = refusal {
            return e.msg["data"]["reason"].as_str().unwrap_or_default().to_owned();
        }
        assert!(std::time::Instant::now() < deadline, "{prompt_id} refused within 10 s");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// The phone's Full access went off while its message was held: at the reset the app gets the
/// agent's message, never the phone's, and the phone's call answers the refusal.
#[tokio::test]
async fn the_phones_held_message_goes_at_the_reset_only_while_its_full_access_holds() {
    let (hub, session, inbox, got, phone) = held_chat("hold-phone-reset").await;
    let agent = send(&hub, &session, "p-agent", "agent report", None);
    held(&session, "p-agent").await;
    let theirs = send(&hub, &session, "p-phone", "phone report", Some(&phone));
    held(&session, "p-phone").await;
    hub.pairing.set_full_access(&phone, false).unwrap();
    lift(&session.id);
    assert!(agent.await.unwrap().is_ok());
    assert_eq!(refused(&hub, &session, "p-phone").await, "remote.full_access_ended");
    let answer = tokio::time::timeout(Duration::from_secs(10), theirs).await.unwrap().unwrap();
    assert!(answer.is_err(), "the phone's call hears the refusal: {answer:?}");
    assert_eq!(inbox.load(Ordering::SeqCst), 2, "one message at the reset");
    let sent = got.lock().unwrap()[1].clone();
    assert!(sent.contains("agent report") && !sent.contains("phone report"), "{sent}");
    hub.shutdown_all().await;
}

/// Turning the phone's Full access off refuses its held message then, not at the reset
/// (`phone_sweep.rs`): its call answers now, and the reset sends the rest.
#[tokio::test]
async fn turning_the_phones_full_access_off_refuses_its_held_message_now() {
    let (hub, session, inbox, got, phone) = held_chat("hold-phone-off").await;
    let theirs = send(&hub, &session, "p-phone", "phone report", Some(&phone));
    held(&session, "p-phone").await;
    hub.pairing.set_full_access(&phone, false).unwrap();
    hub.hold_policies_again().await;
    let answer = tokio::time::timeout(Duration::from_secs(10), theirs)
        .await
        .expect("the phone's call answers before the reset")
        .unwrap();
    assert!(answer.is_err(), "{answer:?}");
    assert_eq!(refused(&hub, &session, "p-phone").await, "remote.full_access_ended");
    assert!(held_until(&session.id).is_some(), "the chat is still held");
    lift(&session.id);
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while inbox.load(Ordering::SeqCst) < 2 {
        assert!(std::time::Instant::now() < deadline, "the reset's message went");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(!got.lock().unwrap()[1].contains("phone report"));
    hub.shutdown_all().await;
}

#[test]
fn gateway_unreachable_or_pool_exhausted_429_is_not_held_as_account_rate_limit() {
    let record_429 = json!({"isApiErrorMessage": true, "apiErrorStatus": 429});
    for error in [
        "API Error: Request rejected (429) · inference gateway unreachable from this machine; retrying (dial tcp 127.0.0.1:4026: connect: connection refused)",
        "API Error: Request rejected (429) · inference gateway unreachable from this machine; retrying (i/o timeout)",
        "API Error: Request rejected (429) · no non-exhausted claude accounts available",
    ] {
        assert!(!rate_limited(&record_429, error), "{error}");
    }
    assert!(rate_limited(
        &record_429,
        "API Error: Request rejected (429) · This request would exceed your account's rate limit",
    ));
    assert!(rate_limited(&record_429, "API Error: 429"));
}

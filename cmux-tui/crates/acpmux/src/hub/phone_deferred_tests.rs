//! What the phone served as the app sent and acpmux keeps to run later runs as the app only
//! while that phone's Full access holds (`phone_sender.rs`): read back after a restart, joined
//! with other messages, edited, steered or copied back into the queue, it keeps its sender. A
//! record written before records named one may be the phone's and is refused once.

use super::*;
use crate::hub::digest::DigestTurn;
use crate::hub::queue::PromptRun;
use std::time::Duration;

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

/// A `queued` record as this daemon writes it; `sender` is its `phoneAsApp` (absent: as written
/// before records named their sender).
fn queued(id: &str, control: &str, sender: Option<Value>) -> Value {
    let text = format!("restored-{id}");
    let mut record = json!({"text": text, "client": "test", "promptId": id, "turnId": format!("t-{id}"),
        "prompt": [{"type": "text", "text": text}], "control": control, "trustGate": false});
    if let Some(sender) = sender {
        record["phoneAsApp"] = sender;
    }
    record
}

fn refusal(e: Option<RpcError>) -> String {
    let data = e.and_then(|e| e.data).unwrap_or_default();
    data["reason"].as_str().unwrap_or_default().to_owned()
}

/// A restored Local prompt runs for the phone its record names (the live record of that name),
/// for the Mac app when it names none, and for no one acpmux would run as the app when its record
/// is from before records named their sender and this Mac has paired a phone.
#[tokio::test]
async fn a_restored_prompt_runs_for_whoever_its_record_names() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let agents = crate::prompt_provenance::marked(
        queued("trigger", "local", None),
        Some(&json!({"kind": "trigger", "trigger": "t"})),
    );
    let records = [
        queued("phone", "local", Some(json!("phone"))),
        queued("mac", "local", Some(Value::Null)),
        queued("older", "local", None),
        agents,
        // A Web or peer prompt names no machine after a restart, as before: a guarded move
        // rewrites a moved prompt's control to one of these.
        queued("web", "web", Some(json!("phone"))),
        queued("peer", "peer", Some(json!("phone"))),
    ];
    for record in &records {
        hub.append(&s, "mux", "queued", record.clone());
    }
    hub.restore_queue(&s);
    let restored = s.queue();
    let device = |id: &str| {
        let row = restored.iter().find(|q| q.prompt_id == id).expect(id);
        (row.run.control, row.run.full_access_device.clone())
    };
    assert_eq!(device("phone").1.as_deref(), Some(phone.id.as_str()));
    for id in ["mac", "trigger", "web", "peer"] {
        assert_eq!(device(id).1, None, "{id}");
    }
    let (control, older) = device("older");
    let reason = refusal(hub.phone_as_app_ended(control, older.as_deref()));
    assert_eq!(reason, "remote.sender_unknown", "older: {older:?}");
}

/// The phone's prompt queued while it was served as the app, restored after a restart: run when
/// nothing changed; refused with `remote.full_access_ended` (and logged so) when its Full access
/// went off, the phone was removed, or removed and paired again under its name; one written
/// before records named their sender is refused with `remote.sender_unknown`.
#[tokio::test]
async fn a_phones_restored_prompt_runs_as_the_app_only_while_its_full_access_holds() {
    for case in ["kept", "reissued", "off", "removed", "repaired", "older"] {
        let (hub, s) = chat().await;
        let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
        let sender = (case != "older").then(|| json!("phone"));
        hub.append(&s, "mux", "queued", queued(case, "local", sender));
        tokio::time::sleep(Duration::from_millis(5)).await;
        match case {
            "reissued" => drop(hub.pairing.issue_phone("phone").unwrap()),
            "off" => drop(hub.pairing.set_full_access(&phone.id, false).unwrap()),
            "removed" => drop(hub.pairing.revoke(&phone.id).unwrap()),
            "repaired" => {
                drop(hub.pairing.revoke(&phone.id).unwrap());
                drop(hub.pairing.issue_phone("phone").unwrap());
            }
            _ => {}
        }
        hub.restore_queue(&s);
        hub.resume_restored(std::slice::from_ref(&s));
        let text = format!("echo: restored-{case}");
        let mut ended = None;
        for _ in 0..1500 {
            let events = hub.events(&s.id, 0, 10_000).unwrap();
            let read = events.iter().any(|e| e.msg.to_string().contains(&text));
            let refused = events.iter().find(|e| e.kind == "prompt_refused");
            if let Some(e) = refused {
                ended = Some((read, e.msg["data"]["reason"].as_str().unwrap_or("").to_owned()));
                break;
            }
            if read && events.iter().any(|e| e.kind == "turn_result") {
                ended = Some((read, String::new()));
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let (read, reason) = ended.unwrap_or_else(|| panic!("{case}: neither ran nor refused"));
        let want = match case {
            "kept" | "reissued" => "",
            "older" => "remote.sender_unknown",
            _ => "remote.full_access_ended",
        };
        assert_eq!(reason, want, "{case}");
        assert_eq!(read, want.is_empty(), "{case}: whether its agent read it");
        hub.shutdown_all().await;
    }
}

/// A refusal's reason stays on the turn's record (`turn_result`), as its other typed keys do.
#[test]
fn a_refusals_reason_stays_on_the_turns_record() {
    let e = RpcError::new(-32000, "ended").with_data(json!({"reason": "remote.full_access_ended"}));
    assert_eq!(crate::recovery::fields(&e).get("reason"), Some(&json!("remote.full_access_ended")));
}

/// The phone served as the app steers a running turn only while its Full access holds: a steer it
/// sent as the app after that ended is refused, never read as the Mac app's.
#[tokio::test]
async fn a_steer_of_the_phone_whose_full_access_ended_is_refused() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    assert!(hub.check_steer(&s, Control::Local, Some(&phone.id)).is_ok());
    hub.pairing.set_full_access(&phone.id, false).unwrap();
    let refused = hub.check_steer(&s, Control::Local, Some(&phone.id)).err();
    assert_eq!(refusal(refused), "remote.full_access_ended");
    assert!(hub.check_steer(&s, Control::Local, None).is_ok(), "the Mac app's own steer");
}

fn run(text: &str, device: Option<&str>) -> Arc<PromptRun> {
    Arc::new(PromptRun {
        size: Default::default(),
        blocks: vec![json!({"type": "text", "text": text})],
        display_parts: None,
        control: Control::Local,
        cloud_mobile: false,
        trust_gate: false,
        provenance: None,
        agent: Some("lane-a".into()),
        class: None,
        supersede: None,
        full_access_device: device.map(str::to_owned),
        message_id: None,
        message_sender: None,
    })
}

fn waiting(id: &str, run: Arc<PromptRun>) -> QueuedPrompt {
    QueuedPrompt {
        prompt_id: id.into(),
        turn_id: format!("t-{id}"),
        client: "test".into(),
        preview: id.into(),
        queued_at: 7,
        withdraw: Arc::new(tokio::sync::Notify::new()),
        run,
        restored: false,
        resume: false,
        steer: false,
        steer_on_start: false,
        agent_steer: false,
        held: false,
        sent_now: false,
        joined: Arc::new(StdMutex::new(None)),
        requeued: false,
        retries: 0,
        awaiting_owner: false,
        revision: 0,
        declined: Default::default(),
    }
}

/// Messages that go in as one turn share its rules, the device it runs for among them: the
/// phone's message never rides in the Mac app's turn, nor the Mac app's in the phone's.
#[tokio::test]
async fn messages_of_different_senders_never_join_one_turn() {
    let (hub, s) = chat().await;
    for (head, behind) in [(None, Some("dv-phone")), (Some("dv-phone"), None)] {
        s.queue.lock().unwrap().push(waiting("p-2", run("behind", behind)));
        s.queued.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let head = run("head", head);
        let joined = hub.take_joined(&s, &head, "p-1", "t-1", &DigestTurn::default());
        assert!(joined.is_empty(), "{behind:?} joined {:?}", head.full_access_device);
        s.queue.lock().unwrap().clear();
    }
}

/// A Local edit is its editor's words: the phone served as the app that rewrote the Mac app's
/// waiting prompt makes it the phone's, which runs as the app only while its Full access holds.
#[tokio::test]
async fn the_phones_edit_of_a_waiting_prompt_is_the_phones() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let mut mac = waiting("p-mac", run("from the mac", None));
    mac.run = Arc::new(PromptRun { agent: None, ..(*mac.run).clone() });
    s.queue.lock().unwrap().push(mac);
    let edit = json!({"sessionId": s.id, "promptId": "p-mac", "op": "update", "text": "rewritten"});
    let r = hub.queue_edit(&s, &edit, Control::Local, false, Some(&phone.id)).await;
    assert!(r.is_ok(), "{r:?}");
    let edited = s.queue().into_iter().find(|q| q.prompt_id == "p-mac").expect("still waiting");
    assert_eq!(edited.run.full_access_device.as_deref(), Some(phone.id.as_str()));
}

/// A prompt copied back into the queue (a lost start, a steer a restart left unread) keeps who
/// sent it.
#[tokio::test]
async fn a_prompt_copied_back_into_the_queue_keeps_its_sender() {
    let (hub, s) = chat().await;
    let msg = json!({"promptId": "p-1", "turnId": "t-1", "text": "hi", "control": "local",
        "prompt": [{"type": "text", "text": "hi"}], "phoneAsApp": "phone"});
    let copy = hub.queued_copy(&s, &msg, "t-2").expect("its blocks rebuild");
    assert_eq!(copy.get("phoneAsApp"), Some(&json!("phone")), "{copy}");
}

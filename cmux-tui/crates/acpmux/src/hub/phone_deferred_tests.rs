//! What the phone served as the app sent and acpmux keeps to run later runs as the app only
//! while that phone's Full access holds (`phone_sender.rs`): read back after a restart, joined
//! with other messages, edited, steered or copied back into the queue, it keeps its sender. A
//! record written before records named one runs as the daemon before ran it
//! (`phone_upgrade_tests.rs`).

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
/// and for the Mac app when it names none or is from before records named their sender.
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
    // One from before records named their sender names none, as before (`phone_sender.rs`).
    for id in ["mac", "older", "trigger", "web", "peer"] {
        assert_eq!(device(id).1, None, "{id}");
    }
    assert!(restored.iter().all(|q| !q.held), "none waits held");
}

/// The phone's prompt queued while it was served as the app, restored after a restart: run when
/// nothing changed; refused with `remote.full_access_ended` (and logged so) when its Full access
/// went off, the phone was removed, or removed and paired again under its name.
#[tokio::test]
async fn a_phones_restored_prompt_runs_as_the_app_only_while_its_full_access_holds() {
    for case in ["kept", "reissued", "off", "removed", "repaired"] {
        let (hub, s) = chat().await;
        let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
        hub.append(&s, "mux", "queued", queued(case, "local", Some(json!("phone"))));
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
/// sent it as of when it was sent (`Hub::queued_copy_of`): a phone removed since, though paired
/// again under its name, is not its sender.
#[tokio::test]
async fn a_prompt_copied_back_into_the_queue_keeps_its_sender() {
    for repaired in [false, true] {
        let (hub, s) = chat().await;
        let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
        let mut steer = queued("steer", "local", Some(json!("phone")));
        steer["steer"] = json!(true);
        hub.append(&s, "mux", "user_message", steer);
        tokio::time::sleep(Duration::from_millis(5)).await;
        if repaired {
            drop(hub.pairing.revoke(&phone.id).unwrap());
            drop(hub.pairing.issue_phone("phone").unwrap());
        }
        let unread = json!({"error": {"message": crate::claude_stdio::STEER_NO_TURN}});
        hub.steer_answered_unread(&s, Some("steer"), &unread, false);
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        let copy = events.iter().find(|e| e.kind == "queued" && e.msg["promptId"] == "steer");
        let copy = copy.expect("copied back");
        // As a restart reads the copy back.
        let sender = hub.restored_phone(&copy.msg, Control::Local, copy.at);
        let ended = hub.phone_as_app_ended(Control::Local, sender.as_deref()).is_some();
        assert_eq!(ended, repaired, "repaired {repaired}: {}", copy.msg);
        hub.shutdown_all().await;
    }
}

/// A restored prompt's sender is its newest editor's, read as of that edit (`queue_restore.rs`):
/// the phone paired again that rewrote the removed one's prompt runs it as the app. An update that
/// names no sender (`transfer_out.rs`) keeps the first record's, as of that record.
#[tokio::test]
async fn a_restored_edit_is_its_editors_as_of_the_edit() {
    // The first record's sender, the update's, and whether it runs as the app no longer.
    let cases = [
        ("repaired-edit", Some(json!("phone")), Some(json!("phone")), false),
        ("repaired-unnamed", Some(json!("phone")), None, true),
        ("mac-unnamed", Some(Value::Null), None, false),
    ];
    for (case, first, update, ends) in cases {
        let (hub, s) = chat().await;
        let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
        hub.append(&s, "mux", "queued", queued(case, "local", first));
        tokio::time::sleep(Duration::from_millis(5)).await;
        drop(hub.pairing.revoke(&phone.id).unwrap());
        drop(hub.pairing.issue_phone("phone").unwrap());
        tokio::time::sleep(Duration::from_millis(5)).await;
        let mut edit = queued(case, "local", update);
        edit["text"] = json!("edited");
        hub.append(&s, "mux", "queue_updated", edit);
        hub.restore_queue(&s);
        let q = s.queue().into_iter().find(|q| q.prompt_id == case).expect(case);
        let device = q.run.full_access_device.as_deref();
        let ended = hub.phone_as_app_ended(Control::Local, device);
        assert_eq!(ended.is_some(), ends, "{case}: {device:?}");
        hub.shutdown_all().await;
    }
}

/// A Web turn's continuation runs for no machine: only the phone served as the app's Local turn
/// keeps its sender across a cut (`CutTurn::device`), as only a Local record names one after a
/// restart. Kept, a Web turn's Full-access machine would carry on a turn another Web client
/// steered since (no machine's then) as that machine's, outside the chat's asking mode. So does
/// one a restart adopted (`durable_agents` `adopted_overload.rs`) or continued from its log
/// (`phone_upgrade_tests.rs`).
#[tokio::test]
async fn a_web_turns_continuation_names_no_machine() {
    let (hub, s) = chat().await;
    {
        let mut config = hub.config.write().await;
        let root = std::fs::canonicalize(std::env::temp_dir()).unwrap();
        config.web_roots = vec![root.to_string_lossy().into_owned()];
        config.web_asking_modes.insert("fake".into(), vec!["normal".into(), "strict".into()]);
        config.auto_resume_delays_ms = Some(vec![50]);
    }
    let opts = PromptOptions {
        control: Control::Web,
        full_access_device: Some("dv-machine".into()),
        prompt_id: Some("p-cut".into()),
        ..PromptOptions::default()
    };
    let blocks = vec![json!({"type": "text", "text": "net-fail-once: build it"})];
    let first = hub.prompt_with(&s, blocks, "test", false, opts).await;
    assert!(first.is_err(), "the first send is cut: {first:?}");
    let resumed = |e: &&crate::store::EventRecord| {
        e.kind == "turn_started"
            && e.msg["promptId"].as_str().is_some_and(|p| p.starts_with("p-cut~"))
    };
    let mut started = None;
    for _ in 0..500 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        started = events.iter().find(resumed).map(|e| e.msg.clone());
        if started.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let started = started.expect("the continuation started");
    assert_eq!(started["control"], "web", "{started}");
    assert_eq!(started["device"], Value::Null, "{started}");
    hub.shutdown_all().await;
}

/// Review of #77642 at d126dfa5, F5: a continuation of the phone's cut turn that starts to wait
/// just as the person turns the phone's Full access off and the sweep runs is woken by that
/// sweep, not left asleep for its whole delay (hours at a rate limit's reset).
#[tokio::test]
async fn a_continuation_that_starts_to_wait_as_the_phone_ends_is_woken() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let wake = Arc::new(tokio::sync::Notify::new());
    let (h, id) = (hub.clone(), phone.id.clone());
    crate::hub::remote_floor::phone_sweep::set_between(Box::new(move || {
        drop(h.pairing.set_full_access(&id, false).unwrap());
        h.sweep_phone_work();
    }));
    hub.phone_wait(&s, Control::Local, Some(&phone.id), &wake);
    let woken = tokio::time::timeout(Duration::from_secs(5), wake.notified()).await;
    assert!(woken.is_ok(), "the continuation sleeps on after the phone's Full access ended");
}

/// Review of #77642 at d126dfa5, F7: the sweep reads the phone's queued prompt again under the
/// lock that takes it out. The Mac app's edit between its read and the removal made it the Mac's
/// (`edited_device`), and it stays queued, not refused.
#[tokio::test]
async fn a_prompt_the_mac_edited_as_the_sweep_ran_stays_queued() {
    let (hub, s) = chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let mut sent = waiting("p-phone", run("from the phone", Some(&phone.id)));
    sent.run = Arc::new(PromptRun { agent: None, ..(*sent.run).clone() });
    s.queue.lock().unwrap().push(sent);
    s.queued.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    drop(hub.pairing.set_full_access(&phone.id, false).unwrap());
    let (h, session) = (hub.clone(), s.clone());
    crate::hub::remote_floor::phone_sweep::set_between(Box::new(move || {
        let edit = json!({"sessionId": session.id, "promptId": "p-phone", "op": "update",
            "text": "the mac's words"});
        // The Mac app's edit, from another thread, as its request would come.
        std::thread::scope(|scope| {
            let edited = scope.spawn(|| {
                let rt =
                    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
                rt.block_on(h.queue_edit(&session, &edit, Control::Local, false, None))
            });
            edited.join().unwrap().unwrap();
        });
    }));
    hub.sweep_phone_work();
    let kept = s.queue().into_iter().find(|q| q.prompt_id == "p-phone");
    let kept = kept.expect("the Mac's edited prompt was refused");
    assert_eq!(kept.run.full_access_device, None, "the edit made it the Mac's");
    let events = hub.events(&s.id, 0, 10_000).unwrap();
    assert!(!events.iter().any(|e| e.kind == "queue_removed"), "it was taken out");
}

/// The first record of `kind` in `s`'s log that `pick` takes, within 10 s.
async fn logged(hub: &Hub, s: &Session, kind: &str, pick: impl Fn(&Value) -> bool) -> Value {
    for _ in 0..500 {
        let events = hub.events(&s.id, 0, 10_000).unwrap();
        if let Some(e) = events.iter().find(|e| e.kind == kind && pick(&e.msg)) {
            return e.msg.clone();
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("no {kind} in {} within 10 s", s.id);
}

/// The person's Stop of a chat the limit has: it parks, why "stopped".
async fn stop_parks(hub: &Arc<Hub>, s: &Arc<Session>) {
    hub.person_stop(s).await.unwrap();
    let parked = logged(hub, s, "rate_limit_parked", |_| true).await;
    assert_eq!(parked["why"], "stopped", "{parked}");
}

/// The phone's turn cut by the limit, its continuation waiting; the person's Stop parks the chat
/// and the phone's Full access ends, in either order (`stop_first`), refusing the continuation;
/// the daemon restarts; the person's prompt takes the chat back. It runs alone, without the
/// continuation's "HTTP 429" words: the refusal names the cut turn (`rate_hold.rs` `CUT_TURN`)
/// and the restart reads it back with the park (`rate_hold_restore.rs`). A hub over a store on
/// disk, opened twice: the stand-in's (`owner_phone_deferred.rs`) keeps its log in memory and
/// cannot restart.
async fn refused_across_a_restart(stop_first: bool) {
    use crate::config::{Config, ProfileSources, StoreMode};
    const LIMIT: &str =
        "API Error: Request rejected (429) · This request would exceed your account's rate limit";
    let root = tempfile::tempdir().unwrap();
    let open = || {
        let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
        let cfg =
            json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
        let mut cfg: Config = serde_json::from_value(cfg).unwrap();
        cfg.store.mode = StoreMode::Local;
        cfg.profile_sources = ProfileSources::none();
        let store = crate::store::open(&cfg.store, root.path()).unwrap();
        Hub::new(cfg, store)
    };
    let hub = open();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    hub.config.write().await.auto_resume_delays_ms = Some(vec![25; 4]);
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let opts = PromptOptions {
        control: Control::Local,
        full_access_device: Some(phone.id.clone()),
        prompt_id: Some("p-cut".into()),
        ..PromptOptions::default()
    };
    let text = format!("recover-once: {LIMIT}; Retry-After: 600");
    let cut = hub.prompt_with(&s, vec![json!({"type": "text", "text": text})], "test", false, opts);
    assert!(cut.await.is_err(), "the 429 cuts the phone's turn");
    logged(&hub, &s, "auto_resume_scheduled", |_| true).await;
    if stop_first {
        stop_parks(&hub, &s).await;
    }
    drop(hub.pairing.set_full_access(&phone.id, false).unwrap());
    hub.sweep_phone_work();
    let resumed = |m: &Value| m["promptId"].as_str().is_some_and(|p| p.starts_with("p-cut~"));
    let refused = logged(&hub, &s, "prompt_refused", resumed).await;
    assert_eq!(refused["data"]["reason"], "remote.full_access_ended", "{refused}");
    if !stop_first {
        stop_parks(&hub, &s).await;
    }
    hub.store.flush_session(&s.id).unwrap();
    hub.shutdown_all().await;
    let id = s.id.clone();
    drop((hub, s));

    // The daemon restarts: the chat comes back parked, and the person's prompt takes it back.
    let hub = open();
    let s = hub.resolve(&id).unwrap();
    hub.load_session_log(&s);
    hub.resume_queues();
    assert!(s.rate_hold.parked().is_some(), "the restart lost the park");
    let mac = vec![json!({"type": "text", "text": "from-the-mac"})];
    hub.prompt_with(&s, mac, "test", false, PromptOptions::default()).await.unwrap();
    let log = hub.events(&id, 0, 10_000).unwrap();
    let unparked = log.iter().find(|e| e.kind == "rate_limit_unparked").expect("taken back");
    assert_eq!(unparked.msg["continues"], false, "{}", unparked.msg);
    let macs = |e: &&crate::store::EventRecord| e.msg.to_string().contains("from-the-mac");
    let said = log.iter().filter(|e| e.kind == "user_message").find(macs).expect("its words");
    assert!(!said.msg.to_string().contains("HTTP 429"), "it took the refused words: {}", said.msg);
    hub.shutdown_all().await;
}

/// Review of #77642 at bd3939bf, 1: the person's Stop parked the chat, then the phone's Full
/// access ended and refused its continuation, then the daemon restarted.
#[tokio::test]
async fn the_phones_refused_continuation_stays_refused_across_a_restart() {
    refused_across_a_restart(true).await;
}

/// Review of #77642 at 911b9216, 1: the refusal came first, while the chat was held, and the
/// person's Stop parked it after. The restart reads refusals past the park's record, back to the
/// newest completed turn.
#[tokio::test]
async fn a_refusal_before_the_stop_that_parked_the_chat_stays_across_a_restart() {
    refused_across_a_restart(false).await;
}

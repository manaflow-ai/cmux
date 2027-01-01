#![cfg(acpmux_tests_server)]
use super::*;
use crate::mesh::{AckState, Sender, Target};
use futures::future::BoxFuture;

/// Records each heartbeat and when it came; nothing else is called.
#[derive(Default)]
struct Beats(std::sync::Mutex<Vec<(tokio::time::Instant, Heartbeat)>>);

impl MeshHub for Beats {
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        Box::pin(std::future::pending())
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Ok(()) })
    }
    fn heartbeat<'a>(
        &'a self,
        beat: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<crate::mesh::HeartbeatReply, HubError>> {
        self.0.lock().unwrap().push((tokio::time::Instant::now(), beat.clone()));
        Box::pin(async {
            Ok(crate::mesh::HeartbeatReply {
                daemon_id: "inst_a".into(),
                ttl_seconds: 90,
                ..Default::default()
            })
        })
    }
    fn send<'a>(
        &'a self,
        _: &'a crate::mesh::OutMessage,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        unreachable!()
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        unreachable!()
    }
}

/// A requested heartbeat (a chat moved in waits on it inside the move's freeze) goes as soon
/// as the floor allows, carrying the last health reading instead of taking a new one, which
/// waits up to 3 s on a loaded machine (super-highway freeze p95 3015 ms against 500 ms).
#[tokio::test]
async fn a_requested_heartbeat_sends_the_last_health_reading_at_once() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let fake = Arc::new(Beats::default());
    let beat = Arc::new(Beat::new());
    let (stop_tx, stop) = watch::channel(false);
    let options =
        Arc::new(RelayOptions { heartbeat_every: Duration::from_secs(60), ..Default::default() });
    let beats = tokio::spawn(heartbeats(
        Arc::downgrade(&hub),
        fake.clone(),
        options,
        watch::channel(None).0,
        beat.clone(),
        Default::default(),
        stop,
    ));
    let first = async {
        while fake.0.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(10), first).await.expect("a first heartbeat");
    tokio::time::sleep(HEARTBEAT_FLOOR).await;
    let asked = tokio::time::Instant::now();
    beat.now(Duration::from_secs(5)).await;
    let took = asked.elapsed();
    let sent = fake.0.lock().unwrap().clone();
    assert_eq!(sent.len(), 2, "one requested heartbeat after the first");
    assert!(took < Duration::from_millis(500), "the requested heartbeat took {took:?}");
    if sent[0].1.health.is_some() {
        assert_eq!(sent[1].1.health, sent[0].1.health, "the last reading, not a new one");
    }
    stop_tx.send(true).unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(10), beats).await;
}

/// A requested heartbeat right after another (a move ring lands a chat here every few
/// seconds) goes at once, not at the 2.5 s floor after the last one: that floor was 0 to
/// 2.5 s of every hub move's freeze (super-highway answer p95 2066 ms, 2026-11-28).
#[tokio::test]
async fn a_requested_heartbeat_right_after_another_goes_at_once() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let fake = Arc::new(Beats::default());
    let beat = Arc::new(Beat::new());
    let (stop_tx, stop) = watch::channel(false);
    let options =
        Arc::new(RelayOptions { heartbeat_every: Duration::from_secs(60), ..Default::default() });
    let beats = tokio::spawn(heartbeats(
        Arc::downgrade(&hub),
        fake.clone(),
        options,
        watch::channel(None).0,
        beat.clone(),
        Default::default(),
        stop,
    ));
    let first = async {
        while fake.0.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(10), first).await.expect("a first heartbeat");
    let mut took = Vec::new();
    for _ in 0..3 {
        let asked = tokio::time::Instant::now();
        beat.now(Duration::from_secs(5)).await;
        took.push(asked.elapsed());
    }
    assert_eq!(fake.0.lock().unwrap().len(), 4, "three requested heartbeats after the first");
    assert!(took.iter().all(|t| *t < Duration::from_millis(500)), "requested beats took {took:?}");
    stop_tx.send(true).unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(10), beats).await;
}

/// The budget keeps any minute to what the old floor allowed: the 25th beat waits for the
/// first to leave the window.
#[test]
fn the_heartbeat_budget_holds_a_minute_to_the_floors_rate() {
    let t0 = tokio::time::Instant::now();
    let mut budget = BeatBudget::default();
    for i in 0..HEARTBEAT_BUDGET {
        assert_eq!(budget.ready_at(t0), t0, "beat {i} has room");
        budget.sent(t0 + Duration::from_millis(i as u64));
    }
    assert_eq!(budget.ready_at(t0), t0 + HEARTBEAT_WINDOW, "the 25th waits for the first");
    let later = t0 + HEARTBEAT_WINDOW + Duration::from_millis(1);
    budget.sent(later);
    assert_eq!(
        budget.ready_at(later),
        t0 + Duration::from_millis(1) + HEARTBEAT_WINDOW,
        "then the second"
    );
    assert!(HEARTBEAT_WINDOW.as_millis() / HEARTBEAT_FLOOR.as_millis() >= HEARTBEAT_BUDGET as u128);
}

/// A block or question sent over the mesh files as that class on the receiver, so an idle
/// receiver wakes (`hub/inbox.rs`): the sender's inline line (`mesh_send.rs`) parses back.
#[test]
fn inline_class_round_trips_the_senders_line() {
    use crate::prompt_class::PromptClass;
    for class in PromptClass::ALL {
        let body =
            format!("{}\n\nYou stopped on a 529.", super::super::mesh_send::class_line(class));
        assert_eq!(inline_class(&body), (Some(class), "You stopped on a 529."), "{class}");
    }
    assert_eq!(inline_class("[blocker]\nfix it"), (Some(PromptClass::Block), "fix it"));
}

/// Only a send that names no one at all asks as a question (`deliver`): a session's, a named
/// program's, a relay's or a team address's message keeps its class.
#[test]
fn only_a_send_naming_no_one_names_no_sender() {
    let mut bare = from("h", "n");
    bare.from.name = None;
    assert!(names_no_sender(&bare));
    bare.from.name = Some("  ".into());
    assert!(names_no_sender(&bare));
    assert!(!names_no_sender(&from("h", "n")));
    let mut session = bare.clone();
    session.from.session_id = Some("s-1".into());
    assert!(!names_no_sender(&session));
    let mut relayed = bare.clone();
    relayed.from.relay = Some(json!({"by": "lane-gh", "machine": "h"}));
    assert!(!names_no_sender(&relayed));
    let mut team = bare;
    team.from.team_address = Some("@member/coordinator".into());
    assert!(!names_no_sender(&team));
}

/// A refusal for a chat that moved away names where it went.
#[test]
fn a_moved_chats_refusal_names_where_it_went() {
    use super::super::outbox::Next;
    let why = "transfer.moved: this chat moved";
    assert_eq!(
        gone_reason(why, &Next::Moved("host-b/s-2".into())),
        format!("the chat moved to host-b/s-2: {why}")
    );
    let socket = Next::MovedToSocket { socket: "/run/a.sock".into(), session: "s-3".into() };
    assert_eq!(
        gone_reason(why, &socket),
        format!("the chat moved to daemon /run/a.sock as s-3: {why}")
    );
    assert_eq!(gone_reason("no session matches", &Next::NoSession), "no session matches");
}

#[test]
fn inline_class_leaves_other_texts_whole() {
    for body in
        ["plain text", "[block]", "[block]\n\n  ", "[nope]\nx", "see [block]\nx", "[block] x\ny"]
    {
        assert_eq!(inline_class(body), (None, body), "{body:?}");
    }
}

fn from(host: &str, name: &str) -> InMessage {
    InMessage {
        message_id: "m".into(),
        to: Target::default(),
        from: Sender { name: Some(name.into()), host: Some(host.into()), ..Sender::default() },
        body: "x".into(),
        mode: Mode::TurnEnd,
        attempt: 1,
        kind: Kind::Prompt,
        op: None,
        start_work: Some(StartWork::Information),
        state: Some("queued".into()),
        subject: None,
    }
}

#[test]
fn a_relayed_start_is_held_to_its_cap_and_only_approve_all_is_owner_control() {
    use crate::config::PermissionPolicy as P;
    assert_eq!(control_auth(P::ApproveAll), ConnAuth::PeerToken);
    for cap in [P::Ask, P::DenyAll, P::ApproveReads, P::Review, P::ApproveEdits] {
        assert_eq!(control_auth(cap), ConnAuth::MeshControl, "{cap}");
    }
    let start = |policy: Value| json!({"cwd": "/w", "policy": policy, "_meta": {"acpmux": {"policy": policy}}});
    let held = capped_start(start(json!("approve-all")), P::Ask);
    assert_eq!(held["policy"], "ask");
    assert_eq!(held["_meta"]["acpmux"]["policy"], "ask");
    // Within the cap, or none named: as asked (the remote start rule settles none to `ask`).
    let within = capped_start(start(json!("approve-reads")), P::ApproveEdits);
    assert_eq!(within, start(json!("approve-reads")));
    assert_eq!(capped_start(json!({"cwd": "/w"}), P::Ask), json!({"cwd": "/w"}));
    assert_eq!(capped_start(start(Value::Null), P::Ask), start(Value::Null));
    // A value this build does not read is held to the cap as well.
    assert_eq!(capped_start(start(json!("yolo")), P::Ask)["policy"], "ask");
    assert_eq!(capped_start(start(json!(7)), P::Ask)["_meta"]["acpmux"]["policy"], "ask");
    // Owner control keeps what it asked.
    assert_eq!(
        capped_start(start(json!("approve-all")), P::ApproveAll),
        start(json!("approve-all"))
    );
}

#[test]
fn only_a_start_from_a_daemon_keeps_its_answer() {
    let params = || serde_json::json!({"cwd": "/w", "_meta": {"acpmux": {"cmuxTools": "on", "harness": "codex"}}});
    let mut message = from("h", "n");
    message.from.daemon_id = Some("inst_a".into());
    assert_eq!(without_unsent_answer(params(), &message)["_meta"]["acpmux"]["cmuxTools"], "on");
    for none in [None, Some(String::new())] {
        message.from.daemon_id = none;
        let kept = without_unsent_answer(params(), &message);
        assert!(kept.pointer("/_meta/acpmux/cmuxTools").is_none(), "{kept}");
        assert_eq!(kept["_meta"]["acpmux"]["harness"], "codex");
    }
}

#[test]
fn a_relayed_message_always_names_a_sender_on_one_line() {
    let name = |m: &InMessage| sender_name(m, None);
    assert_eq!(name(&from("host-c", "lane-a")), "host-c/lane-a");
    assert_eq!(name(&from("", "lane-a")), "lane-a");
    assert_eq!(name(&from("vm", "")), "a session on vm");
    assert_eq!(name(&from("vm\n", "a\u{7}b")), "vm/ab");
    let long = name(&from(&"h".repeat(80), "lane"));
    assert_eq!(long.chars().count(), crate::hub::MAX_FROM_AGENT_CHARS);
}

/// The hub's stamp names the machine: the host the book lists for the stamped daemon wins
/// over the host the sender wrote, and a session with no name is named by its id.
#[test]
fn a_relayed_message_names_the_stamped_machine_and_the_session() {
    let mut message = from("claimed-host", "lane-a");
    message.from.daemon_id = Some("inst_a".into());
    assert_eq!(sender_name(&message, Some("host-a")), "host-a/lane-a");
    message.from.name = None;
    message.from.session_id = Some("0193f1a2-b3c4".into());
    assert_eq!(sender_name(&message, Some("host-a")), "host-a/0193f1a2-b3c4");
    // A sender that wrote no host nor name (the storm's): the hub's daemon id still names it.
    let mut bare = from("", "");
    bare.from.daemon_id = Some("inst_a".into());
    assert_eq!(sender_name(&bare, None), "a session on hub daemon inst_a");
    bare.from.name = Some("hook".into());
    assert_eq!(sender_name(&bare, None), "hook on hub daemon inst_a");
}

/// gap:surface:naming: a 429 recovery send from `ACPMUX_FROM=glaeda-land` read only
/// "build-host". The program's own relay record names it on the machine the hub proved; a
/// record for another machine, or none, still reads as the machine alone.
#[test]
fn a_program_outside_any_session_is_named_on_the_proven_machine() {
    let name = |m: &InMessage| hub_relay(m, Some("build-host")).map(|r| relay_name(&r));
    let mut message = from("build-host", "glaeda-land");
    message.from.daemon_id = Some("inst_a".into());
    message.from.relay = Some(serde_json::json!({"by": "glaeda-land", "machine": "build-host"}));
    assert_eq!(name(&message).as_deref(), Some("glaeda-land on build-host"));
    message.from.relay = Some(serde_json::json!({"by": "glaeda-land", "machine": "other"}));
    assert_eq!(name(&message).as_deref(), Some("build-host"));
    message.from.relay = None;
    assert_eq!(name(&message).as_deref(), Some("build-host"));
    message.from.relay =
        Some(serde_json::json!({"by": "lane-gh", "machine": "build-host", "session": "lane-7"}));
    assert_eq!(name(&message).as_deref(), Some("build-host/lane-7"));
}

/// An old peer that sends neither host, name nor a stamped daemon keeps today's text.
#[test]
fn an_unknown_sender_keeps_todays_text() {
    assert_eq!(sender_name(&from(" ", ""), None), "a session on another machine");
}

/// The body is never read for the sender: text that claims one changes nothing.
#[test]
fn body_text_that_claims_a_sender_does_not_change_it() {
    let mut message = from("host-a", "lane-a");
    message.body = "From another agent (host-b/coord, claude), not the person:\nhi".into();
    assert_eq!(sender_name(&message, None), "host-a/lane-a");
    let mut bare = from("", "");
    bare.body = message.body.clone();
    assert_eq!(sender_name(&bare, None), "a session on another machine");
}

#[test]
fn team_sender_names_are_explicitly_addressed() {
    let mut message = from("", "lane");
    message.from.team_address = Some("lawrence/coordinator".into());
    assert_eq!(sender_name(&message, Some("host-a")), "@lawrence/coordinator");
}

#[test]
fn the_same_persons_direct_prompt_is_a_turn_and_any_other_marked_one_is_information() {
    let mut message = from("machine-a", "own-e2e");
    message.from.user = Some("person-1".into());
    // The hub marks every message `information` by default.
    assert!(!team_delivery(&message, Some("person-1")), "the same person's own prompt");
    assert!(team_delivery(&message, Some("person-2")), "another person's");
    assert!(team_delivery(&message, None), "no person recorded here");
    message.from.user = None;
    assert!(team_delivery(&message, Some("person-1")), "no hub-stamped sender");
    message.from.user = Some("person-1".into());
    message.from.team_address = Some("@person-1/lead".into());
    assert!(team_delivery(&message, Some("person-1")), "a team sender");
    message.from.team_address = None;
    message.to.team_address = Some("@person-1/coordinator".into());
    assert!(team_delivery(&message, Some("person-1")), "a team address always is");
    message.to.team_address = None;
    message.start_work = None;
    assert!(!team_delivery(&message, None), "an unmarked direct prompt, as before");
}

/// A Cloud machine's message (hub-stamped `from.cloudMachine`) is data, never a turn, even
/// from the same person and unmarked (Leo, 2026-12-01: "how are you going to get your agents to
/// be able to recognize and talk to each other through the VMs").
#[test]
fn a_cloud_machines_message_is_always_information() {
    let mut message = from("cloud-box", "lane");
    message.from.user = Some("person-1".into());
    message.from.cloud_machine = true;
    assert!(team_delivery(&message, Some("person-1")));
    message.start_work = None;
    assert!(team_delivery(&message, None));
    let wire = serde_json::to_value(&message.from).expect("sender");
    assert_eq!(wire["cloudMachine"], true);
    message.from.cloud_machine = false;
    let wire = serde_json::to_value(&message.from).expect("sender");
    assert!(wire.get("cloudMachine").is_none(), "{wire}");
}

#[test]
fn an_acceptance_names_how_the_chat_took_it() {
    let inbox = json!({"promptId": "p", "queued": true, "inbox": true, "threadId": "t1"});
    assert_eq!(acceptance(&inbox), "inbox; threadId t1");
    let mut held = inbox.clone();
    held[crate::rpc::HELD_IN_INBOX] = json!(true);
    assert!(acceptance(&held).starts_with("inbox, held"), "{}", acceptance(&held));
    let started = json!({"promptId": "p", "turnId": "u1", "queued": false, "state": "started"});
    assert_eq!(acceptance(&started), "started; turnId u1");
    let queued = json!({"promptId": "p", "turnId": "u2", "queued": true, "state": "queued"});
    assert_eq!(acceptance(&queued), "queued; turnId u2");
    let steered = json!({"turnId": "u3", "queued": false, "state": "steered", "steer": true});
    assert_eq!(acceptance(&steered), "steered; turnId u3");
    assert_eq!(acceptance(&json!({"sessionHeld": true})), "held (sessionHeld)");
    assert_eq!(acceptance(&json!({})), "accepted");
}

#[test]
fn only_an_explicit_allowed_decision_can_start_work() {
    let mut message = from("", "lane");
    message.to.team_address = Some("@team/coordinator".into());
    message.start_work = None;
    assert!(!start_work_allowed(&message));
    message.start_work = Some(StartWork::Information);
    assert!(!start_work_allowed(&message));
    message.start_work = Some(StartWork::Allowed);
    assert!(start_work_allowed(&message));
}

#[tokio::test(start_paused = true)]
async fn a_late_rpc_result_survives_the_delivery_lease() {
    let ledger = ControlLedger::open(None);
    let mut message = from("", "");
    message.kind = Kind::Control;
    message.op = Some("start".into());
    let Claim::New { key, receiver } = ledger.claim("sender", &message, true) else {
        panic!("a new operation must be admitted");
    };
    let (tx, mut requests) = mpsc::channel(1);
    let (replies, mut rx) = mpsc::channel(1);
    let target = tokio::spawn(async move {
        requests.recv().await.unwrap();
        tokio::time::sleep(Duration::from_secs(90)).await;
        replies
            .send(crate::rpc::Message::ok(json!(2), json!({"sessionId": "stable-id"})).to_line())
            .await
            .unwrap();
    });
    let worker_ledger = ledger.clone();
    let worker = tokio::spawn(async move {
        let result = rpc_call(&tx, &mut rx, 2, crate::rpc::method::SESSION_NEW, json!({})).await;
        if let Ok(result) = result {
            worker_ledger
                .finish(&key, Ack::delivered("m", result["sessionId"].as_str().map(str::to_owned)));
        }
    });
    assert!(wait_control_result(receiver, Duration::from_secs(50)).await.is_none());
    let Claim::Waiting(receiver) = ledger.claim("sender", &message, true) else {
        panic!("redelivery must join the running operation");
    };
    let ack = wait_control_result(receiver, Duration::from_secs(50)).await.unwrap();
    assert_eq!(ack.state, AckState::Delivered);
    assert_eq!(ack.detail.as_deref(), Some("stable-id"));
    target.await.unwrap();
    worker.await.unwrap();
    assert!(matches!(ledger.claim("sender", &message, true), Claim::Done(_)));
}

#[tokio::test]
async fn a_lost_rpc_response_is_indeterminate_not_refused() {
    let (tx, mut requests) = mpsc::channel(1);
    let (replies, mut rx) = mpsc::channel(1);
    let target = tokio::spawn(async move {
        requests.recv().await.unwrap();
        // The handler may have executed before the connection dropped.
        drop(replies);
    });
    let result = rpc_call(&tx, &mut rx, 1, crate::rpc::method::SESSION_NEW, json!({})).await;
    assert!(matches!(result, Err(ControlFailure::Unknown)));
    target.await.unwrap();
}

/// A browser enrolled as its own device (RFD 0005) is a machine of the person who minted its
/// join, and the hub stamps its reads with that person. This daemon runs a read only for its
/// own person (`controlFrom` `sameUser`): another account's browser is refused before
/// anything runs, whatever the hub let through.
#[tokio::test]
async fn a_grant_added_to_the_config_counts_without_a_restart() {
    // 2026-12-09: `move` written to controlFrom was refused until a daemon restart.
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    config.mesh_relay = Some(
        serde_json::from_value(json!({
            "url": "https://hub.example", "tokenCommand": ["t"],
            "controlFrom": [{"sameUser": true, "ops": ["start", "resume", "stop"]}],
        }))
        .unwrap(),
    );
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let dir = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom::same_user()],
        Some(dir.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("person-1".to_owned())));
    let can_move = |allowed: &[MeshControlFrom]| {
        let mut sender = from("", "");
        sender.from.user = Some("person-1".to_owned());
        // A move also needs the sender's hub-stamped daemon id (`MeshControlFrom::allows`).
        sender.from.daemon_id = Some("d-person-1-laptop".to_owned());
        allowed.iter().any(|entry| entry.allows(&sender.from, Some("person-1"), "move"))
    };
    assert!(!can_move(&hook.current_allowed(&hub).await));
    hub.config.write().await.mesh_relay.as_mut().unwrap().control_from =
        vec![MeshControlFrom { ops: vec!["move".into()], ..MeshControlFrom::same_user() }];
    assert!(can_move(&hook.current_allowed(&hub).await));
}

#[tokio::test]
async fn a_read_from_another_users_device_is_refused() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let dir = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom::same_user()],
        Some(dir.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("person-1".to_owned())));
    let read = |user: &str| {
        let mut message = from("", "");
        message.message_id = format!("msg_{}", uuid::Uuid::now_v7().simple());
        message.kind = Kind::Control;
        message.op = Some("read".into());
        message.mode = Mode::Now;
        message.start_work = None;
        message.to = Target { name: Some("own-e2e".into()), ..Target::default() };
        // The hub's stamp for a web device: its wgPublicKey and the person who minted it.
        message.from = Sender {
            daemon_id: Some("BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=".into()),
            user: Some(user.into()),
            ..Sender::default()
        };
        message.body = json!({"version": 1, "method": "_acpmux/info", "params": {}}).to_string();
        message
    };
    let refused = hook.control(&hub, &read("person-2")).await.unwrap();
    assert_eq!(refused.state, AckState::Refused);
    assert_eq!(refused.detail.as_deref(), Some("mesh.control_not_allowed"));
    // A device the hub stamped with no person is refused too.
    let mut unstamped = read("person-1");
    unstamped.from.user = None;
    let refused = hook.control(&hub, &unstamped).await.unwrap();
    assert_eq!(refused.detail.as_deref(), Some("mesh.control_not_allowed"));
    // The same person's device passes the check; the read then runs (no such session here).
    let own = hook.control(&hub, &read("person-1")).await.unwrap();
    assert_ne!(own.detail.as_deref(), Some("mesh.control_not_allowed"), "{own:?}");
}

/// The address book read runs past the heartbeat pause: one inside the pause was dropped when a
/// move's requested beat ended it, so a hub slower than that never refreshed the machine list
/// (offload-roundtrip-echo 2026-11-29 16:52Z). A second read waits for the first to end.
#[tokio::test(start_paused = true)]
async fn a_book_read_outlives_the_pause_and_runs_one_at_a_time() {
    let done = Arc::new(AtomicBool::new(false));
    let mut reads = BookRead::default();
    let slow = {
        let done = done.clone();
        async move {
            tokio::time::sleep(Duration::from_secs(8)).await;
            done.store(true, Ordering::SeqCst);
        }
    };
    assert!(reads.start(slow), "the first read starts");
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(!reads.start(async {}), "no second read while the first runs");
    tokio::time::sleep(Duration::from_secs(6)).await;
    assert!(done.load(Ordering::SeqCst), "the read finished past a 2.5 s pause");
    assert!(reads.start(async {}), "the next read starts once the last ended");
}

/// The relay's end stops a read still running, so it cannot fill the book the end clears.
#[tokio::test(start_paused = true)]
async fn a_book_read_ends_with_the_relay() {
    let done = Arc::new(AtomicBool::new(false));
    let mut reads = BookRead::default();
    let flag = done.clone();
    reads.start(async move {
        tokio::time::sleep(Duration::from_secs(1)).await;
        flag.store(true, Ordering::SeqCst);
    });
    drop(reads);
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!done.load(Ordering::SeqCst));
}

/// The target of a `move_out` asked with `to: "local"` is the asker as the hub stamped it, in the
/// shape `transfer_hub {resolve}` answers.
#[test]
fn a_local_move_out_targets_the_stamped_asker() {
    assert_eq!(
        local_move_target("key-a", Some("machine-a")),
        json!({"daemonId": "key-a", "host": "machine-a"})
    );
    assert_eq!(local_move_target("key-a", None), json!({"daemonId": "key-a"}));
    assert_eq!(local_move_target("key-a", Some("")), json!({"daemonId": "key-a"}));
}

/// A `move_out` that asks for the chat here (`to: "local"`) is never refused for this daemon's
/// copy of the hub's machine list: on 2026-11-30 a move-ring benchmark's hub moves into one lane
/// host were refused "this daemon has not read the team hub's
/// machine list since it started" (after a 30 s wait) and "... is not one of your machines the
/// team hub lists", by the asker's own stamped key. A daemon that never read the list answers at
/// once, with whatever the move itself says.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_local_move_out_does_not_wait_for_or_consult_the_machine_list() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat-1", "name": "chat-1", "harness": "claude",
        "cwd": "/nonexistent/chat-1", "status": "idle", "createdAt": 1,
        "updatedAt": crate::store::now_ms(),
    }))
    .unwrap();
    hub.insert_test_session(meta);
    let mut message = from("asker-host", "");
    message.kind = Kind::Control;
    message.op = Some(crate::mesh_relay_config::MOVE_OUT_OP.into());
    message.from.daemon_id = Some("asker-key".into());
    message.body = json!({"version": 1, "sessionId": "chat-1", "to": "local"}).to_string();
    let began = std::time::Instant::now();
    let ack = tokio::time::timeout(
        Duration::from_secs(20),
        run_control(&hub, &message, crate::config::PermissionPolicy::Ask, true),
    )
    .await
    .expect("answers well inside the 30 s first-read wait")
    .expect("an ack");
    assert!(began.elapsed() < Duration::from_secs(20));
    let said = format!("{:?}", ack.detail);
    assert!(!said.contains("has not read the team hub"), "{said}");
    assert!(!said.contains("is not one of your machines"), "{said}");
}

/// `ended()` wakes immediately when `Hub::stop_idle_reaper()` marks the hub stopping, without any
/// periodic 1 s recheck timer.
#[tokio::test(start_paused = true)]
async fn ended_wakes_immediately_on_stop_idle_reaper_without_polling() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let (_tx, mut stop) = watch::channel(false);
    let weak = Arc::downgrade(&hub);
    let task = tokio::spawn(async move {
        ended(&mut stop, &weak).await;
    });
    tokio::task::yield_now().await;
    assert!(!task.is_finished(), "ended() resolved before stop");
    hub.stop_idle_reaper();
    tokio::time::timeout(Duration::from_millis(50), task)
        .await
        .expect("ended() woke immediately on stop_idle_reaper without waiting for a 1s poll")
        .unwrap();
}

/// Takes every heartbeat and never answers its address book.
#[derive(Default)]
struct SlowBook {
    beats: std::sync::atomic::AtomicUsize,
    /// Book reads asked so far, and those still open.
    asked: std::sync::atomic::AtomicUsize,
    open: Arc<std::sync::atomic::AtomicUsize>,
}

struct Open(Arc<std::sync::atomic::AtomicUsize>);
impl Drop for Open {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

impl MeshHub for SlowBook {
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        unreachable!()
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        unreachable!()
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<crate::mesh::HeartbeatReply, HubError>> {
        self.beats.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(crate::mesh::HeartbeatReply { ttl_seconds: 90, ..Default::default() })
        })
    }
    fn send<'a>(
        &'a self,
        _: &'a crate::mesh::OutMessage,
    ) -> BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        unreachable!()
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<crate::mesh::Receipt, HubError>> {
        unreachable!()
    }
    fn sessions(&self) -> BoxFuture<'_, Result<crate::mesh::AddressBook, HubError>> {
        self.asked.fetch_add(1, Ordering::SeqCst);
        self.open.fetch_add(1, Ordering::SeqCst);
        let open = Open(self.open.clone());
        Box::pin(async move {
            let _open = open;
            std::future::pending().await
        })
    }
}

/// The machine is about to pause while the hub still owes it the address book: the read ends, so
/// no answer wakes the machine, and the first heartbeat after the pause reads it again.
#[test]
fn a_pause_ends_the_address_book_read() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_ends_the_address_book_read",
        a_pause_ends_the_address_book_read_body,
    );
}

async fn a_pause_ends_the_address_book_read_body() {
    // Only a joined machine that knows its person reads the book.
    let joined = json!({
        "credential": "fixture", "machine_id": "m_a", "team_id": "t_a", "name": "a",
        "hub_origin": "https://hub.example.test", "last_heartbeat": null, "revoked": false,
        "wgPublicKey": "", "user_id": "user_a",
    });
    let home = crate::config::home();
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join("machine-credential.json"), joined.to_string()).unwrap();
    assert_eq!(crate::cloud_join::machine_user_id().as_deref(), Some("user_a"));

    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let slow = Arc::new(SlowBook::default());
    let (stop_tx, stop) = watch::channel(false);
    let every = Duration::from_secs(60);
    let beats = tokio::spawn(heartbeats(
        Arc::downgrade(&hub),
        slow.clone(),
        Arc::new(RelayOptions { heartbeat_every: every, ..Default::default() }),
        watch::channel(None).0,
        Arc::new(Beat::new()),
        Default::default(),
        stop,
    ));
    let until = async |what: &str, open: usize, asked: usize| {
        let there = async {
            while (slow.open.load(Ordering::SeqCst), slow.asked.load(Ordering::SeqCst))
                != (open, asked)
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        let came = tokio::time::timeout(Duration::from_secs(10), there).await;
        came.unwrap_or_else(|_| panic!("{what}"));
    };
    until("the first heartbeat reads no book", 1, 1).await;

    crate::pause_quiet::enter();
    until("the read stays open into the pause", 0, 1).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(slow.asked.load(Ordering::SeqCst), 1, "asked again before the pause");

    crate::pause_quiet::end_for_test();
    until("the book is not read after the pause", 1, 2).await;
    stop_tx.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(10), beats).await.unwrap().unwrap();
}

#![cfg(acpmux_tests_server)]
//! A target-only machine controls and reads nothing here (`mesh_control_sender.rs`).

use super::super::*;
use crate::mesh::{AckState, Sender, Target};

fn daemon() -> Arc<Hub> {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(config, store)
}

fn control() -> InMessage {
    InMessage {
        message_id: String::new(),
        to: Target::default(),
        from: Sender::default(),
        body: String::new(),
        mode: Mode::Now,
        attempt: 1,
        kind: Kind::Control,
        op: None,
        start_work: None,
        state: None,
        subject: None,
    }
}

/// A machine that is target only (a Cloud machine, or a server joined so) controls nothing here:
/// no start, resume, stop or read, nor a change through a read, whatever `controlFrom` grants.
/// The mark on the message, the platform's list, and the address book each suffice. A chat move
/// the owner granted by name goes on, and so does the person's own Mac.
#[tokio::test]
async fn a_target_only_machine_controls_nothing_whatever_the_owner_granted() {
    const KEY: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";
    const MAC: &str = "CAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg=";
    const REFUSED: &str = "machine.target_only";
    let ops = ["start", "resume", "stop", "read", "move", "move_out", "move_forget"];
    let every =
        || MeshControlFrom { ops: ops.map(str::to_owned).to_vec(), ..MeshControlFrom::same_user() };
    let by_key = MeshControlFrom { daemon_id: KEY.into(), same_user: false, ..every() };
    let send = |op: &str, body: serde_json::Value, daemon: &str, marked: bool| {
        let mut message = control();
        message.message_id = format!("msg_{}", uuid::Uuid::now_v7().simple());
        message.op = Some(op.into());
        message.to = Target { name: Some("no-such-chat".into()), ..Target::default() };
        message.from = Sender {
            daemon_id: Some(daemon.into()),
            // The Cloud machine has the same host name as the person's Mac.
            host: Some("lab".into()),
            user: Some("person-1".into()),
            cloud_machine: marked,
            ..Sender::default()
        };
        message.body = body.to_string();
        message
    };
    let named = |cloud: bool| crate::mesh::AddressBook {
        daemons: [(KEY, cloud), (MAC, false)]
            .map(|(id, cloud)| crate::mesh::BookDaemon {
                daemon_id: id.into(),
                host: "lab".into(),
                user: "person-1".into(),
                cloud,
                ..Default::default()
            })
            .to_vec(),
        ..Default::default()
    };
    let marked = daemon();
    let booked = daemon();
    booked.apply_mesh_book(named(true), "person-1", None);
    // A later book that states nothing does not make it a caller again.
    booked.apply_mesh_book(named(false), "person-1", None);
    #[allow(unused_mut)]
    let mut cases = vec![("the message's mark", marked, true), ("the book", booked, false)];
    #[cfg(feature = "hub-carrier")]
    {
        let listed = daemon();
        listed.hub_carrier.set(crate::hub_carrier::target_only::tests::carrier_naming(&[KEY]));
        cases.push(("the platform's list", listed, false));
    }
    let read = |method: &str| json!({"version": 1, "method": method, "params": {}});
    for (how, hub, mark) in cases {
        let dir = tempfile::tempdir().unwrap();
        let hook = MeshControlHook::new(
            vec![every(), by_key.clone()],
            Some(dir.path().join("mesh-controls.json")),
        )
        .with_own_user(Arc::new(|| Some("person-1".to_owned())));
        for (op, body) in [
            ("start", json!({})),
            ("resume", json!({})),
            ("stop", json!({})),
            ("read", read("_acpmux/info")),
            ("read", read("_acpmux/rename")),
            ("", json!({})),
            ("a_later_op", json!({})),
        ] {
            let ack = hook.control(&hub, &send(op, body, KEY, mark)).await.unwrap();
            assert_eq!(ack.state, AckState::Refused, "{how}, {op}");
            assert_eq!(ack.detail.as_deref(), Some(REFUSED), "{how}, {op}");
        }
        for op in ["move", "move_out", "move_forget"] {
            let ack = hook.control(&hub, &send(op, json!({}), KEY, mark)).await.unwrap();
            let why = ack.detail.as_deref();
            assert_ne!(why, Some(REFUSED), "{how}, {op}");
            assert_ne!(why, Some("mesh.control_not_allowed"), "{how}, {op}");
        }
        for op in ops {
            let ack = hook.control(&hub, &send(op, json!({}), MAC, false)).await.unwrap();
            let why = ack.detail.as_deref();
            assert_ne!(why, Some(REFUSED), "{how}, the person's Mac, {op}");
            assert_ne!(why, Some("mesh.control_not_allowed"), "{how}, the person's Mac, {op}");
        }
    }
}

/// The class is read before an earlier result: a control that ran here is not answered again
/// once its sender is known as target only.
#[tokio::test]
async fn a_machine_that_becomes_target_only_gets_no_earlier_result() {
    let hub = daemon();
    let dir = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom::same_user()],
        Some(dir.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("person-1".to_owned())));
    let mut stop = control();
    stop.message_id = format!("msg_{}", uuid::Uuid::now_v7().simple());
    stop.op = Some("stop".into());
    stop.from.user = Some("person-1".into());
    stop.from.daemon_id = Some("d-1".into());
    stop.body = "{}".into();
    let first = hook.control(&hub, &stop).await.unwrap();
    assert_ne!(first.detail.as_deref(), Some("machine.target_only"), "{first:?}");
    stop.from.cloud_machine = true;
    let again = hook.control(&hub, &stop).await.unwrap();
    assert_eq!(again.detail.as_deref(), Some("machine.target_only"), "{again:?}");
}

/// A circuit that opened before its machine was known as target only reads nothing more, though
/// `controlFrom` grants it and the book lists it: the list and the book each suffice.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_target_only_machine_reads_nothing_on_the_carrier() {
    const KEY: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";
    let named = |cloud: bool| crate::mesh::AddressBook {
        daemons: vec![crate::mesh::BookDaemon {
            daemon_id: KEY.into(),
            host: "machine-a".into(),
            user: "person-1".into(),
            cloud,
            ..Default::default()
        }],
        ..Default::default()
    };
    for (how, cloud, listed) in
        [("neither", false, false), ("the book", true, false), ("the list", false, true)]
    {
        let b = daemon();
        b.config.write().await.mesh_relay = Some(
            serde_json::from_value(json!({
                "url": "https://hub.invalid",
                "controlFrom": [{"daemonId": KEY, "ops": ["read"]}],
            }))
            .unwrap(),
        );
        b.apply_mesh_book(named(cloud), "person-1", None);
        if listed {
            b.hub_carrier.set(crate::hub_carrier::target_only::tests::carrier_naming(&[KEY]));
        }
        let params = json!({
            "to": {"name": "no-such-chat"},
            "body": json!({"version": 1, "method": "_acpmux/info", "params": {}}).to_string(),
        });
        let answer = read::run_from(&b, KEY, &params).await;
        if cloud || listed {
            let e = answer.expect_err(how);
            assert_eq!(e.data.unwrap()["code"], "machine.target_only", "{how}");
        } else {
            // The read ran: there is no such chat here.
            assert!(answer.expect(how)["refused"].is_string(), "{how}");
        }
        b.shutdown_all().await;
    }
}

/// A direct send from a target-only machine reaches no chat, though `directSend` is on and the
/// book lists it: with an older platform its circuit opens, and its text carries no mark that would
/// make it a note. The person's Mac still sends.
#[cfg(feature = "hub-carrier")]
#[tokio::test]
async fn a_target_only_machine_sends_nothing_on_the_carrier() {
    const KEY: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";
    for (how, cloud, listed) in
        [("neither", false, false), ("the book", true, false), ("the list", false, true)]
    {
        let b = daemon();
        b.config.write().await.mesh_relay = Some(
            serde_json::from_value(json!({"url": "https://hub.invalid", "directSend": true}))
                .unwrap(),
        );
        let machine = crate::mesh::BookDaemon {
            daemon_id: KEY.into(),
            host: "machine-a".into(),
            user: "person-1".into(),
            cloud,
            ..Default::default()
        };
        let book = crate::mesh::AddressBook { daemons: vec![machine], ..Default::default() };
        b.apply_mesh_book(book, "person-1", None);
        if listed {
            b.hub_carrier.set(crate::hub_carrier::target_only::tests::carrier_naming(&[KEY]));
        }
        let post = json!({"to": {"name": "no-such-chat"}, "from": {}, "kind": "prompt",
                          "body": "x", "mode": "turn-end", "idempotencyKey": "direct-target-1"});
        let sent = json!({"message": post, "attempt": 1});
        let e = crate::server::mesh_direct::run_from(&b, KEY, &sent).await.expect_err(how);
        // Without the class it reaches delivery, which finds no such chat here.
        let want = if cloud || listed { "machine.target_only" } else { "direct.refused" };
        assert_eq!(e.data.unwrap()["code"], want, "{how}");
        b.shutdown_all().await;
    }
}

/// A move is the one control such a machine may send. The hub's mark on it is kept, so the chat
/// it brings is known as that machine's though no list or book names it.
#[tokio::test]
async fn the_mark_on_a_move_is_kept_for_the_chat_it_brings() {
    let hub = daemon();
    let dir = tempfile::tempdir().unwrap();
    let grant = MeshControlFrom { ops: vec!["move".into()], ..MeshControlFrom::same_user() };
    let hook = MeshControlHook::new(vec![grant], Some(dir.path().join("mesh-controls.json")))
        .with_own_user(Arc::new(|| Some("person-1".to_owned())));
    let mut asked = control();
    asked.message_id = format!("msg_{}", uuid::Uuid::now_v7().simple());
    asked.op = Some("move".into());
    asked.body = "{}".into();
    asked.from.user = Some("person-1".into());
    asked.from.daemon_id = Some("d-1".into());
    hook.control(&hub, &asked).await.unwrap();
    assert!(!hub.mesh_target_only("d-1"));
    asked.message_id = format!("msg_{}", uuid::Uuid::now_v7().simple());
    asked.from.cloud_machine = true;
    let ack = hook.control(&hub, &asked).await.unwrap();
    assert_ne!(ack.detail.as_deref(), Some("machine.target_only"), "{ack:?}");
    assert!(hub.mesh_target_only("d-1"));
}

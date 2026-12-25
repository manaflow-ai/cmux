//! `Inbound::Exited` must fence its synchronous teardown and post-await `hold_at_exit`
//! against a replacement child so an old child's exit cannot wipe live grants, pending
//! permissions, floor/turn state, or apply a rate-limit hold to the replacement.

use super::*;
use crate::config::{Config, StoreMode};
use std::path::Path;
use std::time::Duration;

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

async fn send_barrier(session: &Session) {
    let (done, applied) = oneshot::channel();
    session.inbound_tx().send(Inbound::Barrier(done)).await.unwrap();
    applied.await.unwrap();
}

fn pending_permission() -> (PendingPermission, oneshot::Receiver<Value>) {
    let (reply, receiver) = oneshot::channel();
    (
        PendingPermission {
            request: json!({
                "toolCall": {"toolCallId": "replacement-call"},
                "options": [{"optionId": "allow_once", "kind": "allow_once"}]
            }),
            reply,
            decision_nonce: "replacement-nonce".into(),
            ancestor_may_answer: false,
            prev_status: SessionStatus::Running,
            agent_request: None,
            agent_host_incarnation: None,
        },
        receiver,
    )
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn exited_holds_child_lock_across_teardown_so_replacement_state_is_preserved() {
    let (hub, session) = chat().await;
    let donor = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let old_child = session.child.lock().await.clone().expect("initial child runs");
    let replacement = donor.child.lock().await.take().expect("donor child runs");
    assert_ne!(old_child.pid, replacement.pid);

    // Pause `Inbound::Exited` inside `cancel_pending_permissions` by holding `session.permissions`
    // from a dedicated OS thread.
    let (locked_tx, locked_rx) = oneshot::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel::<bool>();
    let (bg_perm_tx, bg_perm_rx) = oneshot::channel::<Option<oneshot::Receiver<Value>>>();
    let s_bg = session.clone();
    let bg = std::thread::spawn(move || {
        let mut perms = s_bg.permissions.lock().unwrap();
        let _ = locked_tx.send(());
        let insert_live_perm = release_rx.recv().unwrap_or(false);
        let rx = if insert_live_perm {
            let (entry, rx) = pending_permission();
            perms.pending.insert("perm-replacement".into(), entry);
            Some(rx)
        } else {
            None
        };
        drop(perms);
        let _ = bg_perm_tx.send(rx);
    });
    locked_rx.await.unwrap();

    session
        .inbound_tx()
        .send(Inbound::Exited {
            agent: old_child.generation,
            pid: old_child.pid,
            code: Some(1),
            host_seq: None,
        })
        .await
        .unwrap();

    // Wait until `Inbound::Exited` has entered teardown (holding `session.child` in the fixed
    // code, or having already cleared and dropped `session.child` in the buggy code).
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let entered = match session.child.try_lock() {
            Err(_) => true,
            Ok(slot) => slot.is_none(),
        };
        if entered {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "Inbound::Exited never began teardown");
        tokio::time::sleep(Duration::from_millis(2)).await;
    }

    // Attempt to install a replacement child concurrently with `Inbound::Exited`'s teardown.
    let (installed_tx, installed_rx) = oneshot::channel();
    let s_repl = session.clone();
    let repl = replacement.clone();
    let install = tokio::spawn(async move {
        let mut slot = s_repl.child.lock().await;
        s_repl.set_child(&mut slot, repl);
        s_repl.floor.harness_grant.store(true, Ordering::SeqCst);
        s_repl.floor.unsandboxed.store(true, Ordering::SeqCst);
        *s_repl.floor.undeclared_mode.lock().unwrap() = Some("bypassPermissions".into());
        s_repl.floor.asked_options.lock().unwrap().push(json!({"id": "mode", "value": "full"}));
        s_repl.harness_turn.store(true, Ordering::SeqCst);
        drop(slot);
        let _ = installed_tx.send(());
    });

    // If `Inbound::Exited` dropped `session.child` early, `install` completes immediately while
    // `session.permissions` is still held; inject the replacement's pending permission right
    // before releasing `session.permissions` so teardown races directly against it.
    // If `Inbound::Exited` keeps `session.child` held, `install` blocks until teardown finishes.
    let raced_before_teardown =
        tokio::time::timeout(Duration::from_millis(100), installed_rx).await.is_ok();
    release_tx.send(raced_before_teardown).unwrap();
    bg.join().unwrap();
    install.await.unwrap();

    let mut perm_reply_rx = match bg_perm_rx.await.unwrap() {
        Some(rx) => rx,
        None => {
            let (entry, rx) = pending_permission();
            session.permissions.lock().unwrap().pending.insert("perm-replacement".into(), entry);
            rx
        }
    };

    send_barrier(&session).await;

    let current = session.child.lock().await.clone();
    assert!(
        current.as_ref().is_some_and(|c| Arc::ptr_eq(c, &replacement)),
        "replacement child must remain attached"
    );
    assert!(
        session.floor.harness_grant.load(Ordering::SeqCst),
        "stale exit wiped replacement child's floor.harness_grant"
    );
    assert!(
        session.floor.unsandboxed.load(Ordering::SeqCst),
        "stale exit wiped replacement child's floor.unsandboxed"
    );
    assert_eq!(
        session.floor.undeclared_mode.lock().unwrap().as_deref(),
        Some("bypassPermissions"),
        "stale exit wiped replacement child's floor.undeclared_mode"
    );
    assert_eq!(
        session.floor.asked_options.lock().unwrap().len(),
        1,
        "stale exit wiped replacement child's floor.asked_options"
    );
    assert!(
        session.harness_turn.load(Ordering::SeqCst),
        "stale exit wiped replacement child's harness_turn"
    );
    assert!(
        session.permissions.lock().unwrap().pending.contains_key("perm-replacement"),
        "stale exit cancelled replacement child's pending permission"
    );
    assert!(
        matches!(perm_reply_rx.try_recv(), Err(oneshot::error::TryRecvError::Empty)),
        "replacement child's pending permission reply must still be open"
    );

    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn exited_rate_limit_does_not_hold_replacement_child_installed_during_config_read() {
    let (hub, session) = chat().await;
    let donor = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let old_child = session.child.lock().await.clone().expect("initial child runs");
    let replacement = donor.child.lock().await.take().expect("donor child runs");

    hub.set_status(&session, NotWaiting::Ready);
    let limit_line = "API Error: 429 rate_limit_error";
    assert_eq!(crate::hub::exit_reason::exit_cause(limit_line), "rate_limit");
    session.exit_line.lock().unwrap().heard(limit_line);

    // Pause `hold_at_exit` on `self.config.read().await`.
    let config_writer = hub.config.write().await;

    session
        .inbound_tx()
        .send(Inbound::Exited {
            agent: old_child.generation,
            pid: old_child.pid,
            code: Some(1),
            host_seq: None,
        })
        .await
        .unwrap();

    // Wait until synchronous exit teardown has completed and `hold_at_exit` is waiting on config.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        if session.child.try_lock().is_ok_and(|g| g.is_none())
            && session.status() == SessionStatus::Disconnected
        {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "exit teardown never reached hold_at_exit");
        tokio::time::sleep(Duration::from_millis(2)).await;
    }

    // Spawn/install a replacement child while `hold_at_exit` is still paused on config read.
    {
        let mut slot = session.child.lock().await;
        session.set_child(&mut slot, replacement.clone());
    }
    session.floor.harness_grant.store(true, Ordering::SeqCst);
    hub.set_status(&session, NotWaiting::Ready);

    drop(config_writer);
    send_barrier(&session).await;

    assert!(
        !Hub::rate_held(&session),
        "stale exit's hold_at_exit must not apply a rate-limit hold to a live replacement child"
    );
    assert_eq!(
        session.rate_hold_strikes(),
        0,
        "stale exit's hold_at_exit must not charge a strike to a live replacement child"
    );
    assert!(
        session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &replacement)),
        "replacement child must remain attached"
    );
    assert!(
        session.floor.harness_grant.load(Ordering::SeqCst),
        "replacement child's harness_grant must remain intact"
    );
    assert_eq!(session.status(), SessionStatus::Ready);

    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stale_exited_after_replacement_child_cannot_wipe_state_or_trigger_hold() {
    let (hub, session) = chat().await;
    let donor = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let old_child = session.child.lock().await.clone().expect("initial child runs");
    let replacement = donor.child.lock().await.take().expect("donor child runs");

    // Replace `old_child` with `replacement` and seed live replacement state.
    {
        let mut slot = session.child.lock().await;
        session.set_child(&mut slot, replacement.clone());
    }
    hub.set_status(&session, NotWaiting::Ready);
    session.floor.harness_grant.store(true, Ordering::SeqCst);
    session.floor.unsandboxed.store(true, Ordering::SeqCst);
    let (entry, mut perm_rx) = pending_permission();
    session.permissions.lock().unwrap().pending.insert("perm-live".into(), entry);
    session.exit_line.lock().unwrap().heard("API Error: 429 rate_limit_error");

    // Even if a stale exit carries the replacement's pid (e.g., `pid: None` on hosted/in-process
    // agents or OS pid reuse), its older `agent` generation fences it completely.
    session
        .inbound_tx()
        .send(Inbound::Exited {
            agent: old_child.generation,
            pid: replacement.pid,
            code: Some(1),
            host_seq: None,
        })
        .await
        .unwrap();
    send_barrier(&session).await;

    assert!(
        session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &replacement)),
        "stale exit with matching pid must not detach replacement child"
    );
    assert!(session.floor.harness_grant.load(Ordering::SeqCst));
    assert!(session.floor.unsandboxed.load(Ordering::SeqCst));
    assert!(session.permissions.lock().unwrap().pending.contains_key("perm-live"));
    assert!(matches!(perm_rx.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
    assert!(!Hub::rate_held(&session));
    assert_eq!(session.status(), SessionStatus::Ready);

    // Even after the replacement child detaches (`session.child == None`), a late exit from
    // `old_child` remains fenced by `installed_child_generation`.
    *session.child.lock().await = None;
    session
        .inbound_tx()
        .send(Inbound::Exited {
            agent: old_child.generation,
            pid: old_child.pid,
            code: Some(1),
            host_seq: None,
        })
        .await
        .unwrap();
    send_barrier(&session).await;

    assert!(session.floor.harness_grant.load(Ordering::SeqCst));
    assert!(session.permissions.lock().unwrap().pending.contains_key("perm-live"));
    assert!(!Hub::rate_held(&session));
    assert_eq!(session.status(), SessionStatus::Ready);

    hub.shutdown_all().await;
}

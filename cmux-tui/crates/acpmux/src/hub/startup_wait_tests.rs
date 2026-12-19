#![cfg(acpmux_tests_hub)]
//! A new session's wait for the daemon's startup is bounded (`startup.rs`,
//! `NEW_SESSION_STARTUP_WAIT`): 2026-11-07, a startup held by one agent host that never answered
//! its adoption hello left every `acpmux new` on that machine with no reply for hours.

use super::startup::NEW_SESSION_STARTUP_WAIT;
use super::*;
use crate::config::{Config, StoreMode};
use std::path::Path;

fn hub() -> Arc<Hub> {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

#[tokio::test(start_paused = true)]
async fn daemon_peer_gate_waits_for_local_initialization() {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    cfg.peers
        .insert("held".into(), serde_json::from_value(json!({"url": "ws://127.0.0.1:1"})).unwrap());
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::build(cfg, store, Mailbox::memory(), true, true, None, false);
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(1), hub.wait_local_ready())
            .await
            .is_err(),
        "daemon peer dialing was released before local initialization"
    );
    hub.mark_local_ready();
    tokio::time::timeout(std::time::Duration::from_millis(1), hub.wait_local_ready())
        .await
        .expect("local initialization releases peer dialing");
    hub.begin_shutdown();
    hub.start_saved_peers().await;
    assert!(hub.peers.lock().unwrap().is_empty(), "a released peer gate dialed during shutdown");
}

#[tokio::test(start_paused = true)]
async fn a_new_session_behind_a_startup_that_never_ends_fails_naming_the_phase() {
    let hub = hub();
    // A startup that never finishes, as one held by a wedged host's adoption.
    hub.begin_startup(false);
    let phase = hub.loading_status()["phase"].as_str().unwrap().to_owned();
    let started = tokio::time::Instant::now();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let error = hub.new_session(req).await.err().expect("no session starts before startup ends");
    assert!(started.elapsed() >= NEW_SESSION_STARTUP_WAIT, "it gave up early");
    let data = error.data.clone().unwrap_or_default();
    assert_eq!(data["reason"], "deadline_exceeded", "{error:?}");
    assert_eq!(data["retryable"], true, "{error:?}");
    assert_eq!(data["phase"], phase.as_str(), "{error:?}");
    assert!(error.message.contains("daemon startup"), "{}", error.message);
    assert!(error.message.contains(&format!("phase {phase}")), "{}", error.message);
    assert!(hub.sessions.lock().unwrap().is_empty(), "a refused create made a session");
}

#[tokio::test(start_paused = true)]
async fn a_slow_startup_that_ends_within_the_wait_is_waited_for() {
    let hub = hub();
    hub.begin_startup(false);
    let finisher = hub.clone();
    tokio::spawn(async move {
        tokio::time::sleep(NEW_SESSION_STARTUP_WAIT / 2).await;
        finisher.spawn_ready.send_replace(true);
    });
    hub.wait_spawn_ready_within(NEW_SESSION_STARTUP_WAIT)
        .await
        .expect("a slow startup is waited for");
}

/// Leo, 2026-11-12: "everything waits on everything". A startup whose adoption never ends (one
/// agent host that never answers) holds no new chat once what an agent start needs is ready: it
/// answers at once, whatever it answers, never the startup's deadline.
#[tokio::test(start_paused = true)]
async fn a_new_session_does_not_wait_for_another_chats_adoption() {
    let hub = hub();
    hub.begin_startup(false);
    hub.adoption_ready.send_replace(false);
    hub.spawn_ready.send_replace(true);
    let started = tokio::time::Instant::now();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let answer = hub.new_session(req).await;
    assert!(started.elapsed() < NEW_SESSION_STARTUP_WAIT, "the new session waited for adoption");
    if let Err(error) = answer {
        let data = error.data.clone().unwrap_or_default();
        assert_ne!(data["reason"], "deadline_exceeded", "it waited for startup: {error:?}");
    }
}

/// Leo, 2026-11-15, after a restart: "idk why it sent this tho?". His message to a chat whose
/// agent host the start had adopted at once waited ~28 s, shown as queued, until the slowest other
/// host's replay ended: every prompt to an adopted chat waited for every host's adoption. It waits
/// for its own chat's adoption only.
#[tokio::test(start_paused = true)]
async fn a_prompt_waits_for_its_own_chats_adoption_not_another_hosts() {
    let hub = hub();
    hub.adoption_ready.send_replace(false);
    {
        let mut plan = hub.load_plan.lock().unwrap();
        plan.adopting.insert("fast".into());
        plan.adopting.insert("slow".into());
    }
    let within = std::time::Duration::from_millis(1);
    // Neither host is adopted yet: both chats' prompts wait.
    assert!(tokio::time::timeout(within, hub.wait_chat_adopted("fast")).await.is_err());
    // The fast chat's host is adopted and recovered while the slow one still replays.
    let waiting = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.wait_chat_adopted("fast").await })
    };
    tokio::task::yield_now().await;
    hub.chat_adopted("fast");
    tokio::time::timeout(within, waiting)
        .await
        .expect("the prompt waited for another chat's adoption")
        .unwrap();
    tokio::time::timeout(within, hub.wait_chat_adopted("fast"))
        .await
        .expect("a prompt to a chat already adopted waits for nothing");
    // The slow chat still waits, until its own adoption or adoption's end.
    assert!(tokio::time::timeout(within, hub.wait_chat_adopted("slow")).await.is_err());
    // A chat whose host ran at no start, before the start's store list is read, waits for
    // nothing.
    hub.load_plan.lock().unwrap().listed = false;
    tokio::time::timeout(within, hub.wait_chat_adopted("cold")).await.expect("a cold chat waited");
    // Once the list is read, a late host readoption can still find it (#78301): it waits for
    // adoption's end like the slow chat (`a_listed_chat_waits_for_late_host_readoption_...`).
    hub.load_plan.lock().unwrap().listed = true;
    assert!(tokio::time::timeout(within, hub.wait_chat_adopted("cold")).await.is_err());
    hub.adoption_ready.send_replace(true);
    tokio::time::timeout(within, hub.wait_chat_adopted("slow"))
        .await
        .expect("adoption's end lets every chat's prompt go");
    tokio::time::timeout(within, hub.wait_chat_adopted("cold"))
        .await
        .expect("adoption's end lets a listed cold chat's prompt go");
}

/// Once the startup store list is complete, a chat omitted from `adopting` can still be found
/// by a late host readoption. Its prompt must stay behind the global adoption gate until that
/// discovery window closes, or recovery can overwrite the prompt's freshly admitted turn.
#[tokio::test(start_paused = true)]
async fn a_listed_chat_waits_for_late_host_readoption_before_prompting() {
    let hub = hub();
    hub.adoption_ready.send_replace(false);
    hub.load_plan.lock().unwrap().listed = true;
    let within = std::time::Duration::from_millis(1);

    assert!(
        tokio::time::timeout(within, hub.wait_chat_adopted("late-host")).await.is_err(),
        "a listed chat was released while late host readoption was still possible"
    );

    hub.adoption_ready.send_replace(true);
    tokio::time::timeout(within, hub.wait_chat_adopted("late-host"))
        .await
        .expect("adoption completion releases the prompt");
}

#[test]
fn the_error_says_what_each_phase_is_doing() {
    let wait = std::time::Duration::from_secs(1);
    let adopting = super::startup::startup_wait_error("adopting", wait);
    assert!(adopting.message.contains("reattaching the agent hosts"), "{}", adopting.message);
    assert!(adopting.message.contains("no session was created"), "{}", adopting.message);
    let store = super::startup::startup_wait_error("loading-store", wait);
    assert!(store.message.contains("session index"), "{}", store.message);
}

/// Nightly soak, 2026-12-03: on a loaded Mac the catalog reload after a 177 ms login shell read took
/// 10 s, and every first turn waited for it. That reload now runs beside the first starts: a start
/// naming a harness the catalog has goes at once; one the reload can change (no harness named, so
/// the default may change, or a harness the catalog lacks) waits for it, bounded.
#[tokio::test(start_paused = true)]
async fn only_a_start_the_login_catalog_reload_can_change_waits_for_it() {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    cfg.harnesses
        .insert("here".into(), serde_json::from_value(json!({"argv": ["/bin/true"]})).unwrap());
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(true);
    let quick = std::time::Duration::from_millis(1);
    tokio::time::timeout(quick, hub.wait_login_catalog(Some("here"), None))
        .await
        .expect("a start naming a harness the catalog has waited for the reload");
    for (harness, why) in [(None, "no harness named"), (Some("only-on-login-path"), "missing")] {
        assert!(
            tokio::time::timeout(quick, hub.wait_login_catalog(harness, None)).await.is_err(),
            "a start the reload can change ({why}) did not wait for it"
        );
    }
    let finisher = hub.clone();
    tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_secs(5)).await;
        finisher.catalog_ready.send_replace(true);
    });
    let started = tokio::time::Instant::now();
    hub.wait_login_catalog(None, None).await;
    assert_eq!(started.elapsed().as_secs(), 5, "it waited for the reload, and no longer");
    // A reload that never ends holds a start at most LOGIN_CATALOG_WAIT.
    hub.begin_startup(true);
    let started = tokio::time::Instant::now();
    hub.wait_login_catalog(None, None).await;
    assert_eq!(started.elapsed(), super::startup::LOGIN_CATALOG_WAIT);
}

use crate::agent_credentials::{AgentCredential, CHATGPT_TOKEN, CLAUDE_OAUTH};
use crate::config::{Config, StoreMode};
use crate::hub::{Hub, NewRequest};
use serde_json::json;
use std::path::Path;
use std::sync::Arc;

const FIRST: &str = "sk-ant-oat01-first-token-value";
const SECOND: &str = "sk-ant-oat01-second-token-value";
const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn hub() -> Arc<Hub> {
    hub_for("claude", &["python3", FAKE])
}

fn hub_for(family: &str, argv: &[&str]) -> Arc<Hub> {
    let harness = format!("{family}-fake");
    let mut cfg = serde_json::from_value::<Config>(json!({
        "harnesses": {(&harness): {"argv": argv, "family": family}},
        "defaultHarness": harness
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    cfg.profile_sources = crate::config::ProfileSources::none();
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

#[cfg(unix)]
async fn recovery_hub() -> (tempfile::TempDir, Arc<Hub>) {
    use std::os::unix::fs::PermissionsExt as _;

    let root = tempfile::tempdir().unwrap();
    let launcher = root.path().join("claude");
    std::fs::copy(FAKE, &launcher).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let hub = hub();
    {
        let mut cfg = hub.config.write().await;
        let profile = cfg.harnesses.get_mut("claude-fake").unwrap();
        profile.argv = vec![launcher.display().to_string()];
        let cli =
            serde_json::from_value(json!({"kind": "claude-stdio", "argv": [launcher]})).unwrap();
        cfg.harnesses.insert("claude".into(), cli);
    }
    (root, hub)
}

fn credential(token: &str) -> AgentCredential {
    AgentCredential::parse(&json!({"env": {CLAUDE_OAUTH: token}})).unwrap()
}

/// Everything this daemon wrote down about the session: its meta and its whole log.
fn written(hub: &Hub, id: &str) -> String {
    let session = hub.resolve(id).unwrap();
    let records = hub.events(id, 0, 100_000).unwrap();
    let log: Vec<_> = records.into_iter().map(|r| (r.kind, r.msg)).collect();
    format!("{}\n{}", serde_json::to_string(&session.meta()).unwrap(), json!(log))
}

fn launched(session: &crate::hub::Session) -> std::collections::BTreeMap<String, String> {
    session.launch_env.lock().unwrap().clone().unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_credential_reaches_only_its_agent_and_is_never_written_down() {
    let hub = hub();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    hub.child_for(&session).await.unwrap();
    let env = launched(&session);
    assert_eq!(env.get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    let unset = env.get(crate::routes::UNSET_KEY).cloned().unwrap_or_default();
    for key in crate::cloud_model_plane::KEYS {
        assert!(unset.split(',').any(|k| k == key), "{key} is removed for this agent");
    }
    // Another chat on the same daemon runs on the machine's own route.
    let other = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    hub.child_for(&other).await.unwrap();
    assert!(!launched(&other).contains_key(CLAUDE_OAUTH));
    assert!(!written(&hub, &session.id).contains(FIRST), "no meta or log record holds it");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cloud_gemini_fork_refuses_to_replay_on_the_machine_account() {
    let hub = hub_for("gemini", &["python3", FAKE]);
    hub.config.write().await.cloud_host = true;
    hub.config.write().await.harnesses.get_mut("gemini-fake").unwrap().env.extend([
        ("FAKE_NO_FORK".into(), "1".into()),
        ("GEMINI_API_KEY".into(), "machine-fixture".into()),
    ]);
    let credential = AgentCredential::parse(&json!({
        "connection": "google-key",
        "env": {"GEMINI_API_KEY": "owner-fixture"}
    }))
    .unwrap();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    assert_eq!(launched(&session)["GEMINI_API_KEY"], "owner-fixture");

    let prompt = || vec![json!({"type": "text", "text": "parent history"})];
    hub.prompt(&session, prompt(), "test", false).await.unwrap();
    let (shown, showing) = tokio::sync::oneshot::channel();
    let (release, released) = tokio::sync::oneshot::channel();
    *hub.family_write_seam.lock().unwrap() = Some((shown, released));
    let turn = tokio::spawn({
        let (hub, session) = (hub.clone(), session.clone());
        async move { hub.prompt(&session, prompt(), "test", false).await }
    });
    tokio::time::timeout(std::time::Duration::from_secs(10), showing).await.unwrap().unwrap();
    assert_eq!(session.status(), crate::store::SessionStatus::Running);
    let fork = hub.fork(&session, None, None, Default::default(), None, None, true).await;
    release.send(()).unwrap();
    turn.await.unwrap().unwrap();
    let error = fork.err().expect("a fork cannot use the machine's default key");
    assert_eq!(error.data.unwrap()["reason"], "credentials.needed");
    assert!(hub.sessions().iter().all(|s| s.meta().parent_id.is_none()));
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn automatic_restart_refresh_keeps_work_then_uses_the_new_credential() {
    let hub = hub();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;
    *session.work_below_since.lock().unwrap() = 1;
    let reply = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap_err();
    assert_eq!(reply.data.as_ref().unwrap()["reason"], "credentials.pending");
    assert_eq!(hub.session_summary(&session)["credentialOnlyHere"], true);
    let again = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap_err();
    assert_eq!(again.data.unwrap()["reason"], "credentials.pending");
    assert_eq!(hub.child_for(&session).await.unwrap().generation, before);
    assert!(session.respawn_when_quiet.load(std::sync::atomic::Ordering::SeqCst));
    assert!(!hub.idle_eligible(&session), "background work holds the refresh");
    *session.work_below_since.lock().unwrap() = 0;
    // Exercise the shared quiet exit without waiting thirty wall-clock seconds.
    assert!(hub.end_quiet_stale(&session, "credential-test", None).await);
    let after = hub.child_for(&session).await.unwrap().generation;
    assert_ne!(before, after, "a new agent process");
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(SECOND));
    assert_eq!(hub.resolve(&session.id).unwrap().id, session.id, "the same chat");
    let text = format!("{reply:?}{}", written(&hub, &session.id));
    assert!(!text.contains(FIRST) && !text.contains(SECOND));
    // The same credential again restarts nothing.
    let again = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap();
    assert_eq!(again["restart"], "none");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn automatic_restart_refresh_is_redelivered_after_daemon_handoff() {
    use std::sync::atomic::Ordering;

    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;
    let carried: Vec<_> = launched(&session).into_iter().collect();
    let carried = crate::agent_credentials::launched_with(&carried);
    *session.work_below_since.lock().unwrap() = 1;
    let refresh = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap_err();
    assert_eq!(refresh.data.unwrap()["reason"], "credentials.pending");

    // A daemon handoff preserves the busy host but none of the daemon's credential memory
    // or restart marks. Adoption reads the first token from that host, not the newer token.
    *session.credential.lock().unwrap() = None;
    *session.launch_env.lock().unwrap() = None;
    session.respawn_when_quiet.store(false, Ordering::SeqCst);
    session.respawn_required.store(false, Ordering::SeqCst);
    assert!(hub.hold_launch_credential(&session, &carried));
    assert_eq!(*session.credential.lock().unwrap(), Some(credential(FIRST)));

    // The failed delivery remains due on the Mac; neither the first resend nor an identical
    // resend is acknowledged while only the daemon holds the second token.
    for _ in 0..2 {
        let refresh =
            hub.update_credential(&session.id, credential(SECOND), false).await.unwrap_err();
        assert_eq!(refresh.data.unwrap()["reason"], "credentials.pending");
        assert_eq!(hub.child_for(&session).await.unwrap().generation, before);
        assert_eq!(hub.session_summary(&session)["credentialOnlyHere"], true);
    }
    *session.work_below_since.lock().unwrap() = 0;
    let delivered = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap();
    assert_eq!(delivered["restart"], "now");
    assert_ne!(hub.child_for(&session).await.unwrap().generation, before);
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(SECOND));
    assert_ne!(hub.session_summary(&session)["credentialOnlyHere"], true);
    assert_eq!(
        hub.update_credential(&session.id, credential(SECOND), false).await.unwrap()["restart"],
        "none"
    );
    let text = written(&hub, &session.id);
    assert!(!text.contains(FIRST) && !text.contains(SECOND));
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_resend_of_the_adopted_agents_own_credential_is_delivered_while_it_works() {
    // A machine whose acpmux restarted and adopted a working agent; the machine
    // paused in memory and resumed, and the Mac resent the same credential. The agent already
    // carries it (its host said so), so the resend is delivered, not credentials.pending.
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;
    let carried: Vec<_> = launched(&session).into_iter().collect();
    let carried = crate::agent_credentials::launched_with(&carried);
    *session.work_below_since.lock().unwrap() = 1;
    *session.credential.lock().unwrap() = None;
    *session.launch_env.lock().unwrap() = None;
    assert!(hub.hold_launch_credential(&session, &carried));
    let same = hub.update_credential(&session.id, credential(FIRST), false).await.unwrap();
    assert_eq!(same["restart"], "none");
    assert_eq!(
        hub.child_for(&session).await.unwrap().generation,
        before,
        "the working agent stays"
    );
    assert_ne!(hub.session_summary(&session)["credentialOnlyHere"], true);
    // Another credential still waits for a quiet agent.
    let other = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap_err();
    assert_eq!(other.data.unwrap()["reason"], "credentials.pending");
    *session.work_below_since.lock().unwrap() = 0;
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_idle_credential_refresh_restarts_immediately() {
    let hub = hub();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;

    let reply = hub.update_credential(&session.id, credential(SECOND), false).await.unwrap();
    assert_eq!(reply["restart"], "now");
    let after = hub.child_for(&session).await.unwrap().generation;
    assert_ne!(before, after, "the quiet agent restarted immediately");
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(SECOND));
    hub.shutdown_all().await;
}

/// cmux#45776: a daemon restart forgets the credential (memory only), while the agent it adopts
/// still runs on it. Read back from that agent's env, the agent's next start (a wake after the
/// machine paused) runs on it again instead of the machine's route ("Claude is not signed in").
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_adopted_agents_credential_is_held_again_for_its_next_start() {
    let hub = hub();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    let child = hub.child_for(&session).await.unwrap();
    let pid = child.pid.expect("the agent's pid");
    let start = crate::owner_exit::process_start(pid).unwrap();
    let identity = Some((pid, start));
    let other = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    assert!(
        !hub.recover_credential(&other, identity),
        "same-family chat cannot take the credential"
    );
    // What a new daemon has of the session: no credential.
    *session.credential.lock().unwrap() = None;
    assert!(!hub.recover_credential(&session, Some((pid, start + 1))), "a reused PID is refused");
    assert!(hub.recover_credential(&session, identity));
    assert_eq!(*session.credential.lock().unwrap(), Some(credential(FIRST)));
    // One the Mac sent since stays.
    *session.credential.lock().unwrap() = Some(credential(SECOND));
    assert!(!hub.recover_credential(&session, identity));
    assert_eq!(*session.credential.lock().unwrap(), Some(credential(SECOND)));
    // The next start runs on the held credential.
    *session.credential.lock().unwrap() = None;
    assert!(hub.recover_credential(&session, identity));
    let before = child.generation;
    let only = std::collections::BTreeSet::from([session.id.clone()]);
    hub.restart_harnesses(None, Some(&only)).await;
    let after = hub.child_for(&session).await.unwrap().generation;
    assert_ne!(before, after, "a new agent process");
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    assert!(!written(&hub, &session.id).contains(FIRST), "still never written down");
}

#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_launched_without_a_credential_gives_none_back() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let pid = hub.child_for(&session).await.unwrap().pid.expect("the agent's pid");
    let identity = Some((pid, crate::owner_exit::process_start(pid).unwrap()));
    assert!(!hub.recover_credential(&session, identity));
    assert!(session.credential.lock().unwrap().is_none());
    assert!(!hub.recover_credential(&session, None));
}

#[tokio::test]
async fn a_host_report_cannot_restore_a_withdrawn_or_replaced_credential() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let report = |name: &str| {
        vec![(crate::agent_credentials::MARKER.into(), name.into()), (name.into(), FIRST.into())]
    };
    assert!(!hub.hold_launch_credential(&session, &report(crate::byo_endpoint::ANTHROPIC_KEY_ENV)));
    let report = report(CLAUDE_OAUTH);
    assert!(hub.hold_launch_credential(&session, &report));
    assert_eq!(*session.credential.lock().unwrap(), Some(credential(FIRST)));
    *session.credential.lock().unwrap() = None;
    hub.edit_test_meta(&session, |meta| meta.credential_withdrawn = true);
    assert!(!hub.hold_launch_credential(&session, &report));
    hub.edit_test_meta(&session, |meta| {
        meta.credential_withdrawn = false;
        meta.claude_token_recovery = Some(crate::store::ClaudeTokenRecovery::MachineLogin);
    });
    assert!(!hub.hold_launch_credential(&session, &report));
    assert!(session.credential.lock().unwrap().is_none());
}

/// An idle chat's agent is hibernated while a machine update restarts the daemon: the
/// credential was in the daemon's memory only, and the next message said "Claude is not signed
/// in here". The session's summary says so while it lasts, and the wake a machine update asks
/// for starts the agent on the credential, which then carries it in its env.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_hibernated_chats_credential_is_marked_until_a_wake_puts_it_on_an_agent() {
    let hub = hub();
    let only_here =
        |s: &crate::hub::Session| hub.session_summary(s)["credentialOnlyHere"] == json!(true);
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let session = hub.new_session(req).await.unwrap();
    hub.child_for(&session).await.unwrap();
    assert!(!only_here(&session), "its running agent carries it");
    let paused = hub.pause(&session).await.unwrap();
    assert_eq!(paused["paused"], true, "{paused}");
    assert!(only_here(&session), "hibernated: only this daemon's memory holds it");
    let summary = hub.session_summary(&session).to_string();
    assert!(!summary.contains(FIRST) && !summary.contains(CLAUDE_OAUTH), "{summary}");
    // Without a credential a hibernated chat has nothing to lose.
    let plain = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    hub.child_for(&plain).await.unwrap();
    assert_eq!(hub.pause(&plain).await.unwrap()["paused"], true);
    assert!(hub.session_summary(&plain).get("credentialOnlyHere").is_none());
    // The wake starts the agent on it.
    let woke = hub.wake(&session).await.unwrap();
    assert_eq!(woke["woke"], true, "{woke}");
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    assert!(!only_here(&session));
    assert!(!written(&hub, &session.id).contains(FIRST), "still never written down");
}

#[cfg(unix)]
#[tokio::test]
async fn claude_recovery_keeps_the_active_turn_and_restarts_without_the_token() {
    let (_root, hub) = recovery_hub().await;
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;
    let (shown, turn_shown) = tokio::sync::oneshot::channel();
    let (resume, wait) = tokio::sync::oneshot::channel();
    *hub.family_write_seam.lock().unwrap() = Some((shown, wait));
    let turn = tokio::spawn({
        let (hub, session) = (hub.clone(), session.clone());
        async move {
            hub.prompt(&session, vec![json!({"type": "text", "text": "first"})], "test", false)
                .await
        }
    });
    turn_shown.await.unwrap();
    assert!(hub.use_claude_machine_login(&session).await.unwrap());
    let only = std::collections::BTreeSet::from([session.id.clone()]);
    let restarts = hub.restart_harnesses(None, Some(&only)).await;
    assert_eq!((restarts.now, restarts.after_turn), (0, 1));
    assert!(session.turn().is_some());
    assert_eq!(session.child.lock().await.as_ref().unwrap().generation, before);

    resume.send(()).unwrap();
    turn.await.unwrap().unwrap();
    hub.prompt(&session, vec![json!({"type": "text", "text": "next"})], "test", false)
        .await
        .unwrap();
    assert_ne!(hub.child_for(&session).await.unwrap().generation, before);
    assert!(!launched(&session).contains_key(CLAUDE_OAUTH));
    assert_eq!(launched(&session).get("CMUX_CLAUDE_AUTH").map(String::as_str), Some("own"));
    assert_eq!(session.meta().claude_login_restart_pending, Some(false));
    hub.shutdown_all().await;
}

#[tokio::test]
async fn claude_recovery_keeps_the_token_if_the_launcher_cannot_use_the_machine_login() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let error = hub.use_claude_machine_login(&session).await.unwrap_err();
    let data = error.data.unwrap();
    assert_eq!(data["reason"], "route.unavailable");
    // Every route refusal names the check that fired (production probe 2026-11-29 10:00Z).
    assert!(data["gate"].as_str().is_some_and(|gate| gate.starts_with("claude.")), "{data}");
    let status = hub.credential_status(&session.id).await.unwrap();
    assert_eq!(status["held"], true);
    assert!(status["claudeTokenRecovery"].is_null());
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn recovery_saved_after_prompt_preflight_refuses_the_old_child() {
    let (_root, hub) = recovery_hub().await;
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let old = hub.child_for(&session).await.unwrap();
    let (shown, turn_shown) = tokio::sync::oneshot::channel();
    let (resume, wait) = tokio::sync::oneshot::channel();
    *hub.turn_shown_seam.lock().unwrap() = Some((shown, wait));
    let send = tokio::spawn({
        let (hub, session) = (hub.clone(), session.clone());
        async move {
            hub.prompt(
                &session,
                vec![json!({"type": "text", "text": "racing Claude recovery"})],
                "test",
                false,
            )
            .await
        }
    });
    turn_shown.await.unwrap();
    assert!(hub.use_claude_machine_login(&session).await.unwrap());
    let only = std::collections::BTreeSet::from([session.id.clone()]);
    assert_eq!(hub.restart_harnesses(None, Some(&only)).await.after_turn, 1);
    assert!(old.is_alive().await);

    resume.send(()).unwrap();
    let error = send.await.unwrap().unwrap_err();
    assert_eq!(error.data.unwrap()["reason"], "credentials.claude_login_busy");
    assert!(!written(&hub, &session.id).contains("echo: racing Claude recovery"));
    hub.prompt(&session, vec![json!({"type": "text", "text": "next"})], "test", false)
        .await
        .unwrap();
    assert_ne!(hub.child_for(&session).await.unwrap().generation, old.generation);
    assert!(!launched(&session).contains_key(CLAUDE_OAUTH));
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_prompt_waits_for_background_work_before_switching_to_claude_login() {
    use std::sync::atomic::Ordering;

    let (_root, hub) = recovery_hub().await;
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let old = hub.child_for(&session).await.unwrap();
    *session.work_below_since.lock().unwrap() = 1;
    assert!(hub.use_claude_machine_login(&session).await.unwrap());
    let only = std::collections::BTreeSet::from([session.id.clone()]);
    let restarts = hub.restart_harnesses(None, Some(&only)).await;
    assert_eq!(restarts.after_turn, 1);
    assert!(session.route_switch.load(Ordering::SeqCst));

    let prompt = || vec![json!({"type": "text", "text": "hello"})];
    let refused = hub.prompt(&session, prompt(), "test", false).await.unwrap_err();
    assert!(!refused.message.contains(FIRST));
    let data = refused.data.unwrap();
    assert_eq!(data, json!({"reason": "credentials.claude_login_busy"}));
    assert!(hub.holds_work_below(&session));
    assert!(old.is_alive().await);
    assert_eq!(session.child.lock().await.as_ref().unwrap().generation, old.generation);

    *session.work_below_since.lock().unwrap() = 0;
    hub.prompt(&session, prompt(), "test", false).await.unwrap();
    assert_ne!(hub.child_for(&session).await.unwrap().generation, old.generation);
    assert!(!launched(&session).contains_key(CLAUDE_OAUTH));
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_prompt_after_the_recovery_save_uses_the_machine_login_before_restart_is_requested() {
    use std::sync::atomic::Ordering;

    let (_root, hub) = recovery_hub().await;
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let old = hub.child_for(&session).await.unwrap();
    // The state between use_claude_machine_login and restart_harnesses in signed_in.
    assert!(hub.use_claude_machine_login(&session).await.unwrap());
    assert!(!session.route_switch.load(Ordering::SeqCst));
    assert_eq!(session.meta().claude_login_restart_pending, Some(true));

    hub.prompt(&session, vec![json!({"type": "text", "text": "hello"})], "test", false)
        .await
        .unwrap();
    assert_ne!(hub.child_for(&session).await.unwrap().generation, old.generation);
    assert!(!launched(&session).contains_key(CLAUDE_OAUTH));
    assert_eq!(session.meta().claude_login_restart_pending, Some(false));
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_cold_start_waiting_on_recovery_reads_the_new_credential() {
    use std::{future::Future as _, task::Poll};

    let (_root, hub) = recovery_hub().await;
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    assert_eq!(hub.pause(&session).await.unwrap()["paused"], true);
    let lock = session.spawn_lock.lock().await;
    let mut recovery = std::pin::pin!(hub.use_claude_machine_login(&session));
    assert!(futures::poll!(recovery.as_mut()).is_pending());
    let mut start = std::pin::pin!(hub.child_for(&session));
    use super::super::full_access_bound::AT_OPERATION_ENTRY;
    AT_OPERATION_ENTRY.with(|hook| hook.set(Some(|_| {})));
    std::future::poll_fn(|cx| {
        assert!(start.as_mut().poll(cx).is_pending());
        if AT_OPERATION_ENTRY.with(|hook| hook.get().is_none()) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;

    drop(lock);
    assert!(recovery.await.unwrap());
    start.await.unwrap();
    assert!(!launched(&session).contains_key(CLAUDE_OAUTH));
    assert_eq!(launched(&session).get("CMUX_CLAUDE_AUTH").map(String::as_str), Some("own"));
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_saved_claude_rejection_survives_grant_loss_and_later_turns() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    session.meta.lock().unwrap().last_turn =
        Some(json!({"errorCode": "claude_cloud_token_rejected"}));
    hub.check_claude_recovery(&session, None).await.unwrap();
    for connection in [None, Some("custom-mac-only:0123456789abcdef")] {
        {
            let mut meta = session.meta.lock().unwrap();
            meta.credential_connection = connection.map(str::to_owned);
            meta.claude_token_recovery = None;
        }
        hub.record_last_turn(&session, &json!({"errorCode": "claude_cloud_token_rejected"}));
        hub.check_claude_recovery(&session, None).await.unwrap();

        hub.record_last_turn(&session, &json!({"errorCode": "model_not_found"}));
        assert_eq!(session.meta().last_turn.unwrap()["errorCode"], "model_not_found");
        hub.check_claude_recovery(&session, None).await.unwrap();
    }
    hub.shutdown_all().await;
}

#[cfg(unix)]
#[tokio::test]
async fn withdrawal_waits_for_a_live_turn_permission_and_background_work() {
    use crate::hub::{Control, person::Answerer};

    let (_root, hub) = recovery_hub().await;
    let credential = AgentCredential::parse(&json!({
        "env": {"ANTHROPIC_API_KEY": "fixture-key"}, "connection": "personal-models"
    }))
    .unwrap();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let child = hub.child_for(&session).await.unwrap();
    let mut events = hub.subscribe();
    let turn = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.prompt(
                &session,
                vec![json!({"type": "text", "text": "ask: fixture permission"})],
                "test",
                false,
            )
            .await
        })
    };
    let timeout = std::time::Duration::from_secs(15);
    let permission = tokio::time::timeout(timeout, async {
        loop {
            let event = events.recv().await.unwrap();
            if event.record.kind == "permission_request" && event.session_id == session.id {
                break event.record.msg["permissionId"].as_str().unwrap().to_owned();
            }
        }
    })
    .await
    .unwrap();
    let pending = hub.revoke_credential(&session.id).await.unwrap_err();
    assert_eq!(pending.data.unwrap()["reason"], "credentials.host_pending");
    assert!(child.is_alive().await);
    assert_eq!(hub.credential_status(&session.id).await.unwrap()["held"], true);
    hub.respond_permission(
        &session,
        &permission,
        Some("no".into()),
        None,
        None,
        Answerer { person: true, ..Default::default() },
        Control::Local,
    )
    .await
    .unwrap();
    assert_eq!(
        tokio::time::timeout(timeout, turn).await.unwrap().unwrap().unwrap()["stopReason"],
        "end_turn"
    );

    let follow_up = hub
        .prompt(
            &session,
            vec![json!({"type": "text", "text": "follow-up before the owner's retry"})],
            "test",
            false,
        )
        .await
        .unwrap_err();
    assert_eq!(follow_up.data.unwrap()["reason"], "credentials.needed");
    assert!(child.is_alive().await);

    *session.work_below_since.lock().unwrap() = 1;
    let pending = hub.revoke_credential(&session.id).await.unwrap_err();
    assert_eq!(pending.data.unwrap()["reason"], "credentials.host_pending");
    assert!(child.is_alive().await);

    *session.work_below_since.lock().unwrap() = 0;
    hub.revoke_credential(&session.id).await.unwrap();
    assert!(!child.is_alive().await);
    assert_eq!(hub.credential_status(&session.id).await.unwrap()["held"], false);
    let error = hub.child_for(&session).await.err().expect("withdrawn key cannot be used");
    assert_eq!(error.data.unwrap()["reason"], "credentials.needed");
    hub.update_credential(
        &session.id,
        AgentCredential::parse(&json!({"env": {"ANTHROPIC_API_KEY": "fixture-key"}})).unwrap(),
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        hub.prompt(
            &session,
            vec![json!({"type": "text", "text": "after redelivery"})],
            "test",
            false,
        )
        .await
        .unwrap()["stopReason"],
        "end_turn"
    );
    hub.shutdown_all().await;
}

#[tokio::test]
async fn a_named_cloud_connection_refuses_respawn_until_the_owner_redelivers() {
    let hub = hub();
    let credential = AgentCredential::parse(&json!({
        "env": {CLAUDE_OAUTH: FIRST}, "connection": "personal-models"
    }))
    .unwrap();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential.clone()),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    hub.child_for(&session).await.unwrap();
    let status = hub.credential_status(&session.id).await.unwrap();
    assert_eq!(status["connection"], "personal-models");
    assert_eq!(status["held"], true);
    assert!(!written(&hub, &session.id).contains(FIRST));

    hub.revoke_credential(&session.id).await.unwrap();
    let error = hub.child_for(&session).await.err().expect("missing grant blocks launch");
    assert_eq!(error.data.unwrap()["reason"], "credentials.needed");

    hub.update_credential(&session.id, credential, false).await.unwrap();
    hub.child_for(&session).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resending_a_bound_chats_credential_keeps_its_agent() {
    // A Cloud chat's credential is bound to its connection; the Mac resends it. Its warm agent
    // already runs on that token, so the resend restarts nothing and is acknowledged at once.
    let hub = hub();
    let bound = AgentCredential::parse(&json!({
        "env": {CLAUDE_OAUTH: FIRST}, "connection": "personal-models"
    }))
    .unwrap();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(bound.clone()),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    let before = hub.child_for(&session).await.unwrap().generation;
    for _ in 0..3 {
        let reply = hub.update_credential(&session.id, bound.clone(), false).await.unwrap();
        assert_eq!(reply["restart"], "none");
    }
    assert_eq!(hub.child_for(&session).await.unwrap().generation, before, "the same agent");
    assert!(!session.respawn_when_quiet.load(std::sync::atomic::Ordering::SeqCst));
    assert_ne!(hub.session_summary(&session)["credentialOnlyHere"], true, "the agent carries it");
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn legacy_refresh_cannot_replace_a_bound_chatgpt_credential() {
    let hub = hub_for("codex", &["python3", FAKE, "app-server"]);
    let credential =
        AgentCredential::parse(&json!({"env": {CHATGPT_TOKEN: "old-fixture-token"}})).unwrap();
    let fresh =
        AgentCredential::parse(&json!({"env": {CHATGPT_TOKEN: "new-fixture-token"}})).unwrap();
    let binding = format!("chatgpt:{}", "a".repeat(64));
    for (connection, allowed) in [(None, true), (Some(binding.as_str()), false)] {
        let mut initial = credential.clone();
        initial.keep_connection(connection);
        let session = hub
            .new_session(NewRequest {
                cwd: Some(std::env::temp_dir()),
                credential: Some(initial.clone()),
                ..NewRequest::default()
            })
            .await
            .unwrap();
        assert_eq!(hub.update_credential(&session.id, fresh.clone(), true).await.is_ok(), allowed);
        let held = session.credential.lock().unwrap();
        assert_eq!(held.as_ref(), Some(if allowed { &fresh } else { &initial }));
    }
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_update_of_another_family_or_an_unknown_session_is_refused() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let codex = AgentCredential::parse(
        &json!({"env": {crate::agent_credentials::OPENAI_KEY: "sk-proj-x"}}),
    )
    .unwrap();
    let e = hub.update_credential(&session.id, codex, false).await.unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "credentials.family");
    let e = hub.update_credential("no-such-session", credential(FIRST), false).await.unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "credentials.no_session");
}

/// cmux#65625: a chat started with a sent login, put to sleep, its daemon ended with no
/// handoff (a crash: nothing of its memory survives), then woken on the next daemon. It
/// starts with the login it was sent (`kept_credential.rs`), never signed out. Where the
/// kernel keeps no key (no keyring in this sandbox) nothing is kept, and the test says so.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_asleep_through_a_daemon_crash_wakes_on_its_sent_login() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    hub.child_for(&session).await.unwrap();
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    assert!(hub.end_quiet_stale(&session, "test", None).await, "it did not hibernate");
    assert!(session.child.lock().await.is_none());
    let meta = session.meta();
    assert_ne!(meta.hibernated_ms, 0);
    assert!(!written(&hub, &session.id).contains(FIRST), "the credential was written down");
    hub.shutdown_all().await;

    let restarted = hub_for("claude", &["python3", FAKE]);
    let woken = restarted.make_session(meta);
    if crate::kept_credential::read(&woken.id).is_none()
        && woken.credential.lock().unwrap().is_none()
    {
        eprintln!("no user keyring in this sandbox: nothing was kept across the crash");
        return;
    }
    assert_eq!(*woken.credential.lock().unwrap(), Some(credential(FIRST)));
    // Registered, as a loaded chat is: `kill` closes only the hub's own session.
    restarted.sessions.lock().unwrap().insert(woken.id.clone(), woken.clone());
    restarted.child_for(&woken).await.unwrap();
    restarted.clear_hibernation(&woken);
    assert_eq!(
        launched(&woken).get(CLAUDE_OAUTH).map(String::as_str),
        Some(FIRST),
        "the woken chat started signed out"
    );
    // Kept while it is held: a woken agent that crashes before its next sleep still has it.
    assert_eq!(crate::kept_credential::read(&woken.id), Some(credential(FIRST)));
    restarted.kill(&woken, false).await.unwrap();
    assert!(crate::kept_credential::read(&woken.id).is_none(), "closed, it is still kept");
    restarted.shutdown_all().await;
}

/// cmux#57418 (staging journey, 2 of 16 fresh-account runs): a Cloud chat created with the
/// owner's sent login, its daemon ended (a take-over or a crash) with its agent before the chat
/// ever slept. A create starts its agent before it returns (`lifecycle.rs`
/// `ensure_checked_child`), so the gap is any chat that never slept, not only one whose agent
/// never started.
/// No agent carried the login and the chat was not asleep, so the next daemon held none and the
/// first reply said "this Cloud machine lost the Claude sign-in your Mac sent". It starts on
/// the login it was sent. Where the kernel keeps no key (no keyring here) the test says so.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_whose_daemon_ends_before_it_ever_slept_starts_on_its_sent_login() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    assert_eq!(launched(&session).get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    let meta = session.meta();
    assert!(meta.owner_credential);
    assert_eq!(meta.hibernated_ms, 0);
    assert!(!written(&hub, &session.id).contains(FIRST), "the credential was written down");
    hub.shutdown_all().await;

    let restarted = hub_for("claude", &["python3", FAKE]);
    let loaded = restarted.make_session(meta);
    if crate::kept_credential::read(&loaded.id).is_none() {
        eprintln!("no user keyring in this sandbox: nothing was kept across the restart");
        restarted.shutdown_all().await;
        return;
    }
    assert_eq!(*loaded.credential.lock().unwrap(), Some(credential(FIRST)));
    // Registered, as a loaded chat is: `kill` closes only the hub's own session.
    restarted.sessions.lock().unwrap().insert(loaded.id.clone(), loaded.clone());
    restarted.child_for(&loaded).await.unwrap();
    assert_eq!(
        launched(&loaded).get(CLAUDE_OAUTH).map(String::as_str),
        Some(FIRST),
        "the first start ran signed out"
    );
    restarted.kill(&loaded, false).await.unwrap();
    assert!(crate::kept_credential::read(&loaded.id).is_none());
    restarted.shutdown_all().await;
}

/// A chat that says no owner sent it a login takes none from the keyring, even one kept under
/// its id (a recreated id), and a refreshed one replaces the kept one.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_a_chat_sent_a_login_takes_the_kept_one_and_a_refresh_replaces_it() {
    let hub = hub();
    let plain = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    if !crate::kept_credential::keep(&plain.id, &credential(FIRST)) {
        eprintln!("no user keyring in this sandbox");
        hub.shutdown_all().await;
        return;
    }
    let meta = plain.meta();
    assert!(!meta.owner_credential);
    let restarted = hub_for("claude", &["python3", FAKE]);
    assert!(restarted.make_session(meta).credential.lock().unwrap().is_none());
    hub.update_credential(&plain.id, credential(SECOND), false).await.unwrap_or_default();
    assert_eq!(crate::kept_credential::read(&plain.id), Some(credential(SECOND)));
    crate::kept_credential::forget(&plain.id);
    hub.shutdown_all().await;
    restarted.shutdown_all().await;
}

/// A withdrawn credential is not kept for a sleeping chat, and a later daemon holds none.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_withdrawn_credential_is_not_kept_while_the_chat_sleeps() {
    let hub = hub();
    let session = hub
        .new_session(NewRequest {
            cwd: Some(std::env::temp_dir()),
            credential: Some(credential(FIRST)),
            ..NewRequest::default()
        })
        .await
        .unwrap();
    session.meta.lock().unwrap().credential_withdrawn = true;
    hub.keep_held_credential(&session);
    assert!(crate::kept_credential::read(&session.id).is_none());
    let mut meta = session.meta();
    meta.hibernated_ms = 1;
    let restarted = hub_for("claude", &["python3", FAKE]);
    assert!(restarted.make_session(meta).credential.lock().unwrap().is_none());
    hub.shutdown_all().await;
    restarted.shutdown_all().await;
}

/// cmux#57418: a fork of a Cloud chat started its agent with no credential (the parent's was
/// in memory only and the fork took none), so the fork said "Claude Code is signed out".
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_fork_of_a_credentialed_chat_starts_on_its_credential() {
    let hub = hub();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential(FIRST)),
        ..NewRequest::default()
    };
    let parent = hub.new_session(req).await.unwrap();
    hub.child_for(&parent).await.unwrap();
    let fork = hub.fork(&parent, None, None, Default::default(), None, None, false).await.unwrap();
    assert_eq!(*fork.credential.lock().unwrap(), Some(credential(FIRST)));
    hub.child_for(&fork).await.unwrap();
    assert_eq!(launched(&fork).get(CLAUDE_OAUTH).map(String::as_str), Some(FIRST));
    assert!(!written(&hub, &fork.id).contains(FIRST), "never written down");
    // Both say they were given one (a fact, not the value), so a restart that loses it is
    // said as that (`claude_auth::lost_credential_text`).
    assert!(parent.read_meta(|m| m.owner_credential) && fork.read_meta(|m| m.owner_credential));
    // A chat with none forks with none.
    let plain = hub
        .new_session(NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() })
        .await
        .unwrap();
    let fork = hub.fork(&plain, None, None, Default::default(), None, None, true).await.unwrap();
    assert!(fork.credential.lock().unwrap().is_none());
    assert!(!fork.read_meta(|m| m.owner_credential) && !plain.read_meta(|m| m.owner_credential));
    // One the Mac sends later marks the chat too.
    hub.update_credential(&plain.id, credential(SECOND), false).await.unwrap();
    assert!(plain.read_meta(|m| m.owner_credential));
}

#[path = "credentials_sleep_tests.rs"]
mod sleep;

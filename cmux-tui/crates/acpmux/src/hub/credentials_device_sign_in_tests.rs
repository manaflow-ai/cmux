//! A Codex chat on the credential the owner's Mac carries, on a machine that resumed with nothing
//! carried (`credentials.rs` `start_with_nothing_carried`, `codex_device_sign_in.rs`). Leo,
//! 2026-12-01: "for the latter two, how do we avoid needing to log in every time in a non-sus
//! way?"
//!
//! - The Mac sends its credential again: the turn runs on it and no device step is asked for.
//! - No Mac and no sign-in on the machine: the turn names the device code sign-in once; a turn
//!   sent while that step is pending waits for it and runs when it is approved, and a later start
//!   runs on the machine's own sign-in with no step at all.
//! - A team machine: refused as before, with no sign-in offered.
//!
//! The stand-in `codex` is the unmodified CLI's device flow in shape only (its page, its code, an
//! `auth.json` it writes itself); no provider is called.

use crate::agent_credentials::{AgentCredential, OPENAI_KEY};
use crate::agent_login::{self as login, Agent, Cli, Machine};
use crate::config::{Config, StoreMode};
use crate::hub::*;
use std::path::{Path, PathBuf};
use std::time::Duration;

const KEY: &str = "sk-carried-fixture-key-value-0123456789";

fn hub_at(root: &Path) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let home = root.join("home");
    std::fs::create_dir_all(home.join(".codex")).unwrap();
    // The carried key adds Codex's own `-c` overrides to the launch: the stand-in agent drops them.
    let agent = root.join("bin/codex-agent");
    std::fs::create_dir_all(root.join("bin")).unwrap();
    if !agent.exists() {
        crate::test_exec::write_executable(&agent, format!("#!/bin/sh\nexec python3 {fake}\n"));
    }
    let mut cfg = serde_json::from_value::<Config>(json!({
        "harnesses": {"codex-fake": {
            "argv": [agent],
            "family": "codex",
            "env": {"HOME": home, "CODEX_HOME": home.join(".codex")},
        }},
        "defaultHarness": "codex-fake"
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Local;
    cfg.profile_sources = crate::config::ProfileSources::none();
    let store = crate::store::open(&cfg.store, &root.join("store")).unwrap();
    let hub = Hub::new(cfg, store);
    // A machine of the person's own: no `etc/cmux/vm-kind` under the root, unless a test writes one.
    hub.set_vm_marker_root(root.to_owned());
    hub
}

fn credential() -> AgentCredential {
    AgentCredential::parse(&json!({"env": {OPENAI_KEY: KEY}})).unwrap()
}

fn launched(session: &Session) -> std::collections::BTreeMap<String, String> {
    session.launch_env.lock().unwrap().clone().unwrap_or_default()
}

fn text(words: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": words})]
}

/// A stand-in `codex login --device-auth`: counts the call in `calls`, prints the page and the
/// code as the CLI does, and signs in where `CODEX_HOME` says once `approve` exists.
fn codex_stub(root: &Path) -> PathBuf {
    let program = root.join("bin/codex");
    std::fs::create_dir_all(program.parent().unwrap()).unwrap();
    let body = format!(
        "#!/bin/sh\n[ \"$1\" = login ] || exit 9\n\
         if [ \"$2\" = status ]; then \
         if [ -s \"$CODEX_HOME/auth.json\" ]; then echo 'Logged in using ChatGPT' >&2; exit 0; fi; \
         echo 'Not logged in' >&2; exit 1; fi\n\
         echo call >> {calls}\n\
         printf '1. Open https://auth.openai.com/codex/device \\n2. Enter this one-time code\\n   ABCD-EFGH\\n'\n\
         i=0; while [ ! -e {approve} ]; do i=$((i+1)); [ $i -gt 600 ] && exit 3; sleep 0.05; done\n\
         printf '{{\"tokens\":{{\"id_token\":\"x\"}}}}' > \"$CODEX_HOME/auth.json\"\n",
        calls = root.join("calls").display(),
        approve = root.join("approve").display(),
    );
    crate::test_exec::write_executable(&program, body);
    program
}

fn device_steps(root: &Path) -> usize {
    std::fs::read_to_string(root.join("calls")).map(|t| t.lines().count()).unwrap_or(0)
}

/// The sign-in card's CLI for the chat's store, as `server/agent_login.rs` builds it.
fn cli(root: &Path) -> (Machine, Cli) {
    let home = root.join("home");
    let mut cli = Cli { program: codex_stub(root).display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("CODEX_HOME".into(), home.join(".codex").display().to_string());
    (Machine { root: root.to_owned(), home }, cli)
}

/// A chat started on the owner's credential, its agent and daemon then gone (a pause), and a new
/// daemon on the same store (the resume): it holds no credential.
async fn paused_and_resumed() -> (Arc<Hub>, Arc<Session>, cmux_unix_socket::TestDir) {
    let dir = cmux_unix_socket::short_test_dir("cred-device");
    std::fs::set_permissions(dir.path(), std::os::unix::fs::PermissionsExt::from_mode(0o700))
        .unwrap();
    let (resumed, restored) = carried_then_resumed(dir.path()).await;
    (resumed, restored, dir)
}

/// A chat started on the owner's credential at `root`, then paused and resumed with nothing carried.
async fn carried_then_resumed(root: &Path) -> (Arc<Hub>, Arc<Session>) {
    let first = hub_at(root);
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(credential()),
        ..NewRequest::default()
    };
    let session = first.new_session(req).await.unwrap();
    first.child_for(&session).await.unwrap();
    first.prompt(&session, text("before the pause"), "test", false).await.unwrap();
    first.store.flush_session(&session.id).unwrap();
    first.shutdown_all().await;
    drop(first);
    resume(root, &session.id)
}

fn resume(root: &Path, id: &str) -> (Arc<Hub>, Arc<Session>) {
    // The machine itself stopped: the kernel keyring that keeps a held credential across a
    // daemon handoff (`kept_credential.rs`) went with it.
    crate::kept_credential::forget(id);
    let resumed = hub_at(root);
    let restored = resumed.resolve(id).unwrap();
    assert!(restored.credential.lock().unwrap().is_none(), "a resumed daemon holds no credential");
    (resumed, restored)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_carried_credential_takes_the_turn_and_no_device_step_is_asked_for() {
    let (hub, session, dir) = paused_and_resumed().await;
    let (_machine, _cli) = cli(dir.path());
    let turn = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move { hub.prompt(&session, text("back"), "test", false).await })
    };
    tokio::time::sleep(Duration::from_millis(300)).await;
    hub.update_credential(&session.id, credential(), false).await.unwrap();
    let answer = tokio::time::timeout(Duration::from_secs(30), turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "the turn on the carried credential failed: {answer:?}");
    assert_eq!(launched(&session).get(OPENAI_KEY).map(String::as_str), Some(KEY));
    assert_eq!(device_steps(dir.path()), 0, "a carried credential asked for a device step");
    assert!(!login::pending(Agent::Codex, &dir.path().join("home/.codex")));
    assert!(!dir.path().join("home/.codex/auth.json").exists(), "a login was written");
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn no_login_and_nothing_carried_names_the_device_step_once_and_the_launch_then_goes_on() {
    let (hub, session, dir) = paused_and_resumed().await;
    let root = dir.path();
    let store = root.join("home/.codex");
    // The Mac is offline: the turn names the device code sign-in, and starts no agent.
    let e = tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&session, text("back after a pause"), "test", false),
    )
    .await
    .unwrap()
    .unwrap_err();
    let data = e.data.clone().unwrap_or_default();
    assert_eq!(data["errorKind"], "auth.signed_out", "{e:?}");
    assert_eq!(data["reason"], "agent.sign_in_required", "{e:?}");
    assert_eq!(
        data["signIn"],
        json!({
            "agent": "codex",
            "kind": "device_code",
            "method": "_acpmux/agent_login/start",
            "params": {"agent": "codex", "sessionId": session.id},
        }),
        "{e:?}"
    );
    assert!(e.message.starts_with("Codex is not signed in on this machine"), "{}", e.message);
    assert!(launched(&session).is_empty(), "an agent started with no way in");

    // The card starts that sign-in: the machine's own `codex` answers its page and code.
    let (machine, cli) = cli(root);
    assert_eq!(cli.store(Agent::Codex), store);
    let started = login::start(&machine, &cli, Agent::Codex, None).await.expect("started");
    assert_eq!(started.url, "https://auth.openai.com/codex/device");
    assert_eq!(started.user_code.as_deref(), Some("ABCD-EFGH"));
    assert!(login::pending(Agent::Codex, &store));

    // A turn sent while the code waits for its approval: held, neither refused nor a second step.
    let turn = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move { hub.prompt(&session, text("go on"), "test", false).await })
    };
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(!turn.is_finished(), "the turn did not wait for the pending device step");
    // The person approves on the provider's page: the CLI writes its own sign-in and ends.
    std::fs::write(root.join("approve"), "").unwrap();
    let done = login::finish(&started.login_id, None, None).await.expect("finished");
    assert!(done.signed_in);
    let answer = tokio::time::timeout(Duration::from_secs(30), turn).await.unwrap().unwrap();
    assert!(answer.is_ok(), "the held turn did not go on after the approval: {answer:?}");
    assert_eq!(launched(&session).get(OPENAI_KEY), None, "it runs on the machine's own sign-in");
    assert_eq!(device_steps(root), 1);
    hub.prompt(&session, text("and again"), "test", false).await.unwrap();
    hub.store.flush_session(&session.id).unwrap();
    hub.shutdown_all().await;
    drop(hub);

    // Another pause and resume, the Mac still offline: the machine is signed in, so no step.
    let (hub, session) = resume(root, &session.id);
    tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&session, text("a later day"), "test", false),
    )
    .await
    .unwrap()
    .expect("a signed-in machine was asked to sign in again");
    assert_eq!(device_steps(root), 1, "one device step per machine");
    // The Mac comes back: the carry is the default again.
    hub.update_credential(&session.id, credential(), false).await.unwrap();
    hub.prompt(&session, text("with the Mac"), "test", false).await.unwrap();
    assert_eq!(launched(&session).get(OPENAI_KEY).map(String::as_str), Some(KEY));
    hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_team_machine_is_refused_and_offered_no_sign_in() {
    let (hub, session, dir) = paused_and_resumed().await;
    let root = dir.path();
    // Every member is the same Unix user here: an own sign-in would be everyone's.
    std::fs::create_dir_all(root.join("etc/cmux")).unwrap();
    std::fs::write(root.join("etc/cmux/vm-kind"), "team\n").unwrap();
    let e = tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&session, text("back after a pause"), "test", false),
    )
    .await
    .unwrap()
    .unwrap_err();
    let data = e.data.clone().unwrap_or_default();
    assert_eq!(data["errorKind"], "credentials.needs_mac", "{e:?}");
    assert!(data.get("signIn").is_none(), "a team machine was offered a sign-in: {e:?}");
    assert!(launched(&session).is_empty());
    // And the sign-in itself refuses there, whoever asks.
    let (machine, cli) = cli(root);
    let refused = login::start(&machine, &cli, Agent::Codex, None).await.unwrap_err();
    assert_eq!(refused.reason, login::reason::SHARED_MACHINE);
    assert_eq!(device_steps(root), 0);
    // A sign-in someone left in the store does not open the machine either.
    std::fs::write(root.join("home/.codex/auth.json"), r#"{"tokens":{"id_token":"x"}}"#).unwrap();
    let e = tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&session, text("again"), "test", false),
    )
    .await
    .unwrap()
    .unwrap_err();
    assert_eq!(e.data.unwrap_or_default()["errorKind"], "credentials.needs_mac");
    hub.shutdown_all().await;
}

/// The broker, end to end on one of the person's own machines: Codex signs in once there with the
/// device code, and every later Codex chat of theirs on that machine runs on that sign-in. A second
/// new chat and a chat moved in from the Mac with nothing carried ask for no second step, and a
/// work machine forked from this one keeps none of the sign-in.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_device_sign_in_serves_a_second_chat_and_a_moved_chat_and_a_fork_keeps_none() {
    // The first chat, nothing carried and no sign-in here: it names the device code step.
    let (hub, first, dir) = paused_and_resumed().await;
    let root = dir.path();
    let store = root.join("home/.codex");
    let (machine, cli) = cli(root);
    // The harness a moved Codex chat names: the unmodified `codex app-server` on this machine.
    {
        let mut config = hub.config.write().await;
        let moved: crate::config::HarnessProfile = serde_json::from_value(json!({
            "argv": [cli.program, "app-server"], "family": "codex", "kind": "acp",
            "env": {"HOME": root.join("home"), "CODEX_HOME": &store, "OPENAI_API_KEY": ""},
        }))
        .unwrap();
        config.harnesses.insert("codex-moved".into(), moved);
    }
    let e = tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&first, text("hi"), "test", false),
    )
    .await
    .unwrap()
    .unwrap_err();
    let data = e.data.clone().unwrap_or_default();
    assert_eq!(data["errorKind"], "auth.signed_out", "{e:?}");
    assert_eq!(data["signIn"]["kind"], "device_code", "{e:?}");

    // Before the sign-in, a chat moved in with nothing carried cannot start here either.
    let moved_meta = |id: &str| -> SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": "moved",
            "harness": "codex-moved", "cwd": std::env::temp_dir(), "agentSessionId": "native",
            "status": "idle", "createdAt": 1, "updatedAt": 1,
            "credentialConnection": "source-only-binding", "credentialWithdrawn": true,
        }))
        .unwrap()
    };
    let mut before = moved_meta("moved-before");
    let refused = hub.prepare_move_without_credential(&mut before).await.unwrap_err();
    assert_eq!(refused.data.unwrap()["reason"], "credentials.needed");

    // The person signs in once, on this machine, with the machine's own `codex`.
    let started = login::start(&machine, &cli, Agent::Codex, None).await.expect("started");
    assert_eq!(started.user_code.as_deref(), Some("ABCD-EFGH"));
    std::fs::write(root.join("approve"), "").unwrap();
    assert!(login::finish(&started.login_id, None, None).await.expect("finished").signed_in);
    hub.prompt(&first, text("go on"), "test", false).await.expect("the first chat runs");

    // A second chat, also with nothing carried: no second step, no token handed to it.
    hub.shutdown_all().await;
    drop(hub);
    let (hub, second) = carried_then_resumed(root).await;
    tokio::time::timeout(
        Duration::from_secs(30),
        hub.prompt(&second, text("second"), "test", false),
    )
    .await
    .unwrap()
    .expect("a second chat on a signed-in machine was asked to sign in again");
    assert_eq!(launched(&second).get(OPENAI_KEY), None, "no token was handed to the second chat");
    {
        let mut config = hub.config.write().await;
        let moved: crate::config::HarnessProfile = serde_json::from_value(json!({
            "argv": [cli.program, "app-server"], "family": "codex", "kind": "acp",
            "env": {"HOME": root.join("home"), "CODEX_HOME": &store, "OPENAI_API_KEY": ""},
        }))
        .unwrap();
        config.harnesses.insert("codex-moved".into(), moved);
    }

    // A chat moved in from the Mac, its binding withdrawn: it starts on the same sign-in.
    let mut moved = moved_meta("moved-after");
    hub.prepare_move_without_credential(&mut moved)
        .await
        .expect("a moved Codex chat on a signed-in machine was asked to sign in again");
    assert!(moved.credential_connection.is_none());
    assert!(!moved.credential_withdrawn);
    assert_eq!(device_steps(root), 1, "one device step for every chat on this machine");

    // A work machine forked from this one: its copy of the home loses the sign-in before any
    // command runs, and no login variable reaches it.
    let fork = root.join("fork-home");
    std::fs::create_dir_all(fork.join(".codex")).unwrap();
    std::fs::copy(store.join("auth.json"), fork.join(".codex/auth.json")).unwrap();
    let fork_store = fork.join(".codex").display().to_string();
    let paths = crate::placement::work_vm_login::login_paths(&fork, |k| {
        (k == "CODEX_HOME").then(|| fork_store.clone())
    });
    crate::placement::work_vm_login::scrub_paths(&paths).unwrap();
    assert!(!fork.join(".codex/auth.json").exists(), "a fork kept the Codex sign-in");
    assert!(crate::placement::run_vm_env::dropped(std::ffi::OsStr::new(
        "CMUX_CHATGPT_ACCESS_TOKEN"
    )));
    // The machine that signed in still holds its own.
    assert!(login::signed_in_at(Agent::Codex, &store));
    hub.shutdown_all().await;
}

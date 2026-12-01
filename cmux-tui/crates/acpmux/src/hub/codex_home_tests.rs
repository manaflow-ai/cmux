//! Two of one person's Cloud machines, each a hub of its own with its own home folder, joined by
//! a link that runs the home machine's own answer (`codex_home::run_from`) for the asking
//! machine's proven key. Leo, 2026-12-01: "as for codecs, can we just do that broker thing?"
//!
//! - Signed in once on machine A (the device step, counted): a chat on machine B with nothing
//!   carried runs on A's short-lived token, and B is shown no device step and keeps no sign-in.
//! - Turns on B across a forced expiry: the next turn runs on a new token, nothing asked of the
//!   person; A's own `codex` did the renewing, and its refresh token never left A.
//! - Another person's machine is refused; a team machine neither serves nor asks.
//! - A home machine that is gone: B names its own device step within the bound, never a hang.
//!
//! The stand-in `codex` has the unmodified CLI's shape only: `login --device-auth` prints the
//! page and the code and writes its own `auth.json`; `app-server` answers `account/read` and
//! renews a sign-in that is close to its expiry (or when asked to), as Codex does. No provider
//! is called.

use crate::agent_credentials::{AgentCredential, CHATGPT_TOKEN, OPENAI_KEY};
use crate::agent_login::{self as login, Agent, Cli, Machine};
use crate::codex_home::{self, Choice, Link, reason};
use crate::config::{Config, StoreMode};
use crate::hub::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

const KEY: &str = "sk-carried-fixture-key-value-0123456789";
/// What the stand-in writes as its refresh token: it must never be found off machine A.
const REFRESH_SECRET: &str = "rt-fixture-secret";

const CODEX: &str = r#"#!/usr/bin/env python3
import base64, json, os, sys, time
ROOT = "@ROOT@"
AUTH = os.path.join(os.environ["CODEX_HOME"], "auth.json")
def b64(d): return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
def said(name, default):
    try: return open(os.path.join(ROOT, name)).read().strip()
    except OSError: return default
def note(name):
    with open(os.path.join(ROOT, name), "a") as f: f.write("call\n")
def sign_in():
    n = int(said("n", "0")) + 1
    open(os.path.join(ROOT, "n"), "w").write(str(n))
    claims = {"exp": int(time.time()) + int(said("life", "3600")), "n": n,
              "https://api.openai.com/auth": {"chatgpt_account_id": "acct-fixture"}}
    access = b64({"alg": "none"}) + "." + b64(claims) + ".sig"
    tmp = AUTH + ".tmp"
    json.dump({"tokens": {"id_token": "x", "access_token": access, "account_id": "acct-fixture",
                          "refresh_token": "rt-fixture-secret-%d" % n}}, open(tmp, "w"))
    os.replace(tmp, AUTH)
if sys.argv[1:2] == ["login"]:
    note("calls")
    print("1. Open https://auth.openai.com/codex/device \n2. Enter this one-time code\n   ABCD-EFGH", flush=True)
    for _ in range(600):
        if os.path.exists(os.path.join(ROOT, "approve")): break
        time.sleep(0.05)
    else: sys.exit(3)
    sign_in()
elif sys.argv[1:2] == ["app-server"]:
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("method") != "account/read": continue
        token = json.load(open(AUTH))["tokens"]["access_token"]
        exp = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))["exp"]
        forced = m.get("params", {}).get("refreshToken")
        if not os.path.exists(os.path.join(ROOT, "provider-down")) and (forced or exp - time.time() < 300):
            note("refreshes")
            sign_in()
        print(json.dumps({"id": 1, "result": {}}), flush=True)
        break
else:
    sys.exit(9)
"#;

fn hub_at(root: &Path) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let home = root.join("home");
    std::fs::create_dir_all(home.join(".codex")).unwrap();
    // The token adds Codex's own `-c` overrides to the launch: the stand-in agent drops them.
    let agent = root.join("bin/codex-agent");
    std::fs::create_dir_all(root.join("bin")).unwrap();
    if !agent.exists() {
        crate::test_exec::write_executable(&agent, format!("#!/bin/sh\nexec python3 {fake}\n"));
        let stub = CODEX.replace("@ROOT@", &root.display().to_string());
        crate::test_exec::write_executable(&root.join("bin/codex"), stub);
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
    // A Cloud machine of the person's own: no `etc/cmux/vm-kind` under the root.
    hub.set_vm_marker_root(root.to_owned());
    hub.codex_home.set_choice(Choice::Auto);
    hub.codex_home.set_cli(cli(root).1);
    hub
}

fn cli(root: &Path) -> (Machine, Cli) {
    let home = root.join("home");
    let program = root.join("bin/codex").display().to_string();
    let mut cli = Cli { program, ..Cli::default() };
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("CODEX_HOME".into(), home.join(".codex").display().to_string());
    (Machine { root: root.to_owned(), home }, cli)
}

fn dir(name: &str) -> cmux_unix_socket::TestDir {
    let dir = cmux_unix_socket::short_test_dir(name);
    std::fs::set_permissions(dir.path(), std::os::unix::fs::PermissionsExt::from_mode(0o700))
        .unwrap();
    dir
}

fn count(root: &Path, name: &str) -> usize {
    std::fs::read_to_string(root.join(name)).map(|t| t.lines().count()).unwrap_or(0)
}

fn text(words: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": words})]
}

fn launched_token(session: &Session) -> Option<String> {
    session.launch_env.lock().unwrap().as_ref().and_then(|env| env.get(CHATGPT_TOKEN).cloned())
}

fn left(token: &str) -> i64 {
    crate::agent_credentials::chatgpt_token_expiry(token).unwrap() - codex_home::now_secs()
}

/// The access token in machine `root`'s own Codex sign-in.
fn signed_in_token(root: &Path) -> String {
    codex_home::read_access(&root.join("home/.codex/auth.json")).expect("signed in").access_token
}

/// The person signs Codex in on machine `root` with the device code: its one device step.
async fn sign_in(root: &Path) {
    let (machine, cli) = cli(root);
    let started = login::start(&machine, &cli, Agent::Codex, None).await.expect("started");
    assert_eq!(started.user_code.as_deref(), Some("ABCD-EFGH"));
    std::fs::write(root.join("approve"), "").unwrap();
    assert!(login::finish(&started.login_id, None, None).await.expect("finished").signed_in);
    assert_eq!(count(root, "calls"), 1);
}

/// A chat started on the owner's carried credential, its agent and daemon then gone (a pause),
/// and a new daemon on the same store (the resume) with no Mac online: it holds no credential.
async fn resumed_with_nothing_carried(root: &Path) -> (Arc<Hub>, Arc<Session>) {
    let first = hub_at(root);
    let carried = AgentCredential::parse(&json!({"env": {OPENAI_KEY: KEY}})).unwrap();
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        credential: Some(carried),
        ..NewRequest::default()
    };
    let session = first.new_session(req).await.unwrap();
    first.child_for(&session).await.unwrap();
    first.prompt(&session, text("before the pause"), "test", false).await.unwrap();
    first.store.flush_session(&session.id).unwrap();
    first.shutdown_all().await;
    drop(first);
    crate::kept_credential::forget(&session.id);
    let resumed = hub_at(root);
    let restored = resumed.resolve(&session.id).unwrap();
    assert!(restored.credential.lock().unwrap().is_none(), "a resumed daemon holds no credential");
    (resumed, restored)
}

/// The way from machine B to machine A: A's own answer for B's key, or a machine that is gone.
struct ToHome {
    home: Arc<Hub>,
    from: &'static str,
    gone: AtomicBool,
    asks: AtomicU64,
}

#[async_trait::async_trait]
impl Link for ToHome {
    async fn ask(&self, _hub: &Hub, _key: &str, _wait: Duration) -> Result<Value, RpcError> {
        self.asks.fetch_add(1, Ordering::SeqCst);
        if self.gone.load(Ordering::SeqCst) {
            // A paused machine: its circuit never answers.
            std::future::pending::<()>().await;
        }
        codex_home::run_from(&self.home, self.from).await
    }
}

/// A and B list each other as the same person's machines, and B reaches A.
fn join(a: &Arc<Hub>, b: &Arc<Hub>) -> Arc<ToHome> {
    a.set_mesh_book_machines([("key-b".to_owned(), "machine-b".to_owned())].into());
    b.set_mesh_book_machines([("key-a".to_owned(), "machine-a".to_owned())].into());
    let link = Arc::new(ToHome {
        home: a.clone(),
        from: "key-b",
        gone: AtomicBool::new(false),
        asks: AtomicU64::new(0),
    });
    b.codex_home.set_link(link.clone());
    link
}

fn code(error: &RpcError) -> String {
    error.data.as_ref().and_then(|d| d["code"].as_str()).unwrap_or_default().to_owned()
}

/// Every file under `root` that holds `needle`.
fn files_with(root: &Path, needle: &str) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut dirs = vec![root.to_owned()];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                dirs.push(path);
            } else if std::fs::read(&path)
                .is_ok_and(|bytes| String::from_utf8_lossy(&bytes).contains(needle))
            {
                found.push(path);
            }
        }
    }
    found
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_second_machine_runs_on_the_home_machines_token_and_is_shown_no_device_step() {
    let (da, db) = (dir("home-a"), dir("home-b"));
    let a = hub_at(da.path());
    sign_in(da.path()).await;
    let (b, session) = resumed_with_nothing_carried(db.path()).await;
    let link = join(&a, &b);

    // No Mac online and no sign-in on B: the turn runs, on A's short-lived token.
    let turn = tokio::time::timeout(
        Duration::from_secs(30),
        b.prompt(&session, text("back after a pause"), "test", false),
    )
    .await
    .unwrap();
    assert!(turn.is_ok(), "the turn did not run on the home machine's token: {turn:?}");
    assert_eq!(launched_token(&session), Some(signed_in_token(da.path())));
    assert_eq!(link.asks.load(Ordering::SeqCst), 1);

    // One device step in all, on A. B was shown none and keeps no sign-in of its own.
    assert_eq!(count(da.path(), "calls"), 1);
    assert_eq!(count(db.path(), "calls"), 0, "a second machine was shown a device step");
    let store = db.path().join("home/.codex");
    assert!(!login::pending(Agent::Codex, &store));
    assert!(!store.join("auth.json").exists(), "a sign-in was written on the second machine");
    // A's token was fresh: its `codex` was not run, and nothing but the access token left A.
    assert_eq!(count(da.path(), "refreshes"), 0);
    assert!(!files_with(da.path(), REFRESH_SECRET).is_empty(), "the fixture's secret is on A");
    assert_eq!(files_with(db.path(), REFRESH_SECRET), Vec::<PathBuf>::new());

    // The next turn asks for nothing: the token has life left.
    b.prompt(&session, text("and again"), "test", false).await.unwrap();
    assert_eq!(link.asks.load(Ordering::SeqCst), 1);
    b.shutdown_all().await;
    a.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn turns_cross_a_forced_expiry_on_a_new_token_with_nothing_asked_of_the_person() {
    let (da, db) = (dir("home-a"), dir("home-b"));
    let a = hub_at(da.path());
    // The provider's tokens live four seconds for now: the expiry is forced, not waited out.
    std::fs::write(da.path().join("life"), "4").unwrap();
    sign_in(da.path()).await;
    let (b, session) = resumed_with_nothing_carried(db.path()).await;
    let _link = join(&a, &b);

    b.prompt(&session, text("turn one"), "test", false).await.expect("turn one");
    let first = launched_token(&session).expect("turn one ran on a token");
    assert!(left(&first) <= 4, "the first token lives {} s", left(&first));
    // A's own codex renewed its sign-in (it was close to its expiry); the daemon called no one.
    let renewed = count(da.path(), "refreshes");
    assert!(renewed >= 1, "the home machine's codex was not asked to look at its sign-in");

    // The token expires while the agent stays up. Codex reads its token once per process.
    std::fs::write(da.path().join("life"), "3600").unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert!(left(&first) < 0);
    assert!(session.child.lock().await.is_some(), "the agent stays up between the turns");

    // The next turn: a new token from A, the agent restarted on it, nothing asked of the person.
    let turn = tokio::time::timeout(
        Duration::from_secs(30),
        b.prompt(&session, text("turn two, past the expiry"), "test", false),
    )
    .await
    .unwrap();
    assert!(turn.is_ok(), "the turn past the expiry failed: {turn:?}");
    let second = launched_token(&session).expect("turn two ran on a token");
    assert_ne!(second, first, "the turn past the expiry ran on the expired token");
    assert!(left(&second) > 3000, "the new token lives {} s", left(&second));
    assert_eq!(second, signed_in_token(da.path()));
    assert_eq!(count(da.path(), "refreshes"), renewed + 1, "one renewal for the expiry");

    // A later turn runs on the same token: nothing is asked for while it has life.
    b.prompt(&session, text("turn three"), "test", false).await.expect("turn three");
    assert_eq!(launched_token(&session), Some(second));
    assert_eq!(count(da.path(), "refreshes"), renewed + 1);
    // Still one device step in all, and none of A's long-lived sign-in on B.
    assert_eq!((count(da.path(), "calls"), count(db.path(), "calls")), (1, 0));
    assert_eq!(files_with(db.path(), REFRESH_SECRET), Vec::<PathBuf>::new());
    b.shutdown_all().await;
    a.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_start_past_the_expiry_takes_a_new_token_first() {
    let (da, db) = (dir("home-a"), dir("home-b"));
    let a = hub_at(da.path());
    std::fs::write(da.path().join("life"), "2").unwrap();
    sign_in(da.path()).await;
    let expired = signed_in_token(da.path());
    std::fs::write(da.path().join("life"), "3600").unwrap();
    let (b, session) = resumed_with_nothing_carried(db.path()).await;
    let _link = join(&a, &b);
    // The chat's agent is asleep and the token it last ran on has expired.
    let held = codex_home::Issued::of(&expired).unwrap().credential().unwrap();
    *session.credential.lock().unwrap() = Some(held);
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(left(&expired) < 0);

    b.prompt(&session, text("wake"), "test", false).await.expect("the wake");
    let token = launched_token(&session).expect("the wake ran on a token");
    assert_ne!(token, expired);
    assert!(left(&token) > 3000);
    assert_eq!(count(db.path(), "calls"), 0);
    b.shutdown_all().await;
    a.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_the_same_persons_machine_is_answered_and_a_team_machine_never_is() {
    let (da, db) = (dir("home-a"), dir("home-b"));
    let a = hub_at(da.path());
    sign_in(da.path()).await;
    let b = hub_at(db.path());
    let _link = join(&a, &b);

    // The person's own other machine: the access token, its expiry and its account; no more.
    let answered = codex_home::run_from(&a, "key-b").await.expect("the person's own machine");
    let mut keys: Vec<&str> = answered.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["accessToken", "account", "expiresAt"]);
    assert_eq!(answered["accessToken"], signed_in_token(da.path()));
    assert!(!answered.to_string().contains(REFRESH_SECRET));

    // A team-mate's machine, or anyone else's: not in this person's rows of the book. Refused,
    // whatever key it proved, and so is a circuit that proved none.
    for stranger in ["key-of-a-team-mate", "key-a", ""] {
        let refused = codex_home::run_from(&a, stranger).await.unwrap_err();
        assert_eq!(code(&refused), reason::NOT_SAME_PERSON, "{stranger:?}: {refused:?}");
    }

    // The setting: off, or moved to another machine.
    a.codex_home.set_choice(Choice::Off);
    assert_eq!(code(&codex_home::run_from(&a, "key-b").await.unwrap_err()), reason::OFF);
    assert!(!codex_home::serves(&a).await);
    a.codex_home.set_choice(Choice::Named("some-other-machine".into()));
    assert_eq!(code(&codex_home::run_from(&a, "key-b").await.unwrap_err()), reason::NOT_HOME);
    a.codex_home.set_choice(Choice::Named(crate::hand::pair::hostname()));
    assert!(codex_home::run_from(&a, "key-b").await.is_ok());
    // B asks only the machine its setting names.
    b.codex_home.set_choice(Choice::Named("machine-a".into()));
    assert!(b.codex_home_token().await.is_ok());
    b.codex_home.set_choice(Choice::Named("machine-z".into()));
    assert_eq!(b.codex_home_token().await.unwrap_err(), reason::UNREACHABLE);
    b.codex_home.set_choice(Choice::Off);
    assert_eq!(b.codex_home_token().await.unwrap_err(), reason::OFF);
    b.codex_home.set_choice(Choice::Auto);
    a.codex_home.set_choice(Choice::Auto);

    // A team machine (every member is the same Unix user): it shares no sign-in, and asks none.
    std::fs::create_dir_all(da.path().join("etc/cmux")).unwrap();
    std::fs::write(da.path().join("etc/cmux/vm-kind"), "team\n").unwrap();
    assert_eq!(code(&codex_home::run_from(&a, "key-b").await.unwrap_err()), reason::SHARED);
    assert!(!codex_home::serves(&a).await);
    std::fs::create_dir_all(db.path().join("etc/cmux")).unwrap();
    std::fs::write(db.path().join("etc/cmux/vm-kind"), "team\n").unwrap();
    assert_eq!(b.codex_home_token().await.unwrap_err(), reason::SHARED);
    b.shutdown_all().await;
    a.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_home_machine_that_is_gone_or_signed_out_leaves_the_device_step_and_never_a_hang() {
    let (da, db) = (dir("home-a"), dir("home-b"));
    let a = hub_at(da.path());
    let (b, session) = resumed_with_nothing_carried(db.path()).await;
    let link = join(&a, &b);
    let device_step = |e: &RpcError| {
        let data = e.data.clone().unwrap_or_default();
        assert_eq!(data["errorKind"], "auth.signed_out", "{e:?}");
        assert_eq!(data["signIn"]["kind"], "device_code", "{e:?}");
        assert!(super::names_device_sign_in(e));
    };

    // A is reachable but nobody signed Codex in there: B names its own device step.
    let refused = b.prompt(&session, text("one"), "test", false).await.unwrap_err();
    device_step(&refused);
    assert_eq!(code(&codex_home::run_from(&a, "key-b").await.unwrap_err()), reason::NOT_SIGNED_IN);

    // A is paused: its circuit never answers. The start waits the bound, then names the step.
    sign_in(da.path()).await;
    link.gone.store(true, Ordering::SeqCst);
    b.codex_home.set_link(link.clone());
    let began = Instant::now();
    let refused = tokio::time::timeout(
        Duration::from_secs(30),
        b.prompt(&session, text("two"), "test", false),
    )
    .await
    .expect("a gone home machine hung the start")
    .unwrap_err();
    device_step(&refused);
    let bound = super::credentials::OWNER_CREDENTIAL_WAIT + codex_home::ASK_WAIT;
    assert!(began.elapsed() < bound + Duration::from_secs(3), "{:?}", began.elapsed());
    assert!(began.elapsed() >= codex_home::ASK_WAIT, "{:?}", began.elapsed());
    // Asked again at once: the home that just gave no answer is not waited on a second time.
    let began = Instant::now();
    device_step(&b.prompt(&session, text("three"), "test", false).await.unwrap_err());
    assert!(
        began.elapsed() < super::credentials::OWNER_CREDENTIAL_WAIT + Duration::from_secs(2),
        "{:?}",
        began.elapsed()
    );
    assert!(session.launch_env.lock().unwrap().is_none(), "an agent started with no way in");

    // A token that expired while the home is gone is dropped, not launched on.
    std::fs::write(da.path().join("life"), "1").unwrap();
    std::fs::write(da.path().join("n"), "7").unwrap();
    let (_, cli) = cli(da.path());
    codex_home::refresh_with_cli(&cli, true, Duration::from_secs(20)).await.unwrap();
    let dying = signed_in_token(da.path());
    tokio::time::sleep(Duration::from_secs(2)).await;
    *session.credential.lock().unwrap() = codex_home::Issued::of(&dying).unwrap().credential();
    device_step(&b.prompt(&session, text("four"), "test", false).await.unwrap_err());
    assert!(session.credential.lock().unwrap().is_none(), "an expired token stayed held");
    b.shutdown_all().await;
    a.shutdown_all().await;
}

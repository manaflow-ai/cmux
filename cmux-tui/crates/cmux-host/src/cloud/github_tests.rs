//! The agent's side of a GitHub token ask against a fake Cloud API: the
//! request it sends (route, bearer, body), the reply line it builds, and
//! that neither the journal note nor a refusal carries a token.

use std::collections::VecDeque;
use std::io::{BufRead, BufReader};
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};

use cmux_server_core::install_key::{InstallKey, SystemRandom};
use serde_json::{Value, json};

use super::client::{CloudClient, Http};
use super::github::{TOKEN_PATH, TokenAsk, note_for, reply_for};
use super::github_minter::Minter;
use super::sender::Answer;
use super::wire::{Bound, Env};

const DEV: &str = "https://cmux-api-development.debussy.workers.dev";
const TEAM: &str = "team_t0000000000000000001";
const INSTALL: &str = "inst_v0000000000000000004";
const T0: u64 = 1_790_000_000_000;
const SECRET: &str = "ghs_fake_installation_token_0000000000";

#[derive(Default)]
struct State {
    seen: Vec<(String, Option<String>, Value)>,
    tokens_minted: usize,
    answers: VecDeque<(u16, Value)>,
}

#[derive(Clone, Default)]
struct Fake(Arc<Mutex<State>>);

impl Http for Fake {
    fn post(&self, url: &str, body: &Value, bearer: Option<&str>) -> Result<(u16, Value), String> {
        let mut st = self.0.lock().unwrap();
        st.seen.push((url.to_owned(), bearer.map(str::to_owned), body.clone()));
        match url.strip_prefix(DEV).unwrap_or("") {
            "/v1/auth/challenge" => Ok((
                200,
                json!({ "install": INSTALL, "nonce": "n-1", "message_prefix": format!("cmux-auth-v1\ndevelopment\n{INSTALL}\n") }),
            )),
            "/v1/auth/token" => {
                st.tokens_minted += 1;
                let n = st.tokens_minted;
                Ok((
                    200,
                    json!({ "access_token": format!("bearer-{n}"), "token_type": "Bearer", "expires_at": T0 + 600_000, "install": INSTALL, "user": "user_u0000000000000000001", "grant": "grant_v000000000000000004", "team": "team_t0000000000000000001" }),
                ))
            }
            TOKEN_PATH => Ok(st.answers.pop_front().unwrap_or((500, json!({})))),
            _ => Ok((404, json!({}))),
        }
    }
}

fn client(fake: &Fake) -> CloudClient<Fake> {
    client_with(fake.clone())
}

fn client_with<H: Http>(http: H) -> CloudClient<H> {
    let bound = Bound {
        machine: "vm_m0000000000000000004".to_owned(),
        team: TEAM.to_owned(),
        host: "host_h0000000000000000004".to_owned(),
        epoch: 1,
        install: INSTALL.to_owned(),
        user: "user_u0000000000000000001".to_owned(),
        grant: "grant_v000000000000000004".to_owned(),
        env: Env::Dev,
        api_origin: DEV.to_owned(),
        keyset: Value::Null,
        bound_at: T0,
    };
    let key = InstallKey::generate(&SystemRandom::new()).unwrap();
    CloudClient::new(http, bound, key)
}

fn ask(perms: Value) -> TokenAsk {
    TokenAsk::from_json(
        &json!({ "repo": "manaflow-ai/cmux", "permissions": perms, "label": "git-credential" }),
    )
    .unwrap()
}

fn minted() -> (u16, Value) {
    (
        200,
        json!({ "token": SECRET, "expires_at": "2026-10-25T02:00:00Z", "repo": "manaflow-ai/cmux",
                "permissions": { "contents": "write" }, "token_id": "0123456789abcdef" }),
    )
}

#[test]
fn asks_the_token_route_as_the_vm_install_for_its_team() {
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.push_back(minted());
    let mut c = client(&fake);
    let a = ask(json!({ "contents": "write" }));
    let answer = c.github_token(&a, T0);
    let reply = reply_for(&a, &answer);
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["token"], SECRET);
    assert_eq!(reply["expires_at"], "2026-10-25T02:00:00Z");
    let st = fake.0.lock().unwrap();
    let (url, bearer, body) = st.seen.last().unwrap().clone();
    assert_eq!(url, format!("{DEV}{TOKEN_PATH}"));
    assert_eq!(bearer.as_deref(), Some("bearer-1"), "the vm install's bearer, minted by the agent");
    assert_eq!(
        body,
        json!({ "team": TEAM, "repo": "manaflow-ai/cmux", "permissions": { "contents": "write" }, "label": "git-credential" })
    );
    let note = note_for(&a, &reply);
    assert_eq!(note, "github token manaflow-ai/cmux contents:write: minted");
    assert!(!note.contains(SECRET));
}

/// cmux#66109: GitHub's newer installation tokens (~390 bytes, with `-` and `.`) are handed to git
/// and gh; before, every mint on a Cloud machine was refused as `integration.bad_answer`.
#[test]
fn a_newer_format_installation_token_is_handed_over() {
    let long = format!("ghs_{}.{}-{}", "a".repeat(200), "B".repeat(120), "c9_".repeat(20));
    assert!(long.len() > 380);
    let answer = Answer::Http {
        status: 200,
        body: json!({ "token": long, "expires_at": "2026-10-25T02:00:00Z", "repo": "manaflow-ai/cmux",
                      "permissions": { "contents": "write", "metadata": "read" }, "token_id": "0123456789abcdef" }),
    };
    let reply = reply_for(&ask(json!({ "contents": "write" })), &answer);
    assert_eq!(reply["ok"], true, "{reply}");
    assert_eq!(reply["token"], long);
    for bad in ["ghs_", "ghs_a b", "ghs_a/b", "ghp_abc", "Bearer ghs_abc"] {
        assert!(!super::github::installation_token(bad), "{bad}");
    }
    assert!(super::github::installation_token(&format!("ghs_{}", "a".repeat(2044))));
    assert!(!super::github::installation_token(&format!("ghs_{}", "a".repeat(2045))));
}

#[test]
fn a_policy_refusal_is_passed_through_without_a_bearer_retry() {
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.push_back((
        403,
        json!({ "error": { "code": "policy.denied", "message": "contents:write is over the grant" } }),
    ));
    let mut c = client(&fake);
    let a = ask(json!({ "contents": "write" }));
    let reply = reply_for(&a, &c.github_token(&a, T0));
    assert_eq!(
        reply,
        json!({ "ok": false, "status": 403, "error": { "code": "policy.denied", "message": "contents:write is over the grant" } })
    );
    let st = fake.0.lock().unwrap();
    assert_eq!(st.tokens_minted, 1);
    assert_eq!(st.seen.iter().filter(|s| s.0.ends_with(TOKEN_PATH)).count(), 1);
}

/// A 401 or an `auth.*` 403 drops the bearer and retries once.
#[test]
fn a_stale_bearer_is_dropped_and_retried_once() {
    for (status, code) in [(401, "auth.required"), (403, "auth.forbidden")] {
        let fake = Fake::default();
        fake.0
            .lock()
            .unwrap()
            .answers
            .extend([(status, json!({ "error": { "code": code } })), minted()]);
        let mut c = client(&fake);
        let a = ask(json!({ "contents": "read" }));
        assert_eq!(reply_for(&a, &c.github_token(&a, T0))["ok"], true, "{code}");
        let st = fake.0.lock().unwrap();
        assert_eq!(st.tokens_minted, 2);
        assert_eq!(st.seen.last().unwrap().1.as_deref(), Some("bearer-2"));
    }
}

#[test]
fn rate_limits_and_transport_errors_become_refusals() {
    let limited = Answer::Http {
        status: 429,
        body: json!({ "error": { "code": "rate_limited", "message": "slow down" }, "retry_after": 30 }),
    };
    let a = ask(json!({ "contents": "read" }));
    let reply = reply_for(&a, &limited);
    assert_eq!(reply["error"]["code"], "rate_limited");
    assert_eq!(reply["retry_after"], 30);
    assert_eq!(reply_for(&a, &Answer::Transport)["error"]["code"], "integration.unreachable");
    // A 200 without a token is not a success.
    let empty = Answer::Http { status: 200, body: json!({ "expires_at": "x" }) };
    assert_eq!(reply_for(&a, &empty)["ok"], false);
    let unknown = Answer::Http { status: 502, body: json!({}) };
    assert_eq!(reply_for(&a, &unknown)["error"]["code"], "http.502");
}

#[test]
fn a_refusal_keeps_a_github_configure_page_and_drops_any_other_url() {
    let a = ask(json!({ "contents": "read" }));
    let page = "https://github.com/organizations/acme/settings/installations/9";
    let refused = |url: &str| {
        let body =
            json!({ "error": { "code": "policy.denied", "message": "m", "configure_url": url } });
        reply_for(&a, &Answer::Http { status: 403, body })["error"].clone()
    };
    assert_eq!(
        refused(page),
        json!({ "code": "policy.denied", "message": "m", "configure_url": page })
    );
    for other in [
        "http://github.com/settings/installations/9",
        "https://evil.example/settings",
        "https://github.com.evil.example/x",
        "https://github.com/settings?token=x",
        "https://github.com/",
    ] {
        assert_eq!(refused(other), json!({ "code": "policy.denied", "message": "m" }), "{other}");
    }
}

#[test]
fn a_refusal_keeps_a_known_deny_reason_and_drops_any_other() {
    let a = ask(json!({ "contents": "read" }));
    let refused = |reason: &str| {
        let body =
            json!({ "error": { "code": "policy.denied", "message": "m", "reason": reason } });
        reply_for(&a, &Answer::Http { status: 403, body })["error"].clone()
    };
    for reason in super::github::DENY_REASONS {
        assert_eq!(
            refused(reason),
            json!({ "code": "policy.denied", "message": "m", "reason": reason })
        );
    }
    for other in ["", "something_new", "repo_not_granted\nx", "<script>"] {
        assert_eq!(refused(other), json!({ "code": "policy.denied", "message": "m" }), "{other:?}");
    }
}

#[test]
fn asks_are_checked_before_they_reach_the_api() {
    let bad = |v: Value| TokenAsk::from_json(&v).is_err();
    assert!(bad(json!({ "repo": "manaflow-ai", "permissions": { "contents": "read" } })));
    assert!(bad(json!({ "repo": "a/b/c", "permissions": { "contents": "read" } })));
    assert!(bad(json!({ "repo": "a/..", "permissions": { "contents": "read" } })));
    assert!(bad(json!({ "repo": "a/b", "permissions": {} })));
    assert!(bad(json!({ "repo": "a/b", "permissions": { "administration": "write" } })));
    assert!(bad(json!({ "repo": "a/b", "permissions": { "contents": "admin" } })));
    assert!(bad(
        json!({ "repo": "a/b", "permissions": { "contents": "read" }, "label": "has space" })
    ));
    let ok =
        TokenAsk::from_json(&json!({ "repo": "a-b/c.d_e", "permissions": { "metadata": "read" } }))
            .unwrap();
    assert_eq!(ok.label, None);
    // The line round-trips.
    let line: Value = serde_json::from_str(&ask(json!({ "contents": "write" })).to_line()).unwrap();
    assert_eq!(
        TokenAsk::from_json(&line["github_token"]).unwrap(),
        ask(json!({ "contents": "write" }))
    );
}

#[test]
fn a_200_must_carry_every_field_for_the_asked_repo() {
    let a = ask(json!({ "contents": "write" }));
    let full = || {
        json!({ "token": SECRET, "expires_at": "2026-10-25T02:00:00Z", "repo": "manaflow-ai/cmux",
                "permissions": { "contents": "write", "metadata": "read" }, "token_id": "0123456789abcdef" })
    };
    let reply = |body: Value| reply_for(&a, &Answer::Http { status: 200, body });
    assert_eq!(reply(full())["ok"], true);
    assert_eq!(reply(full())["permissions"]["metadata"], "read", "as granted");
    for key in ["token", "expires_at", "repo", "permissions", "token_id"] {
        let mut body = full();
        body.as_object_mut().unwrap().remove(key);
        let out = reply(body);
        assert_eq!(out["error"]["code"], "integration.bad_answer", "{key}");
        assert!(!out.to_string().contains(SECRET));
    }
    let mut other = full();
    other["repo"] = json!("manaflow-ai/other");
    assert_eq!(reply(other)["ok"], false);
    // A downgrade or a missing asked permission is not a success.
    let mut downgraded = full();
    downgraded["permissions"] = json!({ "contents": "read" });
    assert_eq!(reply(downgraded)["ok"], false);
    let mut missing = full();
    missing["permissions"] = json!({ "metadata": "read" });
    assert_eq!(reply(missing)["ok"], false);
    let read = ask(json!({ "contents": "read" }));
    let wider = Answer::Http { status: 200, body: full() };
    assert_eq!(reply_for(&read, &wider)["ok"], true, "write covers read");
    for token in ["bearer-1", "ghs_", "ghp_personal0000", "ghs_a b", "ghs_a/b"] {
        let mut odd = full();
        odd["token"] = json!(token);
        assert_eq!(reply(odd)["error"]["code"], "integration.bad_answer", "{token}");
    }
    let mut short_id = full();
    short_id["token_id"] = json!("abc");
    assert_eq!(reply(short_id)["ok"], false);
}

fn no_log(_: &str) {}
fn fixed_now() -> u64 {
    T0
}

/// One ask through the minter thread: the reply line on `ours`.
fn ask_minter<H: Http + Send + 'static>(minter: &Minter<H>, a: Result<TokenAsk, String>) -> Value {
    let (ours, theirs) = UnixStream::pair().unwrap();
    ours.set_read_timeout(Some(std::time::Duration::from_secs(10))).unwrap();
    minter.ask(a, theirs);
    let mut line = String::new();
    BufReader::new(ours).read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

#[test]
fn the_minter_answers_each_connection_off_the_poll_loop() {
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.extend([minted(), minted()]);
    let minter: Minter<Fake> = Minter::spawn(fixed_now, no_log, Arc::default()).unwrap();
    let a = ask(json!({ "contents": "write" }));
    assert_eq!(ask_minter(&minter, Ok(a.clone()))["error"]["code"], "vm.unbound");
    assert_eq!(ask_minter(&minter, Err("bad".to_owned()))["error"]["code"], "request.invalid");
    minter.bound(client(&fake));
    // A client gone before its turn costs no token and does not stop the
    // minter.
    let (gone, theirs) = UnixStream::pair().unwrap();
    drop(gone);
    minter.ask(Ok(a.clone()), theirs);
    let reply = ask_minter(&minter, Ok(a));
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["token"], SECRET);
    let mints = |f: &Fake| {
        f.0.lock().unwrap().seen.iter().filter(|(url, _, _)| url.ends_with(TOKEN_PATH)).count()
    };
    assert_eq!(mints(&fake), 1);
    // Dropping the handle stops and joins the thread.
    drop(minter);
}

/// A fake with one pooled connection: once a pause killed it, every post fails until it is reset.
struct Pooled {
    inner: Fake,
    dead: Arc<std::sync::atomic::AtomicBool>,
}

impl Http for Pooled {
    fn post(&self, url: &str, body: &Value, bearer: Option<&str>) -> Result<(u16, Value), String> {
        if self.dead.load(std::sync::atomic::Ordering::SeqCst) {
            return Err("connection reset".to_owned());
        }
        self.inner.post(url, body, bearer)
    }

    fn reset(&self) {
        self.dead.store(false, std::sync::atomic::Ordering::SeqCst);
    }
}

#[test]
fn the_first_ask_after_a_pause_dials_a_fresh_connection() {
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.extend([minted(), minted()]);
    let dead = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let minter: Minter<Pooled> = Minter::spawn(fixed_now, no_log, Arc::default()).unwrap();
    // Before a bind there is no connection to drop.
    minter.woke();
    minter.bound(client_with(Pooled { inner: fake, dead: Arc::clone(&dead) }));
    let a = ask(json!({ "contents": "write" }));
    assert_eq!(ask_minter(&minter, Ok(a.clone()))["ok"], true);
    // The pause: nothing says that the pooled connection died.
    dead.store(true, std::sync::atomic::Ordering::SeqCst);
    minter.woke();
    assert_eq!(ask_minter(&minter, Ok(a))["ok"], true);
}

/// A fake whose token route says it was reached, then waits for the test
/// to release each call.
struct Gated {
    inner: Fake,
    entered: Mutex<std::sync::mpsc::Sender<()>>,
    gate: Mutex<std::sync::mpsc::Receiver<()>>,
}

/// A gated fake, its release and its "reached the token route" signal.
fn gated(inner: Fake) -> (Gated, std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>) {
    let (release, gate) = std::sync::mpsc::channel();
    let (entered, reached) = std::sync::mpsc::channel();
    (Gated { inner, entered: Mutex::new(entered), gate: Mutex::new(gate) }, release, reached)
}

impl Http for Gated {
    fn post(&self, url: &str, body: &Value, bearer: Option<&str>) -> Result<(u16, Value), String> {
        if url.ends_with(TOKEN_PATH) {
            let _ = self.entered.lock().unwrap().send(());
            let _ = self.gate.lock().unwrap().recv();
        }
        self.inner.post(url, body, bearer)
    }
}

#[test]
fn asks_past_the_old_queue_cap_all_wait_their_turn() {
    // Past the 8 waiting asks the minter once answered `busy` at once.
    let past_old_cap = 17;
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.extend((0..past_old_cap).map(|_| minted()));
    let (http, release, _reached) = gated(fake);
    let minter: Minter<Gated> = Minter::spawn(fixed_now, no_log, Arc::default()).unwrap();
    minter.bound(client_with(http));
    let a = ask(json!({ "contents": "write" }));
    let mut held = Vec::new();
    for _ in 0..past_old_cap {
        let (ours, theirs) = UnixStream::pair().unwrap();
        // Before the reply: macOS refuses socket options once the peer closed.
        ours.set_read_timeout(Some(std::time::Duration::from_secs(10))).unwrap();
        minter.ask(Ok(a.clone()), theirs);
        held.push(ours);
    }
    for _ in 0..past_old_cap {
        release.send(()).unwrap();
    }
    for ours in held {
        let mut line = String::new();
        BufReader::new(ours).read_line(&mut line).unwrap();
        assert!(line.contains(SECRET));
    }
}

#[test]
fn a_stop_from_the_role_withholds_the_token_of_a_mint_in_flight() {
    let fake = Fake::default();
    fake.0.lock().unwrap().answers.push_back(minted());
    let (http, release, reached) = gated(fake);
    let stop = Arc::new(super::github_minter::Stop::default());
    let minter: Minter<Gated> = Minter::spawn(fixed_now, no_log, Arc::clone(&stop)).unwrap();
    minter.bound(client_with(http));
    let (ours, theirs) = UnixStream::pair().unwrap();
    ours.set_read_timeout(Some(std::time::Duration::from_secs(10))).unwrap();
    minter.ask(Ok(ask(json!({ "contents": "write" }))), theirs);
    // The role sets the flag while the mint is in flight; the minter is
    // not dropped (a worker stuck past the deadline).
    reached.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
    stop.set();
    release.send(()).unwrap();
    let mut line = String::new();
    BufReader::new(ours).read_line(&mut line).unwrap();
    assert!(!line.contains(SECRET));
    assert!(line.contains("vm.agent_stopping"));
}

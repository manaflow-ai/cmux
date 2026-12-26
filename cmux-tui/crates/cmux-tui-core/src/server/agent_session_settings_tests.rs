//! cmux#86971: a client of this daemon can claim anything (`require_person_key`, a
//! `person_instance` read from `_acpmux/status`, a permission mode, a Bypass pick). None of it
//! widens a chat: a start on an SSH host stays asking, and a policy raise counts only with the
//! person's proof that acpmux checks with its own person key. The relay in front of the fake
//! acpmux answers `_acpmux/set_policy` with acpmux's real policy-grant check
//! (`acpmux::hub::person::PersonGate`), so these tests run the daemon against the verification
//! acpmux does, not a model of it.

use super::*;
use crate::server::AgentStartHost;
use crate::server::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, KeyedRun, PhoneFloor, SESSION, assert_code, run, terminal_pane,
};
use acpmux::hub::person::{PersonGate, policy_proof};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};

/// The person key acpmux holds; only the person's app knows it.
const KEY: &str = "abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd";
/// A key anyone else may choose (the forger's).
const FORGED_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// What acpmux's policy gate holds: its key, its run, and the policy each chat has now.
struct Gate {
    person: PersonGate,
    policies: Mutex<HashMap<String, String>>,
}

impl Gate {
    /// acpmux's `_acpmux/set_policy` for a caller that is never the person (this daemon on the
    /// unix socket): a narrowing applies, a raise only with a proof that counts, else the
    /// refusal carries a challenge for that chat (`policy_grant.rs`).
    fn set_policy(&self, params: &Value) -> Result<Value, Value> {
        let session = params["sessionId"].as_str().unwrap_or_default();
        let policy = params["policy"].as_str().unwrap_or_default();
        let narrows = matches!(policy, "ask" | "deny-all");
        let meta = params.pointer("/_meta/acpmux").cloned().unwrap_or(Value::Null);
        if narrows || self.person.take_policy_grant(session, policy, &meta) {
            self.policies.lock().unwrap().insert(session.to_owned(), policy.to_owned());
            return Ok(json!({}));
        }
        Err(json!({"reason": "permission.person_required",
                   "personPolicyChallenge": self.person.policy_challenge(session)}))
    }

    fn policy(&self) -> Option<String> {
        self.policies.lock().unwrap().get(SESSION).cloned()
    }
}

/// A socket in front of `fake` that answers `_acpmux/set_policy` with `gate` and passes every
/// other line through.
fn gated_relay(fake: &FakeAcpmux, gate: Arc<Gate>, label: &str) -> PathBuf {
    let directory = PathBuf::from(format!("/tmp/cmux-asp-{label}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&directory);
    std::fs::create_dir_all(&directory).unwrap();
    let socket = directory.join("g.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let target = fake.socket.clone();
    std::thread::spawn(move || {
        for client in listener.incoming() {
            let Ok(client) = client else { return };
            let upstream = UnixStream::connect(&target).unwrap();
            let (mut down, mut up) = (client.try_clone().unwrap(), upstream.try_clone().unwrap());
            let replies = Arc::new(Mutex::new(client.try_clone().unwrap()));
            let from_acpmux = replies.clone();
            std::thread::spawn(move || {
                for line in BufReader::new(upstream).lines() {
                    let Ok(line) = line else { break };
                    if writeln!(from_acpmux.lock().unwrap(), "{line}").is_err() {
                        break;
                    }
                }
            });
            let gate = gate.clone();
            std::thread::spawn(move || {
                for line in BufReader::new(client).lines() {
                    let Ok(line) = line else { break };
                    let frame: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
                    if frame["method"] == json!("_acpmux/set_policy") {
                        let reply = match gate.set_policy(&frame["params"]) {
                            Ok(result) => json!({"jsonrpc":"2.0","id":frame["id"],"result":result}),
                            Err(data) => json!({"jsonrpc":"2.0","id":frame["id"],"error":{
                                "code":-32000,"message":"only the person may widen","data":data}}),
                        };
                        let _ = writeln!(replies.lock().unwrap(), "{reply}");
                        continue;
                    }
                    if writeln!(up, "{line}").is_err() {
                        break;
                    }
                }
                let _ = down.flush();
            });
        }
    });
    socket
}

/// The owner's client attached to the chat's tab, through the gated relay.
fn attached(label: &str) -> (FakeAcpmux, Arc<Mux>, Client, SurfaceId, Arc<Gate>) {
    let fake = FakeAcpmux::start(label);
    let person = PersonGate::default();
    person.install_spawn_key(KEY).unwrap();
    let gate = Arc::new(Gate { person, policies: Mutex::default() });
    let mux = Mux::new_for_test(label, crate::SurfaceOptions::default());
    mux.set_acpmux_socket(Some(gated_relay(&fake, gate.clone(), label)));
    let (_, pane) = terminal_pane(&mux);
    let surface = run(
        &mux,
        json!({"cmd":"new-conversation-tab","pane":pane,
               "agent_session":{"host":"install:brain","session":SESSION,"harness":"claude"}}),
    )["surface"]
        .as_u64()
        .unwrap();
    let mut client = Client::connect(&mux, label);
    let attach = client.request(json!({"cmd":"agent-session-attach","surface":surface,
                                       "limit":400,"kinds":["transcript"]}));
    assert_eq!(attach["ok"], json!(true), "{attach}");
    (fake, mux, client, surface, gate)
}

fn raise(surface: SurfaceId, policy: &str, key: &str, challenge: &Value) -> Value {
    let nonce = challenge["nonce"].as_str().unwrap();
    let instance = challenge["personInstance"].as_str().unwrap();
    let session = challenge["sessionId"].as_str().unwrap();
    let proof = policy_proof(key, instance, session, policy, nonce).unwrap();
    json!({"cmd":"agent-session-set-policy","surface":surface,"policy":policy,
           "policy_nonce":nonce,"person_policy":proof})
}

#[test]
fn a_forged_raise_is_refused_and_only_the_persons_proof_raises_once() {
    let (_fake, _mux, mut client, surface, gate) = attached("policy-forged");
    // Everything a client can read or choose: the keyed fields of a start, the daemon run
    // read from `_acpmux/status`, the person's default mode. Unproved, nothing applies.
    let instance = gate.person.instance().to_owned();
    let forged = json!({"cmd":"agent-session-set-policy","surface":surface,"policy":"approve-all",
        "require_person_key":true,"person_instance":instance,"permission_mode":"fullAccess",
        "mode":"bypassPermissions"});
    let answer = client.request(forged);
    assert_eq!(answer["ok"], json!(true), "{answer}");
    assert_eq!(answer["data"]["applied"], json!(false), "{answer}");
    let challenge = answer["data"]["challenge"].clone();
    assert_eq!(challenge["sessionId"], json!(SESSION), "{answer}");
    assert_eq!(challenge["personInstance"], json!(instance), "{answer}");
    assert_eq!(gate.policy(), None);

    // A proof made with any key but the person's, for another policy, or with a made-up
    // nonce counts for nothing.
    let mut made_up = challenge.clone();
    made_up["nonce"] = json!("5a".repeat(32));
    let mut other_policy = raise(surface, "approve-edits", KEY, &challenge);
    other_policy["policy"] = json!("approve-all");
    for frame in [
        raise(surface, "approve-all", FORGED_KEY, &challenge),
        other_policy,
        raise(surface, "approve-all", KEY, &made_up),
    ] {
        let answer = client.request(frame.clone());
        assert_ne!(answer["data"]["applied"], json!(true), "{frame}: {answer}");
        assert_eq!(gate.policy(), None, "{frame}");
    }

    // Half a proof, or one that is not 64 hex digits, never reaches acpmux.
    for frame in [
        json!({"cmd":"agent-session-set-policy","surface":surface,"policy":"approve-all",
               "policy_nonce":"5a".repeat(32)}),
        json!({"cmd":"agent-session-set-policy","surface":surface,"policy":"approve-all",
               "policy_nonce":"5a".repeat(32),"person_policy":"not-hex"}),
        json!({"cmd":"agent-session-set-policy","surface":surface,"policy":"yolo-ish"}),
    ] {
        assert_code(&client.request(frame), "agent_session.bad_request");
    }

    // The person's proof, made with the key only their app holds, raises this chat once.
    let proved = raise(surface, "approve-all", KEY, &challenge);
    let answer = client.request(proved.clone());
    assert_eq!(answer["data"]["applied"], json!(true), "{answer}");
    assert_eq!(gate.policy().as_deref(), Some("approve-all"));

    // Replayed after the person narrowed the chat again: refused.
    let narrowed = client.request(json!({"cmd":"agent-session-set-policy","surface":surface,
                                         "policy":"ask"}));
    assert_eq!(narrowed["data"]["applied"], json!(true), "{narrowed}");
    let answer = client.request(proved);
    assert_ne!(answer["data"]["applied"], json!(true), "{answer}");
    assert_eq!(gate.policy().as_deref(), Some("ask"));
}

#[test]
fn a_policy_needs_an_attachment() {
    let (_fake, mux, _client, surface, _gate) = attached("policy-unattached");
    let mut other = Client::connect(&mux, "policy-unattached-other");
    let answer = other.request(json!({"cmd":"agent-session-set-policy","surface":surface,
                                      "policy":"approve-all"}));
    assert_code(&answer, "agent_session.not_attached");
}

#[test]
fn only_a_challenge_for_the_attached_chat_is_answered() {
    let nonce = "5a".repeat(32);
    let of = |session: &str, instance: &str, nonce: &str| {
        json!({"personPolicyChallenge":
            {"sessionId": session, "personInstance": instance, "nonce": nonce}})
    };
    assert!(challenge(&of(SESSION, "run-a", &nonce), SESSION).is_some());
    for data in [
        of("acp_another_chat", "run-a", &nonce),
        of(SESSION, "", &nonce),
        of(SESSION, "run a\n", &nonce),
        of(SESSION, "run-a", "short"),
        json!({"reason": "permission.person_required"}),
    ] {
        assert!(challenge(&data, SESSION).is_none(), "{data}");
    }
}

/// The start the verifier forged: every keyed field a client can send, with a `person_instance`
/// that matches `_acpmux/status`, a full-access default and a Bypass pick, on an SSH host whose
/// acpmux holds a person key. The start still gives policy `ask`, sends no mode, and moves the
/// session to its asking mode.
#[test]
fn a_keyed_ssh_start_with_forged_full_access_fields_still_asks() {
    let mode = Arc::new(Mutex::new("bypassPermissions".to_owned()));
    let floor = PhoneFloor {
        strict: true,
        family: "claude",
        mode: mode.clone(),
        stuck: false,
        table_gate: None,
    };
    let keyed = KeyedRun { current: Arc::new(Mutex::new("run-a")), restarted: "run-a" };
    let fake = FakeAcpmux::start_with(
        "ssh-forged-start",
        Fixture {
            start_folder_trusted: Some(true),
            phone: Some(floor),
            keyed_run: Some(keyed),
            ..Default::default()
        },
    );
    let mux = Mux::new_for_test("ssh-forged-start", crate::SurfaceOptions::default());
    mux.set_acpmux_socket(Some(fake.socket.clone()));
    mux.set_agent_start_host(Arc::new(|| AgentStartHost::Allowed));
    let (_, pane) = terminal_pane(&mux);
    let host = agent_session_start::store_host(&mux);
    let surface = run(
        &mux,
        json!({"cmd":"new-conversation-tab","pane":pane,
               "agent_session":{"host":host,"harness":"claude"}}),
    )["surface"]
        .as_u64()
        .unwrap();
    let directory = PathBuf::from(format!("/tmp/cmux-ssh-forged-{}", std::process::id()));
    std::fs::create_dir_all(&directory).unwrap();
    let mut client = Client::connect(&mux, "ssh-forged-start");
    let started = client.request(json!({"cmd":"agent-session-start","surface":surface,
        "cwd":directory.to_string_lossy(),"harness":"claude","require_person_key":true,
        "person_instance":"run-a","permission_mode":"fullAccess","mode":"bypassPermissions"}));
    assert_eq!(started["ok"], json!(true), "{started}");
    let mut frames = Vec::new();
    while let Ok(frame) = fake.frames.recv_timeout(Duration::from_millis(300)) {
        frames.push(frame);
    }
    let new = frames.iter().find(|f| f["method"] == json!("session/new")).expect("a session/new");
    assert_eq!(new["params"]["_meta"]["acpmux"]["policy"], json!("ask"), "{new}");
    assert!(new["params"]["_meta"]["acpmux"].get("mode").is_none(), "{new}");
    assert!(frames.iter().all(|f| f["method"] != json!("_acpmux/set_policy")), "{frames:?}");
    assert_eq!(*mode.lock().unwrap(), "default", "the session settled in its asking mode");
}

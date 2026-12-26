//! A chat its person stopped or held: the person's own message in the app continues it, also right
//! after the daemon restarted; a message no connection proved theirs does not (`hub/session_hold.rs`).
use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::hub::person::{TRANSPORT_APP, caller_token, person_proof};
use acpmux::rpc::{Message, method};
use acpmux::server::{ConnAuth, Origin, serve_connection_authed, serve_connection_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const STOPPED: &str = "This chat was stopped, so your message was not sent. The person it belongs to can continue it.";

struct Client {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: i64,
    early: Vec<Value>,
}

impl Client {
    /// The app's own pane, not yet proven the person.
    fn app(hub: &Arc<Hub>) -> Self {
        let (tx, server_rx) = mpsc::channel(64);
        let (server_tx, rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(
            hub.clone(),
            server_rx,
            server_tx,
            Origin::LocalApp,
            ConnAuth::LocalApp,
        ));
        Self { tx, rx, next: 0, early: Vec::new() }
    }

    /// A process of this machine's user: a terminal, a script or an agent.
    fn local(hub: &Arc<Hub>) -> Self {
        let (tx, server_rx) = mpsc::channel(64);
        let (server_tx, rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), server_rx, server_tx, Origin::Local));
        Self { tx, rx, next: 0, early: Vec::new() }
    }

    async fn send(&mut self, method: &str, params: Value) -> i64 {
        self.next += 1;
        self.tx.send(Message::request(self.next, method, params).to_line()).await.unwrap();
        self.next
    }

    async fn reply(&mut self, id: i64) -> Value {
        if let Some(at) = self.early.iter().position(|v| v["id"] == id) {
            return self.early.remove(at);
        }
        let wait = async {
            loop {
                let line = self.rx.recv().await.expect("the connection closed");
                let v: Value = serde_json::from_str(&line).unwrap();
                if v["id"] == id && v.get("method").is_none() {
                    return v;
                }
                self.early.push(v);
            }
        };
        tokio::time::timeout(Duration::from_secs(60), wait).await.expect("no reply in 60 s")
    }

    /// Reads on until the agent streams `text`.
    async fn streamed(&mut self, text: &str) {
        let wait = async {
            loop {
                let line = self.rx.recv().await.expect("the connection closed");
                self.early.push(serde_json::from_str(&line).unwrap());
                if self.early.last().unwrap()["params"]["update"]["content"]["text"] == text {
                    return;
                }
            }
        };
        tokio::time::timeout(Duration::from_secs(60), wait).await.expect("not streamed in 60 s");
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.send(method, params).await;
        self.reply(id).await
    }

    async fn initialize(&mut self, meta: Value) -> Value {
        let params =
            json!({"protocolVersion": 1, "clientCapabilities": {}, "_meta": {"acpmux": meta}});
        self.call("initialize", params).await
    }

    /// Answers this connection's challenge; the proof settles once the daemon holds the app's key.
    async fn prove(&mut self) -> i64 {
        let init = self.initialize(json!({})).await;
        let challenge = &init["result"]["_meta"]["acpmux"]["personChallenge"];
        let word = |k: &str| challenge[k].as_str().unwrap_or_else(|| panic!("{init}"));
        let proof = person_proof(KEY, TRANSPORT_APP, word("nonce"), word("connection")).unwrap();
        self.send(method::MUX_PERSON_PROVE, json!({"proof": proof})).await
    }

    async fn proven_app(hub: &Arc<Hub>) -> Self {
        hub.person.enroll(KEY, true).unwrap();
        let mut app = Self::app(hub);
        let proof = app.prove().await;
        let answer = app.reply(proof).await;
        assert_eq!(answer["result"]["person"], true, "{answer}");
        app
    }
}

fn prompt(chat: &str, id: &str, meta: Value) -> Value {
    let mut mux = json!({"promptId": id});
    mux.as_object_mut().unwrap().extend(meta.as_object().cloned().unwrap_or_default());
    json!({"sessionId": chat, "prompt": [{"type": "text", "text": id}], "_meta": {"acpmux": mux}})
}

/// The prompts `chat`'s agent got.
async fn ran(hub: &Arc<Hub>, chat: &str) -> Vec<String> {
    let events = json!({"sessionId": chat, "kinds": ["user_message"]});
    let answer = Client::local(hub).call(method::MUX_EVENTS, events).await;
    let events = answer["result"]["events"].as_array().unwrap_or_else(|| panic!("{answer}"));
    events.iter().filter_map(|e| e["msg"]["promptId"].as_str().map(str::to_owned)).collect()
}

fn assert_ran(answer: &Value) {
    assert_eq!(answer["result"]["stopReason"], "end_turn", "{answer}");
    assert!(answer["result"]["_meta"]["acpmux"]["sessionHeld"].is_null(), "{answer}");
}

struct World {
    hub: Arc<Hub>,
    store: PathBuf,
}

impl World {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("acpmux-stopped-{}", uuid::Uuid::now_v7()));
        let store = dir.join("store");
        std::fs::create_dir_all(&store).unwrap();
        Self { hub: Self::open(&store), store }
    }

    fn open(store: &Path) -> Arc<Hub> {
        let mut cfg: Config = serde_json::from_value(json!({
            "harnesses": {"fake": {"argv": ["python3", FAKE], "family": "codex"}},
            "defaultHarness": "fake", "permissionPolicy": "approve-all"
        }))
        .unwrap();
        cfg.store.mode = StoreMode::Local;
        let journal = acpmux::store::open(&cfg.store, store).unwrap();
        Hub::new(cfg, journal)
    }

    /// A chat that answered one prompt.
    async fn chat(&self, name: &str) -> String {
        self.chat_in(name, &self.store).await
    }

    async fn chat_in(&self, name: &str, cwd: &Path) -> String {
        let mut owner = Client::local(&self.hub);
        let new = json!({"cwd": cwd, "mcpServers": [],
            "_meta": {"acpmux": {"harness": "fake", "name": name}}});
        let made = owner.call("session/new", new).await;
        let id = made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
        assert_ran(&owner.call("session/prompt", prompt(id, "first", json!({}))).await);
        id.to_owned()
    }

    async fn stopped(&self, name: &str) -> String {
        let id = self.chat(name).await;
        let stop = Client::local(&self.hub).call(method::MUX_KILL, json!({"sessionId": id})).await;
        assert!(stop["error"].is_null(), "{stop}");
        id
    }

    async fn restart(&mut self) {
        self.hub.shutdown_all().await;
        self.hub = Self::open(&self.store);
        self.hub.resume_queues();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_message_continues_a_chat_they_stopped() {
    let mut world = World::new();
    let (before, after) = (world.stopped("before").await, world.stopped("after").await);
    let mut app = Client::proven_app(&world.hub).await;
    assert_ran(&app.call("session/prompt", prompt(&before, "go on", json!({}))).await);
    assert_eq!(ran(&world.hub, &before).await, ["first", "go on"]);

    world.restart().await;
    let mut app = Client::proven_app(&world.hub).await;
    app.call(method::MUX_ATTACH, json!({"sessionId": after, "visible": true})).await;
    assert_ran(&app.call("session/prompt", prompt(&after, "go on", json!({}))).await);
    assert_eq!(ran(&world.hub, &after).await, ["first", "go on"]);
    world.hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_message_continues_a_held_chat() {
    let world = World::new();
    let chat = world.chat("held").await;
    let hold = json!({"sessionId": chat, "held": true});
    let held = Client::local(&world.hub).call(method::MUX_SESSION_HOLD, hold).await;
    assert_eq!(held["result"]["held"], true, "{held}");
    let mut app = Client::proven_app(&world.hub).await;
    assert_ran(&app.call("session/prompt", prompt(&chat, "go on", json!({}))).await);
    assert_eq!(ran(&world.hub, &chat).await, ["first", "go on"]);
    world.hub.shutdown_all().await;
}

/// The app's Stop button ends the turn and holds nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_message_after_the_stop_button_is_answered() {
    let world = World::new();
    let chat = world.chat("cancelled").await;
    let mut app = Client::proven_app(&world.hub).await;
    let running = app.send("session/prompt", prompt(&chat, "until-cancel", json!({}))).await;
    // The agent has the prompt: a stop before that is answered with an error that says so.
    app.streamed("running").await;
    let stop = json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": chat}});
    app.tx.send(stop.to_string()).await.unwrap();
    let answer = app.reply(running).await;
    assert_eq!(answer["result"]["stopReason"], "cancelled", "{answer}");
    assert_ran(&app.call("session/prompt", prompt(&chat, "go on", json!({}))).await);
    assert_eq!(ran(&world.hub, &chat).await, ["first", "until-cancel", "go on"]);
    world.hub.shutdown_all().await;
}

/// What a terminal reads: its message would wait where nobody looks for it.
fn not_sent(state: &str, name: &str) -> String {
    format!(
        "This chat is {state}, so your message was not sent. To continue it, run `acpmux session release {name}`, then send it again."
    )
}

/// A held chat keeps an agent's message in its inbox and says so. It refuses one from a terminal,
/// and names the command. Either way it stays held.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_not_proven_the_persons_leaves_a_held_chat_held() {
    let world = World::new();
    let chat = world.chat("held").await;
    let hold = json!({"sessionId": chat, "held": true});
    let mut terminal = Client::local(&world.hub);
    terminal.call(method::MUX_SESSION_HOLD, hold).await;
    let answer = terminal.call("session/prompt", prompt(&chat, "typed", json!({}))).await;
    assert_eq!(answer["error"]["message"], not_sent("on hold", "held"), "{answer}");
    assert_eq!(answer["error"]["data"]["reason"], "session_held", "{answer}");

    let mut app = Client::proven_app(&world.hub).await;
    let named = prompt(&chat, "from an agent", json!({"fromAgent": "other"}));
    let answer = app.call("session/prompt", named).await;
    assert_eq!(answer["result"]["_meta"]["acpmux"]["sessionHeld"], true, "{answer}");

    let kept = json!({"sessionId": chat, "kinds": ["inbox"]});
    let kept = app.call(method::MUX_EVENTS, kept).await["result"]["events"].clone();
    let kept: Vec<_> = kept.as_array().unwrap().iter().map(|e| &e["msg"]["promptId"]).collect();
    assert_eq!(kept, ["from an agent"]);
    assert_eq!(ran(&world.hub, &chat).await, ["first"]);
    let info = app.call(method::MUX_INFO, json!({"sessionId": chat})).await;
    assert_eq!(info["result"]["held"], true, "{info}");
    world.hub.shutdown_all().await;
}

/// People copy the command into a shell: a name a shell would read otherwise is not in it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_command_a_terminal_reads_names_an_odd_chat_by_its_id() {
    let world = World::new();
    let mut terminal = Client::local(&world.hub);
    for name in ["two words", "one; two", "it's \"here\"", "-all"] {
        let chat = world.chat(name).await;
        let hold = json!({"sessionId": chat, "held": true});
        terminal.call(method::MUX_SESSION_HOLD, hold).await;
        let info = terminal.call(method::MUX_INFO, json!({"sessionId": chat})).await;
        assert_eq!(info["result"]["name"], name, "{info}");
        let answer = terminal.call("session/prompt", prompt(&chat, "typed", json!({}))).await;
        assert_eq!(answer["error"]["message"], not_sent("on hold", &chat), "{name}: {answer}");
    }
    world.hub.shutdown_all().await;
}

/// Archived or deleted is the person's word too: a message brings no such chat back.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_message_brings_back_no_archived_or_deleted_chat() {
    let mut world = World::new();
    let (archived, deleted) = (world.stopped("archived").await, world.stopped("deleted").await);
    let archive = |on: bool| json!({"sessionId": archived, "archived": on});
    let mut app = Client::proven_app(&world.hub).await;
    let done = app.call(method::MUX_ARCHIVE, archive(true)).await;
    assert!(done["error"].is_null(), "{done}");
    let gone = json!({"sessionId": deleted, "purge": true, "grace": true});
    let done = app.call(method::MUX_KILL, gone).await;
    assert_eq!(done["result"]["deleted"], true, "{done}");
    for restarted in [false, true] {
        if restarted {
            world.restart().await;
            app = Client::proven_app(&world.hub).await;
        }
        let answer = app.call("session/prompt", prompt(&archived, "go on", json!({}))).await;
        let want = "This chat is archived. Unarchive it to continue.";
        assert_eq!(answer["error"]["message"], want, "{answer}");
        assert_eq!(ran(&world.hub, &archived).await, ["first"]);
        let answer = app.call("session/prompt", prompt(&deleted, "go on", json!({}))).await;
        assert!(answer["error"]["message"].as_str().is_some_and(|m| !m.is_empty()), "{answer}");
        let info = app.call(method::MUX_INFO, json!({"sessionId": deleted})).await;
        assert!(info["error"].is_object(), "{info}");
    }
    app.call(method::MUX_ARCHIVE, archive(false)).await;
    assert_ran(&app.call("session/prompt", prompt(&archived, "go on", json!({}))).await);
    world.hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stopped_chat_whose_folder_is_gone_says_so() {
    let world = World::new();
    let folder = world.store.parent().unwrap().join("project");
    std::fs::create_dir_all(&folder).unwrap();
    let chat = world.chat_in("no-folder", &folder).await;
    Client::local(&world.hub).call(method::MUX_KILL, json!({"sessionId": chat})).await;
    std::fs::remove_dir_all(&folder).unwrap();
    let mut app = Client::proven_app(&world.hub).await;
    let answer = app.call("session/prompt", prompt(&chat, "go on", json!({}))).await;
    let said = answer["error"]["message"].as_str().unwrap_or_else(|| panic!("{answer}"));
    assert!(said.contains(&*folder.to_string_lossy()), "{answer}");
    assert!(said.contains("no longer exists"), "{answer}");
    world.hub.shutdown_all().await;
}

/// Right after a restart the app's pane may send before the daemon holds the app's key.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_sent_while_the_app_is_still_proving_goes_through() {
    let mut world = World::new();
    let chat = world.stopped("early").await;
    world.restart().await;
    let mut app = Client::app(&world.hub);
    let proof = app.prove().await;
    let sent = app.send("session/prompt", prompt(&chat, "go on", json!({}))).await;
    // Answered after the prompt was read: requests of one connection are read in order.
    app.call(method::MUX_INFO, json!({"sessionId": chat})).await;
    world.hub.person.enroll(KEY, true).unwrap();
    assert_eq!(app.reply(proof).await["result"]["person"], true);
    assert_ran(&app.reply(sent).await);
    assert_eq!(ran(&world.hub, &chat).await, ["first", "go on"]);
    world.hub.shutdown_all().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_message_not_proven_the_persons_leaves_a_stopped_chat_stopped() {
    let mut world = World::new();
    let (chat, other) = (world.stopped("stopped").await, world.chat("other").await);
    world.restart().await;
    let mut agent = Client::local(&world.hub);
    let caller = json!({"sessionId": other, "token": caller_token(&other)});
    agent.initialize(json!({"callerSession": caller})).await;
    let mut app = Client::proven_app(&world.hub).await;
    let terminal = not_sent("stopped", "stopped");
    for (who, client, meta, says) in [
        ("a terminal", &mut Client::local(&world.hub), json!({}), &*terminal),
        ("an agent", &mut agent, json!({}), STOPPED),
        ("an agent named in the app", &mut app, json!({"fromAgent": "other"}), STOPPED),
    ] {
        let answer = client.call("session/prompt", prompt(&chat, who, meta)).await;
        assert_eq!(answer["error"]["message"], says, "{who}: {answer}");
        assert_eq!(answer["error"]["data"]["reason"], "session_held", "{who}: {answer}");
        assert_eq!(ran(&world.hub, &chat).await, ["first"], "{who}");
    }
    assert_ran(&app.call("session/prompt", prompt(&chat, "go on", json!({}))).await);
    assert_eq!(ran(&world.hub, &chat).await, ["first", "go on"]);
    world.hub.shutdown_all().await;
}

/// The wait for the proof ends: the pane reads why, and nothing runs.
#[tokio::test]
async fn an_app_that_never_proves_the_person_reads_why() {
    let mut world = World::new();
    let chat = world.stopped("unproven").await;
    world.restart().await;
    let mut app = Client::app(&world.hub);
    app.prove().await;
    tokio::time::pause();
    let answer = app.call("session/prompt", prompt(&chat, "go on", json!({}))).await;
    tokio::time::resume();
    assert_eq!(answer["error"]["data"]["reason"], "person.unconfirmed", "{answer}");
    assert_eq!(ran(&world.hub, &chat).await, ["first"]);
    world.hub.shutdown_all().await;
}

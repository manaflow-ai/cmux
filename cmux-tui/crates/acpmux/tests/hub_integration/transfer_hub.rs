//! A chat moved through the team hub (`hub/transfer_pull.rs`): machine B takes mesh control op
//! `move` from machine A, builds its own guard, makes or checks the folder, pulls the bundle's
//! pages from A and imports it. The hub's delivery is the control hook called as the relay calls
//! it; A's pages come through an in-process stand-in for the carrier circuit that names the
//! dialer as the circuit's Noise handshake does (`transfer_service.rs` serves the real one, and
//! `tests/hub_carrier.rs` runs it over the relay).
//!
//! - the chat lands on B with its history and queue, each queued prompt run once there, under
//!   the guard's `peer` control;
//! - a dialer other than the move's `to.hub` reads no page;
//! - a sender that is not this machine's person, or an entry that does not list `move`, is
//!   refused before anything runs;
//! - a folder outside B's `webRoots` is refused, and the chat stays frozen on A;
//! - a lost ack, or the same move sent again, imports the chat once;
//! - a manifest past one hub message (64 KiB) goes by reference and the target pulls it over the
//!   circuit, the chat landing whole; a small one still goes inline as version 1;
//! - a target too old to pull a manifest refuses with the old words, and the source answers a
//!   clear refusal the client aborts the move on, so the chat is not left frozen.

use super::transfer::texts;
use super::*;
use acpmux::hub::transfer_pull::{MANIFEST_PULL_WIRE_VERSION, MAX_BODY, OLD_VERSION_REFUSAL};
use acpmux::hub::transfer_pull::{PageSource, TransferDial};
use acpmux::mesh::{
    Ack, Heartbeat, HeartbeatReply, HubError, InMessage, MeshHub, OutMessage, Receipt,
};
use acpmux::mesh_http::MeshControlFrom;
use acpmux::rpc::RpcError;
use acpmux::server::mesh_relay::{ControlHook, MeshControlHook};
use futures::future::BoxFuture;
use std::path::{Path, PathBuf};

const A_KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
const B_KEY: &str = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=";
const C_KEY: &str = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=";

/// A folder of one test, removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn under(parent: &Path, tag: &str) -> Self {
        let dir = parent.join(format!("acpmux-hub-move-{tag}-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&dir).unwrap();
        Scratch(std::fs::canonicalize(&dir).unwrap())
    }

    /// Under the home directory: a guard's roots must be.
    fn home(tag: &str) -> Self {
        Self::under(&dirs::home_dir().expect("a home directory"), tag)
    }

    fn text(&self) -> String {
        self.0.to_string_lossy().into_owned()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The carrier circuit to A as B dials it: every request names `from`, the key the circuit's
/// handshake proved, and reaches A's `transfer_source_page`.
struct Direct {
    source: Arc<Hub>,
    from: String,
}

struct DirectPages {
    source: Arc<Hub>,
    from: String,
}

impl PageSource for DirectPages {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        Box::pin(async move { self.source.transfer_source_page(&self.from, method, &params).await })
    }
}

impl TransferDial for Direct {
    fn open<'a>(&'a self, daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        Box::pin(async move {
            if daemon != A_KEY {
                return Err(format!("no machine {daemon}"));
            }
            let pages = DirectPages { source: self.source.clone(), from: self.from.clone() };
            Ok(Box::new(pages) as Box<dyn PageSource>)
        })
    }
}

/// B's control hook as `host join` writes it, with `move` listed, for person `user-1`.
fn hook(ledger: &Path, ops: &[&str]) -> MeshControlHook {
    let entry = MeshControlFrom {
        daemon_id: String::new(),
        max_policy: None,
        same_user: true,
        ops: ops.iter().map(|o| (*o).to_owned()).collect(),
    };
    MeshControlHook::new(vec![entry], Some(ledger.join("mesh-controls.json")))
        .with_own_user(Arc::new(|| Some("user-1".to_owned())))
}

/// Op `move` as the hub delivers it to B: from A's daemon, stamped with `user`.
fn move_message(message_id: &str, user: &str, body: &Value) -> InMessage {
    serde_json::from_value(json!({
        "messageId": message_id, "kind": "control", "op": "move", "mode": "now",
        "to": {"daemonId": B_KEY},
        "from": {"daemonId": A_KEY, "user": user, "host": "machine-a"},
        "body": body.to_string(),
    }))
    .unwrap()
}

fn ack_json(ack: &Ack) -> Value {
    serde_json::to_value(ack).unwrap()
}

/// The `msg` of every record of `kind` in a session's log.
async fn records(c: &mut TestClient, id: &str, kind: &str) -> Vec<Value> {
    let mut out = Vec::new();
    let mut after_seq = 0u64;
    loop {
        let page = c
            .request(
                method::MUX_EVENTS,
                json!({"sessionId": id, "afterSeq": after_seq, "limit": 5000}),
            )
            .await
            .unwrap();
        for e in page["events"].as_array().unwrap() {
            if e["kind"] == kind {
                out.push(e["msg"].clone());
            }
        }
        let next = page["pageThrough"].as_u64().unwrap_or(after_seq);
        if page["hasMore"].as_bool() != Some(true) || next <= after_seq {
            break;
        }
        after_seq = next;
    }
    out
}

fn prompt(id: &str, prompt_id: &str, text: &str) -> Value {
    json!({"sessionId": id, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": prompt_id}}})
}

/// A chat with a reply in its history and a turn running with `queued` behind it.
async fn busy_chat(c: &mut TestClient, queued: &[(&str, &str)]) -> String {
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    c.send(method::SESSION_PROMPT, prompt(&id, "p-turn", "until-cancel")).await;
    c.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "running").await;
    for (prompt_id, text) in queued {
        c.send(method::SESSION_PROMPT, prompt(&id, prompt_id, text)).await;
        c.wait_for(method::MUX_PROMPT_ACCEPTED, |p| {
            p["promptId"] == *prompt_id && p["queued"] == true
        })
        .await;
    }
    id
}

/// A on one side, B on the other, B with `root` as its one webRoot and A behind the dialer
/// that names `dialer` as B's key.
async fn machines(root: &Scratch, dialer: &str) -> (Arc<Hub>, TestClient, Arc<Hub>, TestClient) {
    // A guarded receive takes only a plain agent session id (`transfer_guard.rs`).
    let env = || BTreeMap::from([("FAKE_SESSION_PREFIX".to_owned(), "fake-session-".to_owned())]);
    let (a, src) = setup_env(PermissionPolicy::ApproveAll, env()).await;
    let (b, dst) = setup_env(PermissionPolicy::ApproveAll, env()).await;
    {
        let mut cfg = b.config.write().await;
        cfg.web_roots = vec![root.text()];
        // A chat under the guard's `peer` control runs only in a mode that asks (`resolve.rs`).
        cfg.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    }
    b.set_transfer_dial(Arc::new(Direct { source: a.clone(), from: dialer.to_owned() }));
    (a, src, b, dst)
}

/// Begins the hub move of `id` on A to B, and op `move`'s body for it in `folder`.
async fn begin(src: &mut TestClient, id: &str, folder: Value) -> (Value, Value) {
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "gatesQueueApproval": true,
                   "to": {"hub": B_KEY, "host": "machine-b"}}),
        )
        .await
        .unwrap();
    let body = json!({"version": 1, "transferId": begin["transferId"], "sessionId": id,
                      "manifest": begin, "folder": folder, "branch": "lane/x", "commit": "c0ffee"});
    (begin, body)
}

#[tokio::test]
async fn a_chat_moved_through_the_hub_lands_with_its_queue_and_runs_it_once_under_peer() {
    let root = Scratch::home("lands");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let id = busy_chat(&mut src, &[("p-a", "a"), ("p-b", "b")]).await;
    let (begin, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-1", "user-1", &body)).await;
    let ack = ack_json(&ack.expect("an answer within the hook's wait"));
    assert_eq!(ack["state"], "delivered", "{ack}");
    let moved: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
    assert_eq!(moved["sessionId"], id.as_str(), "{moved}");
    assert_eq!(moved["cwd"], root.text(), "{moved}");
    assert_eq!(
        (moved["branch"].as_str(), moved["commit"].as_str()),
        (Some("lane/x"), Some("c0ffee"))
    );

    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": moved["cwd"]});
    let committed = src
        .request(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
        )
        .await
        .unwrap();
    assert_eq!(committed["committed"], true, "{committed}");

    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !texts(&mut dst, &id, "user_message").await.contains(&"b".to_owned()) {
        assert!(tokio::time::Instant::now() < deadline, "the moved queue never ran");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ran_there = texts(&mut dst, &id, "user_message").await;
    assert_eq!(ran_there[..2], ["hi", "until-cancel"], "history: {ran_there:?}");
    assert_eq!(ran_there[ran_there.len() - 2..], ["a", "b"], "the queue once: {ran_there:?}");
    assert_eq!(ran_there.iter().filter(|t| *t == "a").count(), 1, "{ran_there:?}");
    let ran_here = texts(&mut src, &id, "user_message").await;
    assert_eq!(ran_here, ["hi", "until-cancel"], "the source ran nothing after the move began");

    let guarded = records(&mut dst, &id, "transfer_guarded").await;
    assert_eq!(guarded.len(), 1, "{guarded:?}");
    assert_eq!(guarded[0]["control"], "peer", "{guarded:?}");
    let landed = records(&mut dst, &id, "transferred_in").await;
    assert_eq!(landed.len(), 1, "{landed:?}");
    assert_eq!(landed[0]["from"]["via"], "hub", "{landed:?}");
    assert_eq!(landed[0]["from"]["daemonId"], A_KEY, "{landed:?}");
    let arrived = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(arrived["cwd"], root.text(), "{arrived}");
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["status"], "closed", "{left}");
}

#[tokio::test]
async fn a_dialer_the_move_does_not_name_reads_no_page_and_the_chat_stays_frozen() {
    let root = Scratch::home("wrong-dialer");
    let ledger = tempfile::tempdir().unwrap();
    // B dials A, but the circuit's proven key is C's: A's move names B.
    let (a, mut src, b, mut dst) = machines(&root, C_KEY).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (begin, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-2", "user-1", &body)).await;
    let ack = ack_json(&ack.unwrap());
    assert_eq!(ack["state"], "refused", "{ack}");
    assert!(ack["detail"].as_str().unwrap().contains("transfer.not_yours"), "{ack}");
    // Asked directly too: no page, no renew, for any key but B's.
    let read = json!({"transferId": begin["transferId"], "path": "session.json", "offset": 0,
                      "epoch": begin["epoch"]});
    for key in [C_KEY, "", A_KEY] {
        let refused = a.transfer_source_page(key, "read", &read).await.unwrap_err();
        assert!(refused.message.contains("not_yours"), "{key}: {}", refused.message);
    }
    assert!(a.transfer_source_page(B_KEY, "read", &read).await.is_ok(), "B reads its move");
    let commit = json!({"sessionId": id, "transferId": begin["transferId"]});
    assert!(a.transfer_source_page(B_KEY, "commit", &commit).await.is_err(), "only read and renew");

    assert!(dst.request(method::MUX_INFO, json!({"sessionId": id})).await.is_err(), "not on B");
    let here = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(here["moving"], true, "frozen on A until the move ends: {here}");
}

#[tokio::test]
async fn another_persons_sender_or_an_entry_without_move_is_refused_before_anything_runs() {
    let root = Scratch::home("other-person");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let id = busy_chat(&mut src, &[]).await;
    let (_begin, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-3", "user-2", &body)).await;
    let ack = ack_json(&ack.unwrap());
    assert_eq!(ack, json!({"state": "refused", "detail": "mesh.control_not_allowed"}));
    // The person's own machine, but `move` not listed (the lifecycle default `host join` writes).
    for ops in [&["start", "resume", "stop"][..], &["read"][..], &[][..]] {
        let ack = hook(ledger.path(), ops).control(&b, &move_message("m-4", "user-1", &body)).await;
        assert_eq!(ack_json(&ack.unwrap())["detail"], "mesh.control_not_allowed", "{ops:?}");
    }
    assert!(dst.request(method::MUX_INFO, json!({"sessionId": id})).await.is_err(), "not on B");
}

#[tokio::test]
async fn a_folder_outside_the_targets_roots_is_refused_and_the_chat_stays_frozen() {
    let root = Scratch::home("roots");
    let outside = Scratch::under(&std::env::temp_dir(), "outside");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (_begin, body) = begin(&mut src, &id, json!({"cwd": outside.text()})).await;

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-5", "user-1", &body)).await;
    let ack = ack_json(&ack.unwrap());
    assert_eq!(ack["state"], "refused", "{ack}");
    assert!(ack["detail"].as_str().unwrap().contains("transfer.cwd"), "{ack}");
    assert!(dst.request(method::MUX_INFO, json!({"sessionId": id})).await.is_err(), "not on B");
    let here = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(here["moving"], true, "frozen on A: {here}");
    assert_eq!(texts(&mut src, &id, "user_message").await, ["hi", "until-cancel"]);

    // A daemon with no webRoots that is not a VM host (a Mac, or `vmHost: false`) takes no
    // moved chat at all.
    {
        let mut cfg = b.config.write().await;
        cfg.web_roots.clear();
        cfg.vm_host = Some(false);
    }
    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-6", "user-1", &body)).await;
    let ack = ack_json(&ack.unwrap());
    assert!(ack["detail"].as_str().unwrap().contains("transfer.no_roots"), "{ack}");
}

#[tokio::test]
async fn a_lost_ack_or_a_move_sent_again_imports_the_chat_once() {
    let root = Scratch::home("once");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (_begin, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    let hook = hook(ledger.path(), &["move"]);

    let first = ack_json(&hook.control(&b, &move_message("m-7", "user-1", &body)).await.unwrap());
    assert_eq!(first["state"], "delivered", "{first}");
    // The hub leases it again (its ack was lost): the ledger answers the same, nothing runs.
    let again = ack_json(&hook.control(&b, &move_message("m-7", "user-1", &body)).await.unwrap());
    assert_eq!(again, first);
    // The same move as a new message (a ledger that lost the first): it landed, so the same answer.
    let fresh = tempfile::tempdir().unwrap();
    let other = super::transfer_hub::hook(fresh.path(), &["move"]);
    let resent = ack_json(&other.control(&b, &move_message("m-8", "user-1", &body)).await.unwrap());
    assert_eq!(resent["state"], "delivered", "{resent}");
    // The same chat and folder; `timings` only on the answer of the pull that ran.
    let moved = |ack: &Value| {
        let mut moved: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
        moved.as_object_mut().unwrap().remove("timings");
        moved
    };
    assert_eq!(moved(&resent), moved(&first), "{resent}");

    let landed = records(&mut dst, &id, "transferred_in").await;
    assert_eq!(landed.len(), 1, "one import: {landed:?}");
    let listed = dst.request(method::MUX_SESSIONS, json!({})).await.unwrap();
    let rows = listed["sessions"].as_array().unwrap();
    assert_eq!(rows.iter().filter(|s| s["sessionId"] == id.as_str()).count(), 1, "{listed}");
}

#[tokio::test]
async fn op_move_forget_drops_the_move_on_the_target_and_says_whether_it_landed() {
    let root = Scratch::home("forget");
    let (_a, mut src, b, _dst) = machines(&root, B_KEY).await;
    let id = busy_chat(&mut src, &[]).await;
    let (begin, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    let forget = json!({"version": 1, "transferId": begin["transferId"], "sessionId": id});
    let answer = b.transfer_pull_forget(&forget).await.unwrap();
    assert_eq!(answer["landed"], false, "{answer}");
    // A move given up is never taken later.
    let refused = b.transfer_pull(A_KEY, Some("machine-a"), &body).await.unwrap_err();
    assert!(refused.message.contains("forgotten"), "{}", refused.message);
}

/// A's hosted control inbox as a stand-in: each control goes to B's real hook, stamped from A,
/// and its body is kept. `old` plays a target whose acpmux takes only version 1: it refuses
/// any other with the words an old build's `run_control` answers.
struct Mesh {
    target: std::sync::Weak<Hub>,
    hook: MeshControlHook,
    old: bool,
    sent: std::sync::Mutex<Vec<Value>>,
}

impl MeshHub for Mesh {
    fn send<'a>(&'a self, m: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            let body: Value = serde_json::from_str(&m.body).unwrap();
            self.sent.lock().unwrap().push(body.clone());
            let answer = if self.old && body["version"] != 1 {
                Ack::refused(OLD_VERSION_REFUSAL)
            } else {
                let message = move_message(&m.idempotency_key, "user-1", &body);
                self.hook.control(&self.target.upgrade().unwrap(), &message).await.unwrap()
            };
            let mut receipt = serde_json::to_value(answer).unwrap();
            receipt["messageId"] = json!(m.idempotency_key);
            Ok(serde_json::from_value(receipt).unwrap())
        })
    }
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        unreachable!("controls are delivered in send")
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        unreachable!("send returns the final answer")
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        unreachable!("send returns the final receipt")
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        unreachable!("no heartbeat here")
    }
}

/// A joined to the stand-in hub that carries its controls to B.
fn join(a: &Hub, b: &Arc<Hub>, ledger: &Path, old: bool) -> Arc<Mesh> {
    let mesh = Arc::new(Mesh {
        target: Arc::downgrade(b),
        hook: hook(ledger, &["move"]),
        old,
        sent: Default::default(),
    });
    a.mesh.set(mesh.clone());
    mesh
}

/// A request whose error comes back whole, `data` and all (`TestClient::request` keeps only
/// its message).
async fn request_whole(c: &mut TestClient, m: &str, params: Value) -> Result<Value, RpcError> {
    use acpmux::rpc::Message;
    c.next += 1;
    let id = c.next;
    c.tx.send(Message::request(id, m, params).to_line()).await.unwrap();
    loop {
        let line = tokio::time::timeout(Duration::from_secs(60), c.rx.recv())
            .await
            .expect("an answer")
            .expect("connection open");
        if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
            && rid == id
        {
            return match error {
                Some(e) => Err(e),
                None => Ok(result.unwrap_or(Value::Null)),
            };
        }
    }
}

/// A chat whose move manifest is past one hub message: a turn running and `n` prompts queued
/// behind it, each listed in the manifest's summary with its preview.
async fn long_chat(c: &mut TestClient, n: usize) -> (String, Vec<(String, String)>) {
    let queued: Vec<(String, String)> = (0..n)
        .map(|i| (format!("p-{i}"), format!("queued {i}: {}", "the long chat's words ".repeat(12))))
        .collect();
    let refs: Vec<(&str, &str)> = queued.iter().map(|(p, t)| (p.as_str(), t.as_str())).collect();
    (busy_chat(c, &refs).await, queued)
}

/// `_acpmux/transfer_hub` on A for a move begun with `begin`, as the client sends it.
fn hub_move(id: &str, begin: &Value, folder: Value) -> Value {
    json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"],
           "manifest": begin, "folder": folder, "host": "machine-b"})
}

#[tokio::test]
async fn a_manifest_past_one_hub_message_is_pulled_and_the_chat_lands_whole() {
    let root = Scratch::home("pulled");
    let ledger = tempfile::tempdir().unwrap();
    let (a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let mesh = join(&a, &b, ledger.path(), false);
    let (id, queued) = long_chat(&mut src, 160).await;
    let (begin, _) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    let inline = begin.to_string().len();
    assert!(inline > MAX_BODY, "the manifest is past one hub message: {inline} bytes");

    let answer = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        hub_move(&id, &begin, json!({"cwd": root.text()})),
    )
    .await
    .unwrap();
    assert_eq!(answer["moved"]["sessionId"], id.as_str(), "{answer}");
    let sent = mesh.sent.lock().unwrap().clone();
    assert_eq!(sent.len(), 1, "one control");
    assert_eq!(sent[0]["version"], MANIFEST_PULL_WIRE_VERSION, "by reference");
    assert!(sent[0].get("manifest").is_none(), "no manifest inline");
    assert_eq!(sent[0]["manifestPull"]["bytes"], begin.to_string().len(), "{}", sent[0]);
    assert!(sent[0].to_string().len() <= MAX_BODY);

    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": root.text()});
    let committed = src
        .request(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
        )
        .await
        .unwrap();
    assert_eq!(committed["committed"], true, "{committed}");
    let last = &queued.last().unwrap().1;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
    while !texts(&mut dst, &id, "user_message").await.contains(last) {
        assert!(tokio::time::Instant::now() < deadline, "the moved queue never ran");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let ran_there = texts(&mut dst, &id, "user_message").await;
    assert_eq!(ran_there[..2], ["hi", "until-cancel"], "history: {ran_there:?}");
    let expected: Vec<&String> = queued.iter().map(|(_, t)| t).collect();
    // The cut turn's resume notice runs first (`until-cancel` was running): then the queue.
    let ran_queue: Vec<&String> = ran_there.iter().filter(|t| t.starts_with("queued ")).collect();
    assert_eq!(ran_queue, expected, "the queue, once, in order");
    assert_eq!(records(&mut dst, &id, "transferred_in").await.len(), 1);
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["status"], "closed", "{left}");
}

#[tokio::test]
async fn an_old_target_refuses_a_pulled_manifest_clearly_and_the_chat_is_given_back() {
    let root = Scratch::home("old-target");
    let ledger = tempfile::tempdir().unwrap();
    let (a, mut src, b, mut dst) = machines(&root, B_KEY).await;
    let mesh = join(&a, &b, ledger.path(), true);
    let (id, _) = long_chat(&mut src, 160).await;
    let (begin, _) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    let kib = begin.to_string().len().div_ceil(1024);

    let refused = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        hub_move(&id, &begin, json!({"cwd": root.text()})),
    )
    .await
    .unwrap_err();
    assert_eq!(mesh.sent.lock().unwrap()[0]["version"], MANIFEST_PULL_WIRE_VERSION);
    let data = refused.data.clone().unwrap_or(Value::Null);
    assert_eq!(data["refused"], true, "the client aborts on it: {refused:?}");
    assert_eq!(data["reason"], "transfer.target_too_old", "{refused:?}");
    assert!(
        refused
            .message
            .contains("the target's acpmux is too old to take a move manifest over 64 KiB")
            && refused.message.contains("`acpmux machine update machine-b`")
            && refused.message.contains("or move a smaller chat"),
        "{}",
        refused.message
    );
    // The chat's own size is named, within a KiB or so of the body the source would have sent.
    assert!(
        (kib..kib + 2).any(|k| refused.message.contains(&format!("({k} KiB)"))),
        "{}",
        refused.message
    );
    assert!(dst.request(method::MUX_INFO, json!({"sessionId": id})).await.is_err(), "not on B");

    // What the client does on a refusal (`session_move_hub.rs` `Moving::run`): the move is
    // aborted, and the chat runs here again with its queue.
    let abort =
        json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"]});
    src.request("_acpmux/transfer_abort", abort).await.unwrap();
    let here = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_ne!(here["moving"], true, "not frozen: {here}");
    assert_ne!(here["status"], "closed", "{here}");
}

#[tokio::test]
async fn a_manifest_that_fits_still_goes_inline_as_version_1() {
    let root = Scratch::home("inline");
    let ledger = tempfile::tempdir().unwrap();
    let (a, mut src, b, _dst) = machines(&root, B_KEY).await;
    // An old target takes it: a small move asks nothing new of it.
    let mesh = join(&a, &b, ledger.path(), true);
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (begin, _) = begin(&mut src, &id, json!({"cwd": root.text()})).await;

    let answer = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        hub_move(&id, &begin, json!({"cwd": root.text()})),
    )
    .await
    .unwrap();
    assert_eq!(answer["moved"]["sessionId"], id.as_str(), "{answer}");
    let sent = mesh.sent.lock().unwrap().clone();
    assert_eq!(sent[0]["version"], 1, "{}", sent[0]);
    assert_eq!(sent[0]["manifest"], begin, "inline");
    assert!(sent[0].get("manifestPull").is_none());
}

/// B's hub as its relay sees it: it takes heartbeats and keeps the session ids each listed; its
/// inbox stays empty.
#[derive(Default)]
struct Beats {
    listed: std::sync::Mutex<Vec<Vec<String>>>,
}

impl MeshHub for Beats {
    fn send<'a>(&'a self, _: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        unreachable!("B sends nothing here")
    }
    fn inbox(&self, wait: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        Box::pin(async move {
            tokio::time::sleep(wait).await;
            Ok(Vec::new())
        })
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        unreachable!("nothing is delivered here")
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        unreachable!("B sends nothing here")
    }
    fn heartbeat<'a>(
        &'a self,
        beat: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        let ids = beat.sessions.iter().map(|r| r.session_id.clone()).collect();
        self.listed.lock().unwrap().push(ids);
        Box::pin(async {
            Ok(HeartbeatReply { daemon_id: "inst_b".into(), ttl_seconds: 90, ..Default::default() })
        })
    }
}

/// The hub routes `HOST/NAME` only to a session a heartbeat listed: a chat moved in through it
/// is listed before the move answers, so the source addresses it as `HOST/NAME` the moment its
/// move ends. Before, the listing waited for B's next timed heartbeat (30 s), and the source's
/// `last`/`send` right after the move found no session (session-move-gcp, 2026-11-26).
#[tokio::test]
async fn a_chat_moved_through_the_hub_is_listed_on_the_mesh_before_the_move_answers() {
    use acpmux::server::mesh_relay::{MeshRelay, RelayOptions};
    let root = Scratch::home("listed");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, _dst) = machines(&root, B_KEY).await;
    let beats = Arc::new(Beats::default());
    // B's heartbeat timer is far past the test: only the move's own heartbeat can list the chat.
    let options = RelayOptions {
        heartbeat_every: Duration::from_secs(60),
        inbox_wait: Duration::from_millis(200),
        min_poll_gap: Duration::from_millis(100),
        ..RelayOptions::default()
    };
    let relay =
        MeshRelay::start(&b, beats.clone(), Arc::new(hook(ledger.path(), &["move"])), options);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while beats.listed.lock().unwrap().is_empty() {
        assert!(tokio::time::Instant::now() < deadline, "B never sent its first heartbeat");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (_, body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    assert!(
        !beats.listed.lock().unwrap().iter().flatten().any(|s| *s == id),
        "B listed the chat before it moved"
    );

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-1", "user-1", &body)).await;
    let ack = ack_json(&ack.expect("an answer within the hook's wait"));
    assert_eq!(ack["state"], "delivered", "{ack}");
    let listed = beats.listed.lock().unwrap().last().cloned().unwrap_or_default();
    assert!(listed.contains(&id), "the moved chat is not in B's last heartbeat: {listed:?}");
    let moved: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
    assert!(moved["timings"]["listedMs"].is_u64(), "{moved}");
    relay.stop().await;
}

/// A source that asks `listAfter` hears the move landed before the listing heartbeat, so the
/// freeze holds no hub round trip for the address book; its `listed` ask after the commit waits
/// for that heartbeat, which lists the chat (super-highway, 2026-11-28).
#[tokio::test]
async fn a_list_after_move_answers_before_the_listing_and_its_listed_ask_waits_for_it() {
    use acpmux::server::mesh_relay::{MeshRelay, RelayOptions};
    let root = Scratch::home("list-after");
    let ledger = tempfile::tempdir().unwrap();
    let (_a, mut src, b, _dst) = machines(&root, B_KEY).await;
    let beats = Arc::new(Beats::default());
    let options = RelayOptions {
        heartbeat_every: Duration::from_secs(60),
        inbox_wait: Duration::from_millis(200),
        min_poll_gap: Duration::from_millis(100),
        ..RelayOptions::default()
    };
    let relay =
        MeshRelay::start(&b, beats.clone(), Arc::new(hook(ledger.path(), &["move"])), options);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while beats.listed.lock().unwrap().is_empty() {
        assert!(tokio::time::Instant::now() < deadline, "B never sent its first heartbeat");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let (_, mut body) = begin(&mut src, &id, json!({"cwd": root.text()})).await;
    body["listAfter"] = json!(true);

    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-1", "user-1", &body)).await;
    let ack = ack_json(&ack.expect("an answer within the hook's wait"));
    assert_eq!(ack["state"], "delivered", "{ack}");
    let moved: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
    assert_eq!(moved["listPending"], true, "{moved}");
    assert!(moved["timings"]["listedMs"].is_null(), "{moved}");

    let ask = json!({"version": 1, "listed": body["transferId"]});
    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-2", "user-1", &ask)).await;
    let ack = ack_json(&ack.expect("an answer within the hook's wait"));
    assert_eq!(ack["state"], "delivered", "{ack}");
    let listed: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
    assert_eq!(listed["listed"], true, "{listed}");
    assert!(listed["listedMs"].is_u64(), "{listed}");
    let last = beats.listed.lock().unwrap().last().cloned().unwrap_or_default();
    assert!(last.contains(&id), "the moved chat is not in B's last heartbeat: {last:?}");

    // A second ask, or one for a move this daemon never listed, answers at once.
    let ask = json!({"version": 1, "listed": "t-unknown"});
    let ack =
        hook(ledger.path(), &["move"]).control(&b, &move_message("m-3", "user-1", &ask)).await;
    let ack = ack_json(&ack.expect("an answer within the hook's wait"));
    let listed: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
    assert!(listed["listed"].is_null(), "{listed}");
    relay.stop().await;
}

/// Two local-store hubs for hub history-later tests (needs disk store for pack + pending note).
async fn machines_local(
    root: &Scratch,
    dialer: &str,
) -> (tempfile::TempDir, Arc<Hub>, TestClient, tempfile::TempDir, Arc<Hub>, TestClient) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let make = |dir: &Path| {
        let mut agents = BTreeMap::new();
        agents.insert(
            "fake".to_owned(),
            acpmux::config::HarnessProfile {
                kind: Default::default(),
                argv: vec!["python3".into(), fake.into()],
                env: BTreeMap::from([(
                    "FAKE_SESSION_PREFIX".to_owned(),
                    "fake-session-".to_owned(),
                )]),
                description: None,
                fallback: None,
                family: None,
                models: vec![],
                model: None,
                effort: None,
                policy: None,
            },
        );
        let mut cfg = acpmux::config::Config {
            harnesses: agents,
            default_harness: Some("fake".into()),
            permission_policy: PermissionPolicy::ApproveAll,
            ..Default::default()
        };
        cfg.store.mode = acpmux::config::StoreMode::Local;
        Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, dir).unwrap())
    };
    let dir_a = tempfile::tempdir().unwrap();
    let dir_b = tempfile::tempdir().unwrap();
    let a = make(dir_a.path());
    let b = make(dir_b.path());
    {
        let mut cfg = b.config.write().await;
        cfg.web_roots = vec![root.text()];
        cfg.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    }
    b.set_transfer_dial(Arc::new(Direct { source: a.clone(), from: dialer.to_owned() }));
    let src = connect(&a).await;
    let dst = connect(&b).await;
    (dir_a, a, src, dir_b, b, dst)
}

/// A stand-in hub that simulates a target lacking hub history-follow support: either it refuses
/// `historyLater` stages (pre-`transfer-history-later-v1`), or it strips `hubHistoryFollow` from
/// the stage answer (an intermediate daemon with SSH history-later but no hub follow-up).
struct CompatMesh {
    target: std::sync::Weak<Hub>,
    hook: MeshControlHook,
    strip_hub_follow: bool,
    refuse_history_later: bool,
    sent: std::sync::Mutex<Vec<Value>>,
}

impl MeshHub for CompatMesh {
    fn send<'a>(&'a self, m: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            let body: Value = serde_json::from_str(&m.body).unwrap();
            self.sent.lock().unwrap().push(body.clone());
            let is_hl_stage =
                body.pointer("/stage/manifest/historyLater").and_then(Value::as_bool) == Some(true);
            let answer = if self.refuse_history_later && is_hl_stage {
                Ack::refused("transfer.stage: the prefix ends at 0, not 10")
            } else {
                let message = move_message(&m.idempotency_key, "user-1", &body);
                let mut ack =
                    self.hook.control(&self.target.upgrade().unwrap(), &message).await.unwrap();
                if self.strip_hub_follow
                    && is_hl_stage
                    && let Some(raw) = ack.result.as_deref()
                    && let Ok(mut v) = serde_json::from_str::<Value>(raw)
                    && let Some(obj) = v.as_object_mut()
                {
                    obj.remove("hubHistoryFollow");
                    ack.result = Some(v.to_string());
                }
                ack
            };
            let mut receipt = serde_json::to_value(answer).unwrap();
            receipt["messageId"] = json!(m.idempotency_key);
            Ok(serde_json::from_value(receipt).unwrap())
        })
    }
    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        unreachable!()
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        unreachable!()
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        unreachable!()
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        unreachable!()
    }
}

/// A hub move with `historyLater: { keepTurns: 1 }` stages only the tail upfront (no event log
/// lines copied during stage), lands live on the target with `historyFollowing` pending, lets the
/// target take a new prompt immediately, and then streams & installs the packed history over the
/// hub (`historyFollow`), restoring the complete log.
#[tokio::test]
async fn hub_move_with_history_later_transfers_tail_first_and_streams_history_behind() {
    let root = Scratch::home("hub-hl");
    let ledger = tempfile::tempdir().unwrap();
    let (_da, a, mut src, _db, b, mut dst) = machines_local(&root, B_KEY).await;
    let mesh = join(&a, &b, ledger.path(), false);

    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    for n in 0..4 {
        src.request(method::SESSION_PROMPT, prompt(&id, &format!("p-{n}"), &format!("turn-{n}")))
            .await
            .unwrap();
    }
    src.request(method::SESSION_PROMPT, prompt(&id, "p-last", "last-turn")).await.unwrap();
    let before_users = texts(&mut src, &id, "user_message").await;
    assert_eq!(before_users, ["turn-0", "turn-1", "turn-2", "turn-3", "last-turn"]);

    // 1. Hub stage with historyLater: { keepTurns: 1 }.
    let staged = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        json!({
            "sessionId": id,
            "stage": {"daemon": B_KEY},
            "historyLater": {"keepTurns": 1},
        }),
    )
    .await
    .unwrap();
    assert_eq!(staged["historyLater"], true, "{staged}");
    let prepare_id = staged["prepareId"].as_str().unwrap().to_owned();
    let after_seq = staged["afterSeq"].as_u64().unwrap();
    let stage_id = staged["stageId"].as_str().unwrap().to_owned();
    assert!(after_seq > 0, "{staged}");

    // Verify the staged manifest sent over the hub carried NO event log files upfront.
    let sent_stage = mesh.sent.lock().unwrap().last().cloned().unwrap();
    let stage_files = sent_stage["stage"]["manifest"]["files"].as_array().unwrap();
    assert!(
        stage_files.iter().all(|f| !f["path"].as_str().unwrap_or("").starts_with("events/")),
        "historyLater hub stage must not copy event logs upfront: {stage_files:?}"
    );

    // 2. Begin + hub move + commit (tail only).
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({
                "sessionId": id,
                "prepareId": prepare_id,
                "afterSeq": after_seq,
                "to": {"hub": B_KEY, "host": "machine-b"},
            }),
        )
        .await
        .unwrap();
    assert!(begin.get("prefix").is_some(), "begin must use staged prefix: {begin}");
    let mut move_req = hub_move(&id, &begin, json!({"cwd": root.text()}));
    move_req["stageId"] = json!(stage_id);
    let moved = request_whole(&mut src, "_acpmux/transfer_hub", move_req).await.unwrap();
    assert_eq!(moved["moved"]["sessionId"], id.as_str(), "{moved}");
    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": root.text()});
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();

    // 3. Chat is live on B with ONLY its last turn and `historyFollowing` noted.
    let tail_users = texts(&mut dst, &id, "user_message").await;
    assert_eq!(tail_users, ["last-turn"], "target must initially hold only the tail");
    let info = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["historyFollowing"]["throughSeq"], json!(after_seq), "{info}");
    // Cannot move again while history is awaited.
    let refused = dst.request("_acpmux/transfer_prepare", json!({"sessionId": id})).await;
    assert!(refused.unwrap_err().contains("transfer.history_pending"));
    // Can already take a new prompt on B before history arrives!
    dst.request(method::SESSION_PROMPT, prompt(&id, "p-live", "after-move")).await.unwrap();

    // 4. Hub historyFollow streams packed history and installs it on B.
    let arrived = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        json!({
            "sessionId": id,
            "historyFollow": {"daemon": B_KEY, "throughSeq": after_seq, "wait": true},
        }),
    )
    .await
    .unwrap();
    assert_eq!(arrived["throughSeq"], json!(after_seq), "{arrived}");
    assert!(arrived["records"].as_u64().unwrap_or(0) > 0, "{arrived}");

    let info_after = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(
        info_after.get("historyFollowing").is_none(),
        "historyFollowing must clear after history arrives: {info_after}"
    );
    let full_users = texts(&mut dst, &id, "user_message").await;
    assert_eq!(
        full_users,
        ["turn-0", "turn-1", "turn-2", "turn-3", "last-turn", "after-move"],
        "target must have complete ancestor history plus post-move turn"
    );
}

/// Omitting `historyLater` on `_acpmux/transfer_hub` `stage` keeps full pre-copy behavior.
#[tokio::test]
async fn hub_stage_without_history_later_preserves_full_precopy_backwards_compat() {
    let root = Scratch::home("hub-compat-omit");
    let ledger = tempfile::tempdir().unwrap();
    let (_da, a, mut src, _db, b, mut dst) = machines_local(&root, B_KEY).await;
    let _mesh = join(&a, &b, ledger.path(), false);

    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    for n in 0..3 {
        src.request(method::SESSION_PROMPT, prompt(&id, &format!("p-{n}"), &format!("msg-{n}")))
            .await
            .unwrap();
    }

    let staged = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        json!({"sessionId": id, "stage": {"daemon": B_KEY}}),
    )
    .await
    .unwrap();
    assert!(staged.get("historyLater").is_none(), "omitted historyLater must stay off: {staged}");

    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({
                "sessionId": id,
                "prepareId": staged["prepareId"],
                "afterSeq": staged["afterSeq"],
                "to": {"hub": B_KEY, "host": "machine-b"},
            }),
        )
        .await
        .unwrap();
    let mut move_req = hub_move(&id, &begin, json!({"cwd": root.text()}));
    move_req["stageId"] = staged["stageId"].clone();
    request_whole(&mut src, "_acpmux/transfer_hub", move_req).await.unwrap();

    let info = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(info.get("historyFollowing").is_none(), "full precopy awaits no history: {info}");
    assert_eq!(texts(&mut dst, &id, "user_message").await, ["msg-0", "msg-1", "msg-2"]);
}

/// When a target lacks hub `historyLater` support (either refuses the stage like a pre-capability
/// daemon, or answers without `hubHistoryFollow: true` like an intermediate daemon), the source
/// falls back cleanly to a full pre-copy stage so the chat is never stranded awaiting history.
#[tokio::test]
async fn hub_stage_with_history_later_falls_back_when_target_lacks_hub_history_follow() {
    for (tag, strip_hub_follow, refuse_history_later) in
        [("hub-fallback-refuse", false, true), ("hub-fallback-strip", true, false)]
    {
        let root = Scratch::home(tag);
        let ledger = tempfile::tempdir().unwrap();
        let (_da, a, mut src, _db, b, mut dst) = machines_local(&root, B_KEY).await;
        let mesh = Arc::new(CompatMesh {
            target: Arc::downgrade(&b),
            hook: hook(ledger.path(), &["move"]),
            strip_hub_follow,
            refuse_history_later,
            sent: Default::default(),
        });
        a.mesh.set(mesh.clone());

        let s = src
            .request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []}))
            .await
            .unwrap();
        let id = s["sessionId"].as_str().unwrap().to_owned();
        for n in 0..3 {
            src.request(
                method::SESSION_PROMPT,
                prompt(&id, &format!("p-{n}"), &format!("turn-{n}")),
            )
            .await
            .unwrap();
        }

        let staged = request_whole(
            &mut src,
            "_acpmux/transfer_hub",
            json!({
                "sessionId": id,
                "stage": {"daemon": B_KEY},
                "historyLater": {"keepTurns": 1},
            }),
        )
        .await
        .unwrap();
        assert!(
            staged.get("historyLater").is_none(),
            "{tag}: must fall back to full stage without historyLater: {staged}"
        );
        let sent = mesh.sent.lock().unwrap().clone();
        assert_eq!(sent.len(), 2, "{tag}: first historyLater attempt + full fallback stage");
        assert_eq!(sent[0]["stage"]["manifest"]["historyLater"], json!(true));
        assert!(sent[1]["stage"]["manifest"].get("historyLater").is_none());

        // Completing the move lands the whole log with no pending history.
        let begin = src
            .request(
                "_acpmux/transfer_begin",
                json!({
                    "sessionId": id,
                    "prepareId": staged["prepareId"],
                    "afterSeq": staged["afterSeq"],
                    "to": {"hub": B_KEY, "host": "machine-b"},
                }),
            )
            .await
            .unwrap();
        let mut move_req = hub_move(&id, &begin, json!({"cwd": root.text()}));
        move_req["stageId"] = staged["stageId"].clone();
        request_whole(&mut src, "_acpmux/transfer_hub", move_req).await.unwrap();
        let info = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
        assert!(info.get("historyFollowing").is_none(), "{tag}: {info}");
        assert_eq!(texts(&mut dst, &id, "user_message").await, ["turn-0", "turn-1", "turn-2"]);
    }
}

/// A dialer that fails page reads to simulate a source timeout deleting `pre-*` mid-stage.
struct FailingReadDial;

struct FailingReadPages;

impl PageSource for FailingReadPages {
    fn call<'a>(
        &'a mut self,
        _method: &'a str,
        _params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        Box::pin(async { Err(RpcError::new(-32000, "transfer.not_yours: source timed out")) })
    }
}

impl TransferDial for FailingReadDial {
    fn open<'a>(&'a self, _daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        Box::pin(async { Ok(Box::new(FailingReadPages) as Box<dyn PageSource>) })
    }
}

/// When staging fails mid-pull on the target, the partial `in-<stage_id>` folder is cleaned up
/// immediately rather than left stranded on disk.
#[tokio::test]
async fn hub_stage_failure_cleans_up_target_stage_dir() {
    let root = Scratch::home("hub-stage-cleanup");
    let (_da, _a, mut src, _db, b, _dst) = machines_local(&root, B_KEY).await;
    b.set_transfer_dial(Arc::new(FailingReadDial));

    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-0", "hello")).await.unwrap();

    // Prepare on A (with files to pull), then ask B to pull-stage with failing reads.
    let prepared = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        json!({"sessionId": id, "prepare": {"daemon": B_KEY}}),
    )
    .await
    .unwrap();
    assert!(!prepared["files"].as_array().unwrap().is_empty());

    let transfers_dir = acpmux::config::home().join("transfers");
    let before: std::collections::HashSet<String> = std::fs::read_dir(&transfers_dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("in-"))
        .collect();

    let body = json!({"version": 1, "sessionId": id, "stage": {"manifest": prepared}});
    let err = b.transfer_pull_op(A_KEY, Some("machine-a"), &body).await.unwrap_err();
    assert!(err.message.contains("transfer.not_yours"), "{}", err.message);

    let after: std::collections::HashSet<String> = std::fs::read_dir(&transfers_dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("in-"))
        .collect();
    let leaked: Vec<_> = after.difference(&before).collect();
    assert!(leaked.is_empty(), "failed stage left stranded target stage dirs: {leaked:?}");
}

/// Helper: moves a 4-turn chat tail-first (`historyLater: { keepTurns: 1 }`) from A to B and
/// commits on A, leaving B live with `historyFollowing` pending through `after_seq`.
async fn move_tail_first_for_test(
    a: &Arc<Hub>,
    src: &mut TestClient,
    b: &Arc<Hub>,
    root: &Scratch,
    ledger: &Path,
) -> (String, u64) {
    let _mesh = join(a, b, ledger, false);
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    for n in 0..3 {
        src.request(method::SESSION_PROMPT, prompt(&id, &format!("p-{n}"), &format!("turn-{n}")))
            .await
            .unwrap();
    }
    src.request(method::SESSION_PROMPT, prompt(&id, "p-last", "last-turn")).await.unwrap();
    let staged = request_whole(
        src,
        "_acpmux/transfer_hub",
        json!({"sessionId": id, "stage": {"daemon": B_KEY}, "historyLater": {"keepTurns": 1}}),
    )
    .await
    .unwrap();
    let after_seq = staged["afterSeq"].as_u64().unwrap();
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({
                "sessionId": id,
                "prepareId": staged["prepareId"],
                "afterSeq": after_seq,
                "to": {"hub": B_KEY, "host": "machine-b"},
            }),
        )
        .await
        .unwrap();
    let mut move_req = hub_move(&id, &begin, json!({"cwd": root.text()}));
    move_req["stageId"] = staged["stageId"].clone();
    request_whole(src, "_acpmux/transfer_hub", move_req).await.unwrap();
    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": root.text()});
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    (id, after_seq)
}

/// A forged `historyInstall` manifest carrying both `packed` and `historyLater: true` (or a
/// non-null `base`) must be rejected before staging so it can never overwrite `000000.ndjson`
/// with an empty segment or clear `transfer-history-pending.json`.
#[tokio::test]
async fn hub_history_install_rejects_forged_history_later_or_base_manifest() {
    let root = Scratch::home("hub-hl-forged");
    let ledger = tempfile::tempdir().unwrap();
    let (_da, a, mut src, db, b, mut dst) = machines_local(&root, B_KEY).await;
    let (id, after_seq) = move_tail_first_for_test(&a, &mut src, &b, &root, ledger.path()).await;

    let pending_path = db.path().join("sessions").join(&id).join("transfer-history-pending.json");
    let seg_zero = db.path().join("sessions").join(&id).join("events").join("000000.ndjson");
    assert!(pending_path.is_file(), "pending note must exist before forged install");
    assert!(!seg_zero.exists(), "segment 000000 must not exist before forged install");

    let mut export = src
        .request(
            "_acpmux/transfer_history_export",
            json!({"sessionId": id, "throughSeq": after_seq}),
        )
        .await
        .unwrap();
    let export_id = export["prepareId"].as_str().unwrap().to_owned();
    let export_dir = acpmux::config::home().join("transfers").join(&export_id);
    std::fs::write(export_dir.join("to-hub"), B_KEY).unwrap();

    // 1. Forged `historyLater: true` on a packed history manifest.
    let mut forged_hl = export.clone();
    forged_hl["historyLater"] = json!(true);
    let err = b
        .transfer_pull_op(
            A_KEY,
            Some("machine-a"),
            &json!({"version": 1, "sessionId": id, "historyInstall": {"manifest": forged_hl}}),
        )
        .await
        .unwrap_err();
    assert!(err.message.contains("historyInstall names no packed history"), "{}", err.message);

    // 2. Forged non-null `base` on a packed history manifest.
    export["base"] = json!({"afterSeq": 1, "digest": "deadbeef"});
    let err = b
        .transfer_pull_op(
            A_KEY,
            Some("machine-a"),
            &json!({"version": 1, "sessionId": id, "historyInstall": {"manifest": export}}),
        )
        .await
        .unwrap_err();
    assert!(err.message.contains("historyInstall names no packed history"), "{}", err.message);

    // Defensive check in transfer_stage_finish directly too (empty files list ensures we reach
    // the `history_later && is_packed` guard rather than failing earlier on missing bundle files).
    let mut forged_empty_files = forged_hl.clone();
    forged_empty_files["files"] = json!([]);
    let staged = dst
        .request("_acpmux/transfer_stage", json!({"manifest": forged_empty_files}))
        .await
        .unwrap();
    let sid = staged["stageId"].as_str().unwrap().to_owned();
    let fin_err =
        dst.request("_acpmux/transfer_stage_finish", json!({"stageId": sid})).await.unwrap_err();
    assert!(fin_err.contains("both historyLater and packed history"), "{fin_err}");
    let _ =
        std::fs::remove_dir_all(acpmux::config::home().join("transfers").join(format!("in-{sid}")));
    let _ = std::fs::remove_dir_all(&export_dir);

    assert!(pending_path.is_file(), "pending note must remain intact after forged installs");
    assert!(!seg_zero.exists(), "segment 000000 must remain absent after forged installs");
    let info = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["historyFollowing"]["throughSeq"], json!(after_seq), "{info}");
}

/// Dialer that counts open calls (for proving unsolicited `historyInstall` rejects before dialing).
struct CountingDial {
    opens: std::sync::atomic::AtomicUsize,
}

impl TransferDial for CountingDial {
    fn open<'a>(&'a self, _daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        self.opens.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Box::pin(async { Err("should never dial".to_owned()) })
    }
}

/// Concurrent duplicate `historyInstall` calls serialize per session without corrupting
/// `000000.ndjson`, and an unsolicited `historyInstall` on a chat awaiting no history rejects
/// before dialing or touching the pack store.
#[tokio::test]
async fn hub_history_install_serializes_concurrent_calls_and_rejects_unsolicited_before_dial() {
    let root = Scratch::home("hub-hl-conc");
    let ledger = tempfile::tempdir().unwrap();
    let (_da, a, mut src, _db, b, mut dst) = machines_local(&root, B_KEY).await;
    let (id, after_seq) = move_tail_first_for_test(&a, &mut src, &b, &root, ledger.path()).await;

    let export = src
        .request(
            "_acpmux/transfer_history_export",
            json!({"sessionId": id, "throughSeq": after_seq}),
        )
        .await
        .unwrap();
    let export_id = export["prepareId"].as_str().unwrap().to_owned();
    let export_dir = acpmux::config::home().join("transfers").join(&export_id);
    std::fs::write(export_dir.join("to-hub"), B_KEY).unwrap();

    let body = json!({"version": 1, "sessionId": id, "historyInstall": {"manifest": export}});
    let (r1, r2) = tokio::join!(
        b.transfer_pull_op(A_KEY, Some("machine-a"), &body),
        b.transfer_pull_op(A_KEY, Some("machine-a"), &body),
    );
    let r1 = r1.expect("first concurrent historyInstall must succeed");
    let r2 = r2.expect("second concurrent historyInstall must succeed idempotently");
    assert_eq!(r1["throughSeq"], json!(after_seq));
    assert_eq!(r2["throughSeq"], json!(after_seq));
    assert!(
        r1["alreadyArrived"] == true || r2["alreadyArrived"] == true,
        "one concurrent caller must observe alreadyArrived: r1={r1}, r2={r2}"
    );
    assert_eq!(
        texts(&mut dst, &id, "user_message").await,
        ["turn-0", "turn-1", "turn-2", "last-turn"]
    );
    let _ = std::fs::remove_dir_all(&export_dir);

    // Unsolicited historyInstall on a fresh chat awaiting no history must reject before dialing.
    let s2 =
        dst.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id2 = s2["sessionId"].as_str().unwrap().to_owned();
    let counter = Arc::new(CountingDial { opens: std::sync::atomic::AtomicUsize::new(0) });
    b.set_transfer_dial(counter.clone());
    let mut unsolicited_manifest = export.clone();
    unsolicited_manifest["sessionId"] = json!(id2);
    let unsolicited = json!({
        "version": 1,
        "sessionId": id2,
        "historyInstall": {"manifest": unsolicited_manifest},
    });
    let err = b.transfer_pull_op(A_KEY, Some("machine-a"), &unsolicited).await.unwrap_err();
    assert!(err.message.contains("awaits no history"), "{}", err.message);
    assert_eq!(
        counter.opens.load(std::sync::atomic::Ordering::SeqCst),
        0,
        "unsolicited historyInstall must reject before dialing source"
    );
}

/// Dialer that signals once the first page read starts and then pends forever, so a test can drop
/// the in-flight stage/historyInstall future and assert `StageDirGuard` cleans up `in-<stage_id>`.
struct BlockingReadDial {
    entered: Arc<tokio::sync::Notify>,
}

struct BlockingReadPages {
    entered: Arc<tokio::sync::Notify>,
}

impl PageSource for BlockingReadPages {
    fn call<'a>(
        &'a mut self,
        _method: &'a str,
        _params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        let entered = Arc::clone(&self.entered);
        Box::pin(async move {
            entered.notify_one();
            std::future::pending().await
        })
    }
}

impl TransferDial for BlockingReadDial {
    fn open<'a>(&'a self, _daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        let entered = Arc::clone(&self.entered);
        Box::pin(async move { Ok(Box::new(BlockingReadPages { entered }) as Box<dyn PageSource>) })
    }
}

/// Dropping a pending `transfer_pull_stage` or `transfer_pull_history_install` future (such as on
/// relay timeout/cancellation) must remove `in-<stage_id>` immediately via its RAII `Drop` guard.
#[tokio::test]
async fn hub_stage_and_history_install_drop_guards_clean_up_stage_dirs_on_cancel() {
    let root = Scratch::home("hub-drop-guard");
    let ledger = tempfile::tempdir().unwrap();
    let (_da, a, mut src, _db, b, _dst) = machines_local(&root, B_KEY).await;
    let transfers_dir = acpmux::config::home().join("transfers");
    let list_in_dirs = || -> std::collections::HashSet<String> {
        std::fs::read_dir(&transfers_dir)
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.starts_with("in-"))
            .collect()
    };

    // 1. Cancelled `transfer_pull_stage`.
    let (id, after_seq) = move_tail_first_for_test(&a, &mut src, &b, &root, ledger.path()).await;
    let export = src
        .request(
            "_acpmux/transfer_history_export",
            json!({"sessionId": id, "throughSeq": after_seq}),
        )
        .await
        .unwrap();
    let export_id = export["prepareId"].as_str().unwrap().to_owned();
    let export_dir = transfers_dir.join(&export_id);

    let s2 =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id2 = s2["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id2, "p-0", "hi")).await.unwrap();
    let prepared = request_whole(
        &mut src,
        "_acpmux/transfer_hub",
        json!({"sessionId": id2, "prepare": {"daemon": B_KEY}}),
    )
    .await
    .unwrap();

    let entered_stage = Arc::new(tokio::sync::Notify::new());
    b.set_transfer_dial(Arc::new(BlockingReadDial { entered: Arc::clone(&entered_stage) }));
    let before = list_in_dirs();
    let stage_body = json!({"version": 1, "sessionId": id2, "stage": {"manifest": prepared}});
    {
        let fut = b.transfer_pull_op(A_KEY, Some("machine-a"), &stage_body);
        tokio::pin!(fut);
        tokio::select! {
            _ = &mut fut => panic!("blocking stage unexpectedly completed"),
            _ = entered_stage.notified() => {}
        }
        assert!(
            list_in_dirs().len() > before.len(),
            "stage dir should exist while pull is in flight"
        );
    }
    let leaked_stage: Vec<_> = list_in_dirs().difference(&before).cloned().collect();
    assert!(leaked_stage.is_empty(), "cancelled stage leaked dirs: {leaked_stage:?}");

    // 2. Cancelled `transfer_pull_history_install`.
    let entered_hist = Arc::new(tokio::sync::Notify::new());
    b.set_transfer_dial(Arc::new(BlockingReadDial { entered: Arc::clone(&entered_hist) }));
    let before = list_in_dirs();
    let hist_body = json!({"version": 1, "sessionId": id, "historyInstall": {"manifest": export}});
    {
        let fut = b.transfer_pull_op(A_KEY, Some("machine-a"), &hist_body);
        tokio::pin!(fut);
        tokio::select! {
            _ = &mut fut => panic!("blocking historyInstall unexpectedly completed"),
            _ = entered_hist.notified() => {}
        }
        assert!(
            list_in_dirs().len() > before.len(),
            "history stage dir should exist while pull runs"
        );
    }
    let leaked_hist: Vec<_> = list_in_dirs().difference(&before).cloned().collect();
    assert!(leaked_hist.is_empty(), "cancelled historyInstall leaked dirs: {leaked_hist:?}");
    let _ = std::fs::remove_dir_all(&export_dir);
}

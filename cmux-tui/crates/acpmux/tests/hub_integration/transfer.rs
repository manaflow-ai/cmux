//! Moving a chat to another daemon (`_acpmux/transfer_*`, `acpmux.transfer.v1`). Two daemons in
//! one process stand for a sibling build or a remote machine; the test is the client that moves
//! the chat between them, as the app (or a Move to Cloud service) does:
//!
//! - source `transfer_begin` freezes the chat and describes its bundle; `transfer_read` pages it;
//! - target `transfer_receive`, `transfer_write` and `transfer_finish` rebuild it, its queue live;
//! - source `transfer_commit` retires it there (or `transfer_abort` gives it back).
//!
//! The chat arrives with its history, its queue (each queued prompt runs once, on the target)
//! and its draft; the source runs nothing once the move began.

use super::*;

#[path = "transfer_precopy.rs"]
mod transfer_precopy;

/// The `text` of every record of `kind` in a session's log.
pub(super) async fn texts(c: &mut TestClient, id: &str, kind: &str) -> Vec<String> {
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 0, "limit": 5000}))
        .await
        .unwrap();
    page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == kind)
        .filter_map(|e| e["msg"]["text"].as_str().map(str::to_owned))
        .collect()
}

/// Pages every file of the bundle `begin` describes from `src` into the target's `receive_id`.
pub(super) async fn copy_bundle(
    src: &mut TestClient,
    dst: &mut TestClient,
    begin: &Value,
    receive_id: &str,
) {
    let transfer_id = begin["transferId"].as_str().unwrap();
    let epoch = begin["epoch"].as_u64().unwrap_or(0);
    for file in begin["files"].as_array().unwrap() {
        let path = file["path"].as_str().unwrap();
        let mut offset = 0u64;
        loop {
            let part = src
                .request(
                    "_acpmux/transfer_read",
                    json!({"transferId": transfer_id, "path": path, "offset": offset, "limit": 4096, "epoch": epoch}),
                )
                .await
                .unwrap();
            let data = part["data"].as_str().unwrap();
            dst.request(
                "_acpmux/transfer_write",
                json!({"receiveId": receive_id, "path": path, "offset": offset, "data": data, "epoch": epoch}),
            )
            .await
            .unwrap();
            offset = part["next"].as_u64().unwrap();
            if part["eof"] == true {
                break;
            }
        }
    }
}

/// A chat with a reply in its history, a draft, and a turn running with `queued` behind it.
async fn busy_chat(c: &mut TestClient, queued: &[(&str, &str)]) -> String {
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    c.request(method::MUX_DRAFT_SET, json!({"sessionId": id, "text": "unsent words"}))
        .await
        .unwrap();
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

fn prompt(id: &str, prompt_id: &str, text: &str) -> Value {
    json!({"sessionId": id, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": prompt_id}}})
}

/// The hybrid driver moves between turns. A model rejecting the very first prompt
/// leaves no live turn to cut and no reply to resume on the destination.
#[tokio::test]
async fn transfer_begin_after_a_failed_first_prompt_with_no_output() {
    let (_hub, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let session =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = session["sessionId"].as_str().unwrap();
    let error = src
        .request(method::SESSION_PROMPT, prompt(id, "p-first", "fail: HTTP 403 Forbidden"))
        .await
        .unwrap_err();
    assert!(error.contains("403"), "{error}");
    let results = records(&mut src, id, "turn_result").await;
    assert_eq!(results.len(), 1, "{results:?}");
    assert_eq!(results[0]["status"], "failed", "{results:?}");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(info["turn"].is_null(), "{info}");

    let begin = src
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    assert_eq!(begin["sessionId"], id, "{begin}");
    assert!(records(&mut src, id, "auto_resume_scheduled").await.is_empty());
    src.request(
        "_acpmux/transfer_abort",
        json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn a_moved_chat_keeps_its_history_queue_and_draft_and_each_queued_prompt_runs_once_there() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a"), ("p-b", "b")]).await;
    let running = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    let begin_turn = running["turn"]["turnId"].clone();
    assert!(begin_turn.is_string(), "{running}");

    // The running turn stops; nothing queued starts here once the move began.
    let begin = src
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    assert_eq!(begin["schema"], "acpmux.transfer.v1", "{begin}");
    assert_eq!(begin["sessionId"], id.as_str(), "{begin}");
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    let moved = dst
        .request(
            "_acpmux/transfer_finish",
            json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
        )
        .await
        .unwrap();
    assert_eq!(moved["sessionId"], id.as_str(), "{moved}");
    let committed = src
        .request(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": {"sessionId": id}, "epoch": begin["epoch"]}),
        )
        .await
        .unwrap();
    assert_eq!(committed["committed"], true, "{committed}");

    // The queue runs on the target, in order, each prompt once.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !texts(&mut dst, &id, "user_message").await.contains(&"b".to_owned()) {
        assert!(tokio::time::Instant::now() < deadline, "the moved queue never ran");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ran_there = texts(&mut dst, &id, "user_message").await;
    // The turn the move stopped goes on there first (`restart_resume.rs`, reason `moved`).
    assert_eq!(
        ran_there.len(),
        5,
        "history, the cut turn's continuation, the queue: {ran_there:?}"
    );
    assert_eq!(ran_there[..2], ["hi", "until-cancel"], "history: {ran_there:?}");
    assert_moved_continuation(&ran_there[2]);
    assert_eq!(ran_there[3..], ["a", "b"], "then the queue once: {ran_there:?}");
    let scheduled = records(&mut dst, &id, "auto_resume_scheduled").await;
    assert_eq!(scheduled.len(), 1, "{scheduled:?}");
    assert_eq!(scheduled[0]["reason"], "moved", "{scheduled:?}");
    assert_eq!(scheduled[0]["turnId"], begin_turn, "{scheduled:?}");
    assert_eq!(scheduled[0]["promptId"], "p-turn", "{scheduled:?}");
    assert_eq!(begin["continues"], "p-turn~resume-1", "{begin}");
    let ran_here = texts(&mut src, &id, "user_message").await;
    assert_eq!(ran_here, ["hi", "until-cancel"], "the source ran nothing after the move began");

    let draft = dst.request(method::MUX_DRAFT_GET, json!({"sessionId": id})).await.unwrap();
    assert_eq!(draft["draft"], "unsent words", "{draft}");
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["status"], "closed", "{left}");
    assert_eq!(left["transferBlocked"], true, "{left}");
    let arrived = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(arrived["transferBlocked"], false, "import clears the source move: {arrived}");
    let draft = src.request(method::MUX_DRAFT_GET, json!({"sessionId": id})).await.unwrap();
    assert!(draft["draft"].is_null(), "the source keeps no draft: {draft}");
}

/// A running turn moves with its chat (Leo, 2026-11-21: "you're supposed to be able to move shit
/// while it's running"): `atToolBoundary` refuses while a tool call runs, so its work is never
/// cut, and once the call's result is in the chat it stops the turn and the turn goes on there.
#[tokio::test]
async fn a_running_turn_moves_between_its_tool_calls_and_goes_on_there() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let dir = tempfile::tempdir().unwrap();
    let gate = dir.path().join("gate");
    assert!(std::process::Command::new("mkfifo").arg(&gate).status().unwrap().success());
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let turn = format!("tool-then-cancel: {}", gate.display());
    src.send(method::SESSION_PROMPT, prompt(&id, "p-turn", &turn)).await;
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["toolCallId"] == "tc-1").await;

    // The build runs: the move waits for it, and the chat stays as it was.
    let live = json!({"sessionId": id, "atToolBoundary": true});
    let wait = src.request("_acpmux/transfer_begin", live.clone()).await;
    assert!(wait.as_ref().is_err_and(|e| e.contains("transfer.tool_in_flight")), "{wait:?}");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "{info}");
    assert!(info["turn"]["turnId"].is_string(), "the turn still runs: {info}");

    // Its result comes in; the model goes on, and the move takes the turn along.
    let open = gate.clone();
    tokio::task::spawn_blocking(move || std::fs::write(open, "go").unwrap()).await.unwrap();
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "running").await;
    let begin = src.request("_acpmux/transfer_begin", live).await.unwrap();
    assert_eq!(begin["continues"], "p-turn~resume-1", "{begin}");
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": begin["transferId"], "to": {"sessionId": id}, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();

    // There: the tool call's result is in its history, and the turn goes on, once.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while texts(&mut dst, &id, "user_message").await.len() < 2 {
        assert!(tokio::time::Instant::now() < deadline, "the turn never went on there");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let ran = texts(&mut dst, &id, "user_message").await;
    assert_eq!(ran.len(), 2, "{ran:?}");
    assert_eq!(ran[0], turn, "{ran:?}");
    assert!(ran[1].starts_with("This chat moved to another machine"), "{ran:?}");
    let done = records(&mut dst, &id, "tool_call_update").await;
    assert!(
        done.iter().any(|u| u.pointer("/params/update/toolCallId") == Some(&json!("tc-1"))
            && u.pointer("/params/update/status") == Some(&json!("completed"))),
        "the tool call's result moved with the chat: {done:?}"
    );
    let scheduled = records(&mut dst, &id, "auto_resume_scheduled").await;
    assert_eq!(scheduled.len(), 1, "{scheduled:?}");
    assert_eq!(scheduled[0]["reason"], "moved", "{scheduled:?}");
}

#[tokio::test]
async fn a_chat_being_moved_takes_no_prompt_and_an_aborted_move_gives_it_back() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;

    // A running turn is not stopped unless the mover asks.
    let busy = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await;
    assert!(busy.as_ref().is_err_and(|e| e.contains("transfer.busy")), "{busy:?}");

    let begin = src
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], true, "begin revokes authority: {info}");
    let refused = src.request(method::SESSION_PROMPT, prompt(&id, "p-late", "late")).await;
    assert!(refused.as_ref().is_err_and(|e| e.contains("transfer.moving")), "{refused:?}");
    // Its queue and draft move as they are.
    let edit = json!({"sessionId": id, "promptId": "p-a", "op": "update", "text": "changed"});
    let edited = src.request("_acpmux/queue_edit", edit).await;
    assert!(edited.as_ref().is_err_and(|e| e.contains("transfer.moving")), "{edited:?}");
    let draft = src.request(method::MUX_DRAFT_SET, json!({"sessionId": id, "text": "later"})).await;
    assert!(draft.as_ref().is_err_and(|e| e.contains("transfer.moving")), "{draft:?}");
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(texts(&mut src, &id, "user_message").await, ["hi", "until-cancel"]);

    src.request(
        "_acpmux/transfer_abort",
        json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "explicit abort restores authority: {info}");
    // Given back: the stopped turn goes on here, then its queue runs, and it takes prompts again.
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "echo: a").await;
    src.request(method::SESSION_PROMPT, prompt(&id, "p-again", "again")).await.unwrap();
    let ran = texts(&mut src, &id, "user_message").await;
    assert_eq!(ran.len(), 5, "{ran:?}");
    assert_eq!(ran[..2], ["hi", "until-cancel"], "{ran:?}");
    // The move did not happen: the continuation says the chat stayed, never that it moved, so
    // the agent does not report its turn finished on a machine it never reached.
    assert_stayed_continuation(&ran[2]);
    assert_eq!(ran[3..], ["a", "again"], "{ran:?}");
    // The new words are an edit that keeps the continuation's provenance, as a restart restores.
    let edits = records(&mut src, &id, "queue_updated").await;
    assert_eq!(edits.len(), 1, "{edits:?}");
    assert_eq!(edits[0]["promptId"], "p-turn~resume-1", "{edits:?}");
    assert_stayed_continuation(edits[0]["text"].as_str().unwrap());
    assert_eq!(edits[0]["_meta"]["provenance"]["reason"], "moved", "{edits:?}");
}

/// A move that waits for the running turn (`afterTurn`) stops nothing and freezes nothing while
/// the turn runs: a prompt sent meanwhile queues as usual (no `transfer.moving`), the turn ends
/// on its own with no continuation, and the queued prompt moves with the chat and runs there
/// once. Leo, 2026-11-20: "no like pausing or whatever of agents".
#[tokio::test]
async fn a_move_after_the_turn_lets_it_finish_and_takes_the_prompts_sent_meanwhile_along() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let dir = tempfile::tempdir().unwrap();
    let gate = dir.path().join("gate");
    assert!(std::process::Command::new("mkfifo").arg(&gate).status().unwrap().success());
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let gated = format!("gate: {}", gate.display());
    src.send(method::SESSION_PROMPT, prompt(&id, "p-turn", &gated)).await;
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "before-gate").await;

    // The move's client asks on a connection of its own and waits there for the turn's end.
    let mut mover = {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection(a.clone(), in_rx, out_tx));
        let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
        c.become_person().await;
        c
    };
    let begin_id = id.clone();
    let begin = tokio::spawn(async move {
        mover
            .request("_acpmux/transfer_begin", json!({"sessionId": begin_id, "afterTurn": true}))
            .await
            .map(|begin| (begin, mover))
    });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!begin.is_finished(), "the move waits for the turn");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "nothing is frozen while the turn runs: {info}");
    // Sent while the move waits: queued, never refused.
    src.send(method::SESSION_PROMPT, prompt(&id, "p-mid", "mid")).await;
    src.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-mid" && p["queued"] == true)
        .await;

    // The turn ends on its own; the move freezes the chat at its end, ahead of the queue.
    std::fs::write(&gate, "go").unwrap();
    let (begin, mut mover) = tokio::time::timeout(Duration::from_secs(20), begin)
        .await
        .expect("the move began once the turn ended")
        .unwrap()
        .unwrap();
    assert!(begin.get("continues").is_none(), "no turn was cut: {begin}");
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut mover, &mut dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    let commit = json!({"sessionId": id, "transferId": begin["transferId"],
                        "to": {"sessionId": id}, "epoch": begin["epoch"]});
    src.request("_acpmux/transfer_commit", commit).await.unwrap();

    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !texts(&mut dst, &id, "user_message").await.contains(&"mid".to_owned()) {
        assert!(tokio::time::Instant::now() < deadline, "the prompt sent meanwhile never ran");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let ran_there = texts(&mut dst, &id, "user_message").await;
    assert_eq!(ran_there, [gated.as_str(), "mid"], "the whole turn, then the prompt once");
    assert!(records(&mut dst, &id, "auto_resume_scheduled").await.is_empty());
    assert_eq!(texts(&mut src, &id, "user_message").await, [gated.as_str()]);
}

/// The continuation of a move that did not happen: it says the chat stayed and quotes the cut
/// prompt.
fn assert_stayed_continuation(text: &str) {
    assert!(text.starts_with("This chat did not move"), "{text}");
    assert!(!text.contains("moved to another machine"), "{text}");
    assert!(text.contains("<message>\nuntil-cancel\n</message>"), "{text}");
}

/// The prompt a move's continuation sends: it says the chat moved and quotes the cut prompt.
fn assert_moved_continuation(text: &str) {
    assert!(text.starts_with("This chat moved to another machine"), "{text}");
    assert!(text.contains("<message>\nuntil-cancel\n</message>"), "{text}");
}

/// Records of `kind` in a session's log, their `msg`.
async fn records(c: &mut TestClient, id: &str, kind: &str) -> Vec<Value> {
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 0, "kinds": [kind]}))
        .await
        .unwrap();
    page["events"].as_array().unwrap().iter().map(|e| e["msg"].clone()).collect()
}

/// A test's own socket path, unlinked when the test ends (each run left one
/// in `/tmp` before: 101 on gcp-agent-lane-2, 2026-11-12).
struct Socket(std::path::PathBuf);

impl Drop for Socket {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// `hub` on a unix socket of its own, as a sibling build's daemon listens.
async fn listen(hub: &Arc<Hub>) -> Socket {
    static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    // `/tmp`, not the temp dir: a worker's can be too long for a socket path.
    let path = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-move-{}-{n}.sock", std::process::id()));
    let listener = acpmux::server::bind_unix(&path).await.unwrap();
    tokio::spawn(acpmux::server::serve_unix(hub.clone(), listener));
    Socket(path)
}

/// Waits until `id`'s status on `c` is `status`.
async fn wait_status(c: &mut TestClient, id: &str, status: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        let info = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
        if info["status"] == status {
            return;
        }
        assert!(tokio::time::Instant::now() < deadline, "never {status}: {info}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn a_move_whose_client_goes_away_before_the_bundle_is_read_gives_the_chat_back_on_its_own() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let begin = src
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    // One small page, then the client is gone.
    let path = begin["files"][0]["path"].clone();
    let read = json!({"transferId": begin["transferId"], "path": path, "offset": 0, "limit": 1, "epoch": begin["epoch"]});
    src.request("_acpmux/transfer_read", read).await.unwrap();
    // The client is gone from here on: a short lease ends the move soon. Set
    // only now, so a slow request of the client before this point (2 s and
    // more while this binary runs its tests at once, cx-nx5mb) is not taken
    // for a client that went away.
    a.set_transfer_lease(Duration::from_secs(2));

    // No target can have the chat: it comes back here, runs its queue and takes prompts.
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "echo: a").await;
    src.request(method::SESSION_PROMPT, prompt(&id, "p-again", "again")).await.unwrap();
    let aborted = records(&mut src, &id, "transfer_aborted").await;
    assert_eq!(aborted.len(), 1, "{aborted:?}");
    assert_eq!(aborted[0]["reason"], "stalled", "{aborted:?}");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "watchdog abort restores authority: {info}");
}

/// A mover killed at its timeout (`timeout 120 acpmux session move`) hangs up on the source:
/// the chat ends its move within seconds and takes prompts again, not after the whole lease.
#[tokio::test]
async fn a_move_whose_client_hangs_up_before_the_bundle_is_read_gives_the_chat_back_in_seconds() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let mut mover = connect(&a).await;
    let begin = mover
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    let path = begin["files"][0]["path"].clone();
    let read = json!({"transferId": begin["transferId"], "path": path, "offset": 0, "limit": 1, "epoch": begin["epoch"]});
    mover.request("_acpmux/transfer_read", read).await.unwrap();
    // The lease stays at its default (minutes): only the hang-up can end the move this soon.
    drop(mover);

    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "echo: a").await;
    src.request(method::SESSION_PROMPT, prompt(&id, "p-again", "again")).await.unwrap();
    let aborted = records(&mut src, &id, "transfer_aborted").await;
    assert_eq!(aborted.len(), 1, "{aborted:?}");
    assert_eq!(aborted[0]["reason"], "client_gone", "{aborted:?}");
}

/// A client that hangs up but reads on over a new connection keeps its move.
#[tokio::test]
async fn a_move_whose_client_comes_back_on_a_new_connection_goes_on() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let mut mover = connect(&a).await;
    let begin = mover
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    drop(mover);
    let path = begin["files"][0]["path"].clone();
    let read = json!({"transferId": begin["transferId"], "path": path, "offset": 0, "limit": 1, "epoch": begin["epoch"]});
    // It came back: a read on another connection once the hang-up was seen, then past the
    // grace (`CLIENT_GONE_GRACE`, 5 s).
    tokio::time::sleep(Duration::from_secs(2)).await;
    src.request("_acpmux/transfer_read", read.clone()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    src.request("_acpmux/transfer_read", read).await.unwrap();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(records(&mut src, &id, "transfer_aborted").await.is_empty(), "{info}");
}

/// A mover that read the whole bundle and hung up: the source asks the target within seconds
/// (`CLIENT_GONE_ASK_GRACE`, 10 s, after nothing read), not after the lease (minutes). The target
/// took the chat, so the move commits on its own.
#[tokio::test]
async fn a_move_whose_client_hangs_up_after_the_target_took_the_chat_commits_in_seconds() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let socket = listen(&b).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let mut mover = connect(&a).await;
    let begin = mover
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"socket": &socket.0}}),
        )
        .await
        .unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut mover, &mut dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    // The lease stays at its default (minutes): only the hang-up can end the move this soon.
    drop(mover);

    let deadline = tokio::time::Instant::now() + Duration::from_secs(40);
    while records(&mut src, &id, "transferred").await.is_empty() {
        assert!(tokio::time::Instant::now() < deadline, "the move never committed");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    wait_status(&mut src, &id, "closed").await;
    let committed = records(&mut src, &id, "transferred").await;
    assert_eq!(committed.len(), 1, "{committed:?}");
    assert!(records(&mut src, &id, "transfer_aborted").await.is_empty());
    let there = dst.request(method::MUX_INFO, json!({"sessionId": id})).await;
    assert!(there.is_ok(), "the target keeps the chat it took: {there:?}");
}

/// The same hang-up before the target finished: the target drops its receive when asked, the
/// chat runs here again within seconds (`client_gone`), and a late finish there is refused.
#[tokio::test]
async fn a_move_whose_client_hangs_up_before_the_target_finished_gives_the_chat_back_in_seconds() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let socket = listen(&b).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let mut mover = connect(&a).await;
    let begin = mover
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"socket": &socket.0}}),
        )
        .await
        .unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut mover, &mut dst, &begin, &receive_id).await;
    drop(mover);

    let deadline = tokio::time::Instant::now() + Duration::from_secs(40);
    while records(&mut src, &id, "transfer_aborted").await.is_empty() {
        assert!(tokio::time::Instant::now() < deadline, "the move never ended");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let aborted = records(&mut src, &id, "transfer_aborted").await;
    assert_eq!(aborted[0]["reason"], "client_gone", "{aborted:?}");
    // Its queue runs here again (polled: a request here passes over notifications).
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !texts(&mut src, &id, "user_message").await.contains(&"a".to_owned()) {
        assert!(tokio::time::Instant::now() < deadline, "the queue never ran here");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    src.request(method::SESSION_PROMPT, prompt(&id, "p-again", "again")).await.unwrap();
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "{info}");
    let late = dst
        .request(
            "_acpmux/transfer_finish",
            json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
        )
        .await;
    assert!(late.as_ref().is_err_and(|e| e.contains("transfer.unknown")), "{late:?}");
}

#[tokio::test]
async fn a_move_whose_client_goes_away_after_the_target_took_the_chat_commits_on_its_own() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let socket = listen(&b).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"socket": &socket.0}}),
        )
        .await
        .unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    // The client is gone before its commit: the source asks the target, which has the chat.
    // The short lease only from here on, as in the test above (cx-nx5mb).
    a.set_transfer_lease(Duration::from_secs(2));

    wait_status(&mut src, &id, "closed").await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !texts(&mut dst, &id, "user_message").await.contains(&"a".to_owned()) {
        assert!(tokio::time::Instant::now() < deadline, "the moved queue never ran");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(texts(&mut src, &id, "user_message").await, ["hi", "until-cancel"]);
    let committed = records(&mut src, &id, "transferred").await;
    assert_eq!(committed.len(), 1, "{committed:?}");
}

#[tokio::test]
async fn a_move_whose_client_goes_away_before_the_target_finished_is_dropped_there_and_given_back()
{
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let socket = listen(&b).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"socket": &socket.0}}),
        )
        .await
        .unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    // Every page is copied, but the client is gone before its finish.
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    // The short lease only from here on, as in the test above (cx-nx5mb).
    a.set_transfer_lease(Duration::from_secs(2));

    // The target drops the receive and the chat comes back here, its queue running.
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "echo: a").await;
    let late = dst
        .request(
            "_acpmux/transfer_finish",
            json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
        )
        .await;
    assert!(late.as_ref().is_err_and(|e| e.contains("transfer.unknown")), "{late:?}");
    // A client that kept the bundle cannot start the move over there either.
    let again = dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await;
    assert!(again.as_ref().is_err_and(|e| e.contains("transfer.forgotten")), "{again:?}");
    let there = dst.request(method::MUX_INFO, json!({"sessionId": id})).await;
    assert!(there.is_err(), "the target has no copy: {there:?}");
}

/// RFD 0063 item 4: a move whose target never answers (its daemon gone, every ask unanswered)
/// held the chat frozen for ever. After a bound of undecided asks it is offered to the person:
/// a `transfer_undecided` record and `moveUndecided` in info, refused before that bound, and
/// `session move --abort --take-back` gives the chat back here, its queue running.
#[tokio::test]
async fn a_move_whose_target_never_answers_is_offered_back_and_taken_back() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let socket = listen(&b).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let begin = src
        .request(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"socket": &socket.0}}),
        )
        .await
        .unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    // The target is gone (its socket with it): no ask of the source's is answered.
    drop(socket);
    let early =
        src.request("_acpmux/transfer_end_stale", json!({"sessionId": id, "takeBack": true})).await;
    assert!(early.is_err(), "nothing to take back before the move is stale: {early:?}");
    a.set_transfer_lease(Duration::from_secs(2));

    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    let offered = loop {
        let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
        if info["moveUndecided"]["offeredAt"].is_u64() {
            break info;
        }
        assert!(tokio::time::Instant::now() < deadline, "never offered: {info}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(offered["moveUndecided"]["transferId"], begin["transferId"], "{offered}");
    assert_eq!(offered["moving"], true, "still held in its move until the person says: {offered}");
    let undecided = records(&mut src, &id, "transfer_undecided").await;
    assert_eq!(undecided.len(), 1, "offered once: {undecided:?}");
    assert!(undecided[0]["takeBack"].as_str().unwrap().contains("--take-back"), "{undecided:?}");

    let ended = src
        .request("_acpmux/transfer_end_stale", json!({"sessionId": id, "takeBack": true}))
        .await
        .unwrap();
    assert_eq!(ended["ended"], "taken back", "{ended}");
    src.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "echo: a").await;
    let aborted = records(&mut src, &id, "transfer_aborted").await;
    assert_eq!(aborted.len(), 1, "{aborted:?}");
    assert_eq!(aborted[0]["reason"], "taken_back", "{aborted:?}");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "{info}");
    assert!(info["moveUndecided"].is_null(), "{info}");
}

/// A daemon whose store is on disk at `dir`, with `cmux-harness` among its agents: an import of a
/// durable session writes its recovery marker beside the sessions (`hub/transfer.rs`).
fn disk_hub(dir: &std::path::Path) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let harnesses = BTreeMap::from([("cmux-harness".to_owned(), profile)]);
    let mut cfg = Config { harnesses, ..Default::default() };
    cfg.store.mode = StoreMode::Local;
    let store = acpmux::store::open(&cfg.store, dir).unwrap();
    Hub::new(cfg, store)
}

/// A bundle of a cmux-harness chat whose agent session is `agent`, its log `events`, and no
/// durable journal in its manifest.
fn harness_bundle(dir: &std::path::Path, agent: &str, events: &str) -> std::path::PathBuf {
    let id = uuid::Uuid::now_v7().to_string();
    let bundle = dir.join(&id);
    std::fs::create_dir_all(bundle.join("events")).unwrap();
    let meta = json!({
        "schema": "acpmux.session.v1", "id": id, "name": "durable", "harness": "cmux-harness",
        "cwd": cwd(), "agentSessionId": agent, "status": "idle", "createdAt": 1, "updatedAt": 1,
    });
    std::fs::write(bundle.join("session.json"), meta.to_string()).unwrap();
    std::fs::write(bundle.join("events").join("000001.ndjson"), events).unwrap();
    let manifest = json!({"schema": "acpmux.bundle.v1", "id": id, "harness": null});
    std::fs::write(bundle.join("manifest.json"), manifest.to_string()).unwrap();
    bundle
}

#[tokio::test]
async fn a_failed_durable_import_leaves_no_recovery_marker_so_a_retry_runs_on_the_same_daemon() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = disk_hub(&dir.join("daemon"));
    let marker = dir.join("daemon/sessions/.agent-0001.durable-transfer-state");
    // Its log does not parse; then its durable journal is missing.
    for (events, failure) in [("not a record\n", "import events"), ("", "import durable journal")] {
        let bundle = harness_bundle(&dir.join("bundles"), "agent-0001", events);
        for attempt in ["first", "retry"] {
            let failed = hub.import(&bundle, None).await.err().map(|e| e.message);
            assert!(
                failed.as_deref().is_some_and(|m| m.starts_with(failure)),
                "{attempt}: {failed:?}"
            );
            assert!(!marker.exists(), "{attempt} {failure} left its recovery marker");
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// One move, `begin` to `commit`, as `acpmux session move` makes it: `to` is where it went.
async fn move_whole(src: &mut TestClient, dst: &mut TestClient, id: &str, to: Value) -> Value {
    let begin = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await.unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(src, dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn a_stopped_chat_moves_and_never_runs_or_moves_on_the_source_again() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    // `acpmux session stop`: closed, and resumable until it moves.
    src.request(method::MUX_KILL, json!({"sessionId": id, "purge": false})).await.unwrap();
    wait_status(&mut src, &id, "closed").await;

    let to = json!({"host": "gcp-1", "sessionId": id, "cwd": "/home/cmux/Projects"});
    let committed = move_whole(&mut src, &mut dst, &id, to.clone()).await;
    assert_eq!(committed["committed"], true, "{committed}");
    assert_eq!(texts(&mut dst, &id, "user_message").await, ["hi"], "its history moved");
    let there = dst.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(there["movedTo"].is_null(), "the copy it moved to is the live one: {there}");

    // Here it says where it went, and refuses a prompt (which would reopen a stopped chat),
    // another move and a second commit's side effects: one writer, there.
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["movedTo"], to, "{left}");
    assert_eq!(left["moving"], false, "moved, not moving: {left}");
    let refused = src.request(method::SESSION_PROMPT, prompt(&id, "p-late", "late")).await;
    assert!(refused.is_err(), "a moved chat takes no prompt: {refused:?}");
    let again = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await;
    assert!(again.as_ref().is_err_and(|e| e.contains("transfer.moved")), "{again:?}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(texts(&mut src, &id, "user_message").await, ["hi"], "nothing ran here");
    assert!(records(&mut src, &id, "reopened").await.is_empty(), "never reopened here");
}

/// A chat that moves A to B and comes back to A (`session move --machine B`, then `--from B
/// --machine local`) is the same chat: its moved-away copy on A gives way, so it keeps its name,
/// that name reaches it and it takes a prompt. The copy left on B says it moved, never that a
/// move is still under way. A different chat that comes with a name A has still gets a suffix.
#[tokio::test]
async fn a_chat_that_moves_away_and_comes_back_keeps_its_name_and_takes_prompts_by_it() {
    // Each on a local store, as a daemon keeps it: the copy that comes back replaces the
    // moved-away one's folder.
    let dirs = ["a", "b"]
        .map(|n| std::env::temp_dir().join(format!("acpmux-home-{n}-{}", uuid::Uuid::now_v7())));
    let (hub_a, hub_b) = (local_hub(&dirs[0]), local_hub(&dirs[1]));
    let (mut a, mut b) = (connect(&hub_a).await, connect(&hub_b).await);
    let s = a.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    a.request(method::MUX_RENAME, json!({"sessionId": id, "newName": "movetest"})).await.unwrap();
    a.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();

    move_whole(&mut a, &mut b, &id, json!({"host": "b", "sessionId": id})).await;
    let there = b.request(method::MUX_INFO, json!({"sessionId": "movetest"})).await.unwrap();
    assert_eq!(there["sessionId"], id.as_str(), "{there}");

    move_whole(&mut b, &mut a, &id, json!({"host": "a", "sessionId": id})).await;
    let home = a.request(method::MUX_INFO, json!({"sessionId": "movetest"})).await.unwrap();
    assert_eq!(home["sessionId"], id.as_str(), "its name reaches it: {home}");
    assert_eq!(home["name"], "movetest", "it keeps its name: {home}");
    assert!(home["movedTo"].is_null(), "the live copy, not the moved-away one: {home}");
    assert_eq!(home["moving"], false, "{home}");
    let back = a.request(method::SESSION_PROMPT, prompt(&id, "p-back", "back")).await;
    assert!(back.is_ok(), "a chat that came home takes prompts: {back:?}");
    assert_eq!(texts(&mut a, &id, "user_message").await, ["hi", "back"]);

    // B's copy moved, and says so: no move of it is under way.
    let stale = b.request(method::SESSION_PROMPT, prompt(&id, "p-stale", "stale")).await;
    assert!(stale.as_ref().is_err_and(|e| e.contains("transfer.moved")), "{stale:?}");

    // A different chat named like one here is not it: it comes with a suffix.
    let (_c, mut c) = setup(PermissionPolicy::ApproveAll).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let other = s["sessionId"].as_str().unwrap().to_owned();
    c.request(method::MUX_RENAME, json!({"sessionId": other, "newName": "movetest"}))
        .await
        .unwrap();
    move_whole(&mut c, &mut a, &other, json!({"host": "a", "sessionId": other})).await;
    let came = a.request(method::MUX_INFO, json!({"sessionId": other})).await.unwrap();
    assert_eq!(came["name"], "movetest-1", "{came}");
    let mine = a.request(method::MUX_INFO, json!({"sessionId": "movetest"})).await.unwrap();
    assert_eq!(mine["sessionId"], id.as_str(), "{mine}");
    for dir in dirs {
        let _ = std::fs::remove_dir_all(dir);
    }
}

/// A chat on an agent that cannot load its session (no `loadSession`, as the bench's `benchecho`)
/// gets a new agent session on every machine it runs on. Moved A to B, run there and moved back,
/// it is still the same chat: A's moved-away copy gives way instead of refusing the move with
/// "closed session identity does not match transfer bundle", so a ring A, B, C, A goes round.
#[tokio::test]
async fn a_chat_whose_agent_cannot_load_its_session_moves_back_where_it_was() {
    let dirs = ["a", "b"]
        .map(|n| std::env::temp_dir().join(format!("acpmux-home-{n}-{}", uuid::Uuid::now_v7())));
    let no_load = |prefix: &str| {
        BTreeMap::from([
            ("FAKE_NO_LOAD".to_owned(), "1".to_owned()),
            ("FAKE_SESSION_PREFIX".to_owned(), prefix.to_owned()),
        ])
    };
    let hub_a = local_hub_env(&dirs[0], no_load("on-a-"));
    let hub_b = local_hub_env(&dirs[1], no_load("on-b-"));
    let (mut a, mut b) = (connect(&hub_a).await, connect(&hub_b).await);
    let s = a.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    a.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();

    move_whole(&mut a, &mut b, &id, json!({"host": "b", "sessionId": id})).await;
    b.request(method::SESSION_PROMPT, prompt(&id, "p-there", "there")).await.unwrap();
    let there = b.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    let here = a.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_ne!(
        there["agentSessionId"], here["agentSessionId"],
        "a new agent session on B: {there}"
    );

    let back = move_whole(&mut b, &mut a, &id, json!({"host": "a", "sessionId": id})).await;
    assert_eq!(back["committed"], true, "{back}");
    let home = a.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(home["movedTo"].is_null(), "the live copy, not the moved-away one: {home}");
    a.request(method::SESSION_PROMPT, prompt(&id, "p-back", "back")).await.unwrap();
    assert_eq!(texts(&mut a, &id, "user_message").await, ["hi", "there", "back"]);
    for dir in dirs {
        let _ = std::fs::remove_dir_all(dir);
    }
}

/// A daemon on a local store, as a restart sees it: the same folder opened again.
fn local_hub(dir: &std::path::Path) -> Arc<Hub> {
    local_hub_env(dir, BTreeMap::new())
}

/// `local_hub` whose fake agent runs with `env`.
fn local_hub_env(dir: &std::path::Path, env: BTreeMap<String, String>) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env,
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Local;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, dir).unwrap());
    hold_person_key(&hub);
    hub
}

#[tokio::test]
async fn a_moved_stopped_chat_stays_moved_after_the_source_restarts() {
    let dir = std::env::temp_dir().join(format!("acpmux-moved-{}", uuid::Uuid::now_v7()));
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    src.request(method::MUX_KILL, json!({"sessionId": id, "purge": false})).await.unwrap();
    wait_status(&mut src, &id, "closed").await;
    let to = json!({"host": "gcp-1", "sessionId": id});
    let committed = move_whole(&mut src, &mut dst, &id, to.clone()).await;
    assert_eq!(committed["committed"], true, "{committed}");
    hub.shutdown_all().await;
    drop(src);
    drop(hub);

    // The stopped chat's mark was saved at commit (closing it saved nothing): after a restart
    // it still says where it went, and never runs or moves here.
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["movedTo"], to, "{left}");
    let refused = src.request(method::SESSION_PROMPT, prompt(&id, "p-late", "late")).await;
    assert!(refused.is_err(), "a moved chat takes no prompt after a restart: {refused:?}");
    let again = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await;
    assert!(again.as_ref().is_err_and(|e| e.contains("transfer.moved")), "{again:?}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_stopped_chat_whose_move_only_began_is_not_replaced_by_a_receive() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    src.request(method::MUX_KILL, json!({"sessionId": id, "purge": false})).await.unwrap();
    wait_status(&mut src, &id, "closed").await;
    // Closed and moving, but not moved: a same-id bundle arriving here is refused, so the
    // move's own commit cannot land on a replacement.
    let begin = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await.unwrap();
    let received = src.request("_acpmux/transfer_receive", json!({"manifest": begin})).await;
    assert!(received.as_ref().is_err_and(|e| e.contains("transfer.exists")), "{received:?}");
    src.request(
        "_acpmux/transfer_abort",
        json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();
    let back = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(back["moving"], false, "given back: {back}");
    assert!(back["movedTo"].is_null(), "{back}");
}

/// A source daemon that restarts with a move nobody read keeps no chat frozen for the lease: no
/// target can have the chat, so the move ends at start (RFD 0063, "Nothing lives only on the VM").
#[tokio::test]
async fn a_restarted_source_gives_back_a_move_that_was_never_read() {
    let dir = std::env::temp_dir().join(format!("acpmux-unread-{}", uuid::Uuid::now_v7()));
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    src.request(method::MUX_KILL, json!({"sessionId": id, "purge": false})).await.unwrap();
    wait_status(&mut src, &id, "closed").await;
    let begin = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await.unwrap();
    hub.shutdown_all().await;
    drop(src);
    drop(hub);

    // The default lease is 300 s: the abort below comes from the restart, not the lease.
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let started = std::time::Instant::now();
    loop {
        let aborted = records(&mut src, &id, "transfer_aborted").await;
        if !aborted.is_empty() {
            assert_eq!(aborted[0]["transferId"], begin["transferId"], "{aborted:?}");
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(20), "the unread move stayed frozen");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let back = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(back["moving"], false, "given back: {back}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// `git` in `dir`, which must succeed.
fn git(dir: &std::path::Path, args: &[&str]) {
    let out = std::process::Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// A chat in a linked worktree here, moved into a fresh clone of the branch on the target (as
/// `acpmux session move` makes it on a machine without `wt`), runs its turns there. Its
/// linked-worktree record (the source's root and git dir) went with it and never matched, so
/// every turn there was refused as `session.folder_missing` while its folder was there.
#[tokio::test]
async fn a_chat_moved_from_a_linked_worktree_into_a_fresh_clone_runs_there() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let root = tempfile::tempdir().unwrap();
    let main = root.path().join("main");
    std::fs::create_dir_all(&main).unwrap();
    git(&main, &["init", "-q", "-b", "main"]);
    git(
        &main,
        &[
            "-c",
            "user.email=t@t",
            "-c",
            "user.name=t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "base",
        ],
    );
    let linked = root.path().join("linked");
    git(&main, &["worktree", "add", "-q", "-b", "lane/x", &linked.to_string_lossy()]);
    let linked = linked.canonicalize().unwrap();
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": linked, "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    let here = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();

    // The target's fresh clone: its own repository, not a linked worktree of the source's.
    let clone = root.path().join("clone");
    git(root.path(), &["clone", "-q", "--branch", "lane/x", &main.to_string_lossy(), "clone"]);
    let clone = clone.canonicalize().unwrap();
    let begin = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await.unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    copy_bundle(&mut src, &mut dst, &begin, &receive_id).await;
    dst.request(
        "_acpmux/transfer_finish",
        json!({"receiveId": receive_id, "epoch": begin["epoch"], "cwd": clone}),
    )
    .await
    .unwrap();
    src.request(
        "_acpmux/transfer_commit",
        json!({"sessionId": id, "transferId": begin["transferId"], "to": {"sessionId": id}, "epoch": begin["epoch"]}),
    )
    .await
    .unwrap();

    let ran = dst.request(method::SESSION_PROMPT, prompt(&id, "p-there", "there")).await;
    assert!(ran.is_ok(), "the moved chat's turn was refused: {ran:?} (source info: {here})");
    assert_eq!(texts(&mut dst, &id, "user_message").await, ["hi", "there"]);
}

/// A chat moved into the same linked worktree (an export and import on one machine, or two
/// daemons sharing it) keeps a record of it: once the folder is gone, its next turn makes it
/// again from the checkout it was a worktree of (`worktree_care/revive.rs`).
#[tokio::test]
async fn a_chat_moved_into_the_same_linked_worktree_can_still_recreate_it() {
    let (_a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let root = tempfile::tempdir().unwrap();
    let main = root.path().join("main");
    std::fs::create_dir_all(&main).unwrap();
    git(&main, &["init", "-q", "-b", "main"]);
    git(
        &main,
        &[
            "-c",
            "user.email=t@t",
            "-c",
            "user.name=t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "base",
        ],
    );
    let linked = root.path().join("linked");
    git(&main, &["worktree", "add", "-q", "-b", "lane/y", &linked.to_string_lossy()]);
    let linked = linked.canonicalize().unwrap();
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": linked, "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    let committed = move_whole(&mut src, &mut dst, &id, json!({"sessionId": id})).await;
    assert_eq!(committed["committed"], true, "{committed}");

    std::fs::remove_dir_all(&linked).unwrap();
    let ran = dst.request(method::SESSION_PROMPT, prompt(&id, "p-back", "back")).await;
    assert!(ran.is_ok(), "the moved chat's folder was not made again: {ran:?}");
    assert!(linked.is_dir(), "its linked worktree is back");
    assert_eq!(texts(&mut dst, &id, "user_message").await, ["hi", "back"]);
}

/// 2026-11-22: a move whose client lost its daemon left the chat frozen ("it is being moved
/// already") with no move running. `session move --abort` (`_acpmux/transfer_end_stale`) ends
/// it now the way the watch would after the lease: refused while the client was just heard
/// from, then given back here, and the chat runs again.
#[tokio::test]
async fn a_stale_move_is_ended_now_on_asking_and_a_live_one_is_not() {
    let (a, mut src) = setup(PermissionPolicy::ApproveAll).await;
    let id = busy_chat(&mut src, &[("p-a", "a")]).await;
    let begin = src
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "interrupt": true}))
        .await
        .unwrap();
    let path = begin["files"][0]["path"].clone();
    let read = json!({"transferId": begin["transferId"], "path": path, "offset": 0, "limit": 1, "epoch": begin["epoch"]});
    src.request("_acpmux/transfer_read", read).await.unwrap();
    // Long enough that the watch does not end it first; a quarter of it is "just heard from".
    a.set_transfer_lease(Duration::from_secs(12));
    let live = src.request("_acpmux/transfer_end_stale", json!({"sessionId": id})).await;
    assert!(format!("{live:?}").contains("transfer.live"), "{live:?}");
    tokio::time::sleep(Duration::from_millis(3500)).await;
    let ended = src.request("_acpmux/transfer_end_stale", json!({"sessionId": id})).await.unwrap();
    assert_eq!(ended["ended"], "given back", "{ended}");
    assert_eq!(ended["transferId"], begin["transferId"], "{ended}");
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["transferBlocked"], false, "{info}");
    let again = src.request("_acpmux/transfer_end_stale", json!({"sessionId": id})).await;
    assert!(format!("{again:?}").contains("transfer.not_moving"), "{again:?}");
}

/// A daemon taken over mid-copy (`acpmux daemon run --take-over`, 2026-11-22: the move died on
/// `transfer_read` and its abort died the same way) leaves the move whole: the new daemon still
/// holds the chat frozen in it, the copy goes on from the offset it reached against the new one,
/// and the move commits with every prompt once on the target. #58512 restored this after #54328
/// ended every move not read to its end: the restart pass ends only a move nobody read a page of
/// (`transfer_watch.rs` `was_paged`, `a_restarted_source_gives_back_a_move_that_was_never_read`).
#[tokio::test]
async fn a_move_whose_source_daemon_is_taken_over_mid_copy_goes_on_from_its_offset() {
    let dir = std::env::temp_dir().join(format!("acpmux-takeover-{}", uuid::Uuid::now_v7()));
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let (_b, mut dst) = setup(PermissionPolicy::ApproveAll).await;
    let s =
        src.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    src.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    let begin = src.request("_acpmux/transfer_begin", json!({"sessionId": id})).await.unwrap();
    let received =
        dst.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    let (transfer_id, epoch) = (begin["transferId"].clone(), begin["epoch"].clone());
    // Midway through a file longer than one 64-byte read (the chat's log): the manifest's first
    // file can be one a single read finishes (the drafts and sent list, 23 bytes).
    let files = begin["files"].as_array().unwrap();
    let midway = files.iter().find(|f| f["size"].as_u64().unwrap_or(0) > 64).expect("a long file");
    let path = midway["path"].as_str().unwrap().to_owned();
    let read =
        json!({"transferId": transfer_id, "path": path, "offset": 0, "limit": 64, "epoch": epoch});
    let part = src.request("_acpmux/transfer_read", read).await.unwrap();
    let write = json!({"receiveId": receive_id, "path": path, "offset": 0, "data": part["data"], "epoch": epoch});
    dst.request("_acpmux/transfer_write", write).await.unwrap();
    let reached = part["next"].as_u64().unwrap();
    assert!(reached > 0 && part["eof"] != true, "the copy is midway: {part}");

    // The take-over: this daemon goes away and a new one starts on the same store.
    hub.shutdown_all().await;
    drop(src);
    drop(hub);
    let hub = local_hub(&dir);
    let mut src = connect(&hub).await;
    let info = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["moving"], true, "the new daemon holds the chat in its move: {info}");
    let refused = src.request(method::SESSION_PROMPT, prompt(&id, "p-late", "late")).await;
    assert!(refused.is_err(), "a chat in a move takes no prompt after a take-over: {refused:?}");

    // The copy goes on from where it was, against the new daemon.
    for file in begin["files"].as_array().unwrap() {
        let path = file["path"].as_str().unwrap();
        let mut offset = if path == midway["path"] { reached } else { 0 };
        loop {
            let read = json!({"transferId": transfer_id, "path": path, "offset": offset, "limit": 4096, "epoch": epoch});
            let part = src.request("_acpmux/transfer_read", read).await.unwrap();
            let write = json!({"receiveId": receive_id, "path": path, "offset": offset, "data": part["data"], "epoch": epoch});
            dst.request("_acpmux/transfer_write", write).await.unwrap();
            offset = part["next"].as_u64().unwrap();
            if part["eof"] == true {
                break;
            }
        }
    }
    dst.request("_acpmux/transfer_finish", json!({"receiveId": receive_id, "epoch": epoch}))
        .await
        .unwrap();
    let to = json!({"host": "gcp-1", "sessionId": id});
    let committed = src
        .request(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": transfer_id, "to": to, "epoch": epoch}),
        )
        .await
        .unwrap();
    assert_eq!(committed["committed"], true, "{committed}");
    assert_eq!(texts(&mut dst, &id, "user_message").await, ["hi"], "its history moved once");
    let left = src.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert_eq!(left["movedTo"], to, "{left}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Everything the agent said in a session's log, as one string.
async fn agent_said(c: &mut TestClient, id: &str) -> String {
    let page = c
        .request(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": 0, "limit": 5000}))
        .await
        .unwrap();
    page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "agent_message_chunk")
        .map(|e| e["msg"].to_string())
        .collect()
}

/// A moved chat's agent is told where it landed, once per arrival (Leo, 2026-12-01: "thsi is the
/// handoff state we need"): both ends of the log name their device, the first prompt there
/// carries a hidden note (the device it came from, this machine's system, CPU, RAM and disk, its
/// working folder, what came along, how to move back), a later prompt does not, and the move
/// back tells it again. The person's words stay as they were.
#[tokio::test]
async fn a_moved_chats_agent_is_told_where_it_landed_once_per_arrival() {
    // Each on a local store, as a daemon keeps it: the copy that comes back replaces the
    // moved-away one's folder.
    let echo = BTreeMap::from([("FAKE_ECHO_GUIDANCE".to_owned(), "1".to_owned())]);
    let dirs = ["a", "b"]
        .map(|n| std::env::temp_dir().join(format!("acpmux-home-{n}-{}", uuid::Uuid::now_v7())));
    let (hub_a, hub_b) = (local_hub_env(&dirs[0], echo.clone()), local_hub_env(&dirs[1], echo));
    let (mut a, mut b) = (connect(&hub_a).await, connect(&hub_b).await);
    let s = a.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    a.request(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await.unwrap();
    assert!(!agent_said(&mut a, &id).await.contains("just moved here"), "never moved yet");

    move_whole(&mut a, &mut b, &id, json!({"host": "b", "sessionId": id})).await;
    let out = records(&mut b, &id, "transfer_out").await;
    let device = &out.last().expect("the source's transfer_out travelled")["device"];
    assert!(device["name"].as_str().is_some_and(|n| !n.is_empty()), "{out:?}");
    assert!(device["arch"].as_str().is_some_and(|n| !n.is_empty()), "{out:?}");
    let landed = records(&mut b, &id, "transferred_in").await;
    assert!(landed.last().is_some_and(|r| r["device"]["place"].is_string()), "{landed:?}");

    b.request(method::SESSION_PROMPT, prompt(&id, "p-where", "where are we")).await.unwrap();
    let said = agent_said(&mut b, &id).await;
    // A Cloud machine is named "Cloud"; anything else by its name.
    let from = if device["place"] == "cloud" { "Cloud" } else { device["name"].as_str().unwrap() };
    assert!(said.contains(&format!("This chat just moved here from {from}")), "{said}");
    assert!(said.contains("You now run on"), "{said}");
    assert!(said.contains("vCPU"), "{said}");
    assert!(said.contains(&format!("Working folder: {}", cwd())), "{said}");
    assert!(said.contains("Came along: this conversation and this folder"), "{said}");
    assert!(said.contains("`cmux chat move --on"), "{said}");
    assert_eq!(records(&mut b, &id, "arrival_noted").await.len(), 1);
    assert_eq!(texts(&mut b, &id, "user_message").await, ["hi", "where are we"]);

    b.request(method::SESSION_PROMPT, prompt(&id, "p-again", "again")).await.unwrap();
    let again = agent_said(&mut b, &id).await;
    assert_eq!(again.matches("just moved here").count(), 1, "told once: {again}");
    assert_eq!(records(&mut b, &id, "arrival_noted").await.len(), 1);

    move_whole(&mut b, &mut a, &id, json!({"host": "a", "sessionId": id})).await;
    a.request(method::SESSION_PROMPT, prompt(&id, "p-back", "back")).await.unwrap();
    let home = agent_said(&mut a, &id).await;
    assert_eq!(home.matches("just moved here").count(), 2, "told again on the way back: {home}");
    assert_eq!(records(&mut a, &id, "arrival_noted").await.len(), 2);
    for dir in dirs {
        let _ = std::fs::remove_dir_all(dir);
    }
}

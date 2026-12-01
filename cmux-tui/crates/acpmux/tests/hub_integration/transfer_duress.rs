//! Moves under duress (Leo, 2026-12-01, on another product whose move back from its cloud failed
//! half way: "we want to make sure that we buff out those potential edge cases"). A chat with 21
//! turns moves A to B and back, and each way its mover is cut 10 times at a different point of
//! the copy (after `transfer_begin`, part way through the bundle, with the whole bundle written to
//! the target but not finished) before a mover that goes through.
//!
//! After every cut: the chat is on exactly one side and takes prompts there, its whole history
//! is kept, the target holds no part of it (no chat, and its receive is gone, so a late finish is
//! refused), and the next move starts from the beginning and goes through.

use super::*;

const TURNS: usize = 21;
const CUTS: usize = 10;

/// Where a mover is cut.
#[derive(Clone, Copy, Debug)]
enum Cut {
    /// Right after `transfer_begin`: nothing read.
    Begun,
    /// Part way through the bundle, the target's receive half written.
    MidCopy { pages: usize },
    /// The whole bundle written to the target, never finished there.
    Written,
}

fn cut(i: usize) -> Cut {
    match i % 3 {
        0 => Cut::Begun,
        1 => Cut::MidCopy { pages: 1 + i },
        _ => Cut::Written,
    }
}

/// Pages at most `pages` of the bundle into the target, 64 bytes a page.
async fn copy_some(
    src: &mut TestClient,
    dst: &mut TestClient,
    begin: &Value,
    receive_id: &str,
    pages: usize,
) {
    let mut left = pages;
    for file in begin["files"].as_array().unwrap() {
        let path = file["path"].as_str().unwrap();
        let mut offset = 0u64;
        while left > 0 {
            left -= 1;
            let part = src
                .request(
                    "_acpmux/transfer_read",
                    json!({"transferId": begin["transferId"], "path": path, "offset": offset,
                           "limit": 64, "epoch": begin["epoch"]}),
                )
                .await
                .unwrap();
            dst.request(
                "_acpmux/transfer_write",
                json!({"receiveId": receive_id, "path": path, "offset": offset,
                       "data": part["data"], "epoch": begin["epoch"]}),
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

/// One cut move of `id` from `from` (whose daemon is `from_hub`) to the daemon on `to_socket`
/// (`to`, its client): it begins, is cut at `at`, and the source takes the chat back. Answers the
/// receive it left on the target, if any.
async fn cut_move(
    from_hub: &Arc<Hub>,
    to: &mut TestClient,
    to_socket: &std::path::Path,
    id: &str,
    at: Cut,
) -> Option<(String, Value)> {
    let mut mover = connect(from_hub).await;
    let begin = mover
        .request("_acpmux/transfer_begin", json!({"sessionId": id, "to": {"socket": to_socket}}))
        .await
        .unwrap();
    let receive = match at {
        Cut::Begun => None,
        Cut::MidCopy { pages } => {
            let received =
                to.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
            let receive_id = received["receiveId"].as_str().unwrap().to_owned();
            copy_some(&mut mover, to, &begin, &receive_id, pages).await;
            Some(receive_id)
        }
        Cut::Written => {
            let received =
                to.request("_acpmux/transfer_receive", json!({"manifest": begin})).await.unwrap();
            let receive_id = received["receiveId"].as_str().unwrap().to_owned();
            copy_bundle(&mut mover, to, &begin, &receive_id).await;
            Some(receive_id)
        }
    };
    // The network goes: the mover is gone mid-move.
    drop(mover);
    receive.map(|receive_id| (receive_id, begin["epoch"].clone()))
}

/// Waits until `id` on `c` has `n` `transfer_aborted` records, then until it takes prompts.
async fn wait_given_back(c: &mut TestClient, id: &str, n: usize, at: Cut) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
    loop {
        let aborted = records(c, id, "transfer_aborted").await;
        if aborted.len() >= n {
            assert_eq!(aborted.len(), n, "one abort a cut ({at:?}): {aborted:?}");
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "cut {n} ({at:?}) never gave the chat back"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        let info = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
        if info["transferBlocked"] == false && info["moving"] != true {
            return;
        }
        assert!(tokio::time::Instant::now() < deadline, "still moving after cut {n}: {info}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Ten cuts of `id` from `from` to `to`, each given back whole, then one move that goes through.
/// `turns`: the chat's prompts so far, each once in its history.
#[allow(clippy::too_many_arguments)]
async fn cut_ten_times_then_move(
    from_hub: &Arc<Hub>,
    from: &mut TestClient,
    to: &mut TestClient,
    to_socket: &std::path::Path,
    id: &str,
    turns: &[String],
    to_host: &str,
) {
    // A chat that moved before carries the aborts of its earlier moves in its history.
    let before = records(from, id, "transfer_aborted").await.len();
    for i in 0..CUTS {
        let at = cut(i);
        let left = cut_move(from_hub, to, to_socket, id, at).await;
        wait_given_back(from, id, before + i + 1, at).await;
        // Nothing of it on the target: no chat there, and its receive is gone.
        let there = to.request(method::MUX_INFO, json!({"sessionId": id})).await;
        let live_there = there
            .as_ref()
            .is_ok_and(|info| info["movedTo"].is_null() && info["status"] != "closed");
        assert!(!live_there, "cut {i} ({at:?}) left a live copy on the target: {there:?}");
        if let Some((receive_id, epoch)) = left {
            let late = to
                .request(
                    "_acpmux/transfer_finish",
                    json!({"receiveId": receive_id, "epoch": epoch}),
                )
                .await;
            assert!(
                late.as_ref().is_err_and(|e| e.contains("transfer.unknown")),
                "cut {i} ({at:?}) left a receive on the target: {late:?}"
            );
        }
        // Its whole history is here.
        assert_eq!(&texts(from, id, "user_message").await, turns, "cut {i} ({at:?}) lost turns");
    }
    let committed = move_whole(from, to, id, json!({"host": to_host, "sessionId": id})).await;
    assert_eq!(committed["committed"], true, "{committed}");
    assert_eq!(&texts(to, id, "user_message").await, turns, "the moved chat has every turn");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_cut_ten_times_each_way_mid_move_is_never_lost_or_left_half_moved() {
    let dirs = ["a", "b"]
        .map(|n| std::env::temp_dir().join(format!("acpmux-duress-{n}-{}", uuid::Uuid::now_v7())));
    let (hub_a, hub_b) = (local_hub(&dirs[0]), local_hub(&dirs[1]));
    let (socket_a, socket_b) = (listen(&hub_a).await, listen(&hub_b).await);
    let (mut a, mut b) = (connect(&hub_a).await, connect(&hub_b).await);
    // A cut mover reads as stalled in two seconds, not after the default lease.
    hub_a.set_transfer_lease(Duration::from_secs(2));
    hub_b.set_transfer_lease(Duration::from_secs(2));

    let s = a.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let mut turns = Vec::new();
    for t in 0..TURNS {
        let text = format!("turn {t}");
        a.request(method::SESSION_PROMPT, prompt(&id, &format!("p-{t}"), &text)).await.unwrap();
        turns.push(text);
    }
    a.request(method::MUX_DRAFT_SET, json!({"sessionId": id, "text": "unsent words"}))
        .await
        .unwrap();

    cut_ten_times_then_move(&hub_a, &mut a, &mut b, &socket_b.0, &id, &turns, "b").await;
    // It runs there.
    b.request(method::SESSION_PROMPT, prompt(&id, "p-there", "there")).await.unwrap();
    turns.push("there".to_owned());

    cut_ten_times_then_move(&hub_b, &mut b, &mut a, &socket_a.0, &id, &turns, "a").await;
    let home = a.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    assert!(home["movedTo"].is_null(), "home is the live copy: {home}");
    a.request(method::SESSION_PROMPT, prompt(&id, "p-home", "home")).await.unwrap();
    turns.push("home".to_owned());
    assert_eq!(texts(&mut a, &id, "user_message").await, turns);
    for dir in dirs {
        let _ = std::fs::remove_dir_all(dir);
    }
}

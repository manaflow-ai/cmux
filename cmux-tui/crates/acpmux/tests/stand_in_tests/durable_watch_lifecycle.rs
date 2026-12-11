//! Ordinary wake messages across local turns, peer outages and daemon crashes.
#![cfg(unix)]
// durable_watch_lifecycle/daemon.rs reaches it as `super::daemon_env`.
use crate::daemon_env;
#[path = "../durable_watch_lifecycle/daemon.rs"]
mod daemon;
use daemon::{Daemon, Wakes, next_wake, observe, quiet};
use serde_json::{Value, json};
#[path = "../durable_watch_lifecycle/peer.rs"]
mod peer;
#[path = "../durable_watch_lifecycle/purge.rs"]
mod purge;
use peer::Peer;
use std::{sync::atomic::Ordering, time::Duration};

fn deliveries_empty(v: &Value) -> bool {
    v["deliveries"].as_array().unwrap().is_empty()
}
fn watch_gone(v: &Value, id: &Value) -> bool {
    v["watches"].as_array().unwrap().iter().all(|w| &w["id"] != id)
}

#[tokio::test]
async fn local_and_peer_turns_wake_once_and_one_shot_is_removed_after_delivery() {
    let mut a = Daemon::new().await;
    let mut b = Daemon::new().await;
    let sink = a.chat("coordinator").await;
    let local = a.chat("local-job").await;
    let remote = b.chat("peer-job").await;
    a.peer(&b).await;
    let mut notes = observe(&a, &sink).await;
    let watch = a
        .watch(&sink, vec![local.clone(), format!("b/{remote}")], "ready", true, Some("finished"))
        .await;
    a.prompt(&local, "local finished").await;
    let first = next_wake(&mut notes).await;
    assert!(
        first.contains(&local) && first.contains("is ready") && first.contains("local finished"),
        "{first}"
    );
    a.settled(|v| watch_gone(v, &watch["id"])).await;
    a.watch(
        &sink,
        vec![local.clone(), format!("b/{remote}")],
        "ready",
        true,
        Some("peer finished"),
    )
    .await;
    b.prompt(&remote, "peer finished").await;
    let second = next_wake(&mut notes).await;
    assert!(
        second.contains(&format!("b/{remote}")) && second.contains("peer finished"),
        "{second}"
    );
    assert!(
        second.contains(&format!("acpmux history b/{remote}")) && second.contains("acpmux pending")
    );
    quiet(&mut notes).await;
    assert_eq!(a.wakes(&sink).await.len(), 2);
    let once = a.watch(&sink, vec![local.clone()], "ready", true, Some("next finish")).await;
    a.prompt(&local, "next finish").await;
    assert!(next_wake(&mut notes).await.contains(&local));
    a.settled(|v| watch_gone(v, &once["id"]) && deliveries_empty(v)).await;
    a.prompt(&local, "next finish again").await;
    quiet(&mut notes).await;
    assert_eq!(a.wakes(&sink).await.len(), 3);
    a.stop().await;
    b.stop().await;
}

#[tokio::test]
async fn peer_offline_notice_is_once_and_watch_resolves_after_reconnect() {
    let mut a = Daemon::new().await;
    let mut b = Daemon::new().await;
    let sink = a.chat("coordinator").await;
    let source = b.chat("source").await;
    let other = b.chat("other-source").await;
    a.peer(&b).await;
    let mut notes = observe(&a, &sink).await;
    let watch = a
        .watch(
            &sink,
            vec![format!("b/{source}"), format!("b/{other}")],
            "ready",
            true,
            Some("returned"),
        )
        .await;
    b.disconnect().await;
    assert!(next_wake(&mut notes).await.contains("Peer b is offline"));
    quiet(&mut notes).await;
    let listed = a.list().await;
    assert_eq!(listed["watches"][0]["active"], true);
    a.restart().await;
    let mut notes = observe(&a, &sink).await;
    quiet(&mut notes).await;
    b.start_again().await;
    a.peer(&b).await;
    b.prompt(&source, "returned").await;
    let wake = next_wake(&mut notes).await;
    assert!(wake.contains(&source) && wake.contains("is ready"), "{wake}");
    a.settled(|v| watch_gone(v, &watch["id"])).await;
    assert_eq!(a.wakes(&sink).await.len(), 2);
    a.stop().await;
    b.stop().await;
}

#[tokio::test]
async fn pending_permission_wakes_survive_restart_and_reissue_without_duplicates() {
    let mut a = Daemon::new().await;
    let mut b = Daemon::new().await;
    let sink = b.chat("coordinator").await;
    let source = a.chat("source").await;
    a.peer(&b).await;
    let watch = a.watch(&format!("b/{sink}"), vec![source.clone()], "permission", true, None).await;
    // The sink is offline before either permission resolves the watch. Its wakes are owed.
    b.disconnect().await;
    a.send(&source, "permission-batch: watch-pair").await;
    let count = |v: &Value| {
        v["deliveries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|d| d["status"].as_str().unwrap_or_default())
            .filter(|s| *s != "delivered")
            .count()
    };
    // Two pending requests can be one batched delivery or two separate deliveries.
    a.settled(|v| count(v) > 0).await;
    a.state_when("_acpmux/info", json!({"sessionId": source}), |v| {
        v["pending"].as_array().is_some_and(|p| p.len() == 2)
    })
    .await;
    a.restart().await;
    let info = a
        .state_when("_acpmux/info", json!({"sessionId": source}), |v| {
            v["pending"].as_array().is_some_and(|p| p.len() == 2)
        })
        .await;
    assert_eq!(info["pending"].as_array().unwrap().len(), 2, "{info}");
    assert_eq!(a.list().await["watches"][0]["id"], watch["id"]);
    b.start_again().await;
    let mut notes = observe(&b, &sink).await;
    a.peer(&b).await;
    let text = next_wake(&mut notes).await;
    assert!(text.contains("is permission"), "{text}");
    a.settled(|v| deliveries_empty(v) && watch_gone(v, &watch["id"])).await;
    a.restart().await;
    a.peer(&b).await;
    quiet(&mut notes).await;
    assert_eq!(b.wakes(&sink).await.len(), 1);
    a.stop().await;
    b.stop().await;
}

#[tokio::test]
async fn failed_wake_stays_listed_and_retries_after_recipient_is_repaired() {
    let mut a = Daemon::new().await;
    let peer = Peer::new(Duration::ZERO, 1).await;
    peer.reject.store(true, Ordering::SeqCst);
    peer.connect(&a).await;
    let source = a.chat("source").await;
    let watch =
        a.watch("scripted/job-0", vec![source.clone()], "ready", true, Some("finished")).await;
    a.prompt(&source, "finished").await;
    let failed = a
        .settled(|v| v["deliveries"].as_array().unwrap().iter().any(|d| d["status"] == "failed"))
        .await;
    assert!(!watch_gone(&failed, &watch["id"]));
    assert!(failed["deliveries"][0]["error"].is_string(), "{failed}");
    peer.reject.store(false, Ordering::SeqCst);
    peer.connect(&a).await;
    a.settled(|v| watch_gone(v, &watch["id"]) && deliveries_empty(v)).await;
    assert_eq!(peer.accepted.load(Ordering::SeqCst), 1);
    a.stop().await;
}

#[tokio::test]
async fn remote_replay_checkpoints_pages_even_when_total_exceeds_request_deadline() {
    // The watched turn ends after the watch is armed (its turn_result is seq 601): a match watch
    // armed on a turn that had already ended is no news and stays quiet (#60876).
    for (summary, timeout) in [(600, false), (0, false), (600, true)] {
        let mut a = Daemon::new().await;
        let peer = Peer::scripted(Duration::from_millis(100), 1, summary, timeout).await;
        peer.connect(&a).await;
        let sink = a.chat("coordinator").await;
        let mut notes = observe(&a, &sink).await;
        let watch =
            a.watch(&sink, vec!["scripted/job-0".into()], "ready", true, Some("complete")).await;
        assert!(next_wake(&mut notes).await.contains("is ready"));
        a.settled(|v| watch_gone(v, &watch["id"])).await;
        let expected = if timeout { vec![0, 256, 256, 512] } else { vec![0, 256, 512] };
        assert_eq!(*peer.pages.lock().unwrap(), expected, "summary={summary}, timeout={timeout}");
        assert_eq!(a.wakes(&sink).await.len(), 1);
        a.stop().await;
    }
}

#[tokio::test]
async fn stalled_remote_reads_do_not_delay_local_wakes() {
    let mut a = Daemon::new().await;
    // Each remote page takes 60 s and the local wake gets 20 s: it still proves the local wake never waits for a
    // remote read, and a loaded host (the whole suite in parallel) no longer misses a 2 s wall-clock bound.
    let peer = Peer::new(Duration::from_secs(60), 100).await;
    peer.connect(&a).await;
    let sink = a.chat("coordinator").await;
    let local = a.chat("local-job").await;
    let mut notes = observe(&a, &sink).await;
    let mut sources: Vec<_> = (0..100).map(|i| format!("scripted/job-{i}")).collect();
    sources.push(local.clone());
    a.watch(&sink, sources, "ready", true, Some("finished")).await;
    peer.read_started().await;
    a.prompt(&local, "finished").await;
    let wake = tokio::time::timeout(Duration::from_secs(20), next_wake(&mut notes))
        .await
        .expect("local wake blocked by remote reads");
    assert!(wake.contains(&local));
    a.stop().await;
}

#[tokio::test]
async fn remote_replay_resumes_from_saved_page_after_daemon_restart() {
    let mut a = Daemon::new().await;
    // The turn is still running when the watch is armed, so its end (seq 601) is news (#60876).
    let peer = Peer::scripted(Duration::from_millis(100), 1, 600, false).await;
    peer.connect(&a).await;
    let sink = a.chat("coordinator").await;
    a.watch(&sink, vec!["scripted/job-0".into()], "ready", true, Some("complete")).await;
    loop {
        peer.read_started().await;
        if peer.pages.lock().unwrap().contains(&256) {
            break;
        }
    }
    a.restart().await;
    let mut notes = observe(&a, &sink).await;
    assert!(next_wake(&mut notes).await.contains("is ready"));
    assert_eq!(peer.pages.lock().unwrap().iter().filter(|p| **p == 0).count(), 1);
    assert_eq!(a.wakes(&sink).await.len(), 1);
    a.stop().await;
}

#[tokio::test]
async fn corrupt_watch_file_is_quarantined_and_older_cursors_still_resolve() {
    let mut a = Daemon::new().await;
    a.disconnect().await;
    let path = a.dir.path().join("watches.json");
    std::fs::write(&path, b"{bad").unwrap();
    a.start_again().await;
    assert_eq!(a.list().await["watches"], json!([]));
    let bad = std::fs::read_dir(a.dir.path())
        .unwrap()
        .flatten()
        .find(|e| e.file_name().to_string_lossy().starts_with("watches.json.bad-"))
        .unwrap();
    assert_eq!(std::fs::read(bad.path()).unwrap(), b"{bad");
    let sink = a.chat("sink").await;
    let source = a.chat("source").await;
    let watch = a.watch(&sink, vec![source.clone()], "ready", true, Some("migrated")).await;
    a.disconnect().await;
    let mut saved: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let cursor = &mut saved["watches"][watch["id"].as_str().unwrap()]["cursors"][&source];
    cursor.as_object_mut().unwrap().retain(|k, _| {
        ["seq", "initial", "reply", "tail", "matched", "last_resolve"].contains(&k.as_str())
    });
    std::fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();
    a.start_again().await;
    assert_eq!(a.list().await["watches"][0]["id"], watch["id"]);
    let mut notes = observe(&a, &sink).await;
    a.prompt(&source, "migrated").await;
    assert!(next_wake(&mut notes).await.contains("is ready"));
    a.stop().await;
}

/// A match watch armed on a helper whose last finished turn already said the text is not spent
/// by that old turn: it waits for a turn that ends after it was added (2026-11-27: a coordinator's
/// one-shot `match` watch fired at once on the helper's earlier reply, four times in a day, and
/// the real final reply woke no one). A watch without a match still answers at once.
#[tokio::test]
async fn a_match_watch_ignores_the_turn_that_ended_before_it_was_armed() {
    let mut a = Daemon::new().await;
    let sink = a.chat("coordinator").await;
    let plain_sink = a.chat("plain-coordinator").await;
    let helper = a.chat("helper").await;
    a.prompt(&helper, "Final. an earlier report").await;
    let mut wakes = Wakes::observe(&a, &[&sink, &plain_sink]).await;
    a.watch(&sink, vec![helper.clone()], "ready", true, Some("Final.")).await;
    a.watch(&plain_sink, vec![helper.clone()], "ready", true, None).await;
    assert!(wakes.next(&plain_sink).await.contains("is ready"), "a ready source wakes at once");
    wakes.quiet(&sink).await;
    a.prompt(&helper, "Final. the real report").await;
    let wake = wakes.next(&sink).await;
    assert!(wake.contains("the real report"), "{wake}");
    wakes.quiet(&sink).await;
    a.stop().await;
}

/// That old turn stays spent when the helper hibernates and resumes after the watch was armed:
/// its `stopped` (status idle) and `resumed` (status ready) records name the same turn again.
/// A one-shot `match` watch, `matchIn` turn or reply, armed on a ready helper whose last final
/// reply held the text, fired at the hibernation and again at the resume on that old turn
/// (2026-11-28, three times in a row), and the real final reply woke no one.
#[tokio::test]
async fn a_match_watch_is_not_spent_by_the_old_turn_when_the_helper_hibernates_and_resumes() {
    let mut a = Daemon::new().await;
    let turn_sink = a.chat("turn-coordinator").await;
    let reply_sink = a.chat("reply-coordinator").await;
    let helper = a.chat("helper").await;
    a.prompt(&helper, "I will send Final. after the merge").await;
    let mut wakes = Wakes::observe(&a, &[&turn_sink, &reply_sink]).await;
    a.watch(&turn_sink, vec![helper.clone()], "ready", true, Some("Final.")).await;
    a.watch_in(&reply_sink, &helper, "Final.", "reply").await;
    wakes.quiet(&turn_sink).await;
    wakes.quiet(&reply_sink).await;
    let paused = a.call("_acpmux/pause", json!({"sessionId": helper})).await;
    assert_eq!(paused["paused"], true, "{paused}");
    wakes.quiet(&turn_sink).await;
    wakes.quiet(&reply_sink).await;
    let woke = a.call("_acpmux/wake", json!({"sessionId": helper})).await;
    assert_eq!(woke["woke"], true, "{woke}");
    wakes.quiet(&turn_sink).await;
    wakes.quiet(&reply_sink).await;
    a.prompt(&helper, "Final. the real report").await;
    assert!(wakes.next(&turn_sink).await.contains("the real report"));
    assert!(wakes.next(&reply_sink).await.contains("the real report"));
    a.stop().await;
}

/// `matchIn` picks which text of a turn a match is looked for in. `turn` (the default) is any
/// reply text of the turn, as before; `reply` is only the final reply after the last tool call, so
/// interim text that promises the marker does not spend the watch; `replyStart` needs the final
/// reply to begin with it, so a final reply that only mentions it does not either.
#[tokio::test]
async fn match_in_reply_waits_for_the_final_reply_not_interim_text() {
    let mut a = Daemon::new().await;
    let turn_sink = a.chat("turn-coordinator").await;
    let reply_sink = a.chat("reply-coordinator").await;
    let start_sink = a.chat("start-coordinator").await;
    let helper = a.chat("helper").await;
    let mut wakes = Wakes::observe(&a, &[&turn_sink, &reply_sink, &start_sink]).await;
    a.watch(&turn_sink, vec![helper.clone()], "ready", true, Some("Final.")).await;
    a.watch_in(&reply_sink, &helper, "Final.", "reply").await;
    let listed = a.watch_in(&start_sink, &helper, "Final.", "replyStart").await;
    assert_eq!(listed["matchIn"], "replyStart", "{listed}");

    a.prompt(&helper, "interim-then-final: Final. comes after the merge | still waiting on CI")
        .await;
    assert!(wakes.next(&turn_sink).await.contains("still waiting on CI"), "turn keeps its meaning");
    wakes.quiet(&reply_sink).await;
    wakes.quiet(&start_sink).await;

    a.prompt(&helper, "interim-then-final: checking | I will send Final. after the merge").await;
    assert!(wakes.next(&reply_sink).await.contains("I will send Final."));
    wakes.quiet(&start_sink).await;

    a.prompt(&helper, "interim-then-final: checking | Final. merged").await;
    let wake = wakes.next(&start_sink).await;
    assert!(wake.contains("Final. merged"), "{wake}");
    a.stop().await;
}

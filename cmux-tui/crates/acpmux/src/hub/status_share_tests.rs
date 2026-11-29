use super::StatusShare;
use futures::poll;
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::sync::oneshot;

#[tokio::test]
async fn callers_waiting_together_share_one_build() {
    let share = StatusShare::default();
    let (send, receive) = oneshot::channel::<Value>();
    // The first caller's build is running.
    let mut first = Box::pin(share.run(|| async move { receive.await.unwrap() }));
    assert!(poll!(&mut first).is_pending());
    // Ten more arrive during it: none may take the running build (it began before they asked).
    let mut later = Vec::new();
    for i in 0..10 {
        let mut call =
            Box::pin(share.run(move || async move { json!({"build": "second", "i": i}) }));
        assert!(poll!(&mut call).is_pending());
        later.push(call);
    }
    send.send(json!({"build": "first"})).unwrap();
    assert_eq!(first.await, json!({"build": "first"}));
    let mut replies = Vec::new();
    for call in later {
        replies.push(call.await);
    }
    // All ten share the one build that began after they arrived.
    assert!(replies.iter().all(|r| r["build"] == "second" && r == &replies[0]));
    assert_eq!(share.builds(), 2);
}

#[tokio::test]
async fn a_request_after_a_build_ends_gets_a_new_build() {
    let share = StatusShare::default();
    let count = Arc::new(AtomicU64::new(0));
    for want in 1..=3u64 {
        let count = count.clone();
        let got =
            share.run(|| async move { json!(count.fetch_add(1, Ordering::SeqCst) + 1) }).await;
        assert_eq!(got, json!(want));
    }
    assert_eq!(share.builds(), 3);
}

#[tokio::test]
async fn a_cancelled_builder_leaves_the_next_caller_to_build() {
    let share = StatusShare::default();
    let mut first = Box::pin(share.run(|| std::future::pending::<Value>()));
    assert!(poll!(&mut first).is_pending());
    let mut second = Box::pin(share.run(|| async { json!("second") }));
    assert!(poll!(&mut second).is_pending());
    drop(first);
    assert_eq!(second.await, json!("second"));
}

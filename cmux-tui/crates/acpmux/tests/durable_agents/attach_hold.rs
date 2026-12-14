//! `ACPMUX_TEST_HOLD_ATTACH` (debug builds): the hold a media tour (`tour.py` `hold`) puts a
//! DEV app's chat in its loading state with. While the file exists an attach does not answer;
//! once it is gone the same attach answers with the chat's history.
use super::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_attach_waits_while_the_hold_file_exists_and_answers_once_it_is_gone() {
    let mut daemon = Daemon::new("attach-hold", "approve-all");
    let session = new_session(&daemon).await;
    daemon.sigterm();
    let hold = daemon.home.join("attach-hold");
    std::fs::write(&hold, b"").unwrap();
    daemon.env = vec![("ACPMUX_TEST_HOLD_ATTACH".into(), hold.display().to_string())];
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let id = rpc
        .send("_acpmux/attach", json!({"sessionId": session, "waitLogs": false, "limit": 50}))
        .await;
    let answered = |line: &str| {
        serde_json::from_str::<Value>(line).ok().is_some_and(|v| v.get("id") == Some(&json!(id)))
    };
    // Held: no answer to the attach for as long as the file exists (here 1.5 s).
    let early = tokio::time::timeout(Duration::from_millis(1500), async {
        while let Ok(Some(line)) = rpc.lines.next_line().await {
            if answered(&line) {
                return line;
            }
        }
        String::new()
    })
    .await;
    assert!(early.is_err(), "the attach answered while its hold file existed: {early:?}");
    assert!(daemon.home.join("attach-hold.reached").exists(), "the attach never reached its hold");
    // Released: the same attach answers, with the chat.
    std::fs::remove_file(&hold).unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            let line = rpc.lines.next_line().await.unwrap().expect("daemon closed the socket");
            if answered(&line) {
                return serde_json::from_str::<Value>(&line).unwrap();
            }
        }
    })
    .await
    .expect("the attach answered once its hold file was gone");
    assert!(reply.get("error").is_none(), "attach failed after the hold: {reply}");
}

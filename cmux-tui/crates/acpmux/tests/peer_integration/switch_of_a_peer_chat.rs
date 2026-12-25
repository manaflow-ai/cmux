//! A switch of a chat on another computer: onto another harness, or onto another account.

use super::*;

/// A switch of a peer's chat onto another harness (`session/fork` with `_meta.acpmux.harness`)
/// goes only to a peer that lists `sessionForkRetarget`: an older build forks on the chat's own
/// harness and ignores the pick, so the next message would reach the old provider (review of
/// cmux#41030, F3). It is refused here with `peer.retarget_unsupported`; a plain fork still goes.
#[tokio::test]
async fn a_switch_of_a_peer_chat_needs_a_peer_that_takes_one() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        answers: json!({"sessionId": "far-fork"}),
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("old", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("old/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut local = client(a.clone()).await;
    let reply = local
        .raw(
            method::SESSION_FORK,
            json!({"sessionId": "old/far", "cwd": std::env::temp_dir(), "mcpServers": [],
                   "_meta": {"acpmux": {"harness": "other", "model": "m-1"}}}),
        )
        .await;
    assert_eq!(reply["error"]["data"]["reason"], "peer.retarget_unsupported", "{reply}");
    let reply = local
        .raw(
            method::SESSION_FORK,
            json!({"sessionId": "old/far", "cwd": std::env::temp_dir(), "mcpServers": []}),
        )
        .await;
    assert!(reply.get("error").is_none(), "a plain fork still goes to the peer: {reply}");
    a.peer_by_name("old").unwrap().stop();
}

/// An account switch of a peer's chat (`routeId`, null for the default account) is refused here,
/// whatever the peer lists: accounts are switched only on the chat's own computer. The live
/// `acp.session.fork` dropped `routeId` on the way to the peer, which made an ordinary fork on the
/// old account and answered as if it had switched. A fork that asks for no account still goes.
#[tokio::test]
async fn an_account_switch_of_a_peer_chat_is_refused_and_never_an_ordinary_fork() {
    // A build from before account switches, and a current one.
    for features in [vec![], vec!["sessionForkRetarget"]] {
        let a = hub(config(PermissionPolicy::Ask)).await;
        let says = Lying {
            instance: json!("l-run"),
            sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
            features: features.clone(),
            answers: json!({"sessionId": "far-fork"}),
            ..Lying::default()
        };
        let asked = says.asked.clone();
        let forks = || asked.lock().unwrap().iter().filter(|m| *m == method::SESSION_FORK).count();
        let port = lying_peer(says).await;
        let url = format!("ws://127.0.0.1:{port}");
        a.add_peer("studio", &url, Some("tok".into()), None, true).await.unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while a.resolve_remote("studio/far").is_none() {
            assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let mut local = client(a.clone()).await;
        for route in [json!("acct-2"), Value::Null] {
            let live = json!({"sessionId": "studio/far", "live": true, "routeId": route});
            let raw = json!({"sessionId": "studio/far", "cwd": std::env::temp_dir(),
                             "mcpServers": [], "_meta": {"acpmux": {"routeId": route}}});
            for (m, params) in [(method::ACP_SESSION_FORK, live), (method::SESSION_FORK, raw)] {
                let reply = local.raw(m, params).await;
                let error = &reply["error"];
                assert_eq!(
                    error["data"]["reason"], "peer.account_switch_unsupported",
                    "{features:?} {m}: {reply}"
                );
                let says = error["message"].as_str().unwrap_or_default();
                assert!(says.contains("open the chat on studio"), "what to do instead: {says}");
            }
        }
        assert_eq!(forks(), 0, "{features:?}: a refused switch copies nothing on that computer");
        let plain = json!({"sessionId": "studio/far", "live": true});
        let reply = local.raw(method::ACP_SESSION_FORK, plain).await;
        assert!(reply.get("error").is_none(), "a fork on the same account still goes: {reply}");
        assert_eq!(forks(), 1, "{features:?}");
        a.peer_by_name("studio").unwrap().stop();
    }
}

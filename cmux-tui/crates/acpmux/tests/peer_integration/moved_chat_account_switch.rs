//! Account-switching continuity for a chat that moved to a peer/Cloud V3 (`MOVED_FORWARDED`):
//! calling `_acpmux/route/list` and `_acpmux/chat/route.set` against the pre-move session ID
//! forwards cleanly to the target peer for owner connections, refuses non-owners / Web guests /
//! autonomous agents, and fails closed against older peers lacking `peer-account-switch-v1`.

use super::super::*;
use acpmux::server::{ConnAuth, Origin, serve_connection_authed};

/// Stand-in peer daemon that advertises explicit `features` and `capabilities` in `initialize`,
/// recording `(method, params)` of every incoming JSON-RPC request.
async fn recording_peer(
    sessions: Vec<Value>,
    features: Vec<&'static str>,
    capabilities: Vec<&'static str>,
    answers: Value,
) -> (u16, Arc<std::sync::Mutex<Vec<(String, Value)>>>) {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;
    let asked = Arc::new(std::sync::Mutex::new(Vec::new()));
    let asked_srv = asked.clone();
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((tcp, _)) = l.accept().await {
            let Ok(mut ws) = acpmux::server::accept_ws(tcp).await else { continue };
            let (sessions, features, capabilities, answers, asked_srv) = (
                sessions.clone(),
                features.clone(),
                capabilities.clone(),
                answers.clone(),
                asked_srv.clone(),
            );
            tokio::spawn(async move {
                while let Some(Ok(frame)) = ws.next().await {
                    let Ws::Text(text) = frame else { continue };
                    let Ok(Message::Request { id, method: m, params }) = Message::parse(&text)
                    else {
                        continue;
                    };
                    asked_srv.lock().unwrap().push((m.clone(), params.unwrap_or(Value::Null)));
                    let result = match m.as_str() {
                        method::INITIALIZE => json!({"protocolVersion": 1, "_meta": {"acpmux": {
                            "version": "0", "build": "capable", "origin": "peer",
                            "features": features, "capabilities": capabilities,
                            "personInstance": "c-run"}}}),
                        method::MUX_WATCH => json!({"sessions": sessions}),
                        _ => answers.clone(),
                    };
                    let reply = Message::ok(id, result).to_line();
                    if ws.send(Ws::Text(reply.trim_end().to_owned().into())).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    (port, asked)
}

async fn authed_client(a: Arc<Hub>, origin: Origin, auth: ConnAuth, init_meta: Option<Value>) -> C {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(256);
    tokio::spawn(serve_connection_authed(a, in_rx, out_tx, origin, auth));
    let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
    let mut init = json!({"protocolVersion": 1});
    if let Some(meta) = init_meta {
        init["_meta"] = meta;
    }
    c.call(method::INITIALIZE, init).await.unwrap();
    c
}

async fn wait_peer_ready(a: &Hub, peer_name: &str, remote_key: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote(remote_key).is_none()
        || !a.peer_by_name(peer_name).is_some_and(|p| p.ready())
    {
        assert!(
            tokio::time::Instant::now() < deadline,
            "peer {peer_name} / {remote_key} never became ready"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Creates a local chat on `a` and commits its move tombstone to `to_host` / `to_session_id`,
/// returning the pre-move session ID.
async fn create_and_move_chat(a: Arc<Hub>, to_host: &str, to_session_id: &str) -> String {
    let mut owner = client(a).await;
    let made = owner
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let id = made["sessionId"].as_str().unwrap().to_owned();
    let begin = owner
        .call(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "interrupt": true, "to": {"host": to_host}}),
        )
        .await
        .unwrap();
    let committed = owner
        .call(
            "_acpmux/transfer_commit",
            json!({
                "sessionId": id,
                "transferId": begin["transferId"],
                "to": {"host": to_host, "sessionId": to_session_id},
                "epoch": begin["epoch"],
            }),
        )
        .await
        .unwrap();
    assert_eq!(committed["committed"], true, "{committed}");
    id
}

/// After a chat moves from Mac to a capable peer/Cloud V3, owner connections (`LocalSocket`,
/// `LocalApp`, and owner `PeerToken` for multi-hop continuity) can call `_acpmux/route/list` and
/// `_acpmux/chat/route.set` against the pre-move session ID and have them cleanly forwarded to the
/// target peer with rewritten `sessionId` and incremented `movedHops`.
#[tokio::test]
async fn owner_moved_chat_account_switch_forwards_to_capable_peer() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = recording_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["sessionForkRetarget", "trustGate"],
        vec![acpmux::capabilities::PEER_ACCOUNT_SWITCH],
        json!({"routes": [{"id": "acct-2"}], "routeId": "acct-2", "applied": "now"}),
    )
    .await;
    a.add_peer("cloud-v3", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "cloud-v3", "cloud-v3/far").await;

    let moved_id = create_and_move_chat(a.clone(), "cloud-v3", "far-1").await;

    let owners = [
        ("local-socket", Origin::Local, ConnAuth::LocalSocket),
        ("local-app", Origin::LocalApp, ConnAuth::LocalApp),
        ("owner-peer", Origin::Peer, ConnAuth::PeerToken),
    ];

    for (label, origin, auth) in owners {
        let mut owner = authed_client(a.clone(), origin, auth, None).await;

        let listed = owner.raw(method::MUX_ROUTE_LIST, json!({"sessionId": moved_id})).await;
        assert!(listed.get("error").is_none(), "{label} route/list failed: {listed}");
        assert_eq!(listed["result"]["peer"], "cloud-v3", "{label}: {listed}");

        for route in [json!("acct-2"), Value::Null] {
            let switched = owner
                .raw(
                    method::MUX_CHAT_ROUTE_SET,
                    json!({"sessionId": moved_id, "routeId": route, "when": "after-turn"}),
                )
                .await;
            assert!(switched.get("error").is_none(), "{label} chat/route.set failed: {switched}");
            assert_eq!(switched["result"]["peer"], "cloud-v3", "{label}: {switched}");
        }
    }

    let seen = asked.lock().unwrap().clone();
    let lists: Vec<&Value> =
        seen.iter().filter(|(m, _)| m == method::MUX_ROUTE_LIST).map(|(_, p)| p).collect();
    let sets: Vec<&Value> =
        seen.iter().filter(|(m, _)| m == method::MUX_CHAT_ROUTE_SET).map(|(_, p)| p).collect();
    assert_eq!(lists.len(), 3, "each owner route/list must reach peer: {lists:?}");
    assert_eq!(sets.len(), 6, "each owner chat/route.set must reach peer: {sets:?}");
    for params in lists.iter().chain(sets.iter()) {
        assert_eq!(params["sessionId"], "far-1", "forwarded sessionId must be target id: {params}");
        assert_eq!(
            params["_meta"]["acpmux"][acpmux::hub::MOVED_HOPS_FIELD],
            1,
            "forwarded call must carry movedHops=1: {params}"
        );
    }

    a.peer_by_name("cloud-v3").unwrap().stop();
}

/// End-to-end across two real Hub daemons (Mac -> Cloud V3 peer over owner peer token):
/// calling `_acpmux/route/list` and `_acpmux/chat/route.set` against the pre-move session ID
/// succeeds against the real target daemon's `routes::handle`, and fails closed with
/// `transfer.moved` once the peer is offline (never leaking Mac's local routes or mutating the
/// tombstone).
#[tokio::test]
async fn owner_moved_chat_account_switch_succeeds_against_real_peer_hub() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "moved-chat-acct-switch").await;
    let mut cb = client(b.clone()).await;
    let far_id = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                   "_meta": {"acpmux": {"name": "cloud-chat"}}}),
        )
        .await
        .unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer(
        "cloud-v3",
        &format!("ws://127.0.0.1:{port}"),
        Some("tok".into()),
        Some(peer_token),
        true,
    )
    .await
    .unwrap();
    wait_peer_ready(&a, "cloud-v3", "cloud-v3/cloud-chat").await;

    let moved_id = create_and_move_chat(a.clone(), "cloud-v3", &far_id).await;

    for (label, origin, auth) in [
        ("local-socket", Origin::Local, ConnAuth::LocalSocket),
        ("local-app", Origin::LocalApp, ConnAuth::LocalApp),
    ] {
        let mut owner = authed_client(a.clone(), origin, auth, None).await;

        let listed = owner.raw(method::MUX_ROUTE_LIST, json!({"sessionId": moved_id})).await;
        assert!(listed.get("error").is_none(), "{label} route/list failed: {listed}");
        assert_eq!(listed["result"]["peer"], "cloud-v3", "{label}: {listed}");
        assert!(listed["result"]["routes"].is_array(), "{label}: {listed}");

        let switched = owner
            .raw(
                method::MUX_CHAT_ROUTE_SET,
                json!({"sessionId": moved_id, "routeId": Value::Null, "when": "after-turn"}),
            )
            .await;
        assert!(switched.get("error").is_none(), "{label} chat/route.set failed: {switched}");
        assert_eq!(switched["result"]["peer"], "cloud-v3", "{label}: {switched}");
    }

    // Simulating an older peer without `peer-account-switch-v1` on the real link fails closed.
    let peer = a.peer_by_name("cloud-v3").unwrap();
    peer.forget_peer_account_switch_for_tests();
    let mut owner = authed_client(a.clone(), Origin::Local, ConnAuth::LocalSocket, None).await;
    for (m, params) in [
        (method::MUX_ROUTE_LIST, json!({"sessionId": moved_id})),
        (
            method::MUX_CHAT_ROUTE_SET,
            json!({"sessionId": moved_id, "routeId": Value::Null, "when": "after-turn"}),
        ),
    ] {
        let reply = owner.raw(m, params).await;
        assert_eq!(
            reply["error"]["data"]["reason"], "peer.account_switch_unsupported",
            "{m} on real peer without capability must fail closed: {reply}"
        );
    }

    // Once the peer disconnects, calls against the pre-move ID fail with `transfer.moved` instead
    // of falling back to Mac's local routes or mutating the tombstone.
    peer.stop();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while peer.ready() {
        assert!(tokio::time::Instant::now() < deadline, "peer never stopped");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    for (m, params) in [
        (method::MUX_ROUTE_LIST, json!({"sessionId": moved_id})),
        (
            method::MUX_CHAT_ROUTE_SET,
            json!({"sessionId": moved_id, "routeId": Value::Null, "when": "after-turn"}),
        ),
    ] {
        let reply = owner.raw(m, params).await;
        assert!(
            reply["error"]["message"].as_str().unwrap_or("").starts_with("transfer.moved"),
            "{m} against offline moved peer must return transfer.moved: {reply}"
        );
    }
}

/// Non-owner connections (Web guests, paired devices, non-owner teammates/peers, `via: web`,
/// `via: device`, and autonomous agent sessions) are strictly refused when calling
/// `_acpmux/route/list` or `_acpmux/chat/route.set` against a moved chat's pre-move session ID,
/// and zero route calls leak to the target peer.
#[tokio::test]
async fn non_owner_and_web_guests_are_refused_moved_chat_account_switch() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = recording_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["sessionForkRetarget", "trustGate"],
        vec![acpmux::capabilities::PEER_ACCOUNT_SWITCH],
        json!({"routes": [], "applied": "now"}),
    )
    .await;
    a.add_peer("cloud-v3", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "cloud-v3", "cloud-v3/far").await;

    let moved_id = create_and_move_chat(a.clone(), "cloud-v3", "far-1").await;

    // Create a second local session to act as a proven autonomous-agent caller.
    let mut local_owner = client(a.clone()).await;
    let agent_sess = local_owner
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let agent_sid = agent_sess["sessionId"].as_str().unwrap().to_owned();
    let agent_token = acpmux::hub::person::caller_token(&agent_sid);

    let mut callers: Vec<(&str, C, Option<&str>)> = vec![
        (
            "web-guest",
            authed_client(a.clone(), Origin::Web, ConnAuth::ListenerToken, None).await,
            None,
        ),
        (
            "web-device",
            authed_client(a.clone(), Origin::Web, ConnAuth::WebDevice, None).await,
            None,
        ),
        ("paired-device", authed_client(a.clone(), Origin::Web, ConnAuth::Device, None).await, None),
        (
            "read-only-device",
            authed_client(a.clone(), Origin::Web, ConnAuth::ReadOnlyDevice, None).await,
            None,
        ),
        ("peer-device", authed_client(a.clone(), Origin::Peer, ConnAuth::Device, None).await, None),
        (
            "mesh-control",
            authed_client(a.clone(), Origin::Peer, ConnAuth::MeshControl, None).await,
            None,
        ),
        (
            "peer-via-web",
            authed_client(a.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("web"),
        ),
        (
            "peer-via-device",
            authed_client(a.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("device"),
        ),
        (
            "autonomous-agent",
            authed_client(
                a.clone(),
                Origin::Local,
                ConnAuth::LocalSocket,
                Some(json!({"acpmux": {"callerSession": {"sessionId": agent_sid, "token": agent_token}}})),
            )
            .await,
            None,
        ),
    ];

    for (label, caller, via) in &mut callers {
        let via = *via;
        let with_via = |mut params: Value| {
            if let Some(v) = via {
                let obj = params.as_object_mut().unwrap();
                let meta = obj.entry("_meta").or_insert_with(|| json!({})).as_object_mut().unwrap();
                let mux =
                    meta.entry("acpmux").or_insert_with(|| json!({})).as_object_mut().unwrap();
                mux.insert("via".into(), json!(v));
            }
            params
        };
        for (m, params) in [
            (method::MUX_ROUTE_LIST, with_via(json!({"sessionId": moved_id}))),
            (
                method::MUX_CHAT_ROUTE_SET,
                with_via(json!({"sessionId": moved_id, "routeId": "acct-2", "when": "after-turn"})),
            ),
        ] {
            let reply = caller.raw(m, params).await;
            let expected =
                if *label == "read-only-device" { "read_only" } else { "route.origin_refused" };
            assert_eq!(
                reply["error"]["data"]["reason"], expected,
                "{label} must be refused {m} with {expected}: {reply}"
            );
        }
    }

    let leaked: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|(m, _)| matches!(m.as_str(), method::MUX_ROUTE_LIST | method::MUX_CHAT_ROUTE_SET))
        .map(|(m, _)| m.clone())
        .collect();
    assert!(leaked.is_empty(), "non-owner/agent route calls must never reach peer: {leaked:?}");

    a.peer_by_name("cloud-v3").unwrap().stop();
}

/// An older peer without `peer-account-switch-v1` fails closed (`peer.account_switch_unsupported`)
/// for moved-chat `_acpmux/route/list` and `_acpmux/chat/route.set`, and receives zero route calls.
#[tokio::test]
async fn older_peer_without_capability_fails_closed_for_moved_chat_account_switch() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = recording_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["sessionForkRetarget", "trustGate"],
        vec![],
        json!({"routes": [], "applied": "now"}),
    )
    .await;
    a.add_peer("old-cloud", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "old-cloud", "old-cloud/far").await;

    let moved_id = create_and_move_chat(a.clone(), "old-cloud", "far-1").await;

    for (label, origin, auth) in [
        ("local-socket", Origin::Local, ConnAuth::LocalSocket),
        ("local-app", Origin::LocalApp, ConnAuth::LocalApp),
    ] {
        let mut owner = authed_client(a.clone(), origin, auth, None).await;
        for (m, params) in [
            (method::MUX_ROUTE_LIST, json!({"sessionId": moved_id})),
            (
                method::MUX_CHAT_ROUTE_SET,
                json!({"sessionId": moved_id, "routeId": "acct-2", "when": "after-turn"}),
            ),
        ] {
            let reply = owner.raw(m, params).await;
            assert_eq!(
                reply["error"]["data"]["reason"], "peer.account_switch_unsupported",
                "{label} {m} against older peer must fail closed: {reply}"
            );
        }
    }

    let leaked: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|(m, _)| matches!(m.as_str(), method::MUX_ROUTE_LIST | method::MUX_CHAT_ROUTE_SET))
        .map(|(m, _)| m.clone())
        .collect();
    assert!(leaked.is_empty(), "older peer must not receive moved-chat route calls: {leaked:?}");

    a.peer_by_name("old-cloud").unwrap().stop();
}

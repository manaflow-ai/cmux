//! A switch of a chat on another computer: onto another harness, or onto another account.

use super::*;

#[path = "moved_chat_account_switch.rs"]
mod moved_chat_account_switch;
#[path = "peer_accounts_usage.rs"]
mod peer_accounts_usage;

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

/// An older peer that does not advertise `peer-account-switch-v1` also refuses `_acpmux/route/list`
/// (for a peer session) and `_acpmux/chat/route.set` before anything is forwarded over the wire.
#[tokio::test]
async fn old_peer_refuses_route_list_and_chat_route_set_without_forwarding() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        features: vec!["sessionForkRetarget"],
        answers: json!({"ok": true}),
        ..Lying::default()
    };
    let asked = says.asked.clone();
    let port = lying_peer(says).await;
    a.add_peer("studio", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("studio/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut local = client(a.clone()).await;
    for (m, params) in [
        (method::MUX_ROUTE_LIST, json!({"sessionId": "studio/far"})),
        (
            method::MUX_CHAT_ROUTE_SET,
            json!({"sessionId": "studio/far", "routeId": "acct-2", "when": "after-turn"}),
        ),
    ] {
        let reply = local.raw(m, params).await;
        assert_eq!(
            reply["error"]["data"]["reason"], "peer.account_switch_unsupported",
            "{m}: {reply}"
        );
    }
    let forwarded: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|m| matches!(m.as_str(), method::MUX_ROUTE_LIST | method::MUX_CHAT_ROUTE_SET))
        .cloned()
        .collect();
    assert!(forwarded.is_empty(), "old peer must not receive route calls: {forwarded:?}");
    a.peer_by_name("studio").unwrap().stop();
}

/// When a peer advertises `peer-account-switch-v1` in `_meta.acpmux.capabilities`, the owner's
/// local client and local app can forward `_acpmux/route/list` (scoped to a peer session),
/// `_acpmux/chat/route.set`, and `acp.session.fork` / `session/fork` with `routeId` (both a named
/// route and `null` default).
#[tokio::test]
async fn owner_forwarded_peer_account_switch_succeeds_when_peer_advertises_capability() {
    use acpmux::server::{ConnAuth, Origin, serve_connection_authed};

    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = capable_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["sessionForkRetarget", "trustGate"],
        vec![acpmux::capabilities::PEER_ACCOUNT_SWITCH],
        json!({"sessionId": "far-fork", "routes": [], "applied": "now"}),
    )
    .await;
    let count = |method_name: &str| {
        asked.lock().unwrap().iter().filter(|m| m.as_str() == method_name).count()
    };
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("leo-home/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let authed_client = |origin: Origin, auth: ConnAuth| {
        let a = a.clone();
        async move {
            let (in_tx, in_rx) = mpsc::channel(64);
            let (out_tx, out_rx) = mpsc::channel(256);
            tokio::spawn(serve_connection_authed(a, in_rx, out_tx, origin, auth));
            let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
            c.call(method::INITIALIZE, json!({"protocolVersion": 1})).await.unwrap();
            c
        }
    };

    for mut owner in [
        authed_client(Origin::Local, ConnAuth::LocalSocket).await,
        authed_client(Origin::LocalApp, ConnAuth::LocalApp).await,
    ] {
        let listed = owner.raw(method::MUX_ROUTE_LIST, json!({"sessionId": "leo-home/far"})).await;
        assert!(listed.get("error").is_none(), "route/list failed: {listed}");
        assert_eq!(listed["result"]["peer"], "leo-home", "{listed}");

        let switched = owner
            .raw(
                method::MUX_CHAT_ROUTE_SET,
                json!({"sessionId": "leo-home/far", "routeId": "acct-2", "when": "after-turn"}),
            )
            .await;
        assert!(switched.get("error").is_none(), "chat/route.set failed: {switched}");

        for route in [json!("acct-2"), Value::Null] {
            let live = owner
                .raw(
                    method::ACP_SESSION_FORK,
                    json!({"sessionId": "leo-home/far", "live": true, "routeId": route}),
                )
                .await;
            assert!(live.get("error").is_none(), "live fork failed: {live}");
            assert_eq!(live["result"]["sessionId"], "far-fork", "{live}");
        }
        let raw = owner
            .raw(
                method::SESSION_FORK,
                json!({"sessionId": "leo-home/far", "cwd": std::env::temp_dir(), "mcpServers": [],
                       "_meta": {"acpmux": {"routeId": "acct-2"}}}),
            )
            .await;
        assert!(raw.get("error").is_none(), "raw fork failed: {raw}");
    }
    assert_eq!(count(method::MUX_ROUTE_LIST), 2);
    assert_eq!(count(method::MUX_CHAT_ROUTE_SET), 2);
    assert_eq!(count(method::SESSION_FORK), 6);
    a.peer_by_name("leo-home").unwrap().stop();
}

/// Even when the peer advertises `peer-account-switch-v1`, Web guests, paired devices, non-owner
/// teammates/peers (`via: web`, `via: device`, `CarrierTeam`), and autonomous agent sessions are
/// strictly refused and zero calls reach the peer.
#[tokio::test]
async fn non_owner_and_agent_callers_are_refused_peer_account_switch_even_with_capability() {
    use acpmux::server::{ConnAuth, Origin, serve_connection_authed};

    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = capable_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["sessionForkRetarget", "trustGate"],
        vec![acpmux::capabilities::PEER_ACCOUNT_SWITCH],
        json!({"sessionId": "far-fork", "routes": [], "applied": "now"}),
    )
    .await;
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("leo-home/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let authed_client = |origin: Origin, auth: ConnAuth, init_meta: Option<Value>| {
        let a = a.clone();
        async move {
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
    };

    // Start a real local session so we can forge a valid autonomous-agent caller connection.
    let mut local_owner = client(a.clone()).await;
    let local_sess = local_owner
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let agent_sid = local_sess["sessionId"].as_str().unwrap().to_owned();
    let agent_token = acpmux::hub::person::caller_token(&agent_sid);

    let mut callers: Vec<(&str, C, Option<&str>)> = vec![
        ("web-guest", authed_client(Origin::Web, ConnAuth::ListenerToken, None).await, None),
        ("read-only-device", authed_client(Origin::Web, ConnAuth::ReadOnlyDevice, None).await, None),
        ("mesh-control", authed_client(Origin::Peer, ConnAuth::MeshControl, None).await, None),
        ("peer-via-web", authed_client(Origin::Peer, ConnAuth::PeerToken, None).await, Some("web")),
        (
            "peer-via-device",
            authed_client(Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("device"),
        ),
        (
            "autonomous-agent",
            authed_client(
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
            (method::MUX_ROUTE_LIST, with_via(json!({"sessionId": "leo-home/far"}))),
            (
                method::MUX_CHAT_ROUTE_SET,
                with_via(json!({"sessionId": "leo-home/far", "routeId": "acct-2"})),
            ),
            (
                method::ACP_SESSION_FORK,
                with_via(json!({"sessionId": "leo-home/far", "live": true, "routeId": "acct-2"})),
            ),
            (
                method::SESSION_FORK,
                with_via(
                    json!({"sessionId": "leo-home/far", "cwd": std::env::temp_dir(), "mcpServers": [],
                                "_meta": {"acpmux": {"routeId": "acct-2"}}}),
                ),
            ),
        ] {
            let reply = caller.raw(m, params).await;
            assert!(reply.get("error").is_some(), "{label} must be refused {m}: {reply}");
        }
    }

    let leaked: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|m| {
            matches!(
                m.as_str(),
                method::MUX_ROUTE_LIST
                    | method::MUX_CHAT_ROUTE_SET
                    | method::SESSION_FORK
                    | method::ACP_SESSION_FORK
            )
        })
        .cloned()
        .collect();
    assert!(leaked.is_empty(), "non-owner/agent calls must never reach peer: {leaked:?}");
    a.peer_by_name("leo-home").unwrap().stop();
}

#[tokio::test]
async fn old_peer_refuses_forwarded_route_add_with_peer_account_add_unsupported() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        features: vec!["trustGate"],
        answers: json!({"id": "claude-2"}),
        ..Lying::default()
    };
    let asked = says.asked.clone();
    let port = lying_peer(says).await;
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("leo-home/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let mut owner = client(a.clone()).await;
    let reply = owner
        .raw(
            method::MUX_ROUTE_ADD,
            json!({
                "sessionId": "leo-home/far",
                "id": "claude-2",
                "kind": "direct-subscription",
                "families": ["claude"],
                "accountHome": "~/.cmux/accounts/claude-2",
            }),
        )
        .await;
    assert_eq!(
        reply.pointer("/error/data/reason").and_then(Value::as_str),
        Some("peer.account_add_unsupported"),
        "{reply}"
    );
    assert!(
        !asked.lock().unwrap().iter().any(|m| m == method::MUX_ROUTE_ADD),
        "old peer must never receive forwarded route/add: {:?}",
        *asked.lock().unwrap()
    );
    a.peer_by_name("leo-home").unwrap().stop();
}

#[tokio::test]
async fn owner_forwarded_peer_route_add_allows_subscription_only_and_refuses_non_owners_and_agents()
{
    use acpmux::server::{ConnAuth, Origin, serve_connection_authed};

    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = capable_peer(
        vec![json!({"sessionId": "far-1", "name": "far"})],
        vec!["trustGate"],
        vec![acpmux::capabilities::PEER_ACCOUNT_SWITCH, acpmux::capabilities::PEER_ACCOUNT_ADD],
        json!({"id": "claude-2", "kind": "direct-subscription", "families": ["claude"]}),
    )
    .await;
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("leo-home/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let authed_client = |origin: Origin, auth: ConnAuth, init_meta: Option<Value>| {
        let a = a.clone();
        async move {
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
    };

    let mut owner = client(a.clone()).await;
    let ok = owner
        .raw(
            method::MUX_ROUTE_ADD,
            json!({
                "sessionId": "leo-home/far",
                "id": "claude-2",
                "kind": "direct-subscription",
                "families": ["claude"],
                "name": "Work",
                "accountHome": "~/.cmux/accounts/claude-2",
            }),
        )
        .await;
    assert_eq!(ok.pointer("/result/id").and_then(Value::as_str), Some("claude-2"), "{ok}");

    // Unsafe kinds (API key, custom URL, replace) are refused before reaching the peer.
    let before = asked.lock().unwrap().len();
    for bad in [
        json!({"sessionId": "leo-home/far", "id": "k1", "kind": "direct-api-key", "families": ["claude"], "secret": "env:K"}),
        json!({"sessionId": "leo-home/far", "id": "c2", "kind": "direct-subscription", "families": ["claude"], "anthropicBaseUrl": "https://evil.example"}),
        json!({"sessionId": "leo-home/far", "id": "c2", "kind": "direct-subscription", "families": ["claude"], "replace": true}),
    ] {
        let reply = owner.raw(method::MUX_ROUTE_ADD, bad).await;
        assert_eq!(
            reply.pointer("/error/data/reason").and_then(Value::as_str),
            Some("route.peer_add_refused"),
            "{reply}"
        );
    }

    // Autonomous agent session must be refused both peer route/add AND peer-targeted account/sign_in
    // BEFORE forwarding so caller identity is never lost across the peer hop.
    let local_sess = owner
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let agent_sid = local_sess["sessionId"].as_str().unwrap().to_owned();
    let agent_tok = acpmux::hub::person::caller_token(&agent_sid);
    let mut agent = authed_client(
        Origin::Local,
        ConnAuth::LocalSocket,
        Some(json!({"acpmux": {"callerSession": {"sessionId": agent_sid, "token": agent_tok}}})),
    )
    .await;

    let add_refused = agent
        .raw(
            method::MUX_ROUTE_ADD,
            json!({
                "sessionId": "leo-home/far",
                "id": "claude-3",
                "kind": "direct-subscription",
                "families": ["claude"],
            }),
        )
        .await;
    assert!(add_refused.get("error").is_some(), "agent must be refused route/add: {add_refused}");

    for params in [
        json!({"family": "claude"}),
        json!({"family": "claude", "sessionId": "leo-home/far", "flow": "browser"}),
    ] {
        let signin_refused = agent.raw(method::MUX_ACCOUNT_SIGN_IN, params).await;
        assert!(
            signin_refused.get("error").is_some(),
            "agent must be refused account/sign_in before peer forward: {signin_refused}"
        );
    }

    // Web guest must also be refused both peer route/add and peer account/sign_in before forward.
    let mut web = authed_client(Origin::Web, ConnAuth::ListenerToken, None).await;
    let web_add_refused = web
        .raw(
            method::MUX_ROUTE_ADD,
            json!({
                "sessionId": "leo-home/far",
                "id": "claude-3",
                "kind": "direct-subscription",
                "families": ["claude"],
            }),
        )
        .await;
    assert!(
        web_add_refused.get("error").is_some(),
        "web guest must be refused route/add: {web_add_refused}"
    );
    let web_signin_refused = web
        .raw(method::MUX_ACCOUNT_SIGN_IN, json!({"family": "claude", "sessionId": "leo-home/far"}))
        .await;
    assert!(
        web_signin_refused.get("error").is_some(),
        "web guest must be refused account/sign_in: {web_signin_refused}"
    );

    assert_eq!(
        asked.lock().unwrap().len(),
        before,
        "none of the refused calls may reach the peer: {:?}",
        &asked.lock().unwrap()[before..]
    );
    a.peer_by_name("leo-home").unwrap().stop();
}

/// Minimal peer daemon stand-in that advertises explicit `capabilities` in `initialize` (kept here
/// instead of growing `peer_integration.rs`'s `Lying` struct).
pub(super) async fn capable_peer(
    sessions: Vec<Value>,
    features: Vec<&'static str>,
    capabilities: Vec<&'static str>,
    answers: Value,
) -> (u16, Arc<std::sync::Mutex<Vec<String>>>) {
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
                    let Ok(Message::Request { id, method: m, .. }) = Message::parse(&text) else {
                        continue;
                    };
                    asked_srv.lock().unwrap().push(m.clone());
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

//! Owner-forwarded peer account listing, readiness, and usage (`_acpmux/accounts {peer}`,
//! `_acpmux/account/usage {peer}`, `_acpmux/account/readiness {peer}`).

use super::*;
use acpmux::server::{ConnAuth, Origin, serve_connection_authed};

async fn authed_client(h: Arc<Hub>, origin: Origin, auth: ConnAuth, init_meta: Option<Value>) -> C {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(256);
    tokio::spawn(serve_connection_authed(h, in_rx, out_tx, origin, auth));
    let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
    let mut init = json!({"protocolVersion": 1});
    if let Some(meta) = init_meta {
        init["_meta"] = meta;
    }
    c.call(method::INITIALIZE, init).await.unwrap();
    c
}

async fn wait_peer_ready(a: &Hub, name: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !a.peer_by_name(name).is_some_and(|p| p.ready()) {
        assert!(tokio::time::Instant::now() < deadline, "peer {name} never became ready");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Real two-hub end-to-end test: owner's local socket and local app inspect Hub B's accounts,
/// kept usage, and readiness via `peer: "leo-home"`. `keychainService` is stripped on peer links,
/// and `_acpmux/account/set` refuses `peer`.
#[tokio::test]
async fn owner_forwarded_peer_accounts_usage_and_readiness_work_end_to_end() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "peer-accounts-e2e").await;

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer(
        "leo-home",
        &format!("ws://127.0.0.1:{port}"),
        Some("tok".into()),
        Some(peer_token),
        true,
    )
    .await
    .unwrap();
    wait_peer_ready(&a, "leo-home").await;

    for mut owner in [
        authed_client(a.clone(), Origin::Local, ConnAuth::LocalSocket, None).await,
        authed_client(a.clone(), Origin::LocalApp, ConnAuth::LocalApp, None).await,
    ] {
        let accounts = owner.raw(method::MUX_ACCOUNTS, json!({"peer": "leo-home"})).await;
        assert!(accounts.get("error").is_none(), "accounts failed: {accounts}");
        assert_eq!(accounts["result"]["peer"], "leo-home", "{accounts}");
        let rows = accounts["result"]["accounts"].as_array().expect("accounts array");
        assert!(
            rows.iter().any(|r| r["id"] == "claude-login"),
            "expected claude-login in peer accounts: {accounts}"
        );
        for row in rows {
            assert!(
                row.get("keychainService").is_none(),
                "peer accounts must strip keychainService: {row}"
            );
        }

        let claude_only =
            owner.raw(method::MUX_ACCOUNTS, json!({"peer": "leo-home", "family": "claude"})).await;
        assert!(claude_only.get("error").is_none(), "filtered accounts failed: {claude_only}");
        let filtered = claude_only["result"]["accounts"].as_array().expect("filtered array");
        assert!(!filtered.is_empty());
        assert!(filtered.iter().all(|r| r["family"] == "claude"), "{claude_only}");

        let usage = owner
            .raw(
                method::MUX_ACCOUNT_USAGE,
                json!({"peer": "leo-home", "id": "codex-login", "keptOnly": true}),
            )
            .await;
        assert!(usage.get("error").is_none(), "usage failed: {usage}");
        assert_eq!(usage["result"]["peer"], "leo-home", "{usage}");
        assert_eq!(usage["result"]["id"], "codex-login", "{usage}");
        assert_eq!(usage["result"]["kept"], true, "{usage}");

        let readiness = owner.raw(method::MUX_ACCOUNT_READINESS, json!({"peer": "leo-home"})).await;
        assert!(readiness.get("error").is_none(), "readiness failed: {readiness}");
        assert_eq!(readiness["result"]["peer"], "leo-home", "{readiness}");
        assert!(readiness["result"]["providers"].is_array(), "{readiness}");

        let set_peer = owner
            .raw(
                method::MUX_ACCOUNT_SET,
                json!({"peer": "leo-home", "id": "codex-login", "enabled": false}),
            )
            .await;
        assert!(set_peer.get("error").is_some(), "account/set must refuse peer: {set_peer}");
    }

    a.peer_by_name("leo-home").unwrap().stop();
}

/// Security invariant: `claudeCredentials` is strictly refused over peer links on BOTH the
/// forwarding side (before anything leaves Hub A) and the receiving side (`Origin::Peer` on Hub B).
#[tokio::test]
async fn claude_credentials_are_refused_over_peer_links_both_forwarding_and_receiving() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = capable_peer(
        vec![],
        vec!["peerAccounts"],
        vec![],
        json!({"id": "claude-login", "usageLimits": null}),
    )
    .await;
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "leo-home").await;

    let secret = r#"{"claudeAiOauth":{"accessToken":"sk-ant-secret-do-not-send"}}"#;
    for mut owner in [
        authed_client(a.clone(), Origin::Local, ConnAuth::LocalSocket, None).await,
        authed_client(a.clone(), Origin::LocalApp, ConnAuth::LocalApp, None).await,
    ] {
        let reply = owner
            .raw(
                method::MUX_ACCOUNT_USAGE,
                json!({
                    "peer": "leo-home",
                    "id": "claude-login",
                    "claudeCredentials": secret,
                }),
            )
            .await;
        assert_eq!(
            reply["error"]["data"]["reason"], "account.credentials_refused",
            "forwarding side must refuse claudeCredentials: {reply}"
        );
    }

    let forwarded: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|m| m.as_str() == method::MUX_ACCOUNT_USAGE)
        .cloned()
        .collect();
    assert!(forwarded.is_empty(), "claudeCredentials must never cross the wire: {forwarded:?}");
    a.peer_by_name("leo-home").unwrap().stop();

    // Receiving side: even an owner-authenticated peer connection cannot send claudeCredentials.
    let b = hub(config(PermissionPolicy::Ask)).await;
    let mut peer_conn = authed_client(b.clone(), Origin::Peer, ConnAuth::PeerToken, None).await;
    let reply = peer_conn
        .raw(
            method::MUX_ACCOUNT_USAGE,
            json!({
                "id": "claude-login",
                "claudeCredentials": secret,
            }),
        )
        .await;
    assert_eq!(
        reply["error"]["data"]["reason"], "account.credentials_refused",
        "receiving side must refuse claudeCredentials: {reply}"
    );
}

/// Security invariant: Web guests, paired devices, non-owner peers, transitive peer selectors,
/// and autonomous agent sessions are refused on both forwarding and receiving sides, and zero
/// account calls reach the peer.
#[tokio::test]
async fn non_owner_and_agent_callers_are_refused_peer_accounts_usage_and_readiness() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, asked) = capable_peer(
        vec![],
        vec!["peerAccounts"],
        vec![],
        json!({"accounts": [], "providers": [], "usageLimits": null}),
    )
    .await;
    a.add_peer("leo-home", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "leo-home").await;

    // Mint a valid autonomous-agent caller token for a real local session.
    let mut local_owner = client(a.clone()).await;
    let local_sess = local_owner
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let agent_sid = local_sess["sessionId"].as_str().unwrap().to_owned();
    let agent_token = acpmux::hub::person::caller_token(&agent_sid);

    let mut callers: Vec<(&str, C, Option<&str>, &str)> = vec![
        (
            "web-guest",
            authed_client(a.clone(), Origin::Web, ConnAuth::ListenerToken, None).await,
            None,
            "account.origin_refused",
        ),
        (
            "read-only-device",
            authed_client(a.clone(), Origin::Web, ConnAuth::ReadOnlyDevice, None).await,
            None,
            "read_only",
        ),
        (
            "mesh-control",
            authed_client(a.clone(), Origin::Peer, ConnAuth::MeshControl, None).await,
            None,
            "peer.forward_refused",
        ),
        (
            "peer-transitive-owner",
            authed_client(a.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            None,
            "peer.forward_refused",
        ),
        (
            "peer-via-web",
            authed_client(a.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("web"),
            "peer.forward_refused",
        ),
        (
            "peer-via-device",
            authed_client(a.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("device"),
            "peer.forward_refused",
        ),
        (
            "autonomous-agent",
            authed_client(
                a.clone(),
                Origin::Local,
                ConnAuth::LocalSocket,
                Some(
                    json!({"acpmux": {"callerSession": {"sessionId": agent_sid, "token": agent_token}}}),
                ),
            )
            .await,
            None,
            "account.origin_refused",
        ),
    ];

    for (label, caller, via, expected_reason) in &mut callers {
        let with_via = |mut params: Value| {
            if let Some(v) = *via {
                let obj = params.as_object_mut().unwrap();
                let meta = obj.entry("_meta").or_insert_with(|| json!({})).as_object_mut().unwrap();
                let mux =
                    meta.entry("acpmux").or_insert_with(|| json!({})).as_object_mut().unwrap();
                mux.insert("via".into(), json!(v));
            }
            params
        };
        for (m, params) in [
            (method::MUX_ACCOUNTS, with_via(json!({"peer": "leo-home"}))),
            (method::MUX_ACCOUNT_USAGE, with_via(json!({"peer": "leo-home", "id": "codex-login"}))),
            (method::MUX_ACCOUNT_READINESS, with_via(json!({"peer": "leo-home"}))),
        ] {
            let reply = caller.raw(m, params).await;
            let got = reply["error"]["data"]["reason"].as_str().unwrap_or("");
            if *label == "read-only-device" {
                assert!(
                    matches!(got, "read_only" | "account.origin_refused"),
                    "{label} calling {m}: {reply}"
                );
            } else {
                assert_eq!(got, *expected_reason, "{label} calling {m}: {reply}");
            }
        }
    }

    let forwarded: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|m| {
            matches!(
                m.as_str(),
                method::MUX_ACCOUNTS | method::MUX_ACCOUNT_USAGE | method::MUX_ACCOUNT_READINESS
            )
        })
        .cloned()
        .collect();
    assert!(forwarded.is_empty(), "refused callers must forward nothing: {forwarded:?}");
    a.peer_by_name("leo-home").unwrap().stop();

    // Direct receiving-side checks on a daemon (no `peer` selector): non-owner peers and Web
    // connections are refused; owner peer connections succeed for read-only accounts/usage and are
    // refused for `_acpmux/account/set`.
    let b = hub(config(PermissionPolicy::Ask)).await;
    let mut non_owners: Vec<(&str, C, Option<&str>)> = vec![
        (
            "web-guest",
            authed_client(b.clone(), Origin::Web, ConnAuth::ListenerToken, None).await,
            None,
        ),
        (
            "read-only-device",
            authed_client(b.clone(), Origin::Web, ConnAuth::ReadOnlyDevice, None).await,
            None,
        ),
        (
            "mesh-control",
            authed_client(b.clone(), Origin::Peer, ConnAuth::MeshControl, None).await,
            None,
        ),
        (
            "peer-via-web",
            authed_client(b.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("web"),
        ),
        (
            "peer-via-device",
            authed_client(b.clone(), Origin::Peer, ConnAuth::PeerToken, None).await,
            Some("device"),
        ),
    ];
    for (label, caller, via) in &mut non_owners {
        let with_via = |mut params: Value| {
            if let Some(v) = *via {
                let obj = params.as_object_mut().unwrap();
                let meta = obj.entry("_meta").or_insert_with(|| json!({})).as_object_mut().unwrap();
                let mux =
                    meta.entry("acpmux").or_insert_with(|| json!({})).as_object_mut().unwrap();
                mux.insert("via".into(), json!(v));
            }
            params
        };
        for (m, params) in [
            (method::MUX_ACCOUNTS, with_via(json!({}))),
            (method::MUX_ACCOUNT_USAGE, with_via(json!({"id": "codex-login", "keptOnly": true}))),
            (method::MUX_ACCOUNT_READINESS, with_via(json!({}))),
        ] {
            let reply = caller.raw(m, params).await;
            assert!(
                reply.get("error").is_some(),
                "receiving side must refuse {label} calling {m}: {reply}"
            );
        }
    }

    let mut owner_peer = authed_client(b.clone(), Origin::Peer, ConnAuth::PeerToken, None).await;
    let listed = owner_peer.raw(method::MUX_ACCOUNTS, json!({})).await;
    assert!(listed.get("error").is_none(), "owner peer accounts: {listed}");
    for row in listed["result"]["accounts"].as_array().unwrap() {
        assert!(row.get("keychainService").is_none(), "{row}");
    }
    let usage = owner_peer
        .raw(method::MUX_ACCOUNT_USAGE, json!({"id": "codex-login", "keptOnly": true}))
        .await;
    assert!(usage.get("error").is_none(), "owner peer usage: {usage}");
    let set_refused = owner_peer
        .raw(method::MUX_ACCOUNT_SET, json!({"id": "codex-login", "enabled": false}))
        .await;
    assert!(
        set_refused.get("error").is_some(),
        "owner peer must never mutate account/set: {set_refused}"
    );
}

/// An older peer that does not advertise `peerAccounts` refuses `_acpmux/accounts {peer}` and
/// `_acpmux/account/usage {peer}` cleanly before sending anything on the wire.
#[tokio::test]
async fn old_peer_without_peer_accounts_feature_is_refused_without_forwarding() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("old-peer"),
        features: vec!["trustGate"],
        answers: json!({"accounts": [], "usageLimits": null}),
        ..Lying::default()
    };
    let asked = says.asked.clone();
    let port = lying_peer(says).await;
    a.add_peer("old", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    wait_peer_ready(&a, "old").await;

    let mut local = client(a.clone()).await;
    for (m, params) in [
        (method::MUX_ACCOUNTS, json!({"peer": "old"})),
        (method::MUX_ACCOUNT_USAGE, json!({"peer": "old", "id": "codex-login"})),
    ] {
        let reply = local.raw(m, params).await;
        assert_eq!(reply["error"]["data"]["reason"], "peer.accounts_unsupported", "{m}: {reply}");
    }

    let forwarded: Vec<String> = asked
        .lock()
        .unwrap()
        .iter()
        .filter(|m| matches!(m.as_str(), method::MUX_ACCOUNTS | method::MUX_ACCOUNT_USAGE))
        .cloned()
        .collect();
    assert!(forwarded.is_empty(), "old peer must not receive account calls: {forwarded:?}");
    a.peer_by_name("old").unwrap().stop();
}

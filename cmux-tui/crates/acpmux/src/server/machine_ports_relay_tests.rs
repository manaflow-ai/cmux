use super::*;
use crate::config::{Config, StoreMode};
use crate::rpc::Message;
use crate::server::computer_use_relay::DeviceRecord;
use crate::server::conn_auth::ConnAuth;
use crate::server::{Origin, serve_connection_authed};
use tokio::sync::mpsc;

const PORTS: &str = method::MUX_MACHINE_PORTS_CALL;

fn hub() -> Arc<Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(config, store)
}

fn connected_peer(hub: &Hub) -> Arc<crate::peer::Peer> {
    let peer = hub.seed_down_peer_at("leo-home", "ssh://leo-home", vec![]);
    peer.open_link_for_tests();
    hub.seed_peer_back(&peer, vec![]);
    peer
}

async fn rpc(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth, params: Value) -> Value {
    let (tx, incoming) = mpsc::channel(16);
    let (output, mut rx) = mpsc::channel(16);
    tokio::spawn(serve_connection_authed(hub.clone(), incoming, output, origin, auth));
    tx.send(Message::request(1, PORTS, params).to_line()).await.unwrap();
    loop {
        let line = tokio::time::timeout(CALL_WAIT * 2, rx.recv()).await.unwrap().unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply["id"] == 1 {
            return reply;
        }
    }
}

#[test]
fn machine_ports_call_names_one_machine() {
    assert_eq!(parse(&json!({"machine": " studio "})).unwrap(), "studio");
    let name = "é".repeat(256);
    assert_eq!(parse(&json!({"machine": name})).unwrap(), name);
    for params in [
        Value::Null,
        json!([]),
        json!({}),
        json!({"machine": 42}),
        json!({"machine": " "}),
        json!({"machine": "a\nb"}),
        json!({"machine": "x".repeat(257)}),
    ] {
        assert_eq!(parse(&params).unwrap_err().data.unwrap()["code"], "invalid_arguments");
    }
}

#[test]
fn only_the_socket_forwards_and_only_authenticated_machines_run() {
    let client = DeviceRecord { name: "mac".into(), role: "client".into() };
    let phone = DeviceRecord { name: "phone".into(), role: "phone".into() };
    assert_eq!(admit(Origin::Local, ConnAuth::LocalSocket, None), Admission::Forward);
    assert!(matches!(admit(Origin::Peer, ConnAuth::PeerToken, None), Admission::Run { .. }));
    assert!(matches!(admit(Origin::Peer, ConnAuth::Device, Some(&client)), Admission::Run { .. }));
    for (origin, auth, device) in [
        (Origin::Web, ConnAuth::ListenerToken, None),
        (Origin::LocalApp, ConnAuth::LocalApp, None),
        (Origin::Peer, ConnAuth::Device, Some(&phone)),
        (Origin::Peer, ConnAuth::ReadOnlyDevice, Some(&client)),
        (Origin::Peer, ConnAuth::Device, None), // unknown or revoked
        (Origin::Peer, ConnAuth::None, None),
    ] {
        assert!(
            matches!(admit(origin, auth, device), Admission::Refused(_)),
            "{origin:?} {auth:?}"
        );
    }
}

#[tokio::test]
async fn peer_calls_cannot_forward_or_supply_non_object_arguments() {
    let hub = hub();
    for params in [json!({"machine": "third"}), json!({"machine": null})] {
        let reply = rpc(&hub, Origin::Peer, ConnAuth::PeerToken, params).await;
        assert_eq!(reply["error"]["data"]["code"], "machine_call_denied", "{reply}");
        assert_eq!(reply["error"]["message"], "a call runs on one machine only");
    }
    let reply = rpc(&hub, Origin::Peer, ConnAuth::PeerToken, json!([])).await;
    assert_eq!(reply["error"]["data"]["code"], "invalid_arguments", "{reply}");
    let reply = rpc(&hub, Origin::Peer, ConnAuth::Device, json!({})).await;
    assert_eq!(reply["error"]["data"]["code"], "machine_call_denied", "{reply}");
}

#[tokio::test]
async fn unknown_machine_points_to_the_list_command() {
    let err = forward(&hub(), "missing").await.unwrap_err();
    assert_eq!(err.data.unwrap()["code"], "unknown_machine");
    assert!(err.message.contains("`cmux machine ls`"));
    assert!(!err.message.contains("`cmux machines`"));
}

#[tokio::test]
async fn local_socket_lists_ports_over_the_connected_ssh_peer_without_another_target() {
    let hub = hub();
    let peer = connected_peer(&hub);
    let ports = json!({"ports": [{"port": 8080}]});
    let local = rpc(&hub, Origin::Local, ConnAuth::LocalSocket, json!({"machine": " leo-home "}));
    let far = peer.answer_until_for_tests(PORTS, ports.clone());
    let (reply, request) =
        tokio::time::timeout(CALL_WAIT, async { tokio::join!(local, far) }).await.unwrap();
    assert_eq!(request["params"], json!({}));
    assert_eq!(reply["result"], ports, "{reply}");
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test]
async fn peer_token_lists_the_receivers_listeners_as_port_numbers_only() {
    let hub = hub();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    for params in [json!({}), Value::Null] {
        let reply = rpc(&hub, Origin::Peer, ConnAuth::PeerToken, params).await;
        let ports = reply["result"]["ports"].as_array().expect("port list");
        assert!(ports.contains(&json!({"port": port})), "{reply}");
    }
}

#[tokio::test(start_paused = true)]
async fn silent_peer_times_out() {
    let hub = hub();
    let peer = connected_peer(&hub);
    let err = forward(&hub, &peer.name).await.unwrap_err();
    assert_eq!(err.data.unwrap()["code"], "unreachable");
    assert_eq!(err.message, "the machine did not answer the call");
    assert_eq!(peer.queued_for_tests(PORTS).await, 1);
}

#[test]
fn only_transport_errors_become_unreachable() {
    let err = link_error(RpcError::internal("lost").with_data(json!({"code": 1})));
    assert_eq!(err.data.unwrap(), json!({"code": "unreachable", "link": {"code": 1}}));
    let err = link_error(refused(crate::cloud_join::CONSENT_REQUIRED, "denied"));
    assert_eq!(err.data.unwrap()["code"], crate::cloud_join::CONSENT_REQUIRED);
    assert_eq!(err.message, "denied");
}

#[cfg(feature = "hub-carrier")]
#[tokio::test(start_paused = true)]
async fn a_hub_match_never_falls_back_to_the_same_named_peer() {
    let hub = hub();
    let peer = connected_peer(&hub);
    hub.set_mesh_book_machines([("daemon-id".into(), peer.name.clone())].into());
    // No carrier installed: its refusal proves the hub route won.
    let err = forward(&hub, &peer.name).await.unwrap_err();
    assert_eq!(err.data.unwrap()["code"], "carrier.off");
    assert_eq!(peer.queued_for_tests(PORTS).await, 0);
}

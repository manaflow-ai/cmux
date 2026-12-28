#![cfg(acpmux_tests_server)]
//! `initialize` names the `acpmux.v2` surfaces this run serves, to a local client, and the phone
//! refusal reasons it sends, to every connection.

use crate::config::{Config, StoreMode, V2Surfaces};
use crate::rpc::{Message, method};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

fn hub_with(surfaces: &[&str]) -> Arc<crate::hub::Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    config.acpmux_v2 = V2Surfaces(surfaces.iter().map(|name| (*name).to_owned()).collect());
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    crate::hub::Hub::new(config, store)
}

/// The `_meta.acpmux` of the `initialize` reply a connection of `origin` gets.
async fn initialize_meta(hub: &Arc<crate::hub::Hub>, origin: super::super::Origin) -> Value {
    let (input, incoming) = mpsc::channel(32);
    let (output, mut outgoing) = mpsc::channel(256);
    tokio::spawn(super::super::serve_connection_with(hub.clone(), incoming, output, origin));
    let hello =
        json!({"protocolVersion": 1, "clientInfo": {"name": "surfaces-test", "version": "0"}});
    input.send(Message::request(1, method::INITIALIZE, hello).to_line()).await.unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let line = outgoing.recv().await.expect("connection remains open");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == json!(1) {
                return reply;
            }
        }
    })
    .await
    .expect("initialize answers");
    assert!(reply.get("error").is_none(), "{reply}");
    reply["result"]["_meta"]["acpmux"].clone()
}

#[tokio::test]
async fn a_daemon_with_no_v2_surface_says_so_and_a_client_need_not_ask() {
    let meta = initialize_meta(&hub_with(&[]), super::super::Origin::Local).await;
    assert_eq!(meta["v2Surfaces"], json!([]));
}

#[tokio::test]
async fn the_apps_pane_is_told_the_surfaces() {
    // The agent pane's connection (`Origin::LocalApp`) is the client the field is for.
    let none = initialize_meta(&hub_with(&[]), super::super::Origin::LocalApp).await;
    assert_eq!(none["v2Surfaces"], json!([]));
    assert!(none["features"].as_array().is_some_and(|f| f.contains(&json!("inferenceMode"))));
    let chat = initialize_meta(&hub_with(&["chat"]), super::super::Origin::LocalApp).await;
    assert_eq!(chat["v2Surfaces"], json!(["books", "chat"]));
}

#[tokio::test]
async fn a_daemon_with_chat_rows_on_names_the_surfaces_it_serves() {
    // `chat` brings `books` (`config.rs` `V2Surfaces::enabled`); a name it does not know is left out.
    let hub = hub_with(&["chat", "list", "later"]);
    let meta = initialize_meta(&hub, super::super::Origin::Local).await;
    assert_eq!(meta["v2Surfaces"], json!(["books", "chat", "list"]));
}

#[tokio::test]
async fn a_web_client_or_a_peer_is_not_told_the_surfaces() {
    for origin in [super::super::Origin::Web, super::super::Origin::Peer] {
        let meta = initialize_meta(&hub_with(&["chat"]), origin).await;
        assert!(meta.get("v2Surfaces").is_none(), "{meta}");
        // The rest of the reply is as before.
        assert!(meta["capabilities"].is_array(), "{meta}");
    }
}

/// Every connection is told the phone refusal reasons this acpmux sends beyond `device.revoked`
/// (`_meta.acpmux.reasons`), so a phone tells a Mac that sends them from an older one, where
/// `device.revoked` may also be a credential the Mac app replaced.
#[tokio::test]
async fn every_connection_is_told_the_phone_refusal_reasons() {
    use super::super::Origin;
    for origin in [Origin::Local, Origin::LocalApp, Origin::Web, Origin::Peer] {
        let meta = initialize_meta(&hub_with(&[]), origin).await;
        let reasons = json!(["device.replaced", "device.pending", "device.full_access_changed"]);
        assert_eq!(meta["reasons"], reasons, "{meta}");
    }
}

#[tokio::test]
async fn a_text_interrupt_is_negotiated_only_on_local_links() {
    use super::super::Origin;
    for (origin, expected) in [
        (Origin::Local, true),
        (Origin::LocalApp, true),
        (Origin::Web, false),
        (Origin::Peer, false),
    ] {
        let meta = initialize_meta(&hub_with(&[]), origin).await;
        assert_eq!(
            meta["features"].as_array().unwrap().iter().any(|f| f == "cancelTextAtRevision"),
            expected
        );
        for name in ["cancelRunningPrompt", "steerRunningPrompt"] {
            assert_eq!(meta["features"].as_array().unwrap().iter().any(|f| f == name), expected);
        }
    }
}

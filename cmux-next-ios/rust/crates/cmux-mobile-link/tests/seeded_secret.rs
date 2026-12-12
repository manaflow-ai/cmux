//! Seeded secrets through this crate's remaining gated clients, on the wire.

use cmux_egress::capture;
use cmux_mobile_link::api::ApiClient;
use cmux_mobile_link::dial::relay::{RelayCarrier, RelayEndpoint, TICKET_HEADER};
use cmux_mobile_link::signaling::SignalingClient;

const HOST: &str = "mobile-api.cmux.dev";

fn setup() {
    cmux_mobile_link::install_crypto_provider();
    capture::install().unwrap();
}

fn only_in_authorization(secret: &str, prefix: &str, want: usize) {
    let places = capture::leaks(secret);
    assert_eq!(places.len(), want, "{places:?}");
    let head = format!("{HOST} ");
    for place in &places {
        assert!(place.starts_with(&head), "{place}");
        assert!(place.ends_with(": header authorization"), "{place}");
        assert!(place.contains(prefix), "{place}");
    }
}

#[tokio::test]
async fn api_bearer_rides_only_in_authorization() {
    setup();
    let token = "SEEDmobileApiBearer-3b7e";
    let api = ApiClient::new(&format!("https://{HOST}"), token);
    let _ = api.ice().await;
    let sent = capture::requests_to(HOST);
    assert!(sent.iter().any(|r| r.target == "/v1/ice"), "{sent:?}");
    only_in_authorization(token, "/v1/ice", 1);
}

#[tokio::test]
async fn signaling_upgrade_sends_the_token_only_in_authorization() {
    setup();
    let token = "SEEDsignalBearer-4d8a";
    let team = "team-seeded";
    let device = "d2d2d2d2-0000-4000-8000-00000000cafe";
    assert!(SignalingClient::connect(&format!("https://{HOST}"), token, team, device).await.is_err());
    let sent = capture::requests_to(HOST);
    assert!(sent.iter().any(|r| r.target.starts_with(&format!("/v1/teams/{team}/signal"))), "{sent:?}");
    only_in_authorization(token, "/v1/teams/", 1);
}

#[tokio::test]
async fn relay_join_sends_the_token_only_in_authorization_and_the_ticket_only_in_its_header() {
    setup();
    let token = "SEEDrelayBearer-7c1f";
    let ticket = "SEEDrelayTicket-2e90";
    let device = "d3d3d3d3-0000-4000-8000-00000000beef";
    let peer = "d4d4d4d4-0000-4000-8000-00000000f00d";
    let session = "a1b2c3d4-0000-4000-8000-00000000aaaa";
    let endpoint = RelayEndpoint::with_token(format!("https://{HOST}"), None, device, token);
    assert!(RelayCarrier::join(&endpoint, session, peer, Some(ticket)).await.is_err());
    let sent = capture::requests_to(HOST);
    assert!(sent.iter().any(|r| r.target.starts_with(&format!("/v1/relay/{session}"))), "{sent:?}");
    only_in_authorization(token, "/v1/relay/", 1);
    let places = capture::leaks(ticket);
    assert_eq!(places.len(), 1, "{places:?}");
    assert!(places[0].starts_with(&format!("{HOST} ")), "{}", places[0]);
    assert!(places[0].ends_with(&format!(": header {TICKET_HEADER}")), "{}", places[0]);
}

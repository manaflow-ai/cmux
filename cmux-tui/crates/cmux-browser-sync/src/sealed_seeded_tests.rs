//! Seeded-secret test for the sealed browser sync path (tests/egress_seeded.json, site
//! `cmux_browser_sync::sealed`): the access token rides only in `authorization`, and a visited URL and its title,
//! sealed under the profile key, appear in no request at all.

use super::*;
use crate::history::{HistoryActor, HistoryVisit};

#[tokio::test]
async fn seeded_secrets_ride_only_in_authorization_and_history_stays_sealed() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    cmux_egress::capture::install().unwrap();
    let token = "SEEDbrowserSealedToken-41c7";
    let url = "https://SEEDvisitedUrl-9a2e.example/private";
    let title = "SEEDvisitTitle-3b8d";
    let key = ProfileKey::generate().unwrap();
    let visit = HistoryVisit {
        uid: "0123456789abcdef0123456789abcdef".into(),
        url: url.into(),
        title: Some(title.into()),
        visited_at_ms: 1,
        actor: HistoryActor::Person,
    };
    let record = visit.seal(&key, "default", 1, "seeded-device", 1).unwrap();
    let transport =
        HttpSealedTransport::new("https://cmux-platform-production.debussy.workers.dev", token)
            .unwrap();
    // The capture server answers `200 {}`, which is no SealedPull; the request is what this test reads.
    let _ = transport.exchange(0, &[record]).await;

    let host = "cmux-platform-production.debussy.workers.dev";
    let sent = cmux_egress::capture::requests_to(host);
    assert!(sent.iter().any(|r| r.target == "/v1/sync/browser/sealed"), "{sent:?}");
    let at = |place: &str| format!("{host} POST /v1/sync/browser/sealed: {place}");
    assert_eq!(cmux_egress::capture::leaks(token), [at("header authorization")]);
    assert!(cmux_egress::capture::leaks(url).is_empty());
    assert!(cmux_egress::capture::leaks("SEEDvisitedUrl-9a2e").is_empty());
    assert!(cmux_egress::capture::leaks(title).is_empty());
}

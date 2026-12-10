//! rustls is built with both its ring and aws-lc-rs providers (aws-lc-rs carries the post-quantum
//! X25519MLKEM768 key exchange). With two providers built in, rustls cannot pick one by itself:
//! `ClientConfig::builder()` panics unless a process default was installed first. tokio-tungstenite
//! calls it for every `wss://` connect made without a connector, so a process whose first TLS use is
//! such a connect would panic. This file runs as its own process, so nothing installed a provider
//! before the connect below.

use cmux_egress::ws;
use tokio::net::TcpListener;

#[tokio::test]
async fn a_first_wss_connect_without_a_connector_fails_cleanly_and_offers_ml_kem() {
    assert!(
        rustls::crypto::CryptoProvider::get_default().is_none(),
        "this process starts with no provider"
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    // Accept and close at once: the client gets as far as building its TLS config, then fails.
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        drop(socket);
    });
    let result = ws::connect_async(format!("wss://127.0.0.1:{port}/x"), "cmux_egress::tests").await;
    assert!(result.is_err(), "nothing answered TLS");
    server.await.unwrap();
    let provider =
        rustls::crypto::CryptoProvider::get_default().expect("the connect installed one");
    assert_eq!(provider.kx_groups[0].name(), rustls::NamedGroup::X25519MLKEM768);

    // Prove real TLS 1.3 connections through both `cmux_egress::client` (reqwest) and
    // `cmux_egress::ws::connect_async` (tokio-tungstenite) negotiate `X25519MLKEM768`.
    cmux_egress::capture::install().expect("capture TLS server");
    let before = cmux_egress::capture::negotiated_groups().len();
    let client = cmux_egress::client("cmux_egress::tests").expect("reqwest client");
    let resp = client.get("https://cloud-api.cmux.dev/v1/pq-check").send().await.expect("HTTPS");
    assert_eq!(resp.status(), 200);
    // Capture answers 200 to the WS upgrade after completing the real TLS handshake.
    let _ = ws::connect_async("wss://cloud-api.cmux.dev/v1/pq-ws", "cmux_egress::tests").await;
    let groups = cmux_egress::capture::negotiated_groups();
    assert!(
        groups.len() >= before + 2,
        "expected at least 2 real TLS handshakes (HTTPS + WSS), got {:?}",
        &groups[before..]
    );
    for group in &groups[before..] {
        assert_eq!(
            *group,
            Some(rustls::NamedGroup::X25519MLKEM768),
            "every cmux-egress HTTPS and WSS connection must negotiate X25519MLKEM768"
        );
    }
}

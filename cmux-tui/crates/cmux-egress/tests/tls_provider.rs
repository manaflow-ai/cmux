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
}

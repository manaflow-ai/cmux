//! When `rustls_native_certs::load_native_certs()` yields no roots, `websocket::native_tls()`
//! returns `None` and `tokio-tungstenite` falls back to `rustls::ClientConfig::builder()`. With
//! both `ring` and `aws-lc-rs` compiled in, that panics unless the process default provider was
//! installed first. This integration test runs in its own process with an empty `SSL_CERT_FILE`
//! so `native_tls()` takes the `None` fallback path.

use std::collections::BTreeMap;

use cmux_remote::provider::{
    ConnectRequest, DirectWebSocketProvider, LinkRequest, TransportProvider,
};
use cmux_remote_protocol::{Lane, LanePolicy, SessionId};
use rustls::NamedGroup;
use tokio::net::TcpListener;
use url::Url;

#[tokio::test(flavor = "current_thread")]
async fn direct_wss_without_native_roots_does_not_panic_and_installs_pq_provider() {
    assert!(
        rustls::crypto::CryptoProvider::get_default().is_none(),
        "this process starts with no rustls default provider"
    );
    let dir = tempfile::tempdir().expect("tempdir");
    let empty_bundle = dir.path().join("empty.pem");
    std::fs::write(&empty_bundle, b"").expect("write empty bundle");

    // SAFETY: single-threaded test binary before spawning tasks; restores nothing because process ends.
    unsafe {
        std::env::set_var("SSL_CERT_FILE", &empty_bundle);
        std::env::remove_var("SSL_CERT_DIR");
    }

    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let server = tokio::spawn(async move {
        if let Ok((socket, _)) = listener.accept().await {
            drop(socket);
        }
    });

    let provider = DirectWebSocketProvider::new(65_535);
    // rustfmt would move the struct-literal-ok comment off the literal's opening line.
    #[rustfmt::skip]
    let request = ConnectRequest { // struct-literal-ok: for_test is pub(crate), out of reach here
        endpoint: Url::parse(&format!("wss://127.0.0.1:{port}/cmux")).expect("url"),
        session: SessionId([91; 16]),
        lane_policy: LanePolicy::Single,
        routing: BTreeMap::new(),
    };
    let group = provider.connect(request).await.expect("connect group");
    let result = group.open(LinkRequest { lane: Lane::Interactive, generation: 0 }).await;
    assert!(result.is_err(), "empty cert bundle / closed peer must return Err, not panic");
    server.await.expect("server");

    let default_provider = rustls::crypto::CryptoProvider::get_default()
        .expect("websocket::native_tls fallback must install the aws-lc-rs default provider");
    assert_eq!(
        default_provider.kx_groups.first().map(|g| g.name()),
        Some(NamedGroup::X25519MLKEM768)
    );
}

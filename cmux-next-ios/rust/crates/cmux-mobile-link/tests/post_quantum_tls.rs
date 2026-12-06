//! Real-connection post-quantum TLS proof for `cmux-mobile-link` (iPhone <-> Mac link).
//!
//! Runs as its own integration-test process so nothing installed a rustls provider beforehand:
//! - `install_crypto_provider()` must install `aws_lc_rs` (`X25519MLKEM768` first), never `ring`,
//!   and must not poison `cmux_egress::install_tls_provider()` (`dial/relay.rs`).
//! - `egress::connect_tls` (signaling WSS, HTTP API, TURN over TLS) must negotiate
//!   `X25519MLKEM768` on a real connection and still complete HelloRetryRequest with a
//!   classical-only `X25519` server.
//! - `TestTurn`'s TLS listener must negotiate `X25519MLKEM768` too.

use std::sync::Arc;

use cmux_mobile_link::egress::{Egress, ProxyConfig, TlsTrust, connect_tls};
use cmux_mobile_link::testing::{TestCa, TestTurn};
use rustls::NamedGroup;
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;

fn server_acceptor(
    ca: &TestCa,
    provider: rustls::crypto::CryptoProvider,
) -> (TlsAcceptor, Arc<rustls::RootCertStore>) {
    let (chain, key) = ca.issue("127.0.0.1");
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .expect("server config");
    let mut roots = rustls::RootCertStore::empty();
    for root in ca.roots().iter() {
        roots.add(root.clone()).expect("root cert");
    }
    (TlsAcceptor::from(Arc::new(config)), Arc::new(roots))
}

#[test]
fn install_crypto_provider_installs_pq_and_does_not_poison_cmux_egress() {
    cmux_mobile_link::install_crypto_provider();
    cmux_egress::install_tls_provider();
    let provider = rustls::crypto::CryptoProvider::get_default().expect("default provider installed");
    let groups: Vec<NamedGroup> = provider.kx_groups.iter().map(|g| g.name()).collect();
    assert_eq!(groups.first(), Some(&NamedGroup::X25519MLKEM768), "default provider groups: {groups:?}");
}

#[tokio::test]
async fn egress_connect_tls_negotiates_x25519mlkem768_on_real_connection() {
    let ca = TestCa::new();
    let (acceptor, roots) = server_acceptor(&ca, rustls::crypto::aws_lc_rs::default_provider());
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.expect("accept");
        let tls = acceptor.accept(tcp).await.expect("server TLS accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    let egress = Egress { proxy: ProxyConfig::Direct, trust: TlsTrust::Only(roots), ..Egress::default() };
    let (stream, _) = connect_tls("127.0.0.1", port, &egress).await.expect("client TLS connect");
    let client_group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    let server_group = server.await.expect("server task");

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
}

#[tokio::test]
async fn egress_connect_tls_handles_hrr_with_classical_only_server() {
    let ca = TestCa::new();
    let (acceptor, roots) = server_acceptor(&ca, rustls::crypto::ring::default_provider());
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.expect("accept");
        let tls = acceptor.accept(tcp).await.expect("server HRR TLS accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    let egress = Egress { proxy: ProxyConfig::Direct, trust: TlsTrust::Only(roots), ..Egress::default() };
    let (stream, _) = connect_tls("127.0.0.1", port, &egress).await.expect("client HRR TLS connect");
    let client_group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    let server_group = server.await.expect("server task");

    assert_eq!(client_group, Some(NamedGroup::X25519));
    assert_eq!(server_group, Some(NamedGroup::X25519));
}

#[tokio::test]
async fn test_turn_tls_server_negotiates_x25519mlkem768() {
    let turn = TestTurn::start().await;
    let turns_url =
        turn.ice.urls.iter().find(|u| u.starts_with("turns:")).expect("TestTurn exposes a turns: URL");
    let port: u16 = turns_url
        .trim_start_matches("turns:127.0.0.1:")
        .split('?')
        .next()
        .expect("port")
        .parse()
        .expect("u16 port");
    let egress = Egress {
        proxy: ProxyConfig::Direct,
        trust: TlsTrust::Only(Arc::clone(&turn.roots)),
        ..Egress::default()
    };
    let (stream, _) = connect_tls("127.0.0.1", port, &egress).await.expect("TURN TLS connect");
    let group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    assert_eq!(group, Some(NamedGroup::X25519MLKEM768));
}

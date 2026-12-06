//! Real-connection post-quantum QUIC/TLS proof for `noq` and `iroh` (`cmux-remote` and `acpmux`
//! hub carrier).
//!
//! `iroh` with `tls-ring` (and `noq` with `ring`) silently selects `rustls::crypto::ring` even
//! when `aws-lc-rs` is in the workspace, negotiating classical `X25519` only. Switching to
//! `iroh/tls-aws-lc-rs` and `noq/aws-lc-rs` (with `rustls/prefer-post-quantum`) negotiates
//! `X25519MLKEM768` over QUIC (including >1200-byte PQ Initial fragmentation) on both client
//! and server.

use std::net::Ipv4Addr;
use std::sync::Arc;

use rustls::NamedGroup;

#[tokio::test]
async fn noq_quic_negotiates_x25519mlkem768_over_loopback() {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).expect("cert");
    let cert_der = rustls::pki_types::CertificateDer::from(cert.cert);
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(cert.signing_key.serialize_der());
    let server_config =
        noq::ServerConfig::with_single_cert(vec![cert_der.clone()], key.into()).expect("server");
    let server =
        noq::Endpoint::server(server_config, (Ipv4Addr::LOCALHOST, 0).into()).expect("bind server");
    let server_addr = server.local_addr().expect("server addr");

    let server_task = tokio::spawn(async move {
        let conn = server.accept().await.expect("incoming").await.expect("accept");
        let hd = conn
            .handshake_data()
            .expect("server handshake_data")
            .downcast::<noq::crypto::rustls::HandshakeData>()
            .expect("rustls HandshakeData");
        let group = hd.negotiated_key_exchange_group;
        conn.closed().await;
        group
    });

    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert_der).expect("add root");
    let client_config = noq::ClientConfig::with_root_certificates(Arc::new(roots)).expect("client");
    let client = noq::Endpoint::client((Ipv4Addr::LOCALHOST, 0).into()).expect("bind client");
    client.set_default_client_config(client_config);
    let conn = client.connect(server_addr, "localhost").expect("connect").await.expect("handshake");
    let hd = conn
        .handshake_data()
        .expect("client handshake_data")
        .downcast::<noq::crypto::rustls::HandshakeData>()
        .expect("rustls HandshakeData");
    let client_group = hd.negotiated_key_exchange_group;
    conn.close(0u32.into(), b"done");
    client.wait_idle().await;
    let server_group = server_task.await.expect("server task");

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
}

#[cfg(feature = "iroh-transport")]
#[tokio::test]
async fn iroh_minimal_preset_negotiates_x25519mlkem768_over_loopback() {
    use std::net::{IpAddr, SocketAddr};

    use iroh::endpoint::presets;
    use iroh::{Endpoint, RelayMode};

    const ALPN: &[u8] = b"cmux-pq-tls-test/1";
    let loopback = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0);

    let server = Endpoint::builder(presets::Minimal)
        .alpns(vec![ALPN.to_vec()])
        .relay_mode(RelayMode::Disabled)
        .bind_addr(loopback)
        .expect("server bind_addr")
        .bind()
        .await
        .expect("bind server endpoint");
    let server_addr = server.addr();

    let server_task = tokio::spawn(async move {
        let incoming = server.accept().await.expect("incoming");
        let conn = incoming.await.expect("accept");
        let hd = conn
            .handshake_data()
            .expect("server handshake_data")
            .downcast::<noq::crypto::rustls::HandshakeData>()
            .expect("rustls HandshakeData");
        let group = hd.negotiated_key_exchange_group;
        conn.closed().await;
        server.close().await;
        group
    });

    let client = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .bind_addr(loopback)
        .expect("client bind_addr")
        .bind()
        .await
        .expect("bind client endpoint");
    let conn = client.connect(server_addr, ALPN).await.expect("iroh connect");
    let hd = conn
        .handshake_data()
        .expect("client handshake_data")
        .downcast::<noq::crypto::rustls::HandshakeData>()
        .expect("rustls HandshakeData");
    let client_group = hd.negotiated_key_exchange_group;
    conn.close(0u32.into(), b"done");
    client.close().await;
    let server_group = server_task.await.expect("server task");

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
}

//! Real-connection post-quantum TLS proofs for `cmux-proxy` (`cmux-remote` and `cmux-mobile-link`
//! outer TLS):
//! - Direct `cmux_proxy::connect_tls` negotiates `X25519MLKEM768` on both client and server.
//! - Large (>1460-byte) PQ ClientHello carrying the 1216-byte `X25519MLKEM768` key share succeeds
//!   through an HTTP `CONNECT` proxy that splits TCP writes into 200-byte chunks.
//! - HelloRetryRequest works in both directions: PQ client -> classical-only `X25519` server,
//!   and classical-first client (`[secp256r1, X25519MLKEM768]`) -> PQ server (`[X25519MLKEM768, X25519]`).
//! - Removed Kyber draft (`0x6399`) is never offered.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use cmux_proxy::{Egress, Hop, ProxyConfig, ProxyServer, TlsTrust, connect_tls};
use rustls::NamedGroup;
use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer, ServerName};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::{TlsAcceptor, TlsConnector};

fn self_signed_server(
    provider: rustls::crypto::CryptoProvider,
    ignore_client_order: bool,
) -> (TlsAcceptor, Arc<rustls::RootCertStore>) {
    let cert = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()]).expect("cert");
    let cert_der = cert.cert.der().clone();
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(cert.signing_key.serialize_der()));
    let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_no_client_auth()
        .with_single_cert(vec![cert_der.clone()], key)
        .expect("server config");
    config.ignore_client_order = ignore_client_order;
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert_der).expect("root");
    (TlsAcceptor::from(Arc::new(config)), Arc::new(roots))
}

#[test]
fn the_provider_every_client_installs_offers_x25519mlkem768_first() {
    let provider = rustls::crypto::aws_lc_rs::default_provider();
    let groups: Vec<NamedGroup> = provider.kx_groups.iter().map(|g| g.name()).collect();
    assert_eq!(groups.first(), Some(&NamedGroup::X25519MLKEM768), "{groups:?}");
    assert!(
        !groups.contains(&NamedGroup::Unknown(0x6399)),
        "removed Kyber draft 0x6399 must not be offered: {groups:?}"
    );
}

#[test]
fn the_old_ring_provider_has_no_post_quantum_group() {
    let groups: Vec<NamedGroup> =
        rustls::crypto::ring::default_provider().kx_groups.iter().map(|g| g.name()).collect();
    assert!(!groups.contains(&NamedGroup::X25519MLKEM768), "{groups:?}");
}

#[test]
fn a_client_config_from_the_default_provider_prefers_the_hybrid_group() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let provider = rustls::crypto::CryptoProvider::get_default().expect("installed");
    assert_eq!(provider.kx_groups[0].name(), NamedGroup::X25519MLKEM768);
}

#[tokio::test]
async fn connect_tls_negotiates_x25519mlkem768_on_real_connection() {
    let (acceptor, roots) =
        self_signed_server(rustls::crypto::aws_lc_rs::default_provider(), false);
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.expect("accept");
        let tls = acceptor.accept(tcp).await.expect("server TLS accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    let egress =
        Egress { proxy: ProxyConfig::Direct, trust: TlsTrust::Only(roots), ..Egress::default() };
    let (stream, _) = connect_tls("127.0.0.1", port, &egress).await.expect("connect_tls");
    let client_group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    let server_group = server.await.expect("server");

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
}

#[tokio::test]
async fn connect_tls_handles_large_pq_client_hello_split_across_http_connect_proxy() {
    let (acceptor, roots) =
        self_signed_server(rustls::crypto::aws_lc_rs::default_provider(), false);
    let upstream_listener = TcpListener::bind("127.0.0.1:0").await.expect("bind upstream");
    let upstream_port = upstream_listener.local_addr().expect("addr").port();

    let upstream = tokio::spawn(async move {
        let (tcp, _) = upstream_listener.accept().await.expect("accept upstream");
        let tls = acceptor.accept(tcp).await.expect("upstream TLS accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    // Minimal HTTP CONNECT proxy that forwards client->upstream bytes in tiny 200-byte TCP chunks
    // to exercise TCP segmentation of the >1460-byte X25519MLKEM768 ClientHello.
    let proxy_listener = TcpListener::bind("127.0.0.1:0").await.expect("bind proxy");
    let proxy_port = proxy_listener.local_addr().expect("proxy addr").port();
    let client_bytes_seen = Arc::new(AtomicUsize::new(0));
    let recorded = Arc::clone(&client_bytes_seen);
    let proxy = tokio::spawn(async move {
        let (mut client, _) = proxy_listener.accept().await.expect("accept proxy");
        let mut head = Vec::new();
        let mut b = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") {
            client.read_exact(&mut b).await.expect("read CONNECT");
            head.push(b[0]);
        }
        let target = TcpStream::connect(("127.0.0.1", upstream_port)).await.expect("dial upstream");
        client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").await.expect("200");
        let (mut cr, mut cw) = client.into_split();
        let (mut ur, mut uw) = target.into_split();
        let c2u = tokio::spawn(async move {
            let mut buf = [0u8; 200];
            while let Ok(n) = cr.read(&mut buf).await {
                if n == 0 {
                    break;
                }
                recorded.fetch_add(n, Ordering::Relaxed);
                if uw.write_all(&buf[..n]).await.is_err() {
                    break;
                }
            }
        });
        let u2c = tokio::spawn(async move {
            let _ = tokio::io::copy(&mut ur, &mut cw).await;
        });
        let _ = tokio::join!(c2u, u2c);
    });

    let egress = Egress {
        proxy: ProxyConfig::Fixed(vec![Hop::Http(ProxyServer::new("127.0.0.1", proxy_port))]),
        trust: TlsTrust::Only(roots),
        ..Egress::default()
    };
    let (stream, _) = connect_tls("127.0.0.1", upstream_port, &egress).await.expect("proxied TLS");
    let client_group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    drop(stream);
    let server_group = upstream.await.expect("upstream");
    proxy.abort();

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
    assert!(
        client_bytes_seen.load(Ordering::Relaxed) > 1460,
        "PQ ClientHello + handshake should exceed one 1460B TCP MSS segment"
    );
}

#[tokio::test]
async fn connect_tls_completes_hrr_with_classical_only_server() {
    let (acceptor, roots) = self_signed_server(rustls::crypto::ring::default_provider(), false);
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.expect("accept");
        let tls = acceptor.accept(tcp).await.expect("classical server HRR accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    let egress =
        Egress { proxy: ProxyConfig::Direct, trust: TlsTrust::Only(roots), ..Egress::default() };
    let (stream, _) = connect_tls("127.0.0.1", port, &egress).await.expect("HRR connect_tls");
    let client_group = stream.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    let server_group = server.await.expect("server");

    assert_eq!(client_group, Some(NamedGroup::X25519));
    assert_eq!(server_group, Some(NamedGroup::X25519));
}

#[tokio::test]
async fn pq_server_upgrades_client_via_hrr_to_x25519mlkem768() {
    // Server supports X25519MLKEM768 and X25519 (not secp256r1).
    let mut server_provider = rustls::crypto::aws_lc_rs::default_provider();
    server_provider
        .kx_groups
        .retain(|g| matches!(g.name(), NamedGroup::X25519MLKEM768 | NamedGroup::X25519));
    let (acceptor, roots) = self_signed_server(server_provider, false);
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.expect("accept");
        let tls = acceptor.accept(tcp).await.expect("PQ server HRR accept");
        tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name())
    });

    // Client sends a classical secp256r1 key_share first while listing X25519MLKEM768 in
    // supported_groups: the server must issue a HelloRetryRequest for X25519MLKEM768 and the
    // client must retry with the 1216-byte hybrid share.
    let mut classical_first = rustls::crypto::aws_lc_rs::default_provider();
    let p256 = classical_first
        .kx_groups
        .iter()
        .find(|g| g.name() == NamedGroup::secp256r1)
        .expect("secp256r1");
    let pq = classical_first
        .kx_groups
        .iter()
        .find(|g| g.name() == NamedGroup::X25519MLKEM768)
        .expect("X25519MLKEM768");
    classical_first.kx_groups = vec![*p256, *pq];

    let client_cfg = rustls::ClientConfig::builder_with_provider(Arc::new(classical_first))
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
    let tcp = TcpStream::connect(("127.0.0.1", port)).await.expect("connect");
    let tls = TlsConnector::from(Arc::new(client_cfg))
        .connect(ServerName::try_from("127.0.0.1").expect("name"), tcp)
        .await
        .expect("HRR upgrade connect");
    let client_group = tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
    let server_group = server.await.expect("server");

    assert_eq!(client_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(server_group, Some(NamedGroup::X25519MLKEM768));
}

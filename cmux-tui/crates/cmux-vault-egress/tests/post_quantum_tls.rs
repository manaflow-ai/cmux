//! Real-connection post-quantum TLS proof for both legs of `cmux-vault-egress`:
//! - Client -> MITM proxy (`Authority::server_config`) negotiates `X25519MLKEM768`.
//! - MITM proxy -> upstream (`upstream_tls_with_roots`) negotiates `X25519MLKEM768` AND completes
//!   HelloRetryRequest against a classical-only `X25519` upstream server.

mod common;

use std::collections::HashMap;
use std::sync::Arc;

use bytes::Bytes;
use cmux_vault_egress::{Authority, Config, Resolver};
use http_body_util::{BodyExt, Empty};
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use rcgen::{BasicConstraints, CertificateParams, CertifiedIssuer, IsCa, KeyPair, KeyUsagePurpose};
use rustls::NamedGroup;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName};
use tokio::net::TcpListener;
use tokio::sync::oneshot;

async fn spawn_recording_upstream(
    provider: rustls::crypto::CryptoProvider,
) -> (std::net::SocketAddr, CertificateDer<'static>, oneshot::Receiver<Option<NamedGroup>>) {
    let mut ca = CertificateParams::new(Vec::<String>::new()).unwrap();
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::DigitalSignature];
    let issuer = CertifiedIssuer::self_signed(ca, KeyPair::generate().unwrap()).unwrap();
    let ca_der = common::pem_cert(&issuer.pem());
    let params = CertificateParams::new(vec!["allowed.test".to_owned()]).unwrap();
    let key = KeyPair::generate().unwrap();
    let cert = params.signed_by(&key, &issuer).unwrap();
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![cert.der().clone()],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.serialize_der())),
        )
        .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (tx, rx) = oneshot::channel();
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let tls = acceptor.accept(stream).await.unwrap();
        let group = tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());
        let _ = tx.send(group);
        let service = service_fn(|_req: hyper::Request<hyper::body::Incoming>| async move {
            Ok::<_, std::convert::Infallible>(hyper::Response::new(http_body_util::Full::new(
                Bytes::from_static(b"ok"),
            )))
        });
        let _ = hyper::server::conn::http1::Builder::new()
            .serve_connection(TokioIo::new(tls), service)
            .await;
    });
    (addr, ca_der, rx)
}

#[tokio::test]
async fn both_vault_egress_tls_legs_negotiate_x25519mlkem768() {
    let (up_addr, up_ca, up_group_rx) =
        spawn_recording_upstream(rustls::crypto::aws_lc_rs::default_provider()).await;
    let authority = Arc::new(Authority::generate().unwrap());
    let policy = Arc::new(common::secrets());
    let fixed = HashMap::from([(("allowed.test".to_owned(), 443), up_addr)]);
    let config = Arc::new(Config {
        policy: Arc::new(move || policy.clone()),
        authority: authority.clone(),
        upstream_tls: cmux_vault_egress::upstream_tls_with_roots(common::roots(up_ca)).unwrap(),
        resolver: Resolver::Fixed(fixed),
        hold: None,
    });
    let listener = cmux_vault_egress::bind().await.unwrap();
    let proxy_addr = listener.local_addr().unwrap();
    tokio::spawn(cmux_vault_egress::serve(listener, config));

    let tcp = common::tunnel(proxy_addr, "allowed.test").await.unwrap();
    let client_cfg = cmux_vault_egress::upstream_tls_with_roots(common::roots(common::pem_cert(
        authority.pem(),
    )))
    .unwrap();
    let tls = tokio_rustls::TlsConnector::from(client_cfg)
        .connect(ServerName::try_from("allowed.test".to_owned()).unwrap(), tcp)
        .await
        .unwrap();
    let client_leg_group = tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name());

    let (mut sender, conn) =
        hyper::client::conn::http1::handshake(TokioIo::new(tls)).await.unwrap();
    tokio::spawn(conn);
    let resp = sender
        .send_request(
            hyper::Request::get("/ping")
                .header("host", "allowed.test")
                .body(Empty::<Bytes>::new())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    let _ = resp.into_body().collect().await.unwrap();

    let upstream_leg_group = up_group_rx.await.unwrap();
    assert_eq!(client_leg_group, Some(NamedGroup::X25519MLKEM768));
    assert_eq!(upstream_leg_group, Some(NamedGroup::X25519MLKEM768));
}

#[tokio::test]
async fn vault_egress_upstream_leg_completes_hrr_with_classical_only_server() {
    let (up_addr, up_ca, up_group_rx) =
        spawn_recording_upstream(rustls::crypto::ring::default_provider()).await;
    let authority = Arc::new(Authority::generate().unwrap());
    let policy = Arc::new(common::secrets());
    let fixed = HashMap::from([(("allowed.test".to_owned(), 443), up_addr)]);
    let config = Arc::new(Config {
        policy: Arc::new(move || policy.clone()),
        authority: authority.clone(),
        upstream_tls: cmux_vault_egress::upstream_tls_with_roots(common::roots(up_ca)).unwrap(),
        resolver: Resolver::Fixed(fixed),
        hold: None,
    });
    let listener = cmux_vault_egress::bind().await.unwrap();
    let proxy_addr = listener.local_addr().unwrap();
    tokio::spawn(cmux_vault_egress::serve(listener, config));

    let tcp = common::tunnel(proxy_addr, "allowed.test").await.unwrap();
    let (status, body) = common::get(
        tcp,
        "allowed.test",
        common::roots(common::pem_cert(authority.pem())),
        "allowed.test",
        &[],
    )
    .await
    .unwrap();
    assert_eq!(status, 200);
    assert_eq!(body, "ok");
    assert_eq!(up_group_rx.await.unwrap(), Some(NamedGroup::X25519));
}

//! Seeded secret through the TLS edge (tests/egress_seeded.json, site `cmux_vmd::edge`): a rule's
//! token rides only in the upstream request's header. It never reaches the guest: not in what the
//! guest is told at create (its hosts entries and CA), not in the reply the guest reads, not in
//! anything the edge logs about the rule.

use std::collections::BTreeMap;
use std::sync::Arc;

use cmux_egress::capture;
use cmux_vmd::edge::{Edge, EdgeTlsRule, check_rules, guest_setup};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

const TOKEN: &str = "Bearer SEEDedgeRouteToken-9f27";
const ROTATED: &str = "Bearer SEEDedgeRotated-41c0";

fn rules() -> Vec<EdgeTlsRule> {
    serde_json::from_value(serde_json::json!([{
        "action": "allow",
        "domain": "platform.cmux.internal",
        "source": {"vmId": "vm-seeded"},
        "destination": {"host": "seeded-platform.cmux.dev", "port": 443},
        "transform": [{"headers": {"authorization": TOKEN, "x-cmux-route": "platform"}}],
    }]))
    .unwrap()
}

/// One HTTPS request from "the guest" to the edge, trusting only the host CA; the raw reply.
async fn guest_request(addr: std::net::SocketAddr, ca_pem: &str, domain: &str) -> String {
    let mut roots = rustls::RootCertStore::empty();
    let der = rustls_pemfile_der(ca_pem);
    roots.add(rustls::pki_types::CertificateDer::from(der)).unwrap();
    let config =
        rustls::ClientConfig::builder().with_root_certificates(roots).with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
    let tcp = tokio::net::TcpStream::connect(addr).await.unwrap();
    let name = rustls::pki_types::ServerName::try_from(domain.to_owned()).unwrap();
    let mut tls = connector.connect(name, tcp).await.unwrap();
    let req = format!(
        "POST /v1/trace?x=1 HTTP/1.1\r\nhost: {domain}\r\ncontent-type: application/json\r\n\
         content-length: 2\r\nconnection: close\r\n\r\n{{}}"
    );
    tls.write_all(req.as_bytes()).await.unwrap();
    let mut out = Vec::new();
    let _ = tls.read_to_end(&mut out).await;
    String::from_utf8_lossy(&out).into_owned()
}

/// The DER inside a one-certificate PEM.
fn rustls_pemfile_der(pem: &str) -> Vec<u8> {
    use base64::Engine as _;
    let body: String = pem.lines().filter(|l| !l.starts_with("-----")).collect();
    base64::engine::general_purpose::STANDARD.decode(body).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn edge_tokens_ride_only_upstream_and_never_reach_the_guest() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    capture::install().unwrap();
    let dir = std::env::temp_dir().join(format!("vmd-edge-seeded-{}", uuid::Uuid::new_v4()));
    let edge = Edge::open(dir.clone()).unwrap();
    let checked = check_rules(&rules()).unwrap();
    let domains: Vec<String> = checked.iter().map(|r| r.domain.clone()).collect();
    edge.set("vm-seeded", checked).unwrap();

    // What the guest is told at create: its domains and the host CA, no header.
    let script = guest_setup(&domains, edge.ca_pem());
    assert!(script.contains("platform.cmux.internal"));
    for secret in [TOKEN, "SEEDedgeRouteToken-9f27", "x-cmux-route"] {
        assert!(!script.contains(secret), "the guest setup carries {secret:?}");
    }

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let lookup: cmux_vmd::edge::PeerLookup = Arc::new(|_| Some("vm-seeded".to_owned()));
    tokio::spawn(Arc::clone(&edge).serve(listener, lookup));

    let reply = guest_request(addr, edge.ca_pem(), "platform.cmux.internal").await;
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(!reply.contains("SEEDedge"), "the guest's reply carries the token: {reply}");

    // Upstream got the request at the rule's destination, the guest's Host, path and body, and the
    // token in its header only.
    let sent = capture::requests_to("seeded-platform.cmux.dev");
    let req = sent.last().expect("no upstream request");
    assert_eq!((req.method.as_str(), req.target.as_str()), ("POST", "/v1/trace?x=1"));
    assert_eq!(req.body, b"{}");
    let header = |n: &str| req.headers.iter().find(|(k, _)| k == n).map(|(_, v)| v.clone());
    assert_eq!(header("host").as_deref(), Some("platform.cmux.internal"));
    assert_eq!(header("x-cmux-route").as_deref(), Some("platform"));
    assert_eq!(
        capture::leaks("SEEDedgeRouteToken-9f27"),
        ["seeded-platform.cmux.dev POST /v1/trace?x=1: header authorization".to_owned()]
    );

    // A token refresh applies to the next request; the old token goes nowhere new.
    let rotated = cmux_vmd::edge::Rule::new(
        "platform.cmux.internal",
        cmux_vmd::edge::Destination { host: "seeded-platform.cmux.dev".into(), port: 443 },
        BTreeMap::from([("authorization".to_owned(), ROTATED.to_owned())]),
    )
    .unwrap();
    assert!(edge.replace("vm-seeded", rotated).unwrap());
    let reply = guest_request(addr, edge.ca_pem(), "platform.cmux.internal").await;
    assert!(reply.starts_with("HTTP/1.1 200") && !reply.contains("SEEDedge"), "{reply}");
    assert_eq!(capture::leaks("SEEDedgeRotated-41c0").len(), 1);
    assert_eq!(capture::leaks("SEEDedgeRouteToken-9f27").len(), 1);

    // A domain the VM has no rule for gets no certificate and no forward.
    let other =
        tokio::spawn(guest_request(addr, edge.ca_pem().to_owned().leak(), "other.example.com"));
    assert!(other.await.is_err(), "the edge served a domain without a rule");
    std::fs::remove_dir_all(dir).unwrap();
}

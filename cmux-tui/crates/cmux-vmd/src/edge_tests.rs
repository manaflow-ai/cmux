use super::*;

use http_body_util::Empty;
use rustls::client::danger::ServerCertVerifier as _;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

fn rule(domain: &str, host: &str, port: u32, headers: &[(&str, &str)]) -> EdgeRule {
    EdgeRule {
        domain: domain.into(),
        destination: Destination { host: host.into(), port },
        headers: headers.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
    }
}

#[test]
fn rules_parse_from_the_contract_shape() {
    let r: EdgeRule = serde_json::from_str(
        r#"{"domain":"coderouter.cmux.internal","destination":{"host":"router.example.com","port":443},
            "headers":{"x-chatmux-vm-authorization":"Bearer abc"}}"#,
    )
    .unwrap();
    assert!(r.validate().is_ok());
    assert_eq!(r.destination.port, 443);
    // Headers default to none.
    let r: EdgeRule =
        serde_json::from_str(r#"{"domain":"a.example.com","destination":{"host":"b","port":1}}"#)
            .unwrap();
    assert!(r.headers.is_empty() && r.validate().is_ok());
}

#[test]
fn validation_refuses_what_the_contract_refuses() {
    let ok = |r: &EdgeRule| r.validate().is_ok();
    assert!(ok(&rule("a.example.com", "b.example.com", 443, &[("x-a", "v")])));
    // Domain: lowercase DNS name with a dot.
    for d in [
        "A.example.com",
        "example",
        "-a.example.com",
        "a..com",
        "a_b.example.com",
        "a.example.com.",
    ] {
        assert!(!ok(&rule(d, "b", 443, &[])), "{d}");
    }
    assert!(!ok(&rule(&format!("{}.com", "a".repeat(64)), "b", 443, &[])));
    // Port 1-65535.
    assert!(!ok(&rule("a.example.com", "b", 0, &[])));
    assert!(!ok(&rule("a.example.com", "b", 65536, &[])));
    assert!(ok(&rule("a.example.com", "b", 65535, &[])));
    // Destination host.
    assert!(ok(&rule("a.example.com", "10.0.0.1", 443, &[])));
    assert!(ok(&rule("a.example.com", "::1", 443, &[])));
    assert!(!ok(&rule("a.example.com", "b c", 443, &[])));
    assert!(!ok(&rule("a.example.com", "b/c", 443, &[])));
    // Header names: lowercase tokens, not framing headers.
    assert!(!ok(&rule("a.example.com", "b", 443, &[("X-A", "v")])));
    assert!(!ok(&rule("a.example.com", "b", 443, &[("x a", "v")])));
    assert!(!ok(&rule("a.example.com", "b", 443, &[("x:a", "v")])));
    for reserved in
        ["host", "content-length", "transfer-encoding", "connection", "upgrade", "proxy-x"]
    {
        assert!(!ok(&rule("a.example.com", "b", 443, &[(reserved, "v")])), "{reserved}");
    }
    // Header values: no CR/LF, at most 4096 bytes.
    assert!(!ok(&rule("a.example.com", "b", 443, &[("x-a", "v\r\nx-b: w")])));
    assert!(!ok(&rule("a.example.com", "b", 443, &[("x-a", "v\n")])));
    assert!(ok(&rule("a.example.com", "b", 443, &[("x-a", &"v".repeat(4096))])));
    assert!(!ok(&rule("a.example.com", "b", 443, &[("x-a", &"v".repeat(4097))])));
}

#[test]
fn a_refusal_never_quotes_a_header_value() {
    let e = rule("a.example.com", "b", 443, &[("x-a", "secret-token\n")]).validate().unwrap_err();
    assert!(!e.contains("secret-token"), "{e}");
    let shown = format!("{:?}", rule("a.example.com", "b", 443, &[("x-a", "secret-token")]));
    assert!(!shown.contains("secret-token") && shown.contains("x-a"), "{shown}");
}

#[test]
fn a_create_holds_at_most_eight_distinct_domains() {
    let many: Vec<EdgeRule> =
        (0..9).map(|i| rule(&format!("d{i}.example.com"), "b", 443, &[])).collect();
    assert!(validate_rules(&many[..8]).is_ok());
    assert!(validate_rules(&many).is_err());
    let twice = vec![rule("a.example.com", "b", 443, &[]), rule("a.example.com", "c", 443, &[])];
    assert!(validate_rules(&twice).is_err());
}

#[test]
fn a_put_replaces_its_domain_and_never_adds_one() {
    let mut rules = vec![rule("a.example.com", "b", 443, &[("x-a", "old")])];
    assert_eq!(put_rule(&mut rules, rule("a.example.com", "b", 443, &[("x-a", "new")])), Ok(true));
    assert_eq!(rules.len(), 1);
    assert_eq!(rules[0].headers["x-a"], "new");
    // A domain the create did not name is a miss, and nothing changes.
    assert_eq!(put_rule(&mut rules, rule("c.example.com", "b", 443, &[])), Ok(false));
    assert_eq!(rules.len(), 1);
    assert_eq!(rules[0].headers["x-a"], "new");
    // An invalid rule is refused before the lookup.
    assert!(put_rule(&mut rules, rule("BAD", "b", 443, &[])).is_err());
}

#[test]
fn an_edge_put_misses_a_vm_or_domain_without_a_rule_and_keeps_nothing() {
    let root = scratch("put-miss");
    let upstream =
        cmux_vault_egress::upstream_tls_with_roots(rustls::RootCertStore::empty()).unwrap();
    let edge = Edge::open_with(&root, Arc::clone(&upstream)).unwrap();
    // No rules at all for this VM.
    assert_eq!(edge.put("vm-a", rule("a.example.com", "b", 443, &[])), Ok(false));
    assert!(edge.rules("vm-a").is_empty());
    assert!(!root.join("edge/rules/vm-a.json").exists());
    edge.set_rules("vm-a", vec![rule("a.example.com", "b", 443, &[("x-a", "old")])]).unwrap();
    assert_eq!(edge.put("vm-a", rule("c.example.com", "b", 443, &[])), Ok(false));
    assert_eq!(edge.rules("vm-a").len(), 1);
    assert_eq!(edge.put("vm-a", rule("a.example.com", "b", 443, &[("x-a", "new")])), Ok(true));
    assert_eq!(edge.rules("vm-a")[0].headers["x-a"], "new");
    // The replacement is what a restart reloads.
    let again = Edge::open_with(&root, upstream).unwrap();
    assert_eq!(again.rules("vm-a")[0].headers["x-a"], "new");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn rewrite_strips_every_guest_copy_and_injects_the_rules() {
    let r = rule("a.example.com", "up.example.com", 443, &[("x-auth", "real"), ("x-team", "t1")]);
    let mut h = HeaderMap::new();
    h.append("x-auth", HeaderValue::from_static("forged-1"));
    h.append("X-Auth", HeaderValue::from_static("forged-2"));
    h.append("x-team", HeaderValue::from_static("other"));
    h.append("x-keep", HeaderValue::from_static("mine"));
    h.insert(header::HOST, HeaderValue::from_static("a.example.com"));
    rewrite_headers(&mut h, &r);
    let all: Vec<_> = h.get_all("x-auth").iter().collect();
    assert_eq!(all, vec![HeaderValue::from_static("real")]);
    assert!(h.get("x-auth").unwrap().is_sensitive());
    assert_eq!(h.get_all("x-team").iter().count(), 1);
    assert_eq!(h["x-team"], "t1");
    assert_eq!(h["x-keep"], "mine");
    assert_eq!(h[header::HOST], "up.example.com");
    let mut h = HeaderMap::new();
    rewrite_headers(&mut h, &rule("a.example.com", "up.example.com", 8443, &[]));
    assert_eq!(h[header::HOST], "up.example.com:8443");
}

#[test]
fn a_connection_is_a_slots_only_from_its_own_addresses() {
    let s = Slot { n: 3 };
    let at = |ip: &str, port: u16| SocketAddr::new(ip.parse().unwrap(), port);
    let (ns, host) = (s.ns_ip(), s.host_ip());
    assert!(from_slot(&s, at(&ns, 40000), at(&host, EDGE_PORT)));
    // Another slot's namespace, the guest's own address, or another local port.
    let other = Slot { n: 4 };
    assert!(!from_slot(&s, at(&other.ns_ip(), 40000), at(&host, EDGE_PORT)));
    assert!(!from_slot(&s, at(&ns, 40000), at(&other.host_ip(), EDGE_PORT)));
    assert!(!from_slot(&s, at("172.16.0.2", 40000), at(&host, EDGE_PORT)));
    assert!(!from_slot(&s, at(&ns, 40000), at(&host, 443)));
}

#[test]
fn the_ca_is_made_once_kept_private_and_reused() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = scratch("ca");
    let first = load_or_make_ca(&dir).unwrap();
    let mode = std::fs::metadata(dir.join("ca.key")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);
    assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    let again = load_or_make_ca(&dir).unwrap();
    assert_eq!(first.pem(), again.pem());
    // A CA kept under another name (the vault egress CA) is not reused.
    let vault = Authority::generate().unwrap();
    write_private(&dir.join("ca.key"), vault.key_pem().as_bytes()).unwrap();
    write_private(&dir.join("ca.pem"), vault.pem().as_bytes()).unwrap();
    let fresh = load_or_make_ca(&dir).unwrap();
    assert_ne!(fresh.pem(), vault.pem());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_leaf_is_minted_for_the_domain_only() {
    let ca = Authority::generate_named(CA_NAME, CA_DAYS).unwrap();
    let config = ca.server_config("coderouter.cmux.internal").unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(pem_der(ca.pem())).unwrap();
    let verifier = rustls::client::WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .unwrap();
    let chain = leaf_of(&config);
    let now = rustls::pki_types::UnixTime::now();
    let name = |n: &str| rustls::pki_types::ServerName::try_from(n.to_owned()).unwrap();
    assert!(
        verifier
            .verify_server_cert(&chain, &[], &name("coderouter.cmux.internal"), &[], now)
            .is_ok()
    );
    assert!(
        verifier
            .verify_server_cert(&chain, &[], &name("platform.cmux.internal"), &[], now)
            .is_err()
    );
}

#[test]
fn the_guest_script_points_each_domain_at_the_gateway() {
    let s = guest_script(&["coderouter.cmux.internal", "platform.cmux.internal"]);
    assert!(
        s.contains("172.16.0.1 coderouter.cmux.internal\n172.16.0.1 platform.cmux.internal\n"),
        "{s}"
    );
    assert!(s.contains(HOSTS_BEGIN) && s.contains(HOSTS_END));
    assert!(s.contains("update-ca-certificates"));
    assert!(s.contains("NODE_EXTRA_CA_CERTS:-/usr/local/share/ca-certificates/cmux-vmd-edge.crt"));
}

#[test]
fn the_guest_script_replaces_its_hosts_block() {
    // Run the hosts part of the script against a copy of /etc/hosts.
    let dir = scratch("hosts");
    let hosts = dir.join("hosts");
    std::fs::write(
        &hosts,
        format!(
            "127.0.0.1 localhost\n{HOSTS_BEGIN}\n172.16.0.1 old.example.com\n{HOSTS_END}\n::1 x\n"
        ),
    )
    .unwrap();
    let script = guest_script(&["new.example.com"]);
    let hosts_part: String = script
        .lines()
        .take_while(|l| !l.starts_with("if command -v update-ca"))
        .collect::<Vec<_>>()
        .join("\n")
        .replace("/etc/.hosts.cmux-vmd.XXXXXX", &format!("{}/.h.XXXXXX", dir.display()))
        .replace("/etc/hosts", &hosts.display().to_string());
    let out = std::process::Command::new("sh").arg("-c").arg(&hosts_part).output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let got = std::fs::read_to_string(&hosts).unwrap();
    assert_eq!(
        got,
        format!(
            "127.0.0.1 localhost\n::1 x\n{HOSTS_BEGIN}\n172.16.0.1 new.example.com\n{HOSTS_END}\n"
        )
    );
    let _ = std::fs::remove_dir_all(&dir);
}

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-vmd-edge-{tag}-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn pem_der(pem: &str) -> rustls::pki_types::CertificateDer<'static> {
    use rustls::pki_types::pem::PemObject as _;
    rustls::pki_types::CertificateDer::from_pem_slice(pem.as_bytes()).unwrap()
}

/// The certificate chain a server config presents (through one in-memory handshake).
fn leaf_of(config: &Arc<rustls::ServerConfig>) -> rustls::pki_types::CertificateDer<'static> {
    let resolver = Arc::clone(&config.cert_resolver);
    // A client hello is needed to ask the resolver; a single-cert resolver ignores it, so make
    // one by driving a real handshake's first flight.
    let mut client_config = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .dangerous()
    .with_custom_certificate_verifier(Arc::new(NoVerify))
    .with_no_client_auth();
    client_config.alpn_protocols = vec![b"http/1.1".to_vec()];
    let mut client = rustls::ClientConnection::new(
        Arc::new(client_config),
        rustls::pki_types::ServerName::try_from("x.example.com").unwrap(),
    )
    .unwrap();
    let mut server = rustls::ServerConnection::new(Arc::clone(config)).unwrap();
    let mut buf = Vec::new();
    client.write_tls(&mut buf).unwrap();
    server.read_tls(&mut buf.as_slice()).unwrap();
    server.process_new_packets().unwrap();
    let _ = resolver;
    let mut out = Vec::new();
    while server.wants_write() {
        server.write_tls(&mut out).unwrap();
    }
    client.read_tls(&mut out.as_slice()).unwrap();
    let _ = client.process_new_packets();
    client.peer_certificates().unwrap()[0].clone().into_owned()
}

#[derive(Debug)]
struct NoVerify;

impl rustls::client::danger::ServerCertVerifier for NoVerify {
    fn verify_server_cert(
        &self,
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &[rustls::pki_types::CertificateDer<'_>],
        _: &rustls::pki_types::ServerName<'_>,
        _: &[u8],
        _: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }
    fn verify_tls13_signature(
        &self,
        _: &[u8],
        _: &rustls::pki_types::CertificateDer<'_>,
        _: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// An upstream on 127.0.0.1 with a certificate for `localhost` from its own CA: `/echo` answers
/// the request's headers, `/sse` sends two events a beat apart, `/ws` switches protocols and
/// echoes bytes. Returns its port and the roots that trust it.
async fn upstream() -> (u16, rustls::RootCertStore) {
    let ca_key = rcgen::KeyPair::generate().unwrap();
    let mut ca_params = rcgen::CertificateParams::new(Vec::<String>::new()).unwrap();
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let ca_cert = ca_params.self_signed(&ca_key).unwrap();
    let issuer = rcgen::Issuer::new(ca_params, ca_key);
    let leaf_key = rcgen::KeyPair::generate().unwrap();
    let leaf = rcgen::CertificateParams::new(vec!["localhost".to_owned()])
        .unwrap()
        .signed_by(&leaf_key, &issuer)
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(ca_cert.der().clone()).unwrap();
    let mut server = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(
        vec![leaf.der().clone()],
        rustls::pki_types::PrivateKeyDer::Pkcs8(leaf_key.serialize_der().into()),
    )
    .unwrap();
    server.alpn_protocols = vec![b"http/1.1".to_vec()];
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let Ok((tcp, _)) = listener.accept().await else { return };
            let acceptor = acceptor.clone();
            tokio::spawn(async move {
                let Ok(tls) = acceptor.accept(tcp).await else { return };
                let service = service_fn(|mut req: Request<Incoming>| async move {
                    let path = req.uri().path().to_owned();
                    let resp: Response<Body> = match path.as_str() {
                        "/sse" => {
                            let events = futures_util::stream::unfold(0u8, |n| async move {
                                let data: &'static [u8] = match n {
                                    0 => b"data: one\n\n",
                                    1 => {
                                        tokio::time::sleep(Duration::from_millis(300)).await;
                                        b"data: two\n\n"
                                    }
                                    _ => return None,
                                };
                                Some((
                                    Ok::<_, hyper::Error>(hyper::body::Frame::data(
                                        Bytes::from_static(data),
                                    )),
                                    n + 1,
                                ))
                            });
                            let body = http_body_util::StreamBody::new(events);
                            let mut r = Response::new(body.boxed());
                            r.headers_mut().insert(
                                header::CONTENT_TYPE,
                                HeaderValue::from_static("text/event-stream"),
                            );
                            r
                        }
                        "/ws" => {
                            let up = hyper::upgrade::on(&mut req);
                            tokio::spawn(async move {
                                let Ok(up) = up.await else { return };
                                let mut io = TokioIo::new(up);
                                let mut buf = [0u8; 64];
                                while let Ok(n) = io.read(&mut buf).await {
                                    if n == 0 || io.write_all(&buf[..n]).await.is_err() {
                                        return;
                                    }
                                }
                            });
                            let mut r =
                                Response::new(Empty::new().map_err(|never| match never {}).boxed());
                            *r.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
                            r.headers_mut()
                                .insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
                            r.headers_mut()
                                .insert(header::UPGRADE, HeaderValue::from_static("websocket"));
                            r
                        }
                        _ => {
                            let mut lines: Vec<String> = req
                                .headers()
                                .iter()
                                .map(|(k, v)| format!("{k}: {}", v.to_str().unwrap_or("?")))
                                .collect();
                            lines.sort();
                            Response::new(
                                Full::new(Bytes::from(lines.join("\n")))
                                    .map_err(|never| match never {})
                                    .boxed(),
                            )
                        }
                    };
                    Ok::<_, Infallible>(resp)
                });
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(tls), service)
                    .with_upgrades()
                    .await;
            });
        }
    });
    (port, roots)
}

/// A guest's TLS connection to the proxy for `sni`, trusting only the host's edge CA.
async fn guest(
    edge: &Arc<Edge>,
    vm: &str,
    sni: &str,
) -> io::Result<tokio_rustls::client::TlsStream<tokio::io::DuplexStream>> {
    let (guest_end, proxy_end) = tokio::io::duplex(64 * 1024);
    let _proxy = tokio::spawn(Arc::clone(edge).connection(vm.to_owned(), proxy_end));
    let mut roots = rustls::RootCertStore::empty();
    roots.add(pem_der(edge.ca_pem())).unwrap();
    let config = cmux_vault_egress::upstream_tls_with_roots(roots)?;
    let name = rustls::pki_types::ServerName::try_from(sni.to_owned()).unwrap();
    TlsConnector::from(config).connect(name, guest_end).await
}

async fn edge_for(port: u16, roots: rustls::RootCertStore) -> (Arc<Edge>, PathBuf) {
    let dir = scratch("proxy");
    let edge =
        Edge::open_with(&dir, cmux_vault_egress::upstream_tls_with_roots(roots).unwrap()).unwrap();
    edge.set_rules(
        "vm-a",
        vec![rule(
            "coderouter.cmux.internal",
            "localhost",
            u32::from(port),
            &[("x-edge-auth", "real-token")],
        )],
    )
    .unwrap();
    edge.set_rules("vm-b", vec![rule("platform.cmux.internal", "localhost", u32::from(port), &[])])
        .unwrap();
    (edge, dir)
}

#[tokio::test]
async fn the_proxy_injects_the_rule_and_strips_forgeries() {
    let (port, roots) = upstream().await;
    let (edge, dir) = edge_for(port, roots).await;
    let tls = guest(&edge, "vm-a", "coderouter.cmux.internal").await.unwrap();
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(tls)).await.unwrap();
    tokio::spawn(conn);
    for _ in 0..2 {
        // Two requests on one connection: the second reuses the upstream.
        let req = Request::get("/echo")
            .header(header::HOST, "coderouter.cmux.internal")
            .header("x-edge-auth", "forged")
            .header("x-mine", "kept")
            .body(Empty::<Bytes>::new())
            .unwrap();
        let resp = send.send_request(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let body = String::from_utf8(resp.into_body().collect().await.unwrap().to_bytes().to_vec())
            .unwrap();
        assert!(body.contains("x-edge-auth: real-token"), "{body}");
        assert!(!body.contains("forged"), "{body}");
        assert!(body.contains("x-mine: kept"), "{body}");
        assert!(body.contains(&format!("host: localhost:{port}")), "{body}");
    }
    // A refreshed token applies to the next request.
    edge.put(
        "vm-a",
        rule("coderouter.cmux.internal", "localhost", u32::from(port), &[("x-edge-auth", "fresh")]),
    )
    .unwrap();
    let req = Request::get("/echo")
        .header(header::HOST, "coderouter.cmux.internal")
        .body(Empty::<Bytes>::new())
        .unwrap();
    let body =
        send.send_request(req).await.unwrap().into_body().collect().await.unwrap().to_bytes();
    assert!(String::from_utf8_lossy(&body).contains("x-edge-auth: fresh"));
    // A Host other than the TLS name is misdirected.
    let req = Request::get("/echo")
        .header(header::HOST, "platform.cmux.internal")
        .body(Empty::<Bytes>::new())
        .unwrap();
    assert_eq!(send.send_request(req).await.unwrap().status(), StatusCode::MISDIRECTED_REQUEST);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_vm_gets_no_tls_for_another_vms_domain() {
    let (port, roots) = upstream().await;
    let (edge, dir) = edge_for(port, roots).await;
    // vm-a's connection naming vm-b's domain gets no certificate at all.
    assert!(guest(&edge, "vm-a", "platform.cmux.internal").await.is_err());
    assert!(guest(&edge, "vm-b", "platform.cmux.internal").await.is_ok());
    assert!(guest(&edge, "vm-c", "coderouter.cmux.internal").await.is_err());
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn the_proxy_streams_sse_as_it_arrives() {
    let (port, roots) = upstream().await;
    let (edge, dir) = edge_for(port, roots).await;
    let tls = guest(&edge, "vm-a", "coderouter.cmux.internal").await.unwrap();
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(tls)).await.unwrap();
    tokio::spawn(conn);
    let req = Request::get("/sse")
        .header(header::HOST, "coderouter.cmux.internal")
        .body(Empty::<Bytes>::new())
        .unwrap();
    let mut body = send.send_request(req).await.unwrap().into_body();
    let started = std::time::Instant::now();
    let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
    assert_eq!(&first[..], b"data: one\n\n");
    assert!(
        started.elapsed() < Duration::from_millis(250),
        "the first event waited for the second"
    );
    let second = body.frame().await.unwrap().unwrap().into_data().unwrap();
    assert_eq!(&second[..], b"data: two\n\n");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn the_proxy_joins_an_upgrade_end_to_end() {
    let (port, roots) = upstream().await;
    let (edge, dir) = edge_for(port, roots).await;
    let tls = guest(&edge, "vm-a", "coderouter.cmux.internal").await.unwrap();
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(tls)).await.unwrap();
    tokio::spawn(conn.with_upgrades());
    let req = Request::get("/ws")
        .header(header::HOST, "coderouter.cmux.internal")
        .header(header::CONNECTION, "upgrade")
        .header(header::UPGRADE, "websocket")
        .body(Empty::<Bytes>::new())
        .unwrap();
    let resp = send.send_request(req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::SWITCHING_PROTOCOLS);
    let mut io = TokioIo::new(hyper::upgrade::on(resp).await.unwrap());
    io.write_all(b"ping").await.unwrap();
    let mut buf = [0u8; 4];
    tokio::time::timeout(Duration::from_secs(5), io.read_exact(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf, b"ping");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn rules_are_kept_private_and_reloaded() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = scratch("keep");
    let roots = {
        let mut r = rustls::RootCertStore::empty();
        r.add(pem_der(Authority::generate().unwrap().pem())).unwrap();
        r
    };
    let upstream = cmux_vault_egress::upstream_tls_with_roots(roots).unwrap();
    let edge = Edge::open_with(&dir, Arc::clone(&upstream)).unwrap();
    edge.set_rules("vm-a", vec![rule("a.example.com", "b", 443, &[("x-a", "t")])]).unwrap();
    let path = dir.join("edge/rules/vm-a.json");
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let again = Edge::open_with(&dir, upstream).unwrap();
    assert_eq!(again.rules("vm-a"), edge.rules("vm-a"));
    assert_eq!(again.ca_pem(), edge.ca_pem());
    again.forget("vm-a");
    assert!(!path.exists() && again.rules("vm-a").is_empty());
    let _ = std::fs::remove_dir_all(&dir);
}

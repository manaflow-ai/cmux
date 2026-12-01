//! The front door end to end on loopback: a fake forward auth (cmux-platform's preview auth
//! answers), a fake guest app, and the ingress proxy between them.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use axum::Router;
use axum::extract::ws::{Message, WebSocketUpgrade};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{any, get};
use cmux_vmd::ingress::{self, Dial, ForwardAuth, Ingress, PutBody, ReloadingCert, VmTarget, Vms};
use futures_util::{SinkExt as _, StreamExt as _};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};

const SECRET: &str = "test-forward-auth-secret-123";

struct OneVm;
impl Vms for OneVm {
    fn lookup(&self, vm_id: &str) -> Option<VmTarget> {
        (vm_id == "vm1").then_some(VmTarget { slot: 1, running: true })
    }
}

/// Every VM port is a loopback port.
struct Loopback;
#[async_trait::async_trait]
impl Dial for Loopback {
    async fn dial(&self, _: &VmTarget, port: u16) -> std::io::Result<TcpStream> {
        TcpStream::connect(("127.0.0.1", port)).await
    }
}

type Seen = Arc<Mutex<Vec<HeaderMap>>>;

async fn serve(app: Router) -> SocketAddr {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    addr
}

/// Answers as previews/Auth.ts does, picked by the `cookie`.
async fn fake_auth(seen: Seen) -> SocketAddr {
    let app = Router::new().route(
        "/auth",
        get(move |h: HeaderMap| {
            let seen = Arc::clone(&seen);
            async move {
                seen.lock().unwrap().push(h.clone());
                if h.get("x-preview-secret").and_then(|v| v.to_str().ok()) != Some(SECRET) {
                    return (StatusCode::UNAUTHORIZED, "no secret").into_response();
                }
                let cookie = h.get("cookie").and_then(|v| v.to_str().ok()).unwrap_or("");
                if cookie.contains("grant=ok") {
                    return (StatusCode::NO_CONTENT, [("x-auth-user", "u_1")], "").into_response();
                }
                if cookie.contains("grant=waking") {
                    return (
                        StatusCode::SERVICE_UNAVAILABLE,
                        [("content-type", "text/html"), ("retry-after", "2")],
                        "<meta http-equiv=refresh content=2>waking",
                    )
                        .into_response();
                }
                axum::response::Response::builder()
                    .status(StatusCode::FOUND)
                    .header("location", "https://cmux.example/login?next=x")
                    .header("set-cookie", "a=1; Path=/")
                    .header("set-cookie", "b=2; Path=/")
                    .header("x-not-passed", "1")
                    .body(axum::body::Body::from("go sign in"))
                    .unwrap()
            }
        }),
    );
    serve(app).await
}

/// Echoes the request's headers; `/ws` is a WebSocket echo; `/stream` streams a body back.
async fn fake_guest() -> SocketAddr {
    let app = Router::new()
        .route(
            "/ws",
            get(|ws: WebSocketUpgrade| async move {
                ws.on_upgrade(|mut s| async move {
                    while let Some(Ok(m)) = s.recv().await {
                        if let Message::Text(t) = m
                            && s.send(Message::Text(format!("echo:{t}").into())).await.is_err()
                        {
                            break;
                        }
                    }
                })
            }),
        )
        .route(
            "/stream",
            any(|body: axum::body::Body| async move {
                axum::body::Body::from_stream(body.into_data_stream())
            }),
        )
        .fallback(|h: HeaderMap| async move {
            let m: BTreeMap<String, String> = h
                .iter()
                .map(|(k, v)| (k.as_str().to_owned(), v.to_str().unwrap_or("").to_owned()))
                .collect();
            axum::Json(m)
        });
    serve(app).await
}

struct Rig {
    front: SocketAddr,
    seen: Seen,
    ing: Arc<Ingress>,
    guest: SocketAddr,
}

async fn rig() -> Rig {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let seen: Seen = Arc::default();
    let auth_addr = fake_auth(Arc::clone(&seen)).await;
    let guest = fake_guest().await;
    let auth = ForwardAuth::new(
        &format!("http://127.0.0.1:{}/auth", auth_addr.port()),
        "x-preview-secret",
        None,
        SECRET,
        &["x-auth-user".to_owned()],
    )
    .unwrap();
    let auths = BTreeMap::from([("preview".to_owned(), auth)]);
    let ing = Ingress::in_memory(auths, Arc::new(OneVm), Arc::new(Loopback)).unwrap();
    ing.put(
        "app.test.dev",
        &PutBody {
            vm_id: "vm1".into(),
            port: guest.port().into(),
            forward_auth_id: "preview".into(),
            if_rule_id: None,
        },
    )
    .unwrap();
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let front = l.local_addr().unwrap();
    tokio::spawn(ingress::serve_plain(l, Arc::clone(&ing)));
    Rig { front, seen, ing, guest }
}

fn client() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

impl Rig {
    fn url(&self, path: &str) -> String {
        format!("http://{}{path}", self.front)
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn allowed_request_reaches_the_guest_with_spoofed_headers_stripped() {
    let r = rig().await;
    let resp = client()
        .get(r.url("/hello?q=1"))
        .header("host", "app.test.dev")
        .header("cookie", "grant=ok")
        .header("origin", "https://app.test.dev")
        .header("x-forwarded-for", "6.6.6.6")
        .header("x-forwarded-host", "evil.dev")
        .header("x-freestyle-tls-rule-id", "spoof")
        .header("x-preview-secret", "client-guess")
        .header("x-auth-user", "admin")
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    let got: BTreeMap<String, String> = resp.json().await.unwrap();
    assert_eq!(got.get("x-forwarded-host").map(String::as_str), Some("app.test.dev"));
    assert_eq!(got.get("x-forwarded-proto").map(String::as_str), Some("https"));
    assert_eq!(got.get("x-forwarded-for").map(String::as_str), Some("127.0.0.1"));
    assert_eq!(
        got.get("x-auth-user").map(String::as_str),
        Some("u_1"),
        "copied from the auth answer"
    );
    assert!(!got.contains_key("x-freestyle-tls-rule-id"));
    assert!(!got.contains_key("x-preview-secret"), "the secret header never reaches the guest");
    assert!(!got.values().any(|v| v.contains(SECRET)));
    assert_eq!(got.get("cookie").map(String::as_str), Some("grant=ok"));

    let seen = r.seen.lock().unwrap();
    let a = seen.last().unwrap();
    let rule = r.ing.get("app.test.dev").unwrap();
    let h = |n: &str| a.get(n).and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    assert_eq!(h("x-forwarded-proto"), "https");
    assert_eq!(h("x-forwarded-host"), "app.test.dev");
    assert_eq!(h("x-forwarded-uri"), "/hello?q=1");
    assert_eq!(h("x-forwarded-method"), "GET");
    assert_eq!(h("x-freestyle-tls-rule-id"), rule.id);
    assert_eq!(h("origin"), "https://app.test.dev");
    assert_eq!(h("x-preview-secret"), SECRET);
}

#[tokio::test(flavor = "multi_thread")]
async fn denied_request_gets_the_auth_redirect_and_never_reaches_the_guest() {
    let r = rig().await;
    let resp = client().get(r.url("/")).header("host", "app.test.dev").send().await.unwrap();
    assert_eq!(resp.status(), 302);
    assert_eq!(resp.headers()["location"], "https://cmux.example/login?next=x");
    let cookies: Vec<_> = resp.headers().get_all("set-cookie").iter().collect();
    assert_eq!(cookies.len(), 2);
    assert!(!resp.headers().contains_key("x-not-passed"));
    assert_eq!(resp.text().await.unwrap(), "go sign in");
}

#[tokio::test(flavor = "multi_thread")]
async fn waking_machine_gets_the_auth_503() {
    let r = rig().await;
    let resp = client()
        .get(r.url("/"))
        .header("host", "app.test.dev")
        .header("cookie", "grant=waking")
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 503);
    assert_eq!(resp.headers()["retry-after"], "2");
    assert_eq!(resp.headers()["content-type"], "text/html");
    assert!(resp.text().await.unwrap().contains("waking"));
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_host_is_404_without_asking_auth() {
    let r = rig().await;
    let resp = client().get(r.url("/")).header("host", "other.test.dev").send().await.unwrap();
    assert_eq!(resp.status(), 404);
    assert!(r.seen.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn bodies_stream_through() {
    let r = rig().await;
    let big = vec![b'x'; 3 * 1024 * 1024];
    let resp = client()
        .post(r.url("/stream"))
        .header("host", "app.test.dev")
        .header("cookie", "grant=ok")
        .body(big.clone())
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    assert_eq!(resp.bytes().await.unwrap().len(), big.len());
}

#[tokio::test(flavor = "multi_thread")]
async fn websocket_echo_through_the_front_door() {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
    let r = rig().await;
    let mut req = format!("ws://{}/ws", r.front).into_client_request().unwrap();
    req.headers_mut().insert("host", "app.test.dev".parse().unwrap());
    req.headers_mut().insert("cookie", "grant=ok".parse().unwrap());
    let (mut ws, resp) = tokio_tungstenite::connect_async(req).await.unwrap();
    assert_eq!(resp.status(), 101);
    ws.send(tokio_tungstenite::tungstenite::Message::Text("hi".into())).await.unwrap();
    let m = ws.next().await.unwrap().unwrap();
    assert_eq!(m.into_text().unwrap().as_str(), "echo:hi");
    let _ = r.guest;
}

#[tokio::test(flavor = "multi_thread")]
async fn tls_serves_the_cert_and_reloads_it_when_the_files_change() {
    let r = rig().await;
    let dir = std::env::temp_dir().join(format!("vmd-ingress-tls-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let (cert_p, key_p) = (dir.join("cert.pem"), dir.join("key.pem"));
    let write = |names: Vec<String>| {
        let c = rcgen::generate_simple_self_signed(names).unwrap();
        std::fs::write(&cert_p, c.cert.pem()).unwrap();
        std::fs::write(&key_p, c.signing_key.serialize_pem()).unwrap();
        c.cert.der().clone()
    };
    let first = write(vec!["app.test.dev".into()]);
    let cert = ReloadingCert::open(&cert_p, &key_p).unwrap();
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(ingress::serve_tls(l, Arc::clone(&r.ing), Arc::clone(&cert)));

    let get = |der: rustls::pki_types::CertificateDer<'static>, sni: &'static str| async move {
        let mut roots = rustls::RootCertStore::empty();
        roots.add(der).unwrap();
        let cfg =
            rustls::ClientConfig::builder().with_root_certificates(roots).with_no_client_auth();
        let conn = tokio_rustls::TlsConnector::from(Arc::new(cfg));
        let tcp = TcpStream::connect(addr).await.unwrap();
        let name = rustls::pki_types::ServerName::try_from(sni).unwrap();
        let mut s = conn.connect(name, tcp).await?;
        s.write_all(b"GET / HTTP/1.1\r\nhost: app.test.dev\r\ncookie: grant=ok\r\nconnection: close\r\n\r\n").await?;
        let mut out = Vec::new();
        let _ = s.read_to_end(&mut out).await;
        Ok::<_, std::io::Error>(String::from_utf8_lossy(&out).into_owned())
    };
    let resp = get(first.clone(), "app.test.dev").await.unwrap();
    assert!(resp.starts_with("HTTP/1.1 200"), "{resp}");

    // A renewed certificate: new files, same paths, no restart.
    std::thread::sleep(std::time::Duration::from_millis(1100));
    let second = write(vec!["app.test.dev".into()]);
    assert!(cert.reload_if_changed());
    assert!(get(first, "app.test.dev").await.is_err(), "the old cert is no longer served");
    let resp = get(second, "app.test.dev").await.unwrap();
    assert!(resp.starts_with("HTTP/1.1 200"), "{resp}");
    std::fs::remove_file(&cert_p).unwrap();
    std::fs::remove_file(&key_p).unwrap();
    std::fs::remove_dir(&dir).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn rules_survive_a_reopen_and_go_with_their_vm() {
    struct Toggle(Mutex<bool>);
    impl Vms for Toggle {
        fn lookup(&self, vm_id: &str) -> Option<VmTarget> {
            (vm_id == "vm1" && *self.0.lock().unwrap())
                .then_some(VmTarget { slot: 1, running: true })
        }
    }
    let _ = rustls::crypto::ring::default_provider().install_default();
    let root = std::env::temp_dir().join(format!("vmd-ingress-root-{}", std::process::id()));
    let auth = || {
        BTreeMap::from([(
            "preview".to_owned(),
            ForwardAuth::new(
                "http://127.0.0.1:9/auth",
                "authorization",
                Some("Bearer"),
                SECRET,
                &[],
            )
            .unwrap(),
        )])
    };
    let vms = Arc::new(Toggle(Mutex::new(true)));
    let ing = Ingress::open(&root, auth(), vms.clone(), Arc::new(Loopback)).unwrap();
    let body = PutBody {
        vm_id: "vm1".into(),
        port: 3000,
        forward_auth_id: "preview".into(),
        if_rule_id: None,
    };
    let a = ing.put("app.test.dev", &body).unwrap();
    drop(ing);
    let ing = Ingress::open(&root, auth(), vms.clone(), Arc::new(Loopback)).unwrap();
    assert_eq!(ing.get("app.test.dev"), Some(a));
    *vms.0.lock().unwrap() = false;
    assert_eq!(ing.sweep(), 1);
    assert_eq!(ing.get("app.test.dev"), None);
    let ing = Ingress::open(&root, auth(), vms, Arc::new(Loopback)).unwrap();
    assert_eq!(ing.get("app.test.dev"), None);
    std::fs::remove_file(root.join("ingress/rules.json")).unwrap();
    std::fs::remove_dir(root.join("ingress")).unwrap();
    std::fs::remove_dir(&root).unwrap();
}

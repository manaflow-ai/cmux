use super::*;
use crate::net::Slot;

fn rule(name: &str, secret_file: PathBuf, slots: Option<Vec<u16>>) -> Rule {
    Rule {
        name: name.into(),
        upstream: "https://api.example.com/v1".into(),
        header: "authorization".into(),
        prefix: "Bearer ".into(),
        secret_file,
        slots,
        model_wait: true,
    }
}

fn secret(dir: &std::path::Path, value: &str) -> PathBuf {
    let p = dir.join("secret");
    std::fs::write(&p, value).unwrap();
    p
}

fn tmpdir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("credproxy-{tag}-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn slot_of_inverts_the_slot_addresses() {
    for n in [0u16, 1, 63, 64, 255, 4096, crate::net::MAX_SLOT] {
        let s = Slot { n };
        assert_eq!(slot_of(s.ns_ip().parse().unwrap()), Some(n), "v4 slot {n}");
        assert_eq!(slot_of(s.ns_ip6().parse().unwrap()), Some(n), "v6 slot {n}");
        assert_eq!(slot_of(s.host_ip().parse().unwrap()), None, "host side {n}");
        assert_eq!(
            slot_of(s.host_ip6().parse().unwrap()),
            None,
            "host side v6 {n}"
        );
    }
    for n in [0u16, 1, 255, crate::net::MAX_SLOT] {
        let s = Slot { n };
        let v4: std::net::Ipv4Addr = s.ns_ip().parse().unwrap();
        assert_eq!(
            slot_of(IpAddr::V6(v4.to_ipv6_mapped())),
            Some(n),
            "v4-mapped slot {n}"
        );
        let h: std::net::Ipv4Addr = s.host_ip().parse().unwrap();
        assert_eq!(
            slot_of(IpAddr::V6(h.to_ipv6_mapped())),
            None,
            "v4-mapped host side {n}"
        );
    }
    for ip in [
        "127.0.0.1",
        "172.16.0.2",
        "10.200.0.2",
        "fd00:cafe::2",
        "::1",
        "::ffff:127.0.0.1",
    ] {
        assert_eq!(slot_of(ip.parse().unwrap()), None, "{ip}");
    }
}

#[test]
fn rules_validate() {
    let ok = r#"{"rules":[{"name":"git","upstream":"https://git.example.com/api","header":"authorization","secret_file":"/x"}]}"#;
    assert_eq!(Rules::parse(ok).unwrap().rules.len(), 1);
    for (bad, why) in [
        (
            r#"{"rules":[{"name":"g","upstream":"http://git.example.com","header":"a","secret_file":"/x"}]}"#,
            "plain http",
        ),
        (
            r#"{"rules":[{"name":"g","upstream":"http://127.0.0.1:9","header":"a","secret_file":"/x"},{"name":"g","upstream":"https://a.example","header":"a","secret_file":"/x"}]}"#,
            "twice",
        ),
        (
            r#"{"rules":[{"name":"a/b","upstream":"https://a.example","header":"a","secret_file":"/x"}]}"#,
            "name",
        ),
        (
            r#"{"rules":[{"name":"g","upstream":"https://a.example","header":"host","secret_file":"/x"}]}"#,
            "host header",
        ),
        (
            r#"{"rules":[{"name":"g","upstream":"https://a.example","header":"bad header","secret_file":"/x"}]}"#,
            "header",
        ),
        (
            r#"{"rules":[{"name":"g","upstream":"https://a.example/?k=v","header":"a","secret_file":"/x"}]}"#,
            "query",
        ),
    ] {
        assert!(Rules::parse(bad).is_err(), "{why}");
    }
}

#[test]
fn plan_adds_the_credential_and_drops_the_guests() {
    let dir = tmpdir("plan");
    let p = Proxy::with_peer_slot(
        Rules {
            rules: vec![rule("git", secret(&dir, "s3cret\n"), Some(vec![7]))],
        },
        |_| Some(7),
    )
    .unwrap();
    let mut guest = HeaderMap::new();
    guest.insert("authorization", "Bearer guest-own".parse().unwrap());
    guest.insert("proxy-authorization", "x".parse().unwrap());
    guest.insert("cookie", "c=1".parse().unwrap());
    guest.insert("host", "evil.example".parse().unwrap());
    guest.insert("accept", "application/json".parse().unwrap());
    let f = p
        .plan(
            "10.201.0.30".parse().unwrap(),
            "/git/repos/a/b?page=2",
            &guest,
        )
        .unwrap();
    assert_eq!(
        f.url.as_str(),
        "https://api.example.com/v1/repos/a/b?page=2"
    );
    assert_eq!(f.headers.get_all("authorization").iter().count(), 1);
    assert_eq!(f.headers["authorization"], "Bearer s3cret");
    assert!(f.headers["authorization"].is_sensitive());
    assert_eq!(f.headers["accept"], "application/json");
    for gone in ["proxy-authorization", "cookie", "host"] {
        assert!(f.headers.get(gone).is_none(), "{gone}");
    }
}

#[test]
fn plan_refuses() {
    let dir = tmpdir("refuse");
    let s = secret(&dir, "s3cret");
    let p = Proxy::with_peer_slot(
        Rules {
            rules: vec![
                rule("git", s, Some(vec![7])),
                rule("gone", dir.join("missing"), None),
            ],
        },
        |ip| slot_of(ip).or(if ip.is_loopback() { Some(9) } else { None }),
    )
    .unwrap();
    let h = HeaderMap::new();
    let guest7: IpAddr = Slot { n: 7 }.ns_ip().parse().unwrap();
    let cases: &[(IpAddr, &str, StatusCode)] = &[
        (
            "192.0.2.1".parse().unwrap(),
            "/git/x",
            StatusCode::FORBIDDEN,
        ),
        (
            "127.0.0.1".parse().unwrap(),
            "/git/x",
            StatusCode::FORBIDDEN,
        ),
        (guest7, "/nope/x", StatusCode::NOT_FOUND),
        (guest7, "/git/../../etc", StatusCode::BAD_REQUEST),
        (guest7, "/git/a/%2e%2e/b", StatusCode::BAD_REQUEST),
        (guest7, "/git/a%2fb", StatusCode::BAD_REQUEST),
        (guest7, "/gone/x", StatusCode::BAD_GATEWAY),
    ];
    for (ip, target, want) in cases {
        let r = p.plan(*ip, target, &h).unwrap_err();
        assert_eq!(r.status, *want, "{ip} {target}: {}", r.message);
        assert!(!r.message.contains("s3cret"), "{target} leaks the secret");
    }
    assert!(p.plan(guest7, "/git/x", &h).is_ok());
}

#[tokio::test]
async fn forwards_end_to_end_without_following_redirects() {
    use axum::routing::get;
    let upstream = Router::new()
        .route(
            "/api/echo",
            get(|h: HeaderMap| async move {
                let auth = h
                    .get("authorization")
                    .map(|v| v.to_str().unwrap().to_owned());
                let cookie = h.get("cookie").is_some();
                axum::Json(serde_json::json!({"auth": auth, "cookie": cookie}))
            }),
        )
        .route(
            "/api/away",
            get(|| async {
                (
                    StatusCode::FOUND,
                    [("location", "https://elsewhere.example/")],
                    "",
                )
            }),
        );
    let ul = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let uaddr = ul.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(ul, upstream).await.unwrap() });

    let dir = tmpdir("e2e");
    let mut r = rule("svc", secret(&dir, "tok-1"), None);
    r.upstream = format!("http://{uaddr}/api");
    let proxy = Proxy::with_peer_slot(Rules { rules: vec![r] }, |_| Some(3)).unwrap();
    let pl = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let paddr = pl.local_addr().unwrap();
    tokio::spawn(serve(pl, proxy));

    let c = cmux_egress::client_builder("cmux_vmd::credproxy::test")
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap();
    let got: serde_json::Value = c
        .get(format!("http://{paddr}/svc/echo"))
        .header("authorization", "Bearer guest")
        .header("cookie", "a=b")
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        got,
        serde_json::json!({"auth": "Bearer tok-1", "cookie": false})
    );

    // A rotation takes effect on the next request.
    std::fs::write(dir.join("secret"), "tok-2").unwrap();
    let got: serde_json::Value = c
        .get(format!("http://{paddr}/svc/echo"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(got["auth"], "Bearer tok-2");

    let away = c
        .get(format!("http://{paddr}/svc/away"))
        .send()
        .await
        .unwrap();
    assert_eq!(away.status(), StatusCode::FOUND);
    assert_eq!(away.headers()["location"], "https://elsewhere.example/");

    let missing = c
        .get(format!("http://{paddr}/other/x"))
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), StatusCode::NOT_FOUND);
}

/// Records begin/end per slot, and whether the upstream saw the request between them.
struct Recorder {
    log: std::sync::Mutex<Vec<String>>,
}

#[async_trait::async_trait]
impl WaitHook for Recorder {
    async fn begin(&self, slot: u16) {
        self.log.lock().unwrap().push(format!("begin {slot}"));
    }
    async fn end(&self, slot: u16) {
        self.log.lock().unwrap().push(format!("end {slot}"));
    }
}

/// A model rule's call is bracketed by begin and end around the upstream call, end before
/// the reply reaches the guest; a rule marked `model_wait: false` and a refused call are not.
#[tokio::test]
async fn a_model_call_is_bracketed_by_the_wait_hook() {
    use axum::routing::post;
    let rec = Arc::new(Recorder {
        log: std::sync::Mutex::new(Vec::new()),
    });
    let seen = Arc::clone(&rec);
    let upstream = Router::new().route(
        "/api/turn",
        post(move || {
            let seen = Arc::clone(&seen);
            async move {
                seen.log.lock().unwrap().push("upstream".into());
                "reply"
            }
        }),
    );
    let ul = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let uaddr = ul.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(ul, upstream).await.unwrap() });

    let dir = tmpdir("hook");
    let mut model = rule("model", secret(&dir, "k"), None);
    model.upstream = format!("http://{uaddr}/api");
    let mut git = rule("git", secret(&dir, "k"), None);
    git.upstream = format!("http://{uaddr}/api");
    git.model_wait = false;
    let proxy = Proxy::with_peer_slot(
        Rules {
            rules: vec![model, git],
        },
        |_| Some(5),
    )
    .unwrap()
    .with_hook(Arc::clone(&rec) as Arc<dyn WaitHook>);
    let pl = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let paddr = pl.local_addr().unwrap();
    tokio::spawn(serve(pl, proxy));
    let c = cmux_egress::client_builder("cmux_vmd::credproxy::test")
        .build()
        .unwrap();

    let body = c
        .post(format!("http://{paddr}/model/turn"))
        .send()
        .await
        .unwrap();
    assert_eq!(
        rec.log.lock().unwrap().clone(),
        ["begin 5", "upstream", "end 5"]
    );
    assert_eq!(body.text().await.unwrap(), "reply");

    rec.log.lock().unwrap().clear();
    c.post(format!("http://{paddr}/git/turn"))
        .send()
        .await
        .unwrap();
    assert_eq!(rec.log.lock().unwrap().clone(), ["upstream"]);

    rec.log.lock().unwrap().clear();
    let missing = c
        .post(format!("http://{paddr}/nope/turn"))
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), StatusCode::NOT_FOUND);
    assert!(rec.log.lock().unwrap().is_empty());
}

#[test]
fn model_wait_defaults_on() {
    let r = Rules::parse(
        r#"{"rules":[{"name":"m","upstream":"https://x.example","header":"authorization","secret_file":"/s"}]}"#,
    )
    .unwrap();
    assert!(r.rules[0].model_wait);
}

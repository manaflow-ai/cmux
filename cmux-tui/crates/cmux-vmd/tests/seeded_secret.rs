//! Seeded secrets through cmux-vmd's gate sites (tests/egress_seeded.json): `cmux_vmd::provider`,
//! `cmux_vmd::credproxy` and `cmux_vmd::fleet` each send their secret only where it belongs.

use cmux_egress::capture;
use cmux_tui_machine_protocol::operations::{MachineHandle, MachineProvider as _};
use cmux_vmd::provider::VmdProvider;

#[tokio::test(flavor = "multi_thread")]
async fn the_vmd_token_rides_only_in_authorization() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    capture::install().unwrap();
    let token = "SEEDvmdHostToken-5c31";
    let provider = VmdProvider::new("https://seeded-vmd.cmux.dev", token).unwrap();
    provider.pause(&MachineHandle("seeded-machine".into())).await.unwrap();
    assert_eq!(
        capture::leaks(token),
        ["seeded-vmd.cmux.dev POST /v1/machines/seeded-machine/pause: header authorization"
            .to_owned()]
    );
}

/// Site `cmux_vmd::ingress_auth`: the forward-auth secret rides only in its configured header,
/// to the forward-auth host.
#[tokio::test(flavor = "multi_thread")]
async fn the_forward_auth_secret_rides_only_in_its_header() {
    use std::sync::Arc;

    use cmux_vmd::ingress::{Dial, ForwardAuth, Ingress, Rule, VmTarget, Vms};

    struct NoVms;
    impl Vms for NoVms {
        fn lookup(&self, _: &str) -> Option<VmTarget> {
            None
        }
    }
    struct NoDial;
    #[async_trait::async_trait]
    impl Dial for NoDial {
        async fn dial(&self, _: &VmTarget, _: u16) -> std::io::Result<tokio::net::TcpStream> {
            Err(std::io::Error::other("no"))
        }
    }

    let _ = rustls::crypto::ring::default_provider().install_default();
    capture::install().unwrap();
    let secret = "SEEDforwardAuthSecret-9a7e";
    let auth = ForwardAuth::new(
        "https://seeded-auth.cmux.dev/v1/previews/auth",
        "x-preview-secret",
        None,
        secret,
        &[],
    )
    .unwrap();
    let ing = Ingress::in_memory(Default::default(), Arc::new(NoVms), Arc::new(NoDial)).unwrap();
    let rule = Rule {
        id: "ing_seeded".into(),
        hostname: "app.seeded.dev".into(),
        vm_id: "vm1".into(),
        port: 3000,
        forward_auth_id: "preview".into(),
    };
    let answer =
        ing.ask(&auth, &rule, &http::Method::GET, "/", &http::HeaderMap::new()).await.unwrap();
    assert!(answer.status.is_success());
    assert_eq!(
        capture::leaks(secret),
        ["seeded-auth.cmux.dev GET /v1/previews/auth: header x-preview-secret".to_owned()]
    );
}

/// Site `cmux_vmd::credproxy`: the rule's secret rides only in the upstream's `authorization`
/// header, and the guest's own credential and cookie reach the upstream nowhere.
#[tokio::test(flavor = "multi_thread")]
async fn the_credproxy_secret_rides_only_in_the_upstream_authorization() {
    use cmux_vmd::credproxy::{Proxy, Rule, Rules, serve};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

    let _ = rustls::crypto::ring::default_provider().install_default();
    capture::install().unwrap();
    let secret = "SEEDcredproxySecret-7d42";
    let guest_token = "SEEDguestOwnToken-19ab";
    let guest_cookie = "SEEDguestCookie-e310";
    let dir =
        std::env::temp_dir().join(format!("cmux-vmd-seeded-credproxy-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let secret_file = dir.join("secret");
    std::fs::write(&secret_file, secret).unwrap();
    let rule = Rule {
        name: "git".into(),
        upstream: "https://seeded-credproxy.cmux.dev/api".into(),
        header: "authorization".into(),
        prefix: "Bearer ".into(),
        secret_file,
        slots: None,
        model_wait: true,
    };
    let proxy = Proxy::with_peer_slot(Rules { rules: vec![rule] }, |_| Some(3)).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(serve(listener, proxy));

    // The guest's side, as plain HTTP/1.1 on loopback (not a gated client: it is the guest).
    let mut guest = tokio::net::TcpStream::connect(addr).await.unwrap();
    let ask = format!(
        "POST /git/repos/x?q=1 HTTP/1.1\r\nhost: proxy\r\nauthorization: Bearer {guest_token}\r\n\
         cookie: s={guest_cookie}\r\nproxy-authorization: Basic {guest_token}\r\ncontent-length: 2\r\n\
         connection: close\r\n\r\n{{}}"
    );
    guest.write_all(ask.as_bytes()).await.unwrap();
    let mut answer = String::new();
    guest.read_to_string(&mut answer).await.unwrap();
    assert!(answer.starts_with("HTTP/1.1 200"), "proxy answered {answer:?}");
    assert!(!answer.contains(secret), "the proxy's answer to the guest carries the secret");

    assert_eq!(
        capture::leaks(secret),
        ["seeded-credproxy.cmux.dev POST /api/repos/x?q=1: header authorization".to_owned()]
    );
    assert!(capture::leaks(guest_token).is_empty(), "{:?}", capture::leaks(guest_token));
    assert!(capture::leaks(guest_cookie).is_empty(), "{:?}", capture::leaks(guest_cookie));
}

/// Site `cmux_vmd::fleet`: each host's capacity token rides only in that host's `authorization`
/// header, never to another host of the fleet.
#[tokio::test(flavor = "multi_thread")]
async fn each_fleet_token_rides_only_to_its_own_host() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    capture::install().unwrap();
    let shared = "SEEDfleetSharedToken-a0c7";
    let own = "SEEDfleetOwnToken-4b18";
    let dir = std::env::temp_dir().join(format!("cmux-vmd-seeded-fleet-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let shared_file = dir.join("shared");
    let own_file = dir.join("own");
    std::fs::write(&shared_file, shared).unwrap();
    std::fs::write(&own_file, own).unwrap();
    let args = [
        "fill".to_owned(),
        "--host".to_owned(),
        "h1=https://seeded-fleet-1.cmux.dev".to_owned(),
        "--host".to_owned(),
        format!("h2=https://seeded-fleet-2.cmux.dev@{}", own_file.display()),
        "--token-file".to_owned(),
        shared_file.display().to_string(),
    ];
    // Capture answers `200 {}`, not a capacity record: both hosts read as unplaceable, which is
    // fine; what matters is what was sent.
    cmux_vmd::fleet::run(args).await.unwrap();
    assert_eq!(
        capture::leaks(shared),
        ["seeded-fleet-1.cmux.dev GET /v1/placement: header authorization".to_owned()]
    );
    assert_eq!(
        capture::leaks(own),
        ["seeded-fleet-2.cmux.dev GET /v1/placement: header authorization".to_owned()]
    );
}

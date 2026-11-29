//! Seeded secret through the self-hosted vmd provider (tests/egress_seeded.json, site
//! `cmux_vmd::provider`): the host's bearer token rides only in `authorization`.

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

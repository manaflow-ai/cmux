//! Seeded secret through `cmux_vmd::provider` (tests/egress_seeded.json): the host's bearer
//! token rides only in `authorization`, never in a URL, query or body.

use cmux_tui_machine_protocol::operations::{MachineHandle, MachineProvider as _};
use cmux_vmd::provider::VmdProvider;

#[tokio::test]
async fn the_vmd_token_rides_only_in_authorization() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    cmux_egress::capture::install().unwrap();
    let token = "SEEDvmdHostToken-a37c";
    // A named https host, so the gate sends it to the capture server (a private IP never is).
    let provider = VmdProvider::new("https://vmd.seeded-host.dev:7070", token).unwrap();
    let _ = provider.pause(&MachineHandle("seeded-machine".into())).await;

    let sent = cmux_egress::capture::requests_to("vmd.seeded-host.dev");
    assert!(!sent.is_empty(), "{:?}", cmux_egress::capture::requests());
    let at = cmux_egress::capture::leaks(token);
    assert_eq!(
        at,
        ["vmd.seeded-host.dev POST /v1/machines/seeded-machine/pause: header authorization"]
    );
}

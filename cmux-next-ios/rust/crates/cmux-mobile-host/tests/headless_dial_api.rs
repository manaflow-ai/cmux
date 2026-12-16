//! The link API a headless phone outside this workspace builds against: it is
//! copied into this crate's bins at a shipped commit and dials a Mac the way
//! the app does (register, list Macs, ICE, signaling, `dial::connect`, the
//! `auth` and `daemon` channels, `pairing::challenge_message`). This file
//! makes the same calls, so a change to one of them goes red here, on the
//! pull request, instead of in that dialer's next build. Changing one of these
//! on purpose: change this file and the dialer together.
//!
//! The body is only type-checked; nothing here dials.

use std::time::Instant;

use bytes::Bytes;
use cmux_mobile_host::pairing::challenge_message;
use cmux_mobile_link::api::{ApiClient, DeviceRegistration};
use cmux_mobile_link::{
    Channel, ChannelEvent, DialOptions, LinkConfig, SignalingClient, Timeline, TransportKind,
};

async fn headless_dial(base_url: &str, token: &str, team: &str, device: &str, mac: &str) {
    let api = ApiClient::new(base_url, token);
    let registration = DeviceRegistration /* struct-literal-ok: contract covers all fields */ {
        device_id: device.to_owned(),
        kind: "phone".to_owned(),
        name: "phone".to_owned(),
        team_id: team.to_owned(),
        wg_public_key: None,
        machine_id: None,
        sibling_device_ids: Vec::new(),
        capabilities: Vec::new(),
    };
    let _ = api.register_device(&registration).await;
    if let Ok(macs) = api.macs(team).await {
        let _ = macs.iter().any(|m| m.device_id == mac && m.online);
    }
    let ice_servers = api.ice().await.map(|c| c.ice_servers).unwrap_or_default();
    let options = DialOptions {
        input_lane: true,
        timeline: Timeline::starting_at(Instant::now()),
        ice_servers,
        ..DialOptions::default()
    };
    let Ok(signaling) = SignalingClient::connect(base_url, token, team, device).await else {
        return;
    };
    let dialed = cmux_mobile_link::dial::connect(
        &signaling,
        mac,
        TransportKind::WebRtc,
        &options,
        LinkConfig::default(),
    )
    .await;
    let Ok(connected) = dialed else {
        signaling.close();
        return;
    };
    let _ = format!("{:?}", *connected.path.borrow());
    let link = &connected.link;
    let message = challenge_message(mac, device, "nonce", "identity", "approval", "pair");
    if let Ok(mut channel) = link.open("auth", serde_json::json!({"action": "pair"})).await {
        read(&mut channel).await;
        let _ = channel.send(Bytes::from(message)).await;
        channel.close("done", "").await;
    }
    link.close("done");
    signaling.close();
}

async fn read(channel: &mut Channel) {
    match channel.recv().await {
        Some(ChannelEvent::Data(bytes)) => {
            let _ = bytes.len();
        }
        Some(ChannelEvent::Closed(info)) => {
            let _ = format!("{} {}", info.code, info.reason);
        }
        _ => {}
    }
}

#[test]
fn the_headless_dial_api_still_compiles() {
    // Making the future type-checks the whole body above without running it.
    fn type_checks<F: std::future::Future<Output = ()>>(_: F) {}
    type_checks(headless_dial("", "", "", "", ""));
}

//! A media session that fails while it is still coming up must not leave
//! its peer connection's UDP sockets open.
//!
//! webrtc-rs cannot cancel ICE gathering, and a candidate gathered after the
//! agent closed stays in the closed agent with its socket open. A session
//! given up during setup (the phone's dial timed out, or the peer said `bye`
//! right after the answer) closed its peer connection while gathering was
//! still in flight: on a pair Mac 8 UDP sockets stayed after one "media
//! session failed error=the peer ended the session: timeout" (verdict U,
//! 2026-12-13).
//!
//! One test in its own binary: it counts the process's open files.

use std::time::{Duration, Instant};

use cmux_mobile_link::testing::{FakeOptions, FakeSignaling};
use cmux_mobile_link::{DialOptions, SignalingClient, dial};

fn open_files() -> usize {
    std::fs::read_dir("/dev/fd").map(|dir| dir.count()).unwrap_or(0)
}

/// The count once it stopped moving (closes finish on their own tasks).
async fn settled() -> usize {
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut last = open_files();
    let mut same = 0;
    while Instant::now() < deadline && same < 10 {
        tokio::time::sleep(Duration::from_millis(100)).await;
        let now = open_files();
        same = if now == last { same + 1 } else { 0 };
        last = now;
    }
    last
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_media_dial_given_up_while_gathering_leaves_no_sockets() {
    let server = FakeSignaling::start(FakeOptions::default()).await;
    let phone_id = uuid::Uuid::new_v4().to_string();
    let mac_id = uuid::Uuid::new_v4().to_string();
    let phone = SignalingClient::connect(&server.base_url, "user:alice", "team", &phone_id).await.unwrap();
    // One dial that runs past gathering, so everything lazy is open already.
    let warm =
        DialOptions { include_loopback: true, timeout: Duration::from_millis(300), ..DialOptions::default() };
    assert!(dial::webrtc::dial_media(&phone, &mac_id, "link", &warm).await.is_err());
    let before = settled().await;
    // Nobody answers. The dial's bound sweeps across the moment gathering
    // runs, so some of these close their peer connection in the middle of it.
    for step in 0..80u64 {
        let options = DialOptions {
            include_loopback: true,
            timeout: Duration::from_micros(250 * step),
            ..DialOptions::default()
        };
        assert!(dial::webrtc::dial_media(&phone, &mac_id, "link", &options).await.is_err());
    }
    let after = settled().await;
    assert!(
        after <= before,
        "{} file(s) stayed open after 80 media dials given up during setup ({before} before, {after} after)",
        after.saturating_sub(before)
    );
}

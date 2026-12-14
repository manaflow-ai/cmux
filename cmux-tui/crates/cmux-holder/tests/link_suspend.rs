//! Wire version 6 (RFD 0202): the daemon tells the holder its guest is
//! about to be snapshotted and that it runs again; an older link is not told.

#![cfg(unix)]

use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_holder::client::PendingClient;
use cmux_holder::link::HolderLink;
use cmux_holder::suspend::{Resumed, SuspendNotice, SuspendReason};
use cmux_holder::wire;

const TOKEN: [u8; 32] = [0x44; 32];

mod support;

/// The holder process; killed when the test ends, pass or fail.
struct Held(std::process::Child);

impl Drop for Held {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn holder(prefix: &str) -> (Held, std::path::PathBuf) {
    let socket = support::unique_dir(prefix).join("h.sock");
    let holder = cmux_holder::client::launch(
        std::path::Path::new(env!("CARGO_BIN_EXE_cmux-holder")),
        &socket,
        &TOKEN,
    )
    .unwrap();
    (Held(holder), socket)
}

fn link_at(socket: &std::path::Path, version: u16) -> Arc<HolderLink> {
    let mut pending = PendingClient::hello(socket, &TOKEN, version).unwrap();
    pending.welcomed(&|| Duration::from_secs(10)).unwrap();
    HolderLink::from_pending(pending, Box::new(|_| {})).unwrap().0
}

#[test]
fn a_version_6_holder_answers_the_notice_and_takes_resumed() {
    let (_holder, socket) = holder("cmsu");
    let link = link_at(&socket, wire::VERSION);
    assert_eq!(link.version(), wire::SUSPEND_VERSION);
    for (nonce, reason) in [(1, SuspendReason::Idle), (2, SuspendReason::Move)] {
        let notice = SuspendNotice { nonce, reason, deadline_ms: 10_000 };
        let started = Instant::now();
        assert!(link.suspend_notice(notice).unwrap(), "the holder answers notice {nonce}");
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "the answer does not wait out the deadline"
        );
    }
    let resumed =
        Resumed { paused_ms: 1200, wall_jump_ms: 1150, state_digest: b"sha256:00".to_vec() };
    link.resumed(&resumed).unwrap();
    // The link still works after a RESUMED: the next notice is answered.
    let notice = SuspendNotice { nonce: 3, reason: SuspendReason::Drain, deadline_ms: 10_000 };
    assert!(link.suspend_notice(notice).unwrap());
    assert!(link.is_open());
}

#[test]
fn a_version_5_link_is_not_told() {
    let (_holder, socket) = holder("cmsv");
    let link = link_at(&socket, wire::RING_VERSION);
    assert_eq!(link.version(), wire::RING_VERSION);
    let notice = SuspendNotice { nonce: 9, reason: SuspendReason::Idle, deadline_ms: 10_000 };
    let started = Instant::now();
    assert!(!link.suspend_notice(notice).unwrap(), "an older holder gets no notice");
    assert!(started.elapsed() < Duration::from_secs(1), "and nothing waits for an answer");
    link.resumed(&Resumed { paused_ms: 0, wall_jump_ms: 0, state_digest: Vec::new() }).unwrap();
    assert!(link.is_open());
}

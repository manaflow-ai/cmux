//! Consolidated integration test binary for `cmux-mobile-link`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../build_space.rs"]
mod build_space;
#[path = "../corporate_networks.rs"]
mod corporate_networks;
#[path = "../fast_path.rs"]
mod fast_path;
#[path = "../going_offline.rs"]
mod going_offline;
#[path = "../https_relay.rs"]
mod https_relay;
#[path = "../hybrid.rs"]
mod hybrid;
#[path = "../loopback.rs"]
mod loopback;
#[path = "../mailbox_queue.rs"]
mod mailbox_queue;
#[path = "../media.rs"]
mod media;
#[path = "../media_close_sockets.rs"]
mod media_close_sockets;
#[path = "../roaming.rs"]
mod roaming;
#[path = "../seeded_secret.rs"]
mod seeded_secret;
#[path = "../signaling_pong_wait.rs"]
mod signaling_pong_wait;
#[path = "../stream_ranks.rs"]
mod stream_ranks;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "build_space.rs",
        "corporate_networks.rs",
        "fast_path.rs",
        "going_offline.rs",
        "https_relay.rs",
        "hybrid.rs",
        "key_glass_probe.rs",
        "loopback.rs",
        "mailbox_queue.rs",
        "media.rs",
        "media_close_sockets.rs",
        "roaming.rs",
        "seeded_secret.rs",
        "signaling_pong_wait.rs",
        "stream_ranks.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk
                .insert(path.file_name().expect("file name").to_str().expect("utf-8 file name").to_owned());
        }
    }
    let on_disk_refs: std::collections::BTreeSet<&str> = on_disk.iter().map(String::as_str).collect();
    assert_eq!(
        on_disk_refs, registered,
        "cmux-mobile-link: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}

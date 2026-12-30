//! Consolidated integration test binary for `cmux-mobile-host`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../acpmux_zstd_stream.rs"]
mod acpmux_zstd_stream;
#[path = "../build_space.rs"]
mod build_space;
#[path = "../chat_presence.rs"]
mod chat_presence;
#[path = "../chat_traffic_replay.rs"]
mod chat_traffic_replay;
#[path = "../headless_dial_api.rs"]
mod headless_dial_api;
#[path = "../list_first_after_restart.rs"]
mod list_first_after_restart;
#[path = "../machine_id.rs"]
mod machine_id;
#[path = "../phone_full_rights.rs"]
mod phone_full_rights;
#[path = "../remote_mark.rs"]
mod remote_mark;
#[path = "../seeded_secret.rs"]
mod seeded_secret;
#[path = "../session_exposure.rs"]
mod session_exposure;
#[path = "../side_query_latency.rs"]
mod side_query_latency;
#[path = "../slow_link_daemon_lane.rs"]
mod slow_link_daemon_lane;
#[path = "../standby.rs"]
mod standby;
#[path = "../state_dependent_queries.rs"]
mod state_dependent_queries;
#[path = "../terminal_view_requests.rs"]
mod terminal_view_requests;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "acpmux_zstd_stream.rs",
        "build_space.rs",
        "chat_presence.rs",
        "chat_traffic_replay.rs",
        "headless_dial_api.rs",
        "host.rs",
        "list_first_after_restart.rs",
        "machine_id.rs",
        "phone_full_rights.rs",
        "reliability_matrix.rs",
        "remote_mark.rs",
        "seeded_secret.rs",
        "session_exposure.rs",
        "side_query_latency.rs",
        "slow_link_daemon_lane.rs",
        "standby.rs",
        "state_dependent_queries.rs",
        "terminal_view_requests.rs",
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
        "cmux-mobile-host: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}

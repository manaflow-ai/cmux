// Consolidated integration test harness for `cmux-cloud` (first-party-apps/cloud/server).
// Collapses 26 standalone integration test binaries into 1 so shared `*_common` helpers
// compile once and Cargo links a single test binary instead of 26.

#[path = "../attach_common/mod.rs"]
mod attach_common;
#[path = "../common/mod.rs"]
mod common;
#[path = "../edge_common/mod.rs"]
mod edge_common;
#[path = "../frames_common/mod.rs"]
mod frames_common;
#[path = "../serve_common/mod.rs"]
mod serve_common;
#[path = "../wire_common/mod.rs"]
mod wire_common;

mod carrier_port;
mod carrier_socket;
mod cloud_wire;
mod connect_owner;
mod daemon_files;
mod environments;
mod fault_pause_vm_http;
mod file_ops_async;
mod host_link;
mod lifecycle_dispatch;
mod manifest;
mod op_cancel;
mod open_token;
mod ports_forward;
mod ports_loopback;
mod ports_proxy;
mod relay;
mod rescue_conformance;
mod serve;
mod serve_connect;
mod serve_connect_wait;
mod serve_events;
mod serve_frames;
mod serve_transfer;
mod serve_transfer_cancel;
mod wire_contract;

#[test]
fn every_test_file_in_tests_is_registered() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/it");
    let mut found: Vec<String> = std::fs::read_dir(&dir)
        .expect("read tests/it")
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("rs"))
        .filter_map(|p| p.file_stem().and_then(|s| s.to_str()).map(str::to_owned))
        .filter(|s| s != "main")
        .collect();
    found.sort();
    let expected: Vec<String> = vec![
        "carrier_port".to_owned(),
        "carrier_socket".to_owned(),
        "cloud_wire".to_owned(),
        "connect_owner".to_owned(),
        "daemon_files".to_owned(),
        "environments".to_owned(),
        "fault_pause_vm_http".to_owned(),
        "file_ops_async".to_owned(),
        "host_link".to_owned(),
        "lifecycle_dispatch".to_owned(),
        "manifest".to_owned(),
        "op_cancel".to_owned(),
        "open_token".to_owned(),
        "ports_forward".to_owned(),
        "ports_loopback".to_owned(),
        "ports_proxy".to_owned(),
        "relay".to_owned(),
        "rescue_conformance".to_owned(),
        "serve".to_owned(),
        "serve_connect".to_owned(),
        "serve_connect_wait".to_owned(),
        "serve_events".to_owned(),
        "serve_frames".to_owned(),
        "serve_transfer".to_owned(),
        "serve_transfer_cancel".to_owned(),
        "wire_contract".to_owned(),
    ];
    assert_eq!(
        found, expected,
        "every .rs file under tests/it/ must be declared in tests/it/main.rs"
    );
}

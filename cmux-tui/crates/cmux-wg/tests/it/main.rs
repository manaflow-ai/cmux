//! Consolidated integration tests for `cmux-wg` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../mesh_support/mod.rs"]
mod mesh_support;

#[path = "../close.rs"]
mod close;
#[path = "../crossed_initiation.rs"]
mod crossed_initiation;
#[path = "../datagrams.rs"]
mod datagrams;
#[path = "../echo_lossy.rs"]
mod echo_lossy;
#[path = "../hold.rs"]
mod hold;
#[path = "../idle.rs"]
mod idle;
#[path = "../kernel_queue.rs"]
mod kernel_queue;
#[path = "../keys_during_upload.rs"]
mod keys_during_upload;
#[path = "../keystrokes_exact.rs"]
mod keystrokes_exact;
#[path = "../lost_initiation.rs"]
mod lost_initiation;
#[path = "../lost_syn.rs"]
mod lost_syn;
#[path = "../mesh.rs"]
mod mesh;
#[path = "../mesh_paths.rs"]
mod mesh_paths;
#[path = "../mesh_retired_key.rs"]
mod mesh_retired_key;
#[path = "../mesh_security.rs"]
mod mesh_security;
#[path = "../multipath.rs"]
mod multipath;
#[path = "../path_mtu.rs"]
mod path_mtu;
#[path = "../receive_buffer.rs"]
mod receive_buffer;
#[path = "../rtt_rise.rs"]
mod rtt_rise;
#[path = "../sack.rs"]
mod sack;
#[path = "../single_path.rs"]
mod single_path;
#[path = "../spray_backlog.rs"]
mod spray_backlog;
#[path = "../stale_ack.rs"]
mod stale_ack;
#[path = "../tail_loss.rs"]
mod tail_loss;
#[path = "../tunnel.rs"]
mod tunnel;
#[path = "../ultra.rs"]
mod ultra;
#[path = "../ultra_auto.rs"]
mod ultra_auto;
#[path = "../ultra_saturated.rs"]
mod ultra_saturated;
#[path = "../upload.rs"]
mod upload;
#[path = "../user_timeout.rs"]
mod user_timeout;
#[path = "../wake.rs"]
mod wake;
#[path = "../watchdog.rs"]
mod watchdog;
#[path = "../zero_window_upload.rs"]
mod zero_window_upload;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = std::fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&tests_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("rs") {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let in_it = main_src.contains(&format!("../{name}"));
            let in_toml = cargo_toml.contains(&format!("tests/{name}"));
            if !in_it && !in_toml {
                missing.push(name.to_owned());
            }
        }
    }
    missing.sort();
    assert!(
        missing.is_empty(),
        "unregistered integration test file(s) in tests/ (add to tests/it/main.rs or [[test]] in Cargo.toml): {missing:?}"
    );
}

//! Consolidated integration tests for `cmux-agent-pane-policy` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../act_as_me.rs"]
mod act_as_me;
#[path = "../agent_pane_tunables.rs"]
mod agent_pane_tunables;
#[path = "../answer_ticket_boundary.rs"]
mod answer_ticket_boundary;
#[path = "../check_frame_op.rs"]
mod check_frame_op;
#[path = "../click_only.rs"]
mod click_only;
#[path = "../context.rs"]
mod context;
#[path = "../ffi.rs"]
mod ffi;
#[path = "../ffi_bench.rs"]
mod ffi_bench;
#[path = "../frame_refusal_parity.rs"]
mod frame_refusal_parity;
#[path = "../gesture_pick.rs"]
mod gesture_pick;
#[path = "../handshake_reply.rs"]
mod handshake_reply;
#[path = "../home_rule.rs"]
mod home_rule;
#[path = "../page_request.rs"]
mod page_request;
#[path = "../parity.rs"]
mod parity;
#[path = "../path_policy.rs"]
mod path_policy;
#[path = "../pull_request.rs"]
mod pull_request;
#[path = "../races.rs"]
mod races;
#[path = "../reply_shapes.rs"]
mod reply_shapes;
#[path = "../session_routing.rs"]
mod session_routing;
#[path = "../socket_alias.rs"]
mod socket_alias;
#[path = "../state_snapshot.rs"]
mod state_snapshot;
#[path = "../swift.rs"]
mod swift;
#[path = "../typescript.rs"]
mod typescript;
#[path = "../unknown_params.rs"]
mod unknown_params;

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

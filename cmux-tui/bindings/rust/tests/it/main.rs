//! Consolidated integration test binary for `cmux-sdk`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[cfg(unix)]
#[path = "../common/mod.rs"]
mod common;

#[path = "../agent_cli_hybrid_capability.rs"]
mod agent_cli_hybrid_capability;
#[path = "../byte_attachment.rs"]
mod byte_attachment;
#[path = "../clean_consumer.rs"]
mod clean_consumer;
#[path = "../conversation_rules.rs"]
mod conversation_rules;
#[path = "../dock_field_capability.rs"]
mod dock_field_capability;
#[path = "../generic_call.rs"]
mod generic_call;
#[path = "../home_conversation.rs"]
mod home_conversation;
#[path = "../layout_rows.rs"]
mod layout_rows;
#[path = "../mock_server.rs"]
mod mock_server;
#[path = "../notification_live.rs"]
mod notification_live;
#[path = "../operation_reachability.rs"]
mod operation_reachability;
#[path = "../palette_usage_live.rs"]
mod palette_usage_live;
#[path = "../quiet_stream.rs"]
mod quiet_stream;
#[path = "../session_list_sync.rs"]
mod session_list_sync;
#[path = "../typed_state_ops.rs"]
mod typed_state_ops;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "agent_cli_hybrid_capability.rs",
        "byte_attachment.rs",
        "byte_attachment_live.rs",
        "capabilities_per_connection_live.rs",
        "clean_consumer.rs",
        "conversation_rules.rs",
        "dock_field_capability.rs",
        "generic_call.rs",
        "home_conversation.rs",
        "home_conversation_live.rs",
        "layout_rows.rs",
        "local_socket_windows.rs",
        "machine_catalog_reads.rs",
        "mock_server.rs",
        "notification_live.rs",
        "operation_reachability.rs",
        "palette_usage_live.rs",
        "quiet_stream.rs",
        "session_list_sync.rs",
        "state_resources_live.rs",
        "typed_state_ops.rs",
        "typed_state_ops_live.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk.insert(
                path.file_name().expect("file name").to_str().expect("utf-8 file name").to_owned(),
            );
        }
    }
    let on_disk_refs: std::collections::BTreeSet<&str> =
        on_disk.iter().map(String::as_str).collect();
    assert_eq!(
        on_disk_refs, registered,
        "cmux-sdk: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}

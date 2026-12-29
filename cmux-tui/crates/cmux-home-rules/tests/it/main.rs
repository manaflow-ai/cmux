//! Consolidated integration tests for `cmux-home-rules` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../bridge_bench.rs"]
mod bridge_bench;
#[path = "../chief_brain_control.rs"]
mod chief_brain_control;
#[path = "../chief_brain_host.rs"]
mod chief_brain_host;
#[path = "../chief_brain_notices.rs"]
mod chief_brain_notices;
#[path = "../chief_brain_watch.rs"]
mod chief_brain_watch;
#[path = "../chief_home_hosted_copy.rs"]
mod chief_home_hosted_copy;
#[path = "../chief_home_migration.rs"]
mod chief_home_migration;
#[path = "../chief_home_moves.rs"]
mod chief_home_moves;
#[path = "../chief_home_records.rs"]
mod chief_home_records;
#[path = "../chief_home_resolve.rs"]
mod chief_home_resolve;
#[path = "../chief_settings_avatar.rs"]
mod chief_settings_avatar;
#[path = "../chief_settings_avatar_uploads.rs"]
mod chief_settings_avatar_uploads;
#[path = "../chief_settings_card.rs"]
mod chief_settings_card;
#[path = "../chief_settings_connections.rs"]
mod chief_settings_connections;
#[path = "../chief_settings_ops.rs"]
mod chief_settings_ops;
#[path = "../cloud_home.rs"]
mod cloud_home;
#[path = "../cloud_link.rs"]
mod cloud_link;
#[path = "../cloud_source.rs"]
mod cloud_source;
#[path = "../compose_directory_step.rs"]
mod compose_directory_step;
#[path = "../compose_directory_swift.rs"]
mod compose_directory_swift;
#[path = "../compose_draft.rs"]
mod compose_draft;
#[path = "../compose_field_layout.rs"]
mod compose_field_layout;
#[path = "../compose_group.rs"]
mod compose_group;
#[path = "../compose_routing.rs"]
mod compose_routing;
#[path = "../computer_lease.rs"]
mod computer_lease;
#[path = "../dock_chief.rs"]
mod dock_chief;
#[path = "../dock_chief_sidebar.rs"]
mod dock_chief_sidebar;
#[path = "../dock_home.rs"]
mod dock_home;
#[path = "../dock_pins.rs"]
mod dock_pins;
#[path = "../dock_teleport_chip.rs"]
mod dock_teleport_chip;
#[path = "../gh_lease.rs"]
mod gh_lease;
#[path = "../inbox_actions.rs"]
mod inbox_actions;
#[path = "../inbox_parity.rs"]
mod inbox_parity;
#[path = "../inbox_source.rs"]
mod inbox_source;
#[path = "../mapping_cloud.rs"]
mod mapping_cloud;
#[path = "../mapping_core.rs"]
mod mapping_core;
#[path = "../mapping_inbox.rs"]
mod mapping_inbox;
#[path = "../mapping_live.rs"]
mod mapping_live;
#[path = "../mapping_source.rs"]
mod mapping_source;
#[path = "../op_cost.rs"]
mod op_cost;
#[path = "../op_table.rs"]
mod op_table;
#[path = "../wave92_parity.rs"]
mod wave92_parity;
#[path = "../welcome_home.rs"]
mod welcome_home;
#[path = "../welcome_intro.rs"]
mod welcome_intro;
#[path = "../welcome_memory.rs"]
mod welcome_memory;
#[path = "../welcome_script.rs"]
mod welcome_script;
#[path = "../welcome_views.rs"]
mod welcome_views;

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

//! Consolidated integration tests for `cmux-config` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../app_ops_home_table.rs"]
mod app_ops_home_table;
#[path = "../background_memory.rs"]
mod background_memory;
#[path = "../background_placement.rs"]
mod background_placement;
#[path = "../background_recents.rs"]
mod background_recents;
#[path = "../choice_or_url.rs"]
mod choice_or_url;
#[path = "../classic_import.rs"]
mod classic_import;
#[path = "../computer_use.rs"]
mod computer_use;
#[path = "../default_sidebar_is_plain.rs"]
mod default_sidebar_is_plain;
#[path = "../dev_build_own_settings_defaults.rs"]
mod dev_build_own_settings_defaults;
#[path = "../json_schema.rs"]
mod json_schema;
#[path = "../migrate_once.rs"]
mod migrate_once;
#[path = "../new_tab_app.rs"]
mod new_tab_app;
#[path = "../particles_document.rs"]
mod particles_document;
#[path = "../perf_parity.rs"]
mod perf_parity;
#[path = "../quiet_customize_notices.rs"]
mod quiet_customize_notices;
#[path = "../replaced_keys.rs"]
mod replaced_keys;
#[path = "../restore_explicit_off.rs"]
mod restore_explicit_off;
#[path = "../row_raw.rs"]
mod row_raw;
#[path = "../schema_hash.rs"]
mod schema_hash;
#[path = "../session_worktrees.rs"]
mod session_worktrees;
#[path = "../set_default_removes.rs"]
mod set_default_removes;
#[path = "../settings_edit.rs"]
mod settings_edit;
#[path = "../settings_get_reads_default.rs"]
mod settings_get_reads_default;
#[path = "../settings_history.rs"]
mod settings_history;
#[path = "../settings_page_history.rs"]
mod settings_page_history;
#[path = "../sidebar_row_lines.rs"]
mod sidebar_row_lines;
#[path = "../sidebar_sections.rs"]
mod sidebar_sections;
#[path = "../snapshot_secrets.rs"]
mod snapshot_secrets;
#[path = "../surface_parity.rs"]
mod surface_parity;
#[path = "../theme_slots.rs"]
mod theme_slots;
#[path = "../watch.rs"]
mod watch;
#[path = "../worktree_names.rs"]
mod worktree_names;
#[path = "../youtube_backgrounds.rs"]
mod youtube_backgrounds;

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

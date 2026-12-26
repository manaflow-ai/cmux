//! Consolidated integration tests for `cmux-app-ffi` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../acpmux_client_header.rs"]
mod acpmux_client_header;
#[path = "../acpmux_remote_wire_header.rs"]
mod acpmux_remote_wire_header;
#[path = "../background_ready_header.rs"]
mod background_ready_header;
#[path = "../c_header.rs"]
mod c_header;
#[path = "../chat_markdown_header.rs"]
mod chat_markdown_header;
#[path = "../cookie_sync_header.rs"]
mod cookie_sync_header;
#[path = "../daemon_conn_header.rs"]
mod daemon_conn_header;
#[path = "../daemon_launch_header.rs"]
mod daemon_launch_header;
#[path = "../design_header.rs"]
mod design_header;
#[path = "../files_lister_header.rs"]
mod files_lister_header;
#[path = "../health_header.rs"]
mod health_header;
#[path = "../home_header.rs"]
mod home_header;
#[path = "../interactivity_header.rs"]
mod interactivity_header;
#[path = "../keymap_header.rs"]
mod keymap_header;
#[path = "../launch_draft_header.rs"]
mod launch_draft_header;
#[path = "../launch_image_header.rs"]
mod launch_image_header;
#[path = "../launch_record_header.rs"]
mod launch_record_header;
#[path = "../launch_shell_header.rs"]
mod launch_shell_header;
#[path = "../layout_cache_header.rs"]
mod layout_cache_header;
#[path = "../pane_pictures_header.rs"]
mod pane_pictures_header;
#[path = "../screen_stream_header.rs"]
mod screen_stream_header;
#[path = "../screenshots_header.rs"]
mod screenshots_header;
#[path = "../settings_header.rs"]
mod settings_header;
#[path = "../sign_clone_sweep_header.rs"]
mod sign_clone_sweep_header;
#[path = "../system_calendar_header.rs"]
mod system_calendar_header;
#[path = "../terminal_prediction_header.rs"]
mod terminal_prediction_header;
#[path = "../update_prewarm_header.rs"]
mod update_prewarm_header;
#[path = "../updater_header.rs"]
mod updater_header;
#[path = "../wallpaper_header.rs"]
mod wallpaper_header;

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

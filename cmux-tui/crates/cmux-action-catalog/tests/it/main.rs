//! Consolidated integration tests for `cmux-action-catalog` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../action_contract.rs"]
mod action_contract;
#[path = "../agent_chat_reload_key.rs"]
mod agent_chat_reload_key;
#[path = "../app_pane_open.rs"]
mod app_pane_open;
#[path = "../catalog_request.rs"]
mod catalog_request;
#[path = "../chief_picture_rows.rs"]
mod chief_picture_rows;
#[path = "../chief_screen_share_removed.rs"]
mod chief_screen_share_removed;
#[path = "../classic_shortcut_parity.rs"]
mod classic_shortcut_parity;
#[path = "../cloud_desktop_focuses.rs"]
mod cloud_desktop_focuses;
#[path = "../cloud_machine_provider.rs"]
mod cloud_machine_provider;
#[path = "../connected_devices_row.rs"]
mod connected_devices_row;
#[path = "../context_menu_trees.rs"]
mod context_menu_trees;
#[path = "../copy_links.rs"]
mod copy_links;
#[path = "../customize_elements.rs"]
mod customize_elements;
#[path = "../customize_open.rs"]
mod customize_open;
#[path = "../customize_revert.rs"]
mod customize_revert;
#[path = "../deep_link.rs"]
mod deep_link;
#[path = "../deep_link_artifact.rs"]
mod deep_link_artifact;
#[path = "../default_keymap_conflicts.rs"]
mod default_keymap_conflicts;
#[path = "../diff_zoom_rows.rs"]
mod diff_zoom_rows;
#[path = "../documentation_opens_directly.rs"]
mod documentation_opens_directly;
#[path = "../ffi.rs"]
mod ffi;
#[path = "../file_open_on_machine.rs"]
mod file_open_on_machine;
#[path = "../floating_pane_rows.rs"]
mod floating_pane_rows;
#[path = "../hand_built_menus.rs"]
mod hand_built_menus;
#[path = "../helper_rows.rs"]
mod helper_rows;
#[path = "../history_keys.rs"]
mod history_keys;
#[path = "../machine_header_screen_rows.rs"]
mod machine_header_screen_rows;
#[path = "../main_menu_bar.rs"]
mod main_menu_bar;
#[path = "../meet_chief_reopen.rs"]
mod meet_chief_reopen;
#[path = "../menu_bar_load.rs"]
mod menu_bar_load;
#[path = "../menu_bar_trim.rs"]
mod menu_bar_trim;
#[path = "../menu_redesign_guardrail.rs"]
mod menu_redesign_guardrail;
#[path = "../open_last_turn_changes_row.rs"]
mod open_last_turn_changes_row;
#[path = "../pane_move_to_workspace_row.rs"]
mod pane_move_to_workspace_row;
#[path = "../release_workspace_names_row.rs"]
mod release_workspace_names_row;
#[path = "../rename_agent_session_row.rs"]
mod rename_agent_session_row;
#[path = "../run_waits_for_its_work.rs"]
mod run_waits_for_its_work;
#[path = "../screen_sharing_palette.rs"]
mod screen_sharing_palette;
#[path = "../search_chats_leader_chord.rs"]
mod search_chats_leader_chord;
#[path = "../send_selection_to_chief_removed.rs"]
mod send_selection_to_chief_removed;
#[path = "../setup_reopen.rs"]
mod setup_reopen;
#[path = "../shift_cmd_l_new_tab.rs"]
mod shift_cmd_l_new_tab;
#[path = "../sidebar_customization.rs"]
mod sidebar_customization;
#[path = "../status_menus.rs"]
mod status_menus;
#[path = "../stop_sharing_row.rs"]
mod stop_sharing_row;
#[path = "../terminal_theme_removed.rs"]
mod terminal_theme_removed;
#[path = "../update_status.rs"]
mod update_status;
#[path = "../verbose_transcript_row.rs"]
mod verbose_transcript_row;
#[path = "../when_clause.rs"]
mod when_clause;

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

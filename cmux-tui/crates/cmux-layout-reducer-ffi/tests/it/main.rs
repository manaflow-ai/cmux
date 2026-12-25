//! Consolidated integration tests for `cmux-layout-reducer-ffi` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../agent_cursor_typed.rs"]
mod agent_cursor_typed;
#[path = "../agent_cursor_visibility.rs"]
mod agent_cursor_visibility;
#[path = "../auto_archive_ledger.rs"]
mod auto_archive_ledger;
#[path = "../auto_archive_plan.rs"]
mod auto_archive_plan;
#[path = "../auto_namer.rs"]
mod auto_namer;
#[path = "../bookmarks_apply_ffi/cases.rs"]
mod bookmarks_apply;
#[path = "../browser_rules.rs"]
mod browser_rules;
#[path = "../browser_tabs.rs"]
mod browser_tabs;
#[path = "../close_focus_rules.rs"]
mod close_focus_rules;
#[path = "../close_selection.rs"]
mod close_selection;
#[path = "../closed_tabs.rs"]
mod closed_tabs;
#[path = "../cloud_bootstrap_ffi/cases.rs"]
mod cloud_bootstrap;
#[path = "../cloud_config_ffi/cases.rs"]
mod cloud_config;
#[path = "../cloud_handler_ffi/cases.rs"]
mod cloud_handler;
#[path = "../cloud_handoff_ffi/cases.rs"]
mod cloud_handoff;
#[path = "../cloud_hybrid_ffi/cases.rs"]
mod cloud_hybrid;
#[path = "../cloud_machine_ffi/cases.rs"]
mod cloud_machine;
#[path = "../cloud_move_ffi/cases.rs"]
mod cloud_move;
#[path = "../cloud_start_ffi/cases.rs"]
mod cloud_start;
#[path = "../dock_model.rs"]
mod dock_model;
#[path = "../drag_handle.rs"]
mod drag_handle;
#[path = "../drop_rules_ffi/cases.rs"]
mod drop_rules;
#[path = "../empty_workspace.rs"]
mod empty_workspace;
#[path = "../feed_push.rs"]
mod feed_push;
#[path = "../focus_chrome_rules.rs"]
mod focus_chrome_rules;
#[path = "../focus_rules.rs"]
mod focus_rules;
#[path = "../focus_state_rules.rs"]
mod focus_state_rules;
#[path = "../focus_ui.rs"]
mod focus_ui;
#[path = "../focus_ui_creation_hold.rs"]
mod focus_ui_creation_hold;
#[path = "../focus_ui_hold_log.rs"]
mod focus_ui_hold_log;
#[path = "../focus_ui_input.rs"]
mod focus_ui_input;
#[path = "../focus_ui_keys.rs"]
mod focus_ui_keys;
#[path = "../group_hover_summary.rs"]
mod group_hover_summary;
#[path = "../handlers_agentmisc.rs"]
mod handlers_agentmisc;
#[path = "../handlers_close.rs"]
mod handlers_close;
#[path = "../handlers_verbs.rs"]
mod handlers_verbs;
#[path = "../input_handle.rs"]
mod input_handle;
#[path = "../keep_awake_plan.rs"]
mod keep_awake_plan;
#[path = "../keychain_deadline.rs"]
mod keychain_deadline;
#[path = "../layout_geometry.rs"]
mod layout_geometry;
#[path = "../layout_model.rs"]
mod layout_model;
#[path = "../layout_state.rs"]
mod layout_state;
#[path = "../mobile_host.rs"]
mod mobile_host;
#[path = "../new_placement.rs"]
mod new_placement;
#[path = "../new_tab_prefetch.rs"]
mod new_tab_prefetch;
#[path = "../notification_notices_ffi/cases.rs"]
mod notification_notices;
#[path = "../onboarding_ffi/cases.rs"]
mod onboarding;
#[path = "../onboarding_first_run_ffi/cases.rs"]
mod onboarding_first_run;
#[path = "../onboarding_steps_ffi/cases.rs"]
mod onboarding_steps;
#[path = "../optimistic.rs"]
mod optimistic;
#[path = "../pane_close.rs"]
mod pane_close;
#[path = "../pane_drop_zones.rs"]
mod pane_drop_zones;
#[path = "../pane_focus_neighbor.rs"]
mod pane_focus_neighbor;
#[path = "../pane_placement.rs"]
mod pane_placement;
#[path = "../phone.rs"]
mod phone;
#[path = "../registry_store.rs"]
mod registry_store;
#[path = "../scroll.rs"]
mod scroll;
#[path = "../shown_resize.rs"]
mod shown_resize;
#[path = "../sidebar_archive_marks.rs"]
mod sidebar_archive_marks;
#[path = "../sidebar_bridge.rs"]
mod sidebar_bridge;
#[path = "../sidebar_caps.rs"]
mod sidebar_caps;
#[path = "../sidebar_change_failure.rs"]
mod sidebar_change_failure;
#[path = "../sidebar_chat_history.rs"]
mod sidebar_chat_history;
#[path = "../sidebar_doc_listing.rs"]
mod sidebar_doc_listing;
#[path = "../sidebar_doc_target.rs"]
mod sidebar_doc_target;
#[path = "../sidebar_drag_geometry.rs"]
mod sidebar_drag_geometry;
#[path = "../sidebar_edits.rs"]
mod sidebar_edits;
#[path = "../sidebar_face.rs"]
mod sidebar_face;
#[path = "../sidebar_feeds.rs"]
mod sidebar_feeds;
#[path = "../sidebar_geometry.rs"]
mod sidebar_geometry;
#[path = "../sidebar_geometry_keep.rs"]
mod sidebar_geometry_keep;
#[path = "../sidebar_hover_card_rules.rs"]
mod sidebar_hover_card_rules;
#[path = "../sidebar_item_info.rs"]
mod sidebar_item_info;
#[path = "../sidebar_item_order.rs"]
mod sidebar_item_order;
#[path = "../sidebar_launch_order.rs"]
mod sidebar_launch_order;
#[path = "../sidebar_layout_engine.rs"]
mod sidebar_layout_engine;
#[path = "../sidebar_layout_fold.rs"]
mod sidebar_layout_fold;
#[path = "../sidebar_layout_handle.rs"]
mod sidebar_layout_handle;
#[path = "../sidebar_list_rules.rs"]
mod sidebar_list_rules;
#[path = "../sidebar_mirror_batch.rs"]
mod sidebar_mirror_batch;
#[path = "../sidebar_mirror_project.rs"]
mod sidebar_mirror_project;
#[path = "../sidebar_mirror_scale.rs"]
mod sidebar_mirror_scale;
#[path = "../sidebar_mirror_work.rs"]
mod sidebar_mirror_work;
#[path = "../sidebar_model.rs"]
mod sidebar_model;
#[path = "../sidebar_nav.rs"]
mod sidebar_nav;
#[path = "../sidebar_pending_records.rs"]
mod sidebar_pending_records;
#[path = "../sidebar_region_layout.rs"]
mod sidebar_region_layout;
#[path = "../sidebar_region_sections.rs"]
mod sidebar_region_sections;
#[path = "../sidebar_row_content.rs"]
mod sidebar_row_content;
#[path = "../sidebar_row_index.rs"]
mod sidebar_row_index;
#[path = "../sidebar_row_layout.rs"]
mod sidebar_row_layout;
#[path = "../sidebar_row_rules.rs"]
mod sidebar_row_rules;
#[path = "../sidebar_rules.rs"]
mod sidebar_rules;
#[path = "../sidebar_sections.rs"]
mod sidebar_sections;
#[path = "../sidebar_session_tree.rs"]
mod sidebar_session_tree;
#[path = "../sidebar_settle_plan.rs"]
mod sidebar_settle_plan;
#[path = "../tab_discard.rs"]
mod tab_discard;
#[path = "../tab_drag.rs"]
mod tab_drag;
#[path = "../tab_drag_ghost.rs"]
mod tab_drag_ghost;
#[path = "../tab_drag_rules.rs"]
mod tab_drag_rules;
#[path = "../tab_groups.rs"]
mod tab_groups;
#[path = "../tab_layout.rs"]
mod tab_layout;
#[path = "../tab_rules.rs"]
mod tab_rules;
#[path = "../tab_selection.rs"]
mod tab_selection;
#[path = "../tab_strip.rs"]
mod tab_strip;
#[path = "../tasks_preview.rs"]
mod tasks_preview;
#[path = "../window_classic_import.rs"]
mod window_classic_import;
#[path = "../window_close_selection.rs"]
mod window_close_selection;
#[path = "../window_close_selection_settle.rs"]
mod window_close_selection_settle;
#[path = "../window_registry.rs"]
mod window_registry;
mod window_rules;
#[path = "../window_rules_swift_out.rs"]
mod window_rules_swift_out;
#[path = "../window_sidebar_doc_drag.rs"]
mod window_sidebar_doc_drag;
#[path = "../window_sidebar_group_drag.rs"]
mod window_sidebar_group_drag;
#[path = "../window_sidebar_list_drag.rs"]
mod window_sidebar_list_drag;
#[path = "../window_tab_drag_session.rs"]
mod window_tab_drag_session;
#[path = "../window_tab_strip_drag.rs"]
mod window_tab_strip_drag;
#[path = "../window_update_idle.rs"]
mod window_update_idle;
#[path = "../window_workspace_blueprint.rs"]
mod window_workspace_blueprint;
#[path = "../workspace_creation.rs"]
mod workspace_creation;
#[path = "../workspace_naming.rs"]
mod workspace_naming;
#[path = "../workspace_port_links.rs"]
mod workspace_port_links;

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

//! Consolidated integration test harness for `optchat-chief`.
//!
//! Consolidates standalone `tests/*.rs` files into one binary so `cargo test --no-run`
//! and `cargo clippy --all-targets` compile `tests/common/mod.rs` and link the crate once
//! instead of once per file. Files pinned by CI `--test` (including `eval_*`), mutating
//! process env/cwd, owning nested submodules, or carrying crate-level `#![...]` attributes
//! keep standalone `[[test]]` entries in `Cargo.toml`.

#[path = "../common/mod.rs"]
mod common;

#[allow(dead_code)]
#[path = "../exe/mod.rs"]
mod exe;

#[allow(dead_code)]
#[path = "../live_grants/mod.rs"]
mod live_grants;

#[allow(dead_code)]
#[path = "../real_python/mod.rs"]
mod real_python;

#[path = "../acpmux_daemon_switch.rs"]
mod acpmux_daemon_switch;
#[path = "../acpmux_peer.rs"]
mod acpmux_peer;
#[cfg(target_os = "macos")]
#[path = "../acpmux_peer_moved.rs"]
mod acpmux_peer_moved;
#[path = "../acpmux_prompt_outcome.rs"]
mod acpmux_prompt_outcome;
#[path = "../acpmux_restart_cut.rs"]
mod acpmux_restart_cut;
#[path = "../acpmux_session_info.rs"]
mod acpmux_session_info;
#[path = "../acpmux_socket.rs"]
mod acpmux_socket;
#[path = "../acpmux_supervised.rs"]
mod acpmux_supervised;
#[path = "../acpmux_wire.rs"]
mod acpmux_wire;
#[path = "../activity_labels.rs"]
mod activity_labels;
#[path = "../adoption_skill.rs"]
mod adoption_skill;
#[path = "../agent_memory.rs"]
mod agent_memory;
#[path = "../agent_session_teleport_skill.rs"]
mod agent_session_teleport_skill;
#[path = "../analytics.rs"]
mod analytics;
#[path = "../approval_display_tags.rs"]
mod approval_display_tags;
#[path = "../approval_gates.rs"]
mod approval_gates;
#[path = "../auth_escalation.rs"]
mod auth_escalation;
#[path = "../auth_escalation_brain.rs"]
mod auth_escalation_brain;
#[path = "../auto_mode_local_classifier.rs"]
mod auto_mode_local_classifier;
#[path = "../automations.rs"]
mod automations;
#[path = "../backup.rs"]
mod backup;
#[path = "../binary_replaced.rs"]
mod binary_replaced;
#[path = "../carried_steer.rs"]
mod carried_steer;
#[path = "../channels_daemon.rs"]
mod channels_daemon;
#[path = "../chat_delete.rs"]
mod chat_delete;
#[path = "../chat_transcript.rs"]
mod chat_transcript;
#[path = "../chief_continue_retry.rs"]
mod chief_continue_retry;
#[path = "../chief_inbox.rs"]
mod chief_inbox;
#[path = "../chief_media.rs"]
mod chief_media;
#[path = "../chief_move.rs"]
mod chief_move;
#[path = "../chief_move_return.rs"]
mod chief_move_return;
#[path = "../chief_permission_mode.rs"]
mod chief_permission_mode;
#[path = "../chief_start_stall.rs"]
mod chief_start_stall;
#[path = "../chief_start_wait.rs"]
mod chief_start_wait;
#[path = "../chief_turn_retry.rs"]
mod chief_turn_retry;
#[path = "../chief_turn_tools.rs"]
mod chief_turn_tools;
#[path = "../chief_two_workspace_kinds.rs"]
mod chief_two_workspace_kinds;
#[path = "../chief_watch.rs"]
mod chief_watch;
#[path = "../chiefs_daemon.rs"]
mod chiefs_daemon;
#[path = "../ci_landing_skills.rs"]
mod ci_landing_skills;
#[path = "../claude_shim.rs"]
mod claude_shim;
#[path = "../cloud.rs"]
mod cloud;
#[path = "../cloud_app_tools.rs"]
mod cloud_app_tools;
#[allow(clippy::result_large_err)]
#[path = "../cloud_pair.rs"]
mod cloud_pair;
#[path = "../cloud_subagents.rs"]
mod cloud_subagents;
#[path = "../cloud_tick_idle.rs"]
mod cloud_tick_idle;
#[path = "../cloud_workspace.rs"]
mod cloud_workspace;
#[path = "../cmux_views_skill.rs"]
mod cmux_views_skill;
#[path = "../compactor_bound.rs"]
mod compactor_bound;
#[path = "../compactor_leftovers.rs"]
mod compactor_leftovers;
#[path = "../compactor_morph.rs"]
mod compactor_morph;
#[path = "../compactor_name_taken.rs"]
mod compactor_name_taken;
#[path = "../compactor_single_flight.rs"]
mod compactor_single_flight;
#[path = "../compactor_stuck_notice.rs"]
mod compactor_stuck_notice;
#[path = "../compactor_warm.rs"]
mod compactor_warm;
#[path = "../coordinator_contact.rs"]
mod coordinator_contact;
#[path = "../corpus.rs"]
mod corpus;
#[path = "../crash.rs"]
mod crash;
#[path = "../custom_pane_skill.rs"]
mod custom_pane_skill;
#[path = "../daemon_wire.rs"]
mod daemon_wire;
#[path = "../daemon_workspaces.rs"]
mod daemon_workspaces;
#[path = "../default_chief_keeps_existing.rs"]
mod default_chief_keeps_existing;
#[path = "../default_chief_repo_agnostic.rs"]
mod default_chief_repo_agnostic;
#[path = "../delta_edit.rs"]
mod delta_edit;
#[path = "../dm_daemon.rs"]
mod dm_daemon;
#[path = "../done_marker.rs"]
mod done_marker;
#[path = "../drafts_daemon.rs"]
mod drafts_daemon;
#[path = "../engine_offer.rs"]
mod engine_offer;
#[path = "../engine_presets.rs"]
mod engine_presets;
#[path = "../fake_hold.rs"]
mod fake_hold;
#[path = "../fold_stop_unlogged.rs"]
mod fold_stop_unlogged;
#[path = "../folder_context.rs"]
mod folder_context;
#[path = "../fresh_chief_first_run.rs"]
mod fresh_chief_first_run;
#[path = "../fresh_chief_placement.rs"]
mod fresh_chief_placement;
#[path = "../gateway_health.rs"]
mod gateway_health;
#[path = "../harness.rs"]
mod harness;
#[cfg(unix)]
#[path = "../home_view_daemon.rs"]
mod home_view_daemon;
#[path = "../host_stop.rs"]
mod host_stop;
#[path = "../inspect.rs"]
mod inspect;
#[path = "../kept_session_after_cancel.rs"]
mod kept_session_after_cancel;
#[path = "../kept_turn_session.rs"]
mod kept_turn_session;
#[path = "../landed_told.rs"]
mod landed_told;
#[path = "../link_card_message.rs"]
mod link_card_message;
#[path = "../link_preview.rs"]
mod link_preview;
#[path = "../live.rs"]
mod live;
#[path = "../live_subagent_goal.rs"]
mod live_subagent_goal;
#[path = "../lock.rs"]
mod lock;
#[path = "../loop_guard_hold.rs"]
mod loop_guard_hold;
#[path = "../machine_limits.rs"]
mod machine_limits;
#[path = "../mcp.rs"]
mod mcp;
#[cfg(unix)]
#[path = "../mcp_code_runtime.rs"]
mod mcp_code_runtime;
#[path = "../mcp_hub.rs"]
mod mcp_hub;
#[path = "../memory_edit.rs"]
mod memory_edit;
#[path = "../memory_rebuild_dedupe.rs"]
mod memory_rebuild_dedupe;
#[path = "../memory_rebuild_idle.rs"]
mod memory_rebuild_idle;
#[path = "../memory_redescribe.rs"]
mod memory_redescribe;
#[path = "../mid_turn_message.rs"]
mod mid_turn_message;
#[path = "../model_stop_tool.rs"]
mod model_stop_tool;
#[path = "../native_pane_skill.rs"]
mod native_pane_skill;
#[path = "../native_turn_model.rs"]
mod native_turn_model;
#[path = "../needs_you_feed.rs"]
mod needs_you_feed;
#[path = "../new_group_placement.rs"]
mod new_group_placement;
#[path = "../no_shell_daemon.rs"]
mod no_shell_daemon;
#[path = "../no_team_quirks.rs"]
mod no_team_quirks;
#[path = "../open_items.rs"]
mod open_items;
#[path = "../outbox_fairness.rs"]
mod outbox_fairness;
#[path = "../outcome_ledger.rs"]
mod outcome_ledger;
#[path = "../owner_start_now.rs"]
mod owner_start_now;
#[path = "../owner_stop.rs"]
mod owner_stop;
#[path = "../peer_chiefs.rs"]
mod peer_chiefs;
#[path = "../persistent_ids.rs"]
mod persistent_ids;
#[cfg(unix)]
#[path = "../person_profile.rs"]
mod person_profile;
#[path = "../preset_switch.rs"]
mod preset_switch;
#[path = "../profile_daemon.rs"]
mod profile_daemon;
#[path = "../reaction_wake.rs"]
mod reaction_wake;
#[path = "../replies_reactions.rs"]
mod replies_reactions;
#[path = "../reply_guarantee.rs"]
mod reply_guarantee;
#[path = "../reply_to_report.rs"]
mod reply_to_report;
#[path = "../restart_note_turn.rs"]
mod restart_note_turn;
#[path = "../right_column_prompt.rs"]
mod right_column_prompt;
#[path = "../rights_gate.rs"]
mod rights_gate;
#[path = "../runs_daemon.rs"]
mod runs_daemon;
#[path = "../send_agents_skill.rs"]
mod send_agents_skill;
#[path = "../send_attachment_count.rs"]
mod send_attachment_count;
#[path = "../send_command.rs"]
mod send_command;
#[path = "../shared_acpmux.rs"]
mod shared_acpmux;
#[path = "../short_task_close.rs"]
mod short_task_close;
#[path = "../show_after_report.rs"]
mod show_after_report;
#[path = "../spawn_background_start.rs"]
mod spawn_background_start;
#[path = "../spawn_groups_daemon.rs"]
mod spawn_groups_daemon;
#[path = "../spawn_retry.rs"]
mod spawn_retry;
#[path = "../spawn_route_followups.rs"]
mod spawn_route_followups;
#[path = "../spawn_text.rs"]
mod spawn_text;
#[path = "../sr2_family.rs"]
mod sr2_family;
#[path = "../stop_all_edges.rs"]
mod stop_all_edges;
#[path = "../sub_watch.rs"]
mod sub_watch;
#[path = "../subagent_brief_delivered.rs"]
mod subagent_brief_delivered;
#[path = "../subagent_control.rs"]
mod subagent_control;
#[path = "../subagent_goal.rs"]
mod subagent_goal;
#[path = "../subagent_group_top.rs"]
mod subagent_group_top;
#[path = "../subagent_links.rs"]
mod subagent_links;
#[path = "../subagent_peers.rs"]
mod subagent_peers;
#[path = "../subagent_preset_tools.rs"]
mod subagent_preset_tools;
#[path = "../subagent_report_once.rs"]
mod subagent_report_once;
#[path = "../subagent_skills_prompt.rs"]
mod subagent_skills_prompt;
#[path = "../subagent_view.rs"]
mod subagent_view;
#[path = "../subagent_view_noise.rs"]
mod subagent_view_noise;
#[path = "../subagent_waiting.rs"]
mod subagent_waiting;
#[path = "../subagent_watch.rs"]
mod subagent_watch;
#[path = "../subagent_workspace_setting.rs"]
mod subagent_workspace_setting;
#[path = "../toolpack_gdocs.rs"]
mod toolpack_gdocs;
#[path = "../toolpack_mcp.rs"]
mod toolpack_mcp;
#[path = "../toolpacks.rs"]
mod toolpacks;
#[path = "../trace_full_setting.rs"]
mod trace_full_setting;
#[cfg(unix)]
#[path = "../turn_caller_updated_host.rs"]
mod turn_caller_updated_host;
#[path = "../turn_checks.rs"]
mod turn_checks;
#[path = "../turn_compact_window.rs"]
mod turn_compact_window;
#[path = "../turn_fold_subagent.rs"]
mod turn_fold_subagent;
#[path = "../turn_handoff_ledger.rs"]
mod turn_handoff_ledger;
#[path = "../turn_leftovers.rs"]
mod turn_leftovers;
#[path = "../turn_model_route.rs"]
mod turn_model_route;
#[path = "../turn_routing.rs"]
mod turn_routing;
#[path = "../turn_seal_binding.rs"]
mod turn_seal_binding;
#[path = "../turn_survives_lost_acpmux.rs"]
mod turn_survives_lost_acpmux;
#[path = "../upstream_error_agreement.rs"]
mod upstream_error_agreement;
#[path = "../usage.rs"]
mod usage;
#[path = "../usage_limit_move.rs"]
mod usage_limit_move;
#[path = "../usage_limit_pause.rs"]
mod usage_limit_pause;
#[path = "../usage_subagent_attribution.rs"]
mod usage_subagent_attribution;
#[path = "../version_prompt.rs"]
mod version_prompt;
#[path = "../version_tool.rs"]
mod version_tool;
#[path = "../watch_route.rs"]
mod watch_route;
#[path = "../whats_new_skill.rs"]
mod whats_new_skill;
#[path = "../workspace_adoption.rs"]
mod workspace_adoption;
#[path = "../workspace_titles.rs"]
mod workspace_titles;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap();
    let main_rs = std::fs::read_to_string(manifest_dir.join("tests/it/main.rs")).unwrap();
    let env_main_rs = std::fs::read_to_string(manifest_dir.join("tests/it_env/main.rs")).unwrap();
    let eval_main_rs =
        std::fs::read_to_string(manifest_dir.join("tests/eval_suite/main.rs")).unwrap();
    let mut missing = Vec::new();
    for entry in std::fs::read_dir(manifest_dir.join("tests")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let file = path.file_name().unwrap().to_str().unwrap();
        let in_it = main_rs.contains(&format!("../{file}"))
            || env_main_rs.contains(&format!("../{file}"))
            || eval_main_rs.contains(&format!("../{file}"));
        let in_toml = cargo_toml.contains(&format!("tests/{file}"));
        if !in_it && !in_toml {
            missing.push(file.to_string());
        }
    }
    assert!(
        missing.is_empty(),
        "unregistered test file(s) in tests/ (autotests = false): {missing:?}"
    );
}

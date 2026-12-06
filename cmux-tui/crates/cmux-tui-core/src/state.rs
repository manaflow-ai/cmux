//! The workspace-store side of the daemon (plans/cmux-next/OWNERSHIP-PRINCIPLES.md):
//! the v2 state operations and their storage. Workspace identity, ephemeral
//! workspaces, the home workspace (`workspace-kind-v1`), the agent folder, workspace status, progress and log, tab pins, tab state and
//! tab groups, saved tab groups, personal workspace groups, placements and
//! rooms, screen metadata and screen groups, closed history, and window
//! records.
//!
//! Nothing in this tree owns a PTY, a terminal host or a session runtime.
//! Handlers reach layout through [`crate::Mux`] methods and commit through
//! [`commit`], which writes the rows, the replay record and the
//! `session.events` batch in one transaction.

pub mod agent_folder;
#[cfg(test)]
mod agent_folder_tests;
pub mod agent_home_moves;
pub mod agent_message_policy;
pub mod agent_message_release;
pub mod agent_message_schema;
pub mod agent_message_store;
pub mod agent_message_unsend;
pub mod agent_messages;
pub mod agent_start;
pub mod app_workspaces;
pub mod browser_devices;
#[cfg(test)]
mod browser_devices_data_tests;
pub mod browser_devices_ops;
#[cfg(test)]
mod churn_tree_events_tests;
pub mod classic_import_router;
#[cfg(test)]
mod classic_import_tests;
#[cfg(test)]
mod closed_browser_history_tests;
pub mod closed_history;
pub mod closed_history_delete;
pub mod closed_history_privacy;
pub mod closed_history_query;
#[cfg(test)]
mod closed_history_scrub_tests;
pub mod closed_history_store;
#[cfg(test)]
mod closed_history_tests;
#[cfg(test)]
mod closed_layout_tests;
pub mod closed_pane_chain;
#[cfg(test)]
mod closed_pane_chain_tests;
mod closed_pane_split;
#[cfg(test)]
mod closed_relaunch_tests;
mod closed_screen_layout;
mod closed_tab_groups;
#[cfg(test)]
mod command_clear_until_tests;
pub mod command_history_store;
pub mod commit;
pub mod conductor_import_router;
pub mod conductor_import_store;
#[cfg(test)]
mod conductor_import_tests;
pub mod conversation_tabs;
pub mod conversation_tabs_store;
pub mod created_by;
#[cfg(test)]
mod created_by_tests;
pub mod ephemeral_moves;
#[cfg(test)]
mod ephemeral_moves_tests;
pub mod frontend_browser_keys;
#[cfg(test)]
mod group_delete_tests;
#[cfg(test)]
mod group_icon_tests;
#[cfg(test)]
mod group_pin_tests;
#[cfg(test)]
mod group_reuse_tests;
#[cfg(test)]
mod group_update_latency_tests;
pub mod home;
pub mod home_store;
#[cfg(test)]
mod home_tests;
#[cfg(test)]
mod incognito_terminal_tests;
#[cfg(test)]
mod journal_write_budget_tests;
pub mod kept_tab_store;
pub mod kept_tabs;
#[cfg(test)]
mod last_tab_closes_workspace_tests;
#[cfg(test)]
mod last_workspace_closes_space_tests;
pub mod layout_bulk;
#[cfg(test)]
mod layout_bulk_tests;
pub mod layout_sizing;
#[cfg(test)]
mod mixed_order_tests;
#[cfg(test)]
mod new_group_top_tests;
#[cfg(test)]
mod new_workspace_default_top_tests;
#[cfg(test)]
mod new_workspace_top_tests;
pub mod palette_usage;
pub mod palette_usage_ops;
#[cfg(test)]
mod palette_usage_protocol_tests;
pub mod palette_usage_store;
#[cfg(test)]
mod persistent_ids_tests;
pub mod personal;
pub mod personal_order;
pub mod personal_state_store;
pub mod placement_shift;
mod prelude;
pub mod project_sources;
pub mod project_watch;
pub mod projects;
pub mod projects_ops;
pub mod projects_store;
#[cfg(test)]
mod remote_adopt_top_tests;
pub mod remote_terminal_tabs;
pub mod remote_terminal_tabs_store;
#[cfg(test)]
mod reopen_place_tests;
pub mod room_delete;
#[cfg(test)]
mod room_delete_amendment_tests;
#[cfg(test)]
mod room_delete_tests;
pub mod room_emptied;
pub mod router;
#[cfg(test)]
mod screen_group_icon_tests;
pub mod screen_state_store;
pub mod screens;
pub mod sidebar_doc_create;
pub mod sidebar_doc_legacy;
pub mod sidebar_doc_ops;
pub mod sidebar_doc_order;
pub mod sidebar_doc_store;
pub mod sidebar_doc_sync;
pub mod sidebar_doc_workspace_move;
#[cfg(test)]
mod sidebar_doc_workspace_move_tests;
#[cfg(test)]
mod tab_attention_tests;
#[cfg(test)]
mod tab_changed_pin_tests;
pub use cmux_layout_reducer::sidebar_layout;
pub mod sidebar_layout_ops;
#[cfg(test)]
mod sidebar_layout_protocol_tests;
pub mod sidebar_layout_store;
pub mod stash;
#[cfg(test)]
mod stash_member_tests;
#[cfg(test)]
mod stash_protocol_tests;
#[cfg(test)]
mod stash_restore_tests;
pub mod stash_router;
pub mod stash_store;
#[cfg(test)]
mod stash_workspace_tests;
pub mod stash_workspaces;
pub mod status_meta;
pub mod status_owners;
pub mod store;
#[cfg(test)]
mod tab_group_icon_tests;
pub mod tab_state_store;
pub mod tabs;
#[cfg(test)]
mod tests;
pub mod values;
pub mod window_record_store;
pub mod window_records;
pub mod workspace;
pub mod workspace_checklist;
pub mod workspace_checklist_store;
#[cfg(test)]
mod workspace_checklist_tests;
#[cfg(test)]
mod workspace_close_values_tests;
pub mod workspace_extras;
#[cfg(test)]
pub mod workspace_extras_tests;
pub mod workspace_status_store;

pub use home_store::error_code as home_error_code;
pub use personal::PersonalChange;
pub use screens::ScreenChange;
pub use workspace::WorkspaceStatusChange;

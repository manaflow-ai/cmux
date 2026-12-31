//! Session transcripts, subagent trees, write journal, workflows, artifacts, adoption,
//! memory/instructions, mailbox/stash/prompts, and usage/pricing analytics extracted from `acpmux`.

#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]

use serde_json::{Value, json};

pub(crate) use acpmux_claude_stdio as claude_stdio;
#[cfg(test)]
pub(crate) use acpmux_placement::suggestion_gate;
pub(crate) use acpmux_placement::{clock_text, placement, user_settings};
pub(crate) use acpmux_rpc::rpc;
#[cfg(windows)]
pub(crate) use acpmux_store::owner_only;
pub(crate) use acpmux_store::{
    config, context_inventory, git_state, goal, home_fs, hub, no_panic, sha256, store,
};
pub(crate) use cmux_redact::secret_scan;

pub mod adopt_live;
pub mod adopt_replay;
pub mod adopt_tools;
pub mod agent_home;
pub mod artifact_store;
pub mod caller_stats;
pub mod chat_size_fixture;
pub mod cited_memory;
pub mod compose_wake;
pub mod folder_instructions;
pub mod fork_place;
#[cfg(all(unix, any(test, feature = "test-support")))]
pub mod fork_tests;
pub mod generic_goal;
pub mod god_fixture;
pub mod harness_magic_keys;
pub mod journal_replay;
pub mod mailbox;
pub mod memory_inbox;
pub mod perf_trace;
pub mod pricing;
pub mod proc_exit;
pub mod proc_start;
pub mod prompt_cache_env;
pub mod prompt_class;
pub mod prompt_context;
pub mod prompts;
pub mod questions;
pub mod reply_to;
pub mod resume;
pub mod session_identity;
pub mod session_name;
pub mod session_store;
pub mod start_refusals;
pub mod stash;
pub mod stop_continue;
pub mod stop_note;
pub mod subagents;
pub mod time_breakdown;
pub mod todo_tools;
pub mod tool_mentions;
pub mod transcript;
pub mod update_turns;
pub mod usage_insights;
pub mod usage_limit;
pub mod workflow_journal;
pub mod workflow_reply;
pub mod workflow_runs;
pub mod working_set;
pub mod wrap_up_suggestion;
pub mod write_journal;

/// Approximate tokens for text we own. A harness-reported count is always preferred.
pub fn estimated_tokens(text: &str) -> u64 {
    text.chars().count().saturating_add(3).checked_div(4).unwrap_or(0) as u64
}

/// Add `fields` under `_meta.acpmux` of an object, keeping any `_meta` the
/// agent sent.
pub fn merge_mux_meta(v: &mut Value, fields: Value) {
    let Some(obj) = v.as_object_mut() else { return };
    let meta = obj.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    let Some(meta) = meta.as_object_mut() else { return };
    let mux = meta.entry("acpmux").or_insert_with(|| json!({}));
    if !mux.is_object() {
        *mux = json!({});
    }
    // Moved, not cloned: `fields` is ours, and a clone of each value (a record's subagent events) was
    // 310 MB of a 1 GB chat's load-time churn (dhat, `annotate_live`), freed at once.
    if let (Some(dst), Value::Object(src)) = (mux.as_object_mut(), fields) {
        dst.extend(src);
    }
}

#[cfg(test)]
mod fixtures_tests;
#[cfg(test)]
use fixtures_tests::private_tempdir;

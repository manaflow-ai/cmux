//! Claude Code stream-json <-> ACP stdio translator (delegates to [`acpmux_claude_stdio`]).
//!
//! Installs `acpmux`'s runtime hooks (`user_settings`, `bg_hook`, `hook_providers`,
//! `stop_continue`, `gauges`, `catalog`, `model_catalog`, `harness_config`, `home_fs`) and
//! re-exports the translator API so callers inside `acpmux` stay unchanged.

use crate::config::HarnessProfile;
use acpmux_claude_stdio::runtime::{
    BoxFuture, HookProviderSet, LaunchProfile, Runtime, StopContinuation,
};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Once};
use std::time::Duration;

pub use acpmux_claude_stdio::{
    AGENT_NAME, ALLOW_BYPASS_FLAG, BACKGROUND_TASKS, CARRY_HOLD_MAX, DedupeCodexShell,
    EXCLUDE_DYNAMIC_FLAG, FOREGROUND_WORK, HOOK_EVENTS_FLAG, InitSections, LoggedInit,
    MCP_RECONNECT, MCP_SET_SERVERS, MCP_STATUS, MCP_SWAP_BUSY, MODES, OWN_MODE, Outbound,
    PATH_RULES_FEATURE, PERSON_STEER_NOW, PROMPT_BODY_KEPT_UNDER, RECAP, RECAP_OPTION,
    RECAP_PROMPT, RENAME, RENAME_BUSY, RENAME_IN_FLIGHT, RENAME_UNSUPPORTED, SIDE_QUESTION,
    STEER_NO_TURN, STEER_WITHDRAWN, STEP_BY_WATCHDOG, STEP_BY_WATCHDOG_TEXT, STOP_TASK, SpawnPlan,
    TOOL_GATE, Translator, ULTRACODE_OPTION, WARM, agent_transcript, api_error, cache_faults,
    dedupe_enabled_with, has_tool_gate, hook_line_unlogged, is_context_answer, leave_out_bodies,
    leave_out_prompt_bodies, logged_line, logged_line_owned, merge_usage_limits, native_messaging,
    prompt_cache, result_images, settle_write, steers_by_info, takes_effort_at_spawn,
    tool_call_fields, usage_limit_reached,
};

mod usage_limits_compact;
#[cfg(all(test, acpmux_tests_rest))]
mod usage_limits_compact_tests;
pub use usage_limits_compact::usage_limit_reached_compact;

struct AcpmuxStopContinuation(crate::stop_continue::Continuation);

impl StopContinuation for AcpmuxStopContinuation {
    fn on_stop(&mut self, input: &Value, fingerprint: Option<u64>) -> Value {
        self.0.on_stop(input, fingerprint)
    }

    fn turn_ended(&mut self) -> Value {
        self.0.turn_ended().to_json()
    }
}

struct AcpmuxHookProviders(Arc<Vec<crate::hook_providers::Provider>>);

impl HookProviderSet for AcpmuxHookProviders {
    fn add_to_initialize(&self, request: &mut Value) {
        crate::hook_providers::add_to_initialize(request, &self.0);
    }

    fn answer(
        &self,
        name: &str,
        input: Value,
        harness_env: Vec<(String, String)>,
        deadline_for: fn(u64) -> Duration,
    ) -> BoxFuture<'static, Value> {
        let provider = self
            .0
            .iter()
            .find(|p| p.name == name)
            .cloned()
            .or_else(|| crate::hook_providers::find(&crate::config::home(), name));
        let name = name.to_owned();
        let env: BTreeMap<String, String> = provider
            .iter()
            .flat_map(|p| p.env.iter())
            .filter_map(|var| {
                let set = harness_env.iter().rev().find(|(k, _)| k == var).map(|(_, v)| v.clone());
                Some((var.clone(), set.or_else(|| std::env::var(var).ok())?))
            })
            .collect();
        Box::pin(async move {
            match provider {
                Some(provider) => {
                    let bound = deadline_for(provider.timeout_s);
                    crate::hook_providers::answer(&provider, &input, &env, bound).await
                }
                None => {
                    tracing::warn!(%name, "hook provider no longer registered: no decision");
                    serde_json::json!({})
                }
            }
        })
    }
}

struct AcpmuxRuntime;

impl Runtime for AcpmuxRuntime {
    fn read_user_setting(&self, key: &str) -> Option<Value> {
        match crate::user_settings::read() {
            crate::user_settings::Settings::Parsed(doc) => crate::user_settings::value(&doc, key),
            _ => None,
        }
    }

    fn harness_magic_enabled(&self, feature: &str) -> bool {
        crate::harness_magic_keys::enabled(feature)
    }

    fn claude_default_mode(&self, env: &BTreeMap<String, String>) -> Option<String> {
        crate::harness_config::claude_default_mode(&[env])
    }

    fn bundled_claude_models(&self) -> Vec<(String, String)> {
        let catalog = crate::catalog::schema::parse(crate::catalog::BUNDLED.inflate().as_bytes());
        catalog
            .iter()
            .flat_map(|c| &c.harnesses)
            .filter(|h| h.id == "claude")
            .flat_map(|h| &h.models)
            .map(|m| (m.id.clone(), m.short_name.clone()))
            .collect()
    }

    fn canonical_claude_model(&self, value: &str) -> Option<String> {
        crate::model_catalog::bundled_harness("claude")
            .and_then(|entry| crate::model_catalog::canonical_model(&entry, value).ok())
            .filter(|c| c.changed())
            .map(|c| c.model)
    }

    fn hook_answer_missed(&self) {
        crate::gauges::hook_answers().missed();
    }

    fn hook_answer_recorded(&self, elapsed: Duration) {
        crate::gauges::hook_answers().answered(elapsed);
    }

    fn mcp_matcher(&self) -> String {
        crate::bg_hook::mcp_matcher()
    }

    fn tool_hook_pre_matcher_extras(&self) -> Vec<String> {
        let mut out: Vec<String> =
            crate::model_router::SUBAGENT_TOOLS.iter().map(|s| (*s).to_owned()).collect();
        out.push(crate::bg_hook::TASK_STOP_TOOL.to_owned());
        out.push(crate::stop_note::SEND_MESSAGE_TOOL.to_owned());
        out
    }

    fn is_plugin_pre_tool(&self, tool: &str) -> bool {
        tool == "Bash"
            || tool == crate::bg_hook::TASK_STOP_TOOL
            || tool == crate::stop_note::SEND_MESSAGE_TOOL
            || crate::bg_hook::MCP_CALLS.contains(&tool)
            || crate::model_router::SUBAGENT_TOOLS.contains(&tool)
    }

    fn wants_plugin_answer(&self, input: &Value) -> bool {
        input["agent_id"].is_string()
            || (input["hook_event_name"] == "PreToolUse"
                && (input["tool_name"] == "Bash"
                    || input["tool_name"] == crate::bg_hook::TASK_STOP_TOOL
                    || input["tool_name"] == crate::stop_note::SEND_MESSAGE_TOOL))
            || crate::model_router::starts_subagent(input)
    }

    fn plugin_bg_hook_answer(&self, home: PathBuf, session: String, input: Value) -> Option<Value> {
        crate::bg_hook::answer(&home, &session, input)
    }

    fn starts_with_subagent_mark(&self, text: &str) -> bool {
        crate::bg_hook::starts_with_subagent_mark(text)
    }

    fn without_subagent_mark(&self, text: &str) -> String {
        crate::bg_hook::without_subagent_mark(text).to_owned()
    }

    fn stop_continue_enabled(&self) -> bool {
        crate::stop_continue::continue_enabled()
    }

    fn stop_continue_feature(&self) -> &'static str {
        crate::stop_continue::CONTINUE_FEATURE
    }

    fn stop_continue_fingerprint_limit(&self) -> Duration {
        crate::stop_continue::FINGERPRINT_LIMIT
    }

    fn stop_continue_worktree_fingerprint(&self, cwd: &Path) -> Option<u64> {
        crate::stop_continue::worktree_fingerprint(cwd)
    }

    fn stop_continue_repeat_stop(&self, input: &Value) -> Value {
        crate::stop_continue::repeat_stop(input)
    }

    fn new_stop_continuation(&self) -> Box<dyn StopContinuation> {
        Box::new(AcpmuxStopContinuation(crate::stop_continue::Continuation::default()))
    }

    fn hook_provider_callback_prefix(&self) -> &'static str {
        crate::hook_providers::CALLBACK_PREFIX
    }

    fn load_hook_providers(&self) -> Arc<dyn HookProviderSet> {
        Arc::new(AcpmuxHookProviders(Arc::new(crate::hook_providers::load(&crate::config::home()))))
    }

    fn blob_hash(&self, bytes: &[u8]) -> String {
        crate::hub_parts::blob_hash(bytes)
    }

    fn open_rw_nofollow(&self, path: &Path) -> std::io::Result<std::fs::File> {
        crate::home_fs::OpenOptions::new().read(true).write(true).open(path)
    }
}

static ACPMUX_RUNTIME: AcpmuxRuntime = AcpmuxRuntime;
static RUNTIME_INIT: Once = Once::new();

/// Ensure `acpmux`'s runtime hooks are installed in `acpmux-claude-stdio`.
pub fn ensure_runtime() {
    RUNTIME_INIT.call_once(|| acpmux_claude_stdio::runtime::install_runtime(&ACPMUX_RUNTIME));
}

fn launch(profile: &HarnessProfile) -> LaunchProfile<'_> {
    LaunchProfile { argv: &profile.argv, env: &profile.env }
}

pub fn bypass_allowed(profile: &HarnessProfile) -> bool {
    ensure_runtime();
    acpmux_claude_stdio::bypass_allowed(launch(profile))
}

#[allow(clippy::too_many_arguments)]
pub fn spawn_plan(
    profile: &HarnessProfile,
    resume: Option<&str>,
    fork: bool,
    fresh_id: Option<&str>,
    effort: Option<&str>,
    mode: &str,
    model: Option<&str>,
) -> SpawnPlan {
    ensure_runtime();
    acpmux_claude_stdio::spawn_plan(launch(profile), resume, fork, fresh_id, effort, mode, model)
}

pub fn spawn_mode<'a>(profile: &'a HarnessProfile, mode: &'a str) -> &'a str {
    ensure_runtime();
    acpmux_claude_stdio::spawn_mode(launch(profile), mode)
}

pub fn unchosen_mode(profile: &HarnessProfile) -> &'static str {
    ensure_runtime();
    acpmux_claude_stdio::unchosen_mode(launch(profile))
}

pub fn unchosen_mode_given(profile: &HarnessProfile, saved: Option<&str>) -> &'static str {
    ensure_runtime();
    acpmux_claude_stdio::unchosen_mode_given(launch(profile), saved)
}

pub fn models() -> &'static [(String, String)] {
    ensure_runtime();
    acpmux_claude_stdio::models()
}

pub fn model_id(value: &str) -> String {
    ensure_runtime();
    acpmux_claude_stdio::model_id(value)
}

pub(crate) fn dedupe_enabled() -> bool {
    ensure_runtime();
    acpmux_claude_stdio::dedupe_enabled()
}

pub(crate) fn dedupe_enabled_now() -> bool {
    ensure_runtime();
    acpmux_claude_stdio::dedupe_enabled_now()
}

pub(crate) fn dir_rules_enabled() -> bool {
    ensure_runtime();
    acpmux_claude_stdio::dir_rules_enabled()
}

pub(crate) fn path_rules_enabled() -> bool {
    ensure_runtime();
    acpmux_claude_stdio::path_rules_enabled()
}

pub mod prompt_suggestions {
    pub use acpmux_claude_stdio::prompt_suggestions::{
        NO_SUGGESTIONS, OPTION, PERSON_TURN, chat_pick, managed,
    };

    pub fn set_managed(on: Option<bool>) {
        super::ensure_runtime();
        acpmux_claude_stdio::prompt_suggestions::set_managed(on);
    }

    pub fn enabled_in_settings() -> bool {
        super::ensure_runtime();
        acpmux_claude_stdio::prompt_suggestions::enabled_in_settings()
    }
}

pub mod resume_cut {
    pub use acpmux_claude_stdio::resume_cut::env;

    pub fn prepare(path: &std::path::Path) -> std::io::Result<bool> {
        super::ensure_runtime();
        acpmux_claude_stdio::resume_cut::prepare(path)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod context_usage_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod dedupe_prefetch_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod hook_callback_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod logged_bodies_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod unchosen_config_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod workflow_subagent_tests;

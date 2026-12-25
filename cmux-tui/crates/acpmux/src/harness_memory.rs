//! Centralized, overrideable default runtime memory bounds for harnesses spawned by `acpmux`.

use crate::config::HarnessProfile;
use tokio::process::Command;

const MIB: u64 = 1 << 20;

/// Global opt-out env var: truthy values (`1`, `true`, `yes`, `on`) disable all default memory bounds.
pub(crate) const DISABLE_DEFAULT_MEM_LIMITS_ENV: &str = "ACPMUX_DISABLE_DEFAULT_MEM_LIMITS";
/// Node.js / V8 runtime options environment variable.
pub(crate) const NODE_OPTIONS_ENV: &str = "NODE_OPTIONS";
/// Bun / JavaScriptCore simulated RAM size (bytes) controlling GC pacing heuristics.
pub(crate) const BUN_JSC_FORCE_RAM_SIZE_ENV: &str = "BUN_JSC_forceRAMSize";
/// Gemini CLI relaunch switch (prevents self-relaunch with `--max-old-space-size=<50% RAM>`).
pub(crate) const GEMINI_CLI_NO_RELAUNCH_ENV: &str = "GEMINI_CLI_NO_RELAUNCH";

/// Minimum default JS/Bun heap ceiling in MiB on small hosts.
pub(crate) const MIN_JS_HEAP_MIB: u64 = 1024;
/// Maximum default JS/Bun heap ceiling in MiB on large hosts.
pub(crate) const MAX_JS_HEAP_MIB: u64 = 2048;
/// Fallback JS/Bun heap ceiling in MiB when host RAM cannot be queried.
pub(crate) const DEFAULT_JS_HEAP_MIB: u64 = 1536;

/// Runtime memory family of a spawned harness process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HarnessRuntime {
    Go,
    Node,
    GeminiNode,
    Bun,
    NodeAndBun,
    None,
}

/// Classifies a harness launch by its underlying runtime.
pub(crate) fn classify_runtime(
    _name: &str,
    _profile: &HarnessProfile,
    _program: &str,
) -> HarnessRuntime {
    HarnessRuntime::None
}

/// Default JS/Bun heap limit in MiB scaled to host RAM.
pub(crate) fn js_heap_limit_mib(_ram_bytes: Option<u64>) -> u64 {
    let _ = MIB;
    0
}

/// Default `BUN_JSC_forceRAMSize` in bytes scaled to host RAM.
pub(crate) fn bun_force_ram_bytes(_ram_bytes: Option<u64>) -> u64 {
    0
}

/// Whether `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS` in `existing` disables default memory bounds.
pub(crate) fn default_mem_limits_disabled(_existing: &[(String, String)]) -> bool {
    false
}

/// Whether a `NODE_OPTIONS` string already specifies `--max-old-space-size` (or `_` alias).
pub(crate) fn node_options_has_max_old_space_size(_node_options: &str) -> bool {
    false
}

/// Returns the updated `NODE_OPTIONS` value with `--max-old-space-size=<limit_mib>` appended,
/// or `None` if `existing` already sets `--max-old-space-size`.
pub(crate) fn merge_node_options_heap_limit(
    _existing: Option<&str>,
    _limit_mib: u64,
) -> Option<String> {
    None
}

/// Computes default runtime memory env vars for `runtime`, respecting overrides and opt-out.
pub(crate) fn runtime_memory_env(
    _runtime: HarnessRuntime,
    _ram_bytes: Option<u64>,
    _existing: &[(String, String)],
) -> Vec<(&'static str, String)> {
    Vec::new()
}

/// Applies overrideable default runtime memory bounds to `cmd`.
pub(crate) fn apply_runtime_memory_env(
    cmd: &mut Command,
    name: &str,
    profile: &HarnessProfile,
    program: &str,
    inherit_ambient: bool,
) {
    crate::antigravity_memory::apply_go_runtime_env(cmd, name, profile, program, inherit_ambient);
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "harness_memory_tests.rs"]
mod tests;

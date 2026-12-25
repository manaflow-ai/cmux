//! Centralized, overrideable default runtime memory bounds for harnesses spawned by `acpmux`.
//!
//! Multi-tenant Cloud v3 Homes and local Macs can host many concurrent agent harnesses. Left
//! unbounded, managed runtimes (Go, Node.js/V8, Bun/JSC) size their GC headroom to total host
//! RAM and can silently balloon to many gigabytes per process.
//!
//! This module applies conservative, host-RAM-scaled defaults at harness spawn time
//! (`agent/command.rs`):
//!
//! - **Go (`antigravity` / `agy`)**: delegates to [`crate::antigravity_memory::go_runtime_env`]
//!   (`GOMEMLIMIT` scaled to `ram / 16` clamped to `[768 MiB, 1536 MiB]`, `GOGC=50`).
//! - **Node.js / V8 (`pi` / `pi-acp`, `deepseek` / `dsh`, `openclaw`, `github-copilot-cli`,
//!   `prime`, direct `node`/`npx`)**: appends `--max-old-space-size=<mib>` (scaled to `ram / 16`
//!   clamped to `[1024 MiB, 2048 MiB]`, fallback `1536 MiB`) to `NODE_OPTIONS` only when
//!   `NODE_OPTIONS` does not already set `--max-old-space-size` (or `--max_old_space_size`),
//!   preserving any existing unrelated flags verbatim.
//! - **Gemini CLI (`gemini`)**: applies the Node/V8 `NODE_OPTIONS` cap and sets
//!   `GEMINI_CLI_NO_RELAUNCH=true` when unset, because `gemini-cli` otherwise ignores
//!   `NODE_OPTIONS` and relaunches a child `node --max-old-space-size=<50% RAM>` process.
//! - **Dual Node/V8 + Bun/JSC (`claude`, `opencode`, `opencode2`, `openrouter`, `github-copilot`,
//!   `omp` / `oh-my-pi`, `oh-my-opencode`)**: applies both the `NODE_OPTIONS` cap (covering npm/Node
//!   installs and Node child/MCP processes) and `BUN_JSC_forceRAMSize` (bytes, soft JSC GC pacing
//!   heuristic, covering official native Bun single-file builds), preserving any explicit values.
//! - **Native Rust / Python / other (`codex`, `kiro-cli`, `hermes`, `agy_acp_server*`, etc.)**:
//!   untouched.
//!
//! Any explicit user value (from profile env, family defaults, presets, `agents.env`, login shell,
//! daemon ambient env, or Linux `heavy_tool_env`) always wins, `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS=1`
//! disables all default injection globally or per-profile, and `agents.envExclude` (applied
//! afterward in `agent/command.rs`) can still strip any key.

use crate::config::{HarnessKind, HarnessProfile, base_agent, derive_family};
use std::path::Path;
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
    /// Go binary (`agy` / Antigravity).
    Go,
    /// Node.js / V8 runtime (`pi`/`pi-acp`, `dsh`, `openclaw`, `copilot`, `prime-agent`, `node`).
    Node,
    /// Node.js / V8 runtime for `gemini-cli` (also needs `GEMINI_CLI_NO_RELAUNCH=true`).
    GeminiNode,
    /// Direct Bun runtime launcher (`bun`, `bunx`).
    Bun,
    /// Harnesses shipped as Bun SEAs and/or Node.js packages (`claude`, `opencode`, `omp`, `oh-my-*`).
    NodeAndBun,
    /// Native Rust, Python, or unknown runtimes left untouched.
    None,
}

fn basename_lower(raw: &str) -> Option<String> {
    Path::new(raw.trim()).file_name()?.to_str().map(str::to_ascii_lowercase)
}

fn argv_has_basename(argv: &[String], targets: &[&str]) -> bool {
    argv.iter().filter_map(|arg| basename_lower(arg)).any(|name| targets.contains(&name.as_str()))
}

/// Classifies a harness launch by its underlying runtime.
pub(crate) fn classify_runtime(
    name: &str,
    profile: &HarnessProfile,
    program: &str,
) -> HarnessRuntime {
    if crate::antigravity_memory::is_antigravity_launch(name, profile, program) {
        return HarnessRuntime::Go;
    }
    if profile.kind == HarnessKind::ClaudeStdio {
        return HarnessRuntime::NodeAndBun;
    }

    let program_name = basename_lower(program).unwrap_or_default();
    if program_name.starts_with("agy_acp_server") || program_name.starts_with("agy-acp") {
        return HarnessRuntime::None;
    }

    let family = derive_family(name, profile).to_ascii_lowercase();
    let base = base_agent(name, profile).to_ascii_lowercase();

    if matches!(program_name.as_str(), "gemini" | "gemini.exe")
        || family == "gemini"
        || base == "gemini"
    {
        return HarnessRuntime::GeminiNode;
    }

    let is_claude = family == "claude"
        || family.starts_with("claude-")
        || base == "claude"
        || matches!(
            program_name.as_str(),
            "claude" | "claude.exe" | "claude-acp" | "claude-code-acp"
        );
    let is_opencode =
        matches!(family.as_str(), "opencode" | "opencode-v2" | "github-copilot" | "openrouter")
            || base == "opencode"
            || matches!(
                program_name.as_str(),
                "opencode" | "opencode.exe" | "opencode2" | "opencode2.exe"
            );
    let is_oh_my =
        matches!(family.as_str(), "omp" | "oh-my-pi" | "oh-my-opencode" | "oh-my-openagent")
            || base == "omp"
            || matches!(
                program_name.as_str(),
                "omp"
                    | "omp.exe"
                    | "oh-my-opencode"
                    | "oh-my-openagent"
                    | "lazycodex"
                    | "lazycodex-ai"
            )
            || argv_has_basename(
                &profile.argv,
                &["oh-my-opencode", "oh-my-openagent", "lazycodex", "lazycodex-ai"],
            );
    if is_claude || is_opencode || is_oh_my {
        return HarnessRuntime::NodeAndBun;
    }

    let is_node_harness =
        matches!(family.as_str(), "pi" | "deepseek" | "openclaw" | "github-copilot-cli" | "prime")
            || matches!(
                base.as_str(),
                "pi" | "deepseek" | "openclaw" | "github-copilot-cli" | "prime"
            )
            || matches!(
                program_name.as_str(),
                "pi" | "pi.exe"
                    | "pi-acp"
                    | "pi-acp.exe"
                    | "pi-coding-agent"
                    | "dsh"
                    | "dsh.exe"
                    | "openclaw"
                    | "openclaw.exe"
                    | "copilot"
                    | "copilot.exe"
                    | "prime-agent"
                    | "prime-agent.exe"
                    | "node"
                    | "node.exe"
                    | "npx"
                    | "npx.cmd"
            );
    if is_node_harness {
        return HarnessRuntime::Node;
    }

    if matches!(program_name.as_str(), "bun" | "bun.exe" | "bunx" | "bunx.cmd") {
        return HarnessRuntime::Bun;
    }

    HarnessRuntime::None
}

/// Default JS/Bun heap limit in MiB scaled to host RAM (`ram / 16`, clamped to `[1024, 2048]`).
pub(crate) fn js_heap_limit_mib(ram_bytes: Option<u64>) -> u64 {
    match ram_bytes {
        Some(bytes) if bytes > 0 => ((bytes / 16) / MIB).clamp(MIN_JS_HEAP_MIB, MAX_JS_HEAP_MIB),
        _ => DEFAULT_JS_HEAP_MIB,
    }
}

/// Default `BUN_JSC_forceRAMSize` in bytes scaled to host RAM.
pub(crate) fn bun_force_ram_bytes(ram_bytes: Option<u64>) -> u64 {
    js_heap_limit_mib(ram_bytes).saturating_mul(MIB)
}

/// Whether `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS` in `existing` disables default memory bounds.
pub(crate) fn default_mem_limits_disabled(existing: &[(String, String)]) -> bool {
    let Some((_, raw)) = existing.iter().rev().find(|(k, _)| k == DISABLE_DEFAULT_MEM_LIMITS_ENV)
    else {
        return false;
    };
    matches!(raw.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on")
}

/// Splits a `NODE_OPTIONS` string into option tokens matching Node.js parsing rules (ASCII
/// whitespace outside double quotes, with `\"` escapes inside double quotes).
fn split_node_options(raw: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut chars = raw.chars().peekable();
    while let Some(ch) = chars.next() {
        if in_quotes {
            match ch {
                '"' => in_quotes = false,
                '\\' if chars.peek() == Some(&'"') => {
                    chars.next();
                    current.push('"');
                }
                _ => current.push(ch),
            }
        } else {
            match ch {
                ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c' => {
                    if !current.is_empty() {
                        tokens.push(std::mem::take(&mut current));
                    }
                }
                '"' => in_quotes = true,
                _ => current.push(ch),
            }
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

/// Whether a `NODE_OPTIONS` string already specifies `--max-old-space-size` (or `_` alias).
pub(crate) fn node_options_has_max_old_space_size(node_options: &str) -> bool {
    for token in split_node_options(node_options) {
        if token == "--" {
            break;
        }
        let flag = token.split_once('=').map_or(token.as_str(), |(k, _)| k);
        let normalized: String = flag.chars().map(|c| if c == '_' { '-' } else { c }).collect();
        if normalized == "--max-old-space-size" {
            return true;
        }
    }
    false
}

/// Returns the updated `NODE_OPTIONS` value with `--max-old-space-size=<limit_mib>` appended,
/// or `None` if `existing` already sets `--max-old-space-size`.
pub(crate) fn merge_node_options_heap_limit(
    existing: Option<&str>,
    limit_mib: u64,
) -> Option<String> {
    if let Some(raw) = existing
        && node_options_has_max_old_space_size(raw)
    {
        return None;
    }
    let flag = format!("--max-old-space-size={limit_mib}");
    match existing.map(str::trim_end).filter(|s| !s.trim().is_empty()) {
        Some(prefix) => Some(format!("{prefix} {flag}")),
        None => Some(flag),
    }
}

/// Computes default runtime memory env vars for `runtime`, respecting overrides and opt-out.
pub(crate) fn runtime_memory_env(
    runtime: HarnessRuntime,
    ram_bytes: Option<u64>,
    existing: &[(String, String)],
) -> Vec<(&'static str, String)> {
    if default_mem_limits_disabled(existing) {
        return Vec::new();
    }
    let get = |key: &str| existing.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str());
    let has = |key: &str| existing.iter().any(|(k, _)| k == key);

    match runtime {
        HarnessRuntime::None => Vec::new(),
        HarnessRuntime::Go => crate::antigravity_memory::go_runtime_env(ram_bytes, existing),
        HarnessRuntime::Node => {
            let limit = js_heap_limit_mib(ram_bytes);
            merge_node_options_heap_limit(get(NODE_OPTIONS_ENV), limit)
                .map(|val| vec![(NODE_OPTIONS_ENV, val)])
                .unwrap_or_default()
        }
        HarnessRuntime::GeminiNode => {
            let mut out = Vec::with_capacity(2);
            let limit = js_heap_limit_mib(ram_bytes);
            if let Some(val) = merge_node_options_heap_limit(get(NODE_OPTIONS_ENV), limit) {
                out.push((NODE_OPTIONS_ENV, val));
            }
            if !has(GEMINI_CLI_NO_RELAUNCH_ENV) {
                out.push((GEMINI_CLI_NO_RELAUNCH_ENV, "true".to_owned()));
            }
            out
        }
        HarnessRuntime::Bun => {
            if has(BUN_JSC_FORCE_RAM_SIZE_ENV) {
                Vec::new()
            } else {
                vec![(BUN_JSC_FORCE_RAM_SIZE_ENV, bun_force_ram_bytes(ram_bytes).to_string())]
            }
        }
        HarnessRuntime::NodeAndBun => {
            let mut out = Vec::with_capacity(2);
            let limit = js_heap_limit_mib(ram_bytes);
            if let Some(val) = merge_node_options_heap_limit(get(NODE_OPTIONS_ENV), limit) {
                out.push((NODE_OPTIONS_ENV, val));
            }
            if !has(BUN_JSC_FORCE_RAM_SIZE_ENV) {
                out.push((BUN_JSC_FORCE_RAM_SIZE_ENV, bun_force_ram_bytes(ram_bytes).to_string()));
            }
            out
        }
    }
}

/// Applies overrideable default runtime memory bounds to `cmd` based on the harness runtime.
pub(crate) fn apply_runtime_memory_env(
    cmd: &mut Command,
    name: &str,
    profile: &HarnessProfile,
    program: &str,
    inherit_ambient: bool,
) {
    let runtime = classify_runtime(name, profile, program);
    if runtime == HarnessRuntime::None {
        return;
    }
    let existing = if inherit_ambient {
        crate::agent::command_env(cmd)
    } else {
        crate::agent::command_env_cleared(cmd)
    };
    for (key, value) in runtime_memory_env(runtime, crate::hub_parts::ram_total(), &existing) {
        cmd.env(key, value);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "harness_memory_tests.rs"]
mod tests;

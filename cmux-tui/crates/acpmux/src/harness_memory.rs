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
//!   `prime`, direct `node`/`npx`)**: prepends `--max-old-space-size=<mib>` (scaled to `ram / 8`
//!   clamped to `[min(1024, half_ram), 4096]`, fallback `2048 MiB`) to `NODE_OPTIONS` only when
//!   `NODE_OPTIONS` does not already set `--max-old-space-size` (or `--max_old_space_size`).
//!   Because `NODE_OPTIONS` is a hard V8 limit inherited by child build tools (`tsc`, `vite`,
//!   `next build`), the ceiling reaches `4096 MiB` on `>= 32 GiB` hosts so monorepo builds do not
//!   OOM while still preventing 16+ GB Node leaks on large hosts; prepending guarantees any user
//!   flag wins under V8's last-flag-wins semantics.
//! - **Gemini CLI (`gemini`)**: applies the Node/V8 `NODE_OPTIONS` cap and sets
//!   `GEMINI_CLI_NO_RELAUNCH=true` when unset, because `gemini-cli` otherwise ignores
//!   `NODE_OPTIONS` and relaunches a child `node --max-old-space-size=<50% RAM>` process.
//! - **Dual Node/V8 + Bun/JSC (`claude`, `opencode`, `opencode2`, `openrouter`, `github-copilot`,
//!   `omp` / `oh-my-pi`, `oh-my-opencode`)**: applies `BUN_JSC_forceRAMSize` (soft JSC GC pacing
//!   heuristic, `ram / 16` clamped to `[min(1024, half_ram), 2048]`, fallback `1536 MiB`, in bytes)
//!   for official native Bun single-file builds, plus the build-safe `NODE_OPTIONS` cap for npm/Node
//!   installs and child Node plugins/MCP servers, preserving any explicit values.
//! - **Native Rust / Python / other (`codex`, `kiro-cli`, `hermes`, `agy_acp_server*`, etc.)**:
//!   untouched.
//!
//! Any explicit user value (from profile env, family defaults, presets, `agents.env`, login shell,
//! daemon ambient env, or Linux `heavy_tool_env`) always wins. Setting
//! `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS=1` in the daemon environment or per-profile env disables
//! default injection (a per-profile `=0` re-enables defaults over a daemon `=1`), the internal
//! toggle is always stripped before spawning the child, and `agents.envExclude` (applied afterward
//! in `agent/command.rs`) can still strip any key.

use crate::config::{HarnessKind, HarnessProfile, base_agent, derive_family};
use std::path::Path;
use tokio::process::Command;

const MIB: u64 = 1 << 20;
const MIN_HEAP_FLOOR_MIB: u64 = 256;

/// Global opt-out env var: truthy values (`1`, `true`, `yes`, `on`) disable all default memory bounds.
pub(crate) const DISABLE_DEFAULT_MEM_LIMITS_ENV: &str = "ACPMUX_DISABLE_DEFAULT_MEM_LIMITS";
/// Node.js / V8 runtime options environment variable.
pub(crate) const NODE_OPTIONS_ENV: &str = "NODE_OPTIONS";
/// Bun / JavaScriptCore simulated RAM size (bytes) controlling GC pacing heuristics.
pub(crate) const BUN_JSC_FORCE_RAM_SIZE_ENV: &str = "BUN_JSC_forceRAMSize";
/// Gemini CLI relaunch switch (prevents self-relaunch with `--max-old-space-size=<50% RAM>`).
pub(crate) const GEMINI_CLI_NO_RELAUNCH_ENV: &str = "GEMINI_CLI_NO_RELAUNCH";

/// Minimum default Node/V8 heap ceiling in MiB (capped at half of host RAM on small VMs).
pub(crate) const MIN_NODE_HEAP_MIB: u64 = 1024;
/// Maximum default Node/V8 heap ceiling in MiB (build-safe for inherited child `tsc`/`vite`/`next`).
pub(crate) const MAX_NODE_HEAP_MIB: u64 = 4096;
/// Fallback Node/V8 heap ceiling in MiB when host RAM cannot be queried.
pub(crate) const DEFAULT_NODE_HEAP_MIB: u64 = 2048;

/// Minimum default Bun/JSC soft RAM target in MiB (capped at half of host RAM on small VMs).
pub(crate) const MIN_BUN_RAM_MIB: u64 = 1024;
/// Maximum default Bun/JSC soft RAM target in MiB.
pub(crate) const MAX_BUN_RAM_MIB: u64 = 2048;
/// Fallback Bun/JSC soft RAM target in MiB when host RAM cannot be queried.
pub(crate) const DEFAULT_BUN_RAM_MIB: u64 = 1536;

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

/// Extracts the first command word from an `env -S <string>` argument, skipping leading flags
/// and `KEY=VAL` assignments.
fn env_split_string_command(raw: &str) -> Option<&str> {
    for word in raw.split_whitespace() {
        if word == "--" {
            continue;
        }
        if word.starts_with('-') || word.contains('=') {
            continue;
        }
        return Some(word);
    }
    None
}

/// Unwraps leading `/usr/bin/env` wrappers (plus `-u`/`-C`/`-S`/flags/`KEY=VAL` assignments)
/// to find the inner program being launched.
fn unwrap_env_program<'a>(program: &'a str, argv: &'a [String]) -> &'a str {
    if !matches!(basename_lower(program).as_deref(), Some("env" | "env.exe")) {
        return program;
    }
    let Some(args) = argv.get(1..) else {
        return program;
    };
    let mut i = 0;
    while i < args.len() {
        let token = args[i].as_str();
        if token == "--" {
            return args.get(i + 1).map(String::as_str).unwrap_or(program);
        }
        if matches!(
            token,
            "-u" | "--unset"
                | "-C"
                | "--chdir"
                | "--block-signal"
                | "--default-signal"
                | "--ignore-signal"
        ) {
            i += 2;
            continue;
        }
        if matches!(token, "-S" | "--split-string") {
            if let Some(split_arg) = args.get(i + 1)
                && let Some(cmd) = env_split_string_command(split_arg)
            {
                return cmd;
            }
            i += 2;
            continue;
        }
        if let Some(rest) = token.strip_prefix("-S").filter(|s| !s.is_empty()) {
            if let Some(cmd) = env_split_string_command(rest) {
                return cmd;
            }
            i += 1;
            continue;
        }
        if let Some(rest) = token.strip_prefix("--split-string=") {
            if let Some(cmd) = env_split_string_command(rest) {
                return cmd;
            }
            i += 1;
            continue;
        }
        if token.starts_with('-') || token.contains('=') {
            i += 1;
            continue;
        }
        if matches!(basename_lower(token).as_deref(), Some("env" | "env.exe")) {
            i += 1;
            continue;
        }
        return token;
    }
    program
}

/// Classifies a harness launch by its underlying runtime.
pub(crate) fn classify_runtime(
    name: &str,
    profile: &HarnessProfile,
    program: &str,
) -> HarnessRuntime {
    let effective_program = unwrap_env_program(program, &profile.argv);
    if crate::antigravity_memory::is_antigravity_launch(name, profile, effective_program) {
        return HarnessRuntime::Go;
    }
    if profile.kind == HarnessKind::ClaudeStdio {
        return HarnessRuntime::NodeAndBun;
    }

    let program_name = basename_lower(effective_program).unwrap_or_default();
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

fn scaled_limit_mib(
    ram_bytes: Option<u64>,
    divisor: u64,
    min_mib: u64,
    max_mib: u64,
    fallback_mib: u64,
) -> u64 {
    match ram_bytes {
        Some(bytes) if bytes > 0 => {
            // Never clamp a small VM's floor above half of its installed RAM.
            let half_ram_mib = (bytes / (2 * MIB)).max(MIN_HEAP_FLOOR_MIB);
            let floor = min_mib.min(half_ram_mib);
            ((bytes / divisor) / MIB).clamp(floor, max_mib)
        }
        _ => fallback_mib,
    }
}

/// Default Node/V8 `--max-old-space-size` in MiB scaled to host RAM (`ram / 8`,
/// clamped to `[min(1024, half_ram), 4096]`, fallback `2048 MiB`).
pub(crate) fn node_heap_limit_mib(ram_bytes: Option<u64>) -> u64 {
    scaled_limit_mib(ram_bytes, 8, MIN_NODE_HEAP_MIB, MAX_NODE_HEAP_MIB, DEFAULT_NODE_HEAP_MIB)
}

/// Default Bun/JSC `BUN_JSC_forceRAMSize` in MiB scaled to host RAM (`ram / 16`,
/// clamped to `[min(1024, half_ram), 2048]`, fallback `1536 MiB`).
pub(crate) fn bun_force_ram_mib(ram_bytes: Option<u64>) -> u64 {
    scaled_limit_mib(ram_bytes, 16, MIN_BUN_RAM_MIB, MAX_BUN_RAM_MIB, DEFAULT_BUN_RAM_MIB)
}

/// Default `BUN_JSC_forceRAMSize` in bytes scaled to host RAM.
pub(crate) fn bun_force_ram_bytes(ram_bytes: Option<u64>) -> u64 {
    bun_force_ram_mib(ram_bytes).saturating_mul(MIB)
}

fn is_truthy_toggle(raw: &str) -> bool {
    matches!(raw.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on")
}

/// Whether `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS` disables default memory bounds, checking
/// `existing` (command/profile env) first and falling back to `daemon_opt_out` when absent.
fn default_mem_limits_disabled_with_daemon(
    existing: &[(String, String)],
    daemon_opt_out: Option<&str>,
) -> bool {
    if let Some((_, raw)) = existing.iter().rev().find(|(k, _)| k == DISABLE_DEFAULT_MEM_LIMITS_ENV)
    {
        return is_truthy_toggle(raw);
    }
    daemon_opt_out.is_some_and(is_truthy_toggle)
}

/// Whether `ACPMUX_DISABLE_DEFAULT_MEM_LIMITS` in `existing` disables default memory bounds.
#[cfg(test)]
pub(crate) fn default_mem_limits_disabled(existing: &[(String, String)]) -> bool {
    default_mem_limits_disabled_with_daemon(existing, None)
}

/// Splits a `NODE_OPTIONS` string into option tokens matching Node.js `ParseNodeOptionsEnvVar`
/// rules: ASCII whitespace separates tokens outside double quotes, and inside double quotes `\`
/// escapes any following character (including `\\` and `\"`).
fn split_node_options(raw: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut chars = raw.chars();
    while let Some(ch) = chars.next() {
        if in_quotes {
            match ch {
                '"' => in_quotes = false,
                '\\' => {
                    if let Some(next) = chars.next() {
                        current.push(next);
                    }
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

/// Returns the updated `NODE_OPTIONS` value with `--max-old-space-size=<limit_mib>` prepended
/// (so user flags appear last and always win under V8's last-flag-wins semantics), or `None` if
/// `existing` already sets `--max-old-space-size`.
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
    match existing.map(str::trim).filter(|s| !s.is_empty()) {
        Some(rest) => Some(format!("{flag} {rest}")),
        None => Some(flag),
    }
}

/// Computes default runtime memory env vars for `runtime`, checking `existing` overrides and
/// `daemon_opt_out` fallback.
pub(crate) fn runtime_memory_env_with_daemon_opt_out(
    runtime: HarnessRuntime,
    ram_bytes: Option<u64>,
    existing: &[(String, String)],
    daemon_opt_out: Option<&str>,
) -> Vec<(&'static str, String)> {
    if default_mem_limits_disabled_with_daemon(existing, daemon_opt_out) {
        return Vec::new();
    }
    let get = |key: &str| existing.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str());
    let has = |key: &str| existing.iter().any(|(k, _)| k == key);

    match runtime {
        HarnessRuntime::None => Vec::new(),
        HarnessRuntime::Go => crate::antigravity_memory::go_runtime_env(ram_bytes, existing),
        HarnessRuntime::Node => {
            let limit = node_heap_limit_mib(ram_bytes);
            merge_node_options_heap_limit(get(NODE_OPTIONS_ENV), limit)
                .map(|val| vec![(NODE_OPTIONS_ENV, val)])
                .unwrap_or_default()
        }
        HarnessRuntime::GeminiNode => {
            let mut out = Vec::with_capacity(2);
            let limit = node_heap_limit_mib(ram_bytes);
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
            let limit = node_heap_limit_mib(ram_bytes);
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

/// Computes default runtime memory env vars for `runtime`, respecting overrides and opt-out.
#[cfg(test)]
pub(crate) fn runtime_memory_env(
    runtime: HarnessRuntime,
    ram_bytes: Option<u64>,
    existing: &[(String, String)],
) -> Vec<(&'static str, String)> {
    runtime_memory_env_with_daemon_opt_out(runtime, ram_bytes, existing, None)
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
    if runtime != HarnessRuntime::None {
        let existing = if inherit_ambient {
            crate::agent::command_env(cmd)
        } else {
            crate::agent::command_env_cleared(cmd)
        };
        // `agent/command.rs` scrubs ambient `ACPMUX_*` keys from `cmd` earlier, so fall back to
        // the daemon's own env when `inherit_ambient` is true and the profile did not override it.
        let daemon_opt_out =
            inherit_ambient.then(|| std::env::var(DISABLE_DEFAULT_MEM_LIMITS_ENV).ok()).flatten();
        for (key, value) in runtime_memory_env_with_daemon_opt_out(
            runtime,
            crate::hub_parts::ram_total(),
            &existing,
            daemon_opt_out.as_deref(),
        ) {
            cmd.env(key, value);
        }
    }
    // Strip the internal `ACPMUX_*` toggle so it never leaks into spawned agent children.
    cmd.env_remove(DISABLE_DEFAULT_MEM_LIMITS_ENV);
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "harness_memory_tests.rs"]
mod tests;

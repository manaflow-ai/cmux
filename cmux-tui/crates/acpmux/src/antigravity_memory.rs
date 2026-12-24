//! Go runtime memory defaults and RSS recycle policy for Antigravity (`agy acp`) harnesses.
//!
//! Antigravity's `agy` CLI is a Go binary whose runtime uses `GOGC=100` with no `GOMEMLIMIT` when
//! launched on hosts without a Linux cgroup session memory ceiling (macOS, or Linux with session
//! memory budgets disabled). Under long-lived ACP conversations its Go heap can balloon to many
//! gigabytes and stay dirty in memory until the OS kills it.
//!
//! Two complementary guards keep `agy acp` bounded without hurting normal operation:
//!
//! 1. **Go runtime defaults at spawn (`apply_go_runtime_env`)**: sets `GOMEMLIMIT` (scaled to
//!    installed RAM / 16, clamped to `[768 MiB, 1536 MiB]`, fallback `1536 MiB`) and `GOGC=50`
//!    whenever `acpmux` spawns an Antigravity (`agy`) binary and the launch environment does not
//!    already set those keys. Any value from the profile, defaults, preset, `agents.env`, login
//!    shell, daemon ambient env, or Linux `heavy_tool_env` wins, and `agents.envExclude` (applied
//!    afterward in `agent/command.rs`) can still strip either key.
//! 2. **Lossless RSS recycle (`hub/antigravity_rss.rs`)**: `GOMEMLIMIT` is a soft limit, so
//!    genuinely retained heap or native allocations can still grow over long multi-turn sessions.
//!    When an Antigravity process's RSS exceeds [`rss_recycle_threshold_bytes`] (default `2048 MiB`
//!    on >= 24 GiB machines, `1536 MiB` on smaller hosts; override with
//!    `ACPMUX_ANTIGRAVITY_RSS_RECYCLE_MB`, `0` disables), the hub marks it to hibernate at the next
//!    quiet boundary (short 30 s quiet window or before the next prompt when idle) under every
//!    hibernation gate and process census, so active turns, subagents, and background tasks are
//!    never interrupted and the next turn resumes cleanly by conversation ID (`session/load`).

use crate::config::{HarnessProfile, base_agent, canonical_antigravity_agent, derive_family};
use std::path::Path;
use tokio::process::Command;

const MIB: u64 = 1 << 20;

/// Go runtime soft memory limit environment variable.
pub(crate) const GOMEMLIMIT_ENV: &str = "GOMEMLIMIT";
/// Go runtime GC target percentage environment variable.
pub(crate) const GOGC_ENV: &str = "GOGC";
/// Default Go GC target percentage for `agy acp` (halves heap headroom from +100% to +50%).
pub(crate) const DEFAULT_GOGC: &str = "50";

/// Minimum default `GOMEMLIMIT` for `agy acp` on small hosts (avoids GC thrashing).
pub(crate) const MIN_GOMEMLIMIT_MIB: u64 = 768;
/// Maximum default `GOMEMLIMIT` for a single `agy acp` process.
pub(crate) const MAX_GOMEMLIMIT_MIB: u64 = 1536;
/// Fallback `GOMEMLIMIT` when host RAM cannot be queried.
pub(crate) const DEFAULT_GOMEMLIMIT_MIB: u64 = 1536;

/// Environment override (MiB) for the Antigravity RSS recycle threshold; `0` disables recycling.
pub(crate) const RSS_RECYCLE_ENV: &str = "ACPMUX_ANTIGRAVITY_RSS_RECYCLE_MB";
/// Minimum default RSS recycle threshold on small hosts.
pub(crate) const MIN_RSS_RECYCLE_MIB: u64 = 1536;
/// Maximum default RSS recycle threshold on larger hosts.
pub(crate) const MAX_RSS_RECYCLE_MIB: u64 = 2048;
/// Fallback RSS recycle threshold when host RAM cannot be queried.
pub(crate) const DEFAULT_RSS_RECYCLE_MIB: u64 = 2048;

/// Whether `program` is the Go `agy` CLI binary (`agy` or `agy.exe`).
fn is_agy_binary(program: &str) -> bool {
    Path::new(program.trim())
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| matches!(n.to_ascii_lowercase().as_str(), "agy" | "agy.exe"))
}

/// Whether `program` is the legacy Python ACP server (`agy_acp_server*` / `agy-acp*`), which is
/// not a Go binary and does not benefit from Go runtime env defaults.
fn is_legacy_python_agy(program: &str) -> bool {
    Path::new(program.trim()).file_name().and_then(|n| n.to_str()).is_some_and(|n| {
        let lower = n.to_ascii_lowercase();
        lower.starts_with("agy_acp_server") || lower.starts_with("agy-acp")
    })
}

/// Whether a launch of `name`/`profile` running `program` targets the Go Antigravity (`agy`) CLI.
pub(crate) fn is_antigravity_launch(name: &str, profile: &HarnessProfile, program: &str) -> bool {
    if is_legacy_python_agy(program) {
        return false;
    }
    if is_agy_binary(program) {
        return true;
    }
    let family = derive_family(name, profile);
    canonical_antigravity_agent(&family) == "antigravity"
        || canonical_antigravity_agent(&base_agent(name, profile)) == "antigravity"
}

/// Default `GOMEMLIMIT` in MiB for an `agy acp` process on a host with `ram_bytes` of RAM.
pub(crate) fn gomemlimit_mib(ram_bytes: Option<u64>) -> u64 {
    match ram_bytes {
        Some(bytes) if bytes > 0 => {
            ((bytes / 16) / MIB).clamp(MIN_GOMEMLIMIT_MIB, MAX_GOMEMLIMIT_MIB)
        }
        _ => DEFAULT_GOMEMLIMIT_MIB,
    }
}

/// Default Go runtime env entries for `agy acp`, omitting any key already present in `existing`.
pub(crate) fn go_runtime_env(
    ram_bytes: Option<u64>,
    existing: &[(String, String)],
) -> Vec<(&'static str, String)> {
    let has = |key: &str| existing.iter().any(|(k, _)| k == key);
    let mut out = Vec::with_capacity(2);
    if !has(GOMEMLIMIT_ENV) {
        out.push((GOMEMLIMIT_ENV, format!("{}MiB", gomemlimit_mib(ram_bytes))));
    }
    if !has(GOGC_ENV) {
        out.push((GOGC_ENV, DEFAULT_GOGC.to_owned()));
    }
    out
}

/// Applies default `GOMEMLIMIT` and `GOGC` to `cmd` when launching Antigravity (`agy`), preserving
/// any explicit values already present in the effective launch environment.
pub(crate) fn apply_go_runtime_env(
    cmd: &mut Command,
    name: &str,
    profile: &HarnessProfile,
    program: &str,
    inherit_ambient: bool,
) {
    if !is_antigravity_launch(name, profile, program) {
        return;
    }
    let existing = if inherit_ambient {
        crate::agent::command_env(cmd)
    } else {
        crate::agent::command_env_cleared(cmd)
    };
    for (key, value) in go_runtime_env(crate::hub_parts::ram_total(), &existing) {
        cmd.env(key, value);
    }
}

/// Default RSS recycle threshold in MiB on a host with `ram_bytes` of RAM.
pub(crate) fn default_rss_recycle_mib(ram_bytes: Option<u64>) -> u64 {
    match ram_bytes {
        Some(bytes) if bytes > 0 => {
            ((bytes / 12) / MIB).clamp(MIN_RSS_RECYCLE_MIB, MAX_RSS_RECYCLE_MIB)
        }
        _ => DEFAULT_RSS_RECYCLE_MIB,
    }
}

/// RSS recycle threshold in bytes for an `agy acp` process, or `None` when disabled (`0`).
pub(crate) fn rss_recycle_threshold_bytes(
    ram_bytes: Option<u64>,
    override_mb: Option<&str>,
) -> Option<u64> {
    if let Some(raw) = override_mb.map(str::trim).filter(|s| !s.is_empty())
        && let Ok(mb) = raw.parse::<u64>()
    {
        return (mb > 0).then(|| mb.saturating_mul(MIB));
    }
    Some(default_rss_recycle_mib(ram_bytes).saturating_mul(MIB))
}

/// Active RSS recycle threshold from host RAM and `ACPMUX_ANTIGRAVITY_RSS_RECYCLE_MB`.
pub(crate) fn current_rss_recycle_threshold_bytes() -> Option<u64> {
    let override_mb = std::env::var(RSS_RECYCLE_ENV).ok();
    rss_recycle_threshold_bytes(crate::hub_parts::ram_total(), override_mb.as_deref())
}

/// Whether `meta` belongs to an Antigravity (`agy`) session, including numbered account profiles
/// (`antigravity-1`, `antigravity-6`, ...).
pub(crate) fn is_antigravity_session_meta(meta: &crate::store::SessionMeta) -> bool {
    meta.family.as_deref().map(canonical_antigravity_agent) == Some("antigravity")
        || canonical_antigravity_agent(&meta.harness).eq_ignore_ascii_case("antigravity")
        || meta
            .agent_info
            .as_ref()
            .and_then(|v| v.get("name"))
            .and_then(serde_json::Value::as_str)
            .is_some_and(|name| name.to_ascii_lowercase().contains("antigravity"))
}

/// Resident memory (RSS) in bytes for a single live process `pid`, without spawning a subprocess.
#[cfg(target_os = "macos")]
pub(crate) fn process_rss_bytes(pid: u32) -> Option<u64> {
    let id = libc::c_int::try_from(pid).ok().filter(|p| *p > 0)?;
    let mut info = std::mem::MaybeUninit::<libc::rusage_info_v2>::zeroed();
    // SAFETY: `info` is a valid writable `rusage_info_v2` matching `RUSAGE_INFO_V2`.
    let rc = unsafe { libc::proc_pid_rusage(id, libc::RUSAGE_INFO_V2, info.as_mut_ptr().cast()) };
    if rc != 0 {
        return None;
    }
    // SAFETY: `proc_pid_rusage` succeeded and initialized the POD struct.
    let info = unsafe { info.assume_init() };
    Some(info.ri_resident_size)
}

/// Resident memory (RSS) in bytes for a single live process `pid`, read from `/proc/<pid>/stat`.
#[cfg(target_os = "linux")]
pub(crate) fn process_rss_bytes(pid: u32) -> Option<u64> {
    let fields = crate::cpu_class::stat_fields(pid)?;
    // Field 24 of `/proc/<pid>/stat` is RSS in pages; `stat_fields` starts at field 3 (state).
    let rss_pages = fields.get(21)?.parse::<u64>().ok()?;
    // SAFETY: `sysconf(_SC_PAGESIZE)` reads a constant system value.
    let page = u64::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) })
        .ok()
        .filter(|p| *p > 0)
        .unwrap_or(4096);
    Some(rss_pages.saturating_mul(page))
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub(crate) fn process_rss_bytes(_pid: u32) -> Option<u64> {
    None
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "antigravity_memory_tests.rs"]
mod tests;

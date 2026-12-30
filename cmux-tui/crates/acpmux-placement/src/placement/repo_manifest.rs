//! Repository placement hints from `.cmux/setup.json` (`cmux.setup/v1`) and host-level
//! local-build-guard detection (`CMUX_LOCAL_BUILD_GUARD_ACTIVE` / `host-capabilities.json`).
//!
//! A repository may declare an optional `placement` (or legacy `execution`) block in
//! `.cmux/setup.json` to steer Auto chat placement (`_acpmux/place_chat`) even when the local
//! machine is idle:
//!
//! ```json
//! {
//!   "schema": "cmux.setup/v1",
//!   "version": 1,
//!   "steps": [],
//!   "placement": {
//!     "prefer": "devbox",
//!     "defaultMachine": "devbox1",
//!     "fallbackMachines": ["devbox2", "devbox3"],
//!     "localGitFetchRestricted": true
//!   }
//! }
//! ```
//!
//! Parsing and discovery always fail open: missing files, malformed JSON, unknown fields,
//! symlinks, oversized manifests, or unreadable paths yield `None` / unblocked so placement falls
//! back to the daemon's default budget rules.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;
use std::fs::File;
use std::io::Read as _;
use std::path::{Path, PathBuf};

/// Repo-relative path to the cmux repository setup manifest.
pub const SETUP_MANIFEST_REL_PATH: &str = ".cmux/setup.json";
/// Maximum ancestor directories walked from `cwd` toward the repository root.
pub const MAX_WALK_DEPTH: usize = 32;
/// Maximum manifest size read from disk (64 KiB).
pub const MAX_MANIFEST_BYTES: u64 = 64 * 1024;
/// Maximum number of fallback machine names accepted from `placement.fallbackMachines`.
pub const MAX_FALLBACK_MACHINES: usize = 32;
/// Maximum length (bytes) of a single machine name in `defaultMachine` / `fallbackMachines`.
pub const MAX_MACHINE_NAME_BYTES: usize = 128;

/// Environment variable that immediately blocks local builds / steers Auto placement off local.
pub const LOCAL_BUILD_GUARD_ENV: &str = "CMUX_LOCAL_BUILD_GUARD_ACTIVE";
/// Optional override path for the host capabilities manifest (`off`/`0`/`false`/`none` disables).
pub const HOST_CAPABILITIES_FILE_ENV: &str = "CMUX_HOST_CAPABILITIES_FILE";
/// Filename of the canonical host capabilities manifest inside the cmux config directory.
pub const HOST_CAPABILITIES_FILE_NAME: &str = "host-capabilities.json";
/// Maximum host capabilities manifest size read from disk (64 KiB).
pub const MAX_HOST_CAPABILITIES_BYTES: u64 = 64 * 1024;
/// Maximum length (bytes) retained for a `local_builds_blocked_reason` detail string.
const MAX_REASON_DETAIL_BYTES: usize = 256;

/// Portable execution preference declared in `.cmux/setup.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PlacementPreference {
    /// Prefer keeping chats on the local machine.
    Local,
    /// Prefer any healthy remote target (devbox peer first, else Cloud).
    Remote,
    /// Prefer a connected healthy remote devbox/peer.
    Devbox,
    /// Prefer cmux Cloud.
    Cloud,
}

impl PlacementPreference {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Remote => "remote",
            Self::Devbox => "devbox",
            Self::Cloud => "cloud",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "local" => Some(Self::Local),
            "remote" => Some(Self::Remote),
            "devbox" => Some(Self::Devbox),
            "cloud" => Some(Self::Cloud),
            _ => None,
        }
    }
}

/// Actionable placement hint parsed from a repository's `.cmux/setup.json`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RepoPlacementHint {
    pub prefer: Option<PlacementPreference>,
    pub local_git_fetch_restricted: bool,
    pub default_machine: Option<String>,
    pub fallback_machines: Vec<String>,
}

impl RepoPlacementHint {
    /// Whether the manifest declared no actionable placement steering.
    pub fn is_empty(&self) -> bool {
        self.prefer.is_none()
            && !self.local_git_fetch_restricted
            && self.default_machine.is_none()
            && self.fallback_machines.is_empty()
    }

    /// Whether the hint prefers executing off the local machine.
    pub fn prefers_remote(&self) -> bool {
        match self.prefer {
            Some(PlacementPreference::Local) => false,
            Some(
                PlacementPreference::Remote
                | PlacementPreference::Devbox
                | PlacementPreference::Cloud,
            ) => true,
            None => {
                self.local_git_fetch_restricted
                    || self.default_machine.is_some()
                    || !self.fallback_machines.is_empty()
            }
        }
    }
}

/// Local host build-guard status resolved from `CMUX_LOCAL_BUILD_GUARD_ACTIVE` and/or the host
/// capabilities manifest (`host-capabilities.json`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct LocalBuildGuard {
    /// Whether local builds are blocked on this host.
    pub blocked: bool,
    /// Optional human-readable detail (e.g. `"CMUX_LOCAL_BUILD_GUARD_ACTIVE=1"` or
    /// `local_builds_blocked_reason` from `host-capabilities.json`).
    pub reason: Option<String>,
    /// Source of the active block (`"env"` or `"host_capabilities"`).
    pub source: Option<&'static str>,
}

fn parse_machine_name(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_MACHINE_NAME_BYTES {
        return None;
    }
    if trimmed.chars().any(char::is_control) {
        return None;
    }
    Some(trimmed.to_owned())
}

fn parse_fallback_machines(value: Option<&Value>, default_machine: Option<&str>) -> Vec<String> {
    let Some(items) = value.and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut seen: HashSet<String> = HashSet::new();
    if let Some(default) = default_machine {
        seen.insert(crate::placement::canonical(default));
    }
    let mut out = Vec::new();
    for item in items {
        if out.len() >= MAX_FALLBACK_MACHINES {
            break;
        }
        let Some(name) = item.as_str().and_then(parse_machine_name) else {
            continue;
        };
        if seen.insert(crate::placement::canonical(&name)) {
            out.push(name);
        }
    }
    out
}

/// Parse a `.cmux/setup.json` document into a [`RepoPlacementHint`].
///
/// Unknown top-level keys, unknown placement keys, and unknown `prefer` values are ignored for
/// forward compatibility. Malformed JSON or wrong-typed blocks fail open (`None`).
pub fn parse_hint(text: &str) -> Option<RepoPlacementHint> {
    let root: Value = serde_json::from_str(text).ok()?;
    let root_obj = root.as_object()?;
    let block = match root_obj.get("placement") {
        Some(v) => v.as_object()?,
        None => root_obj.get("execution").and_then(Value::as_object)?,
    };
    let prefer = block.get("prefer").and_then(Value::as_str).and_then(PlacementPreference::parse);
    let local_git_fetch_restricted =
        block.get("localGitFetchRestricted").and_then(Value::as_bool) == Some(true);
    let default_machine =
        block.get("defaultMachine").and_then(Value::as_str).and_then(parse_machine_name);
    let fallback_machines =
        parse_fallback_machines(block.get("fallbackMachines"), default_machine.as_deref());
    let hint = RepoPlacementHint {
        prefer,
        local_git_fetch_restricted,
        default_machine,
        fallback_machines,
    };
    (!hint.is_empty()).then_some(hint)
}

/// Walk up from `cwd` (bounded by [`MAX_WALK_DEPTH`], git root, and `$HOME`) to find and parse a
/// repository's `.cmux/setup.json` placement hint. Fails open (`None`) on any error or policy
/// violation (relative path, symlinked `.cmux` or `setup.json`, oversized file, malformed JSON).
pub fn load_for_cwd(cwd: &Path) -> Option<RepoPlacementHint> {
    load_for_cwd_with_home(cwd, dirs::home_dir().as_deref())
}

pub(crate) fn load_for_cwd_with_home(cwd: &Path, home: Option<&Path>) -> Option<RepoPlacementHint> {
    if !cwd.is_absolute() {
        return None;
    }
    let start = std::fs::canonicalize(cwd).ok()?;
    if !start.is_dir() {
        return None;
    }
    let home_canon = home.and_then(|h| std::fs::canonicalize(h).ok());
    let mut dir = start.as_path();

    for _ in 0..MAX_WALK_DEPTH {
        if home.is_some_and(|h| dir == h) || home_canon.as_deref().is_some_and(|hc| dir == hc) {
            break;
        }
        if let Some(found) = read_manifest_in_dir(dir) {
            return found;
        }
        // Stop at the git repository or worktree root so nested repos never inherit an unrelated
        // parent folder's `.cmux/setup.json`.
        if std::fs::symlink_metadata(dir.join(".git")).is_ok() {
            break;
        }
        let Some(parent) = dir.parent() else {
            break;
        };
        if parent == dir {
            break;
        }
        dir = parent;
    }
    None
}

/// Look for `.cmux/setup.json` directly inside `dir`.
///
/// Returns `None` when no `.cmux/setup.json` exists in `dir` (caller may continue walking up),
/// `Some(Some(hint))` when a valid hint was parsed, and `Some(None)` when `.cmux` or
/// `.cmux/setup.json` was present but rejected or carried no hint (caller stops walking).
fn read_manifest_in_dir(dir: &Path) -> Option<Option<RepoPlacementHint>> {
    let setup_path = dir.join(SETUP_MANIFEST_REL_PATH);
    let cmux_dir = setup_path.parent()?;
    let cmux_meta = std::fs::symlink_metadata(cmux_dir).ok()?;
    if cmux_meta.file_type().is_symlink() {
        return Some(None);
    }
    if !cmux_meta.file_type().is_dir() {
        return None;
    }
    let file_meta = std::fs::symlink_metadata(&setup_path).ok()?;
    if file_meta.file_type().is_symlink() || !file_meta.file_type().is_file() {
        return Some(None);
    }
    let Some(text) = read_bounded_utf8(&setup_path, &file_meta, MAX_MANIFEST_BYTES) else {
        return Some(None);
    };
    Some(parse_hint(&text))
}

fn read_bounded_utf8(path: &Path, meta: &std::fs::Metadata, max_bytes: u64) -> Option<String> {
    if meta.file_type().is_symlink() || !meta.file_type().is_file() || meta.len() > max_bytes {
        return None;
    }
    let file = File::open(path).ok()?;
    let mut buf = Vec::with_capacity(meta.len().min(max_bytes) as usize);
    file.take(max_bytes + 1).read_to_end(&mut buf).ok()?;
    if buf.len() as u64 > max_bytes {
        return None;
    }
    String::from_utf8(buf).ok()
}

fn is_truthy_env(raw: &str) -> bool {
    matches!(raw.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on")
}

fn is_falsy_env(raw: &str) -> bool {
    matches!(raw.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no" | "off" | "none")
}

fn normalize_host_name(raw: &str) -> String {
    raw.trim()
        .rsplit('@')
        .next()
        .unwrap_or("")
        .split('.')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase()
}

/// Parse a `host-capabilities.json` document into a [`LocalBuildGuard`] for `current_host`.
///
/// Fails open (`None`) on malformed JSON, wrong types, or when the manifest records a different
/// non-empty `host` than `current_host`.
pub fn parse_host_capabilities(text: &str, current_host: &str) -> Option<LocalBuildGuard> {
    let root: Value = serde_json::from_str(text).ok()?;
    let obj = root.as_object()?;
    let manifest_host = obj.get("host").and_then(Value::as_str).map(normalize_host_name);
    let here_host = normalize_host_name(current_host);
    if let Some(mhost) = manifest_host.as_deref().filter(|s| !s.is_empty())
        && !here_host.is_empty()
        && mhost != here_host
    {
        return None;
    }
    let blocked = obj.get("local_builds_blocked").and_then(Value::as_bool) == Some(true)
        || obj.get("local_build_guard_active").and_then(Value::as_bool) == Some(true);
    if !blocked {
        return Some(LocalBuildGuard::default());
    }
    let reason = obj
        .get("local_builds_blocked_reason")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.len() <= MAX_REASON_DETAIL_BYTES {
                s.to_owned()
            } else {
                let mut end = MAX_REASON_DETAIL_BYTES;
                while !s.is_char_boundary(end) {
                    end -= 1;
                }
                s[..end].to_owned()
            }
        });
    Some(LocalBuildGuard { blocked: true, reason, source: Some("host_capabilities") })
}

/// Resolve whether local builds are blocked on `current_host` from `CMUX_LOCAL_BUILD_GUARD_ACTIVE`
/// and/or the canonical `host-capabilities.json` manifest (fail-open).
pub fn load_local_build_guard(current_host: &str) -> LocalBuildGuard {
    load_local_build_guard_from(current_host, dirs::home_dir().as_deref(), |k| {
        std::env::var(k).ok()
    })
}

/// Like [`load_local_build_guard`], with injected `home` and environment reader for hermetic tests.
pub fn load_local_build_guard_from(
    current_host: &str,
    home: Option<&Path>,
    env: impl Fn(&str) -> Option<String>,
) -> LocalBuildGuard {
    if env(LOCAL_BUILD_GUARD_ENV).as_deref().is_some_and(is_truthy_env) {
        return LocalBuildGuard {
            blocked: true,
            reason: Some(format!("{LOCAL_BUILD_GUARD_ENV}=1")),
            source: Some("env"),
        };
    }

    let candidate_paths = host_capabilities_paths(home, &env);
    for path in candidate_paths {
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        let Some(text) = read_bounded_utf8(&path, &meta, MAX_HOST_CAPABILITIES_BYTES) else {
            continue;
        };
        if let Some(guard) = parse_host_capabilities(&text, current_host) {
            return guard;
        }
    }
    LocalBuildGuard::default()
}

fn host_capabilities_paths(
    home: Option<&Path>,
    env: &impl Fn(&str) -> Option<String>,
) -> Vec<PathBuf> {
    if let Some(raw) = env(HOST_CAPABILITIES_FILE_ENV) {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            if is_falsy_env(trimmed) {
                return Vec::new();
            }
            let path = PathBuf::from(trimmed);
            if let Ok(rest) = path.strip_prefix("~")
                && let Some(h) = home
            {
                return vec![h.join(rest)];
            }
            return vec![path];
        }
    }
    let Some(home) = home else {
        return Vec::new();
    };
    let mut dirs_to_check = vec![cmux_config::NEXT_DIR];
    if cmux_config::location::LEGACY_DIR != cmux_config::NEXT_DIR {
        dirs_to_check.push(cmux_config::location::LEGACY_DIR);
    }
    dirs_to_check
        .into_iter()
        .map(|dir| home.join(".config").join(dir).join(HOST_CAPABILITIES_FILE_NAME))
        .collect()
}

#[cfg(test)]
#[path = "repo_manifest_tests.rs"]
mod tests;

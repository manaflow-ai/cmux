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

use cmux_host_budget::place::{Headroom, Placement, Room};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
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

impl LocalBuildGuard {
    /// Construct an active build guard from `source` with an optional detail `reason`.
    pub fn blocked(source: &'static str, reason: Option<String>) -> Self {
        Self { blocked: true, reason, source: Some(source) }
    }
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
                s.get(..end).unwrap_or_default().to_owned()
            }
        });
    Some(LocalBuildGuard::blocked("host_capabilities", reason))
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
        return LocalBuildGuard::blocked("env", Some(format!("{LOCAL_BUILD_GUARD_ENV}=1")));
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

/// Result of selecting a remote target for `_acpmux/place_chat`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemotePick<'a> {
    pub place: &'a str,
    /// Configured `defaultMachine` (repo or daemon) that was unavailable, causing failover.
    pub failed_default: Option<&'a str>,
    /// Whether `place` was chosen from `.cmux/setup.json` `fallbackMachines`.
    pub from_fallback_list: bool,
    /// Whether `local_build_guard` (rather than the repo manifest) forced remote placement.
    pub forced_by_build_guard: bool,
}

fn is_cloud_place(place: &str) -> bool {
    place.eq_ignore_ascii_case("cloud")
}

/// Pick the preferred remote target from candidate `rooms`, honoring:
/// `defaultMachine` (repo manifest > daemon default) -> `fallbackMachines` in declared order ->
/// daemon `defaultMachine` (if distinct) -> remaining healthy devbox peers -> Cloud (when allowed).
pub fn select_remote_target<'a>(
    hint: Option<&'a RepoPlacementHint>,
    hub_default: Option<&'a str>,
    local_build_guard: &LocalBuildGuard,
    rooms: &'a [Room],
) -> Option<RemotePick<'a>> {
    let find_room = |target: &str| {
        let target_canon = crate::placement::canonical(target);
        rooms
            .iter()
            .find(|r| {
                r.headroom == Headroom::Room
                    && crate::placement::canonical(&r.place) == target_canon
            })
            .map(|r| r.place.as_str())
    };
    let first_devbox = || {
        rooms
            .iter()
            .find(|r| r.headroom == Headroom::Room && !is_cloud_place(&r.place))
            .map(|r| r.place.as_str())
    };
    let first_cloud = || {
        rooms
            .iter()
            .find(|r| r.headroom == Headroom::Room && is_cloud_place(&r.place))
            .map(|r| r.place.as_str())
    };

    let repo_default = hint.and_then(|h| h.default_machine.as_deref());
    let fallback_machines = hint.map(|h| h.fallback_machines.as_slice()).unwrap_or(&[]);
    let primary_default = repo_default.or(hub_default);

    let pick_devbox = || -> Option<(&'a str, Option<&'a str>, bool)> {
        if let Some(primary) = primary_default {
            if let Some(place) = find_room(primary) {
                return Some((place, None, false));
            }
            for fb in fallback_machines {
                if let Some(place) = find_room(fb) {
                    return Some((place, Some(primary), true));
                }
            }
            if repo_default.is_some()
                && let Some(hd) = hub_default
                && let Some(place) = find_room(hd)
            {
                return Some((place, Some(primary), false));
            }
            return first_devbox().map(|place| (place, Some(primary), false));
        }
        for fb in fallback_machines {
            if let Some(place) = find_room(fb) {
                return Some((place, None, true));
            }
        }
        first_devbox().map(|place| (place, None, false))
    };

    let prefer = hint.and_then(|h| h.prefer);
    let restricted = hint.is_some_and(|h| h.local_git_fetch_restricted);
    let repo_wants_remote = hint.is_some_and(RepoPlacementHint::prefers_remote);
    let has_machine_hints = repo_default.is_some() || !fallback_machines.is_empty();

    match prefer {
        Some(PlacementPreference::Cloud) => {
            if let Some(place) = first_cloud() {
                return Some(RemotePick {
                    place,
                    failed_default: None,
                    from_fallback_list: false,
                    forced_by_build_guard: false,
                });
            }
            if (restricted || has_machine_hints || local_build_guard.blocked)
                && let Some((place, failed_default, from_fallback_list)) = pick_devbox()
            {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: !restricted
                        && !has_machine_hints
                        && local_build_guard.blocked,
                });
            }
            None
        }
        Some(PlacementPreference::Devbox) => {
            if let Some((place, failed_default, from_fallback_list)) = pick_devbox() {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: false,
                });
            }
            if (restricted || local_build_guard.blocked)
                && let Some(place) = first_cloud()
            {
                return Some(RemotePick {
                    place,
                    failed_default: primary_default,
                    from_fallback_list: false,
                    forced_by_build_guard: !restricted && local_build_guard.blocked,
                });
            }
            None
        }
        Some(PlacementPreference::Remote) | None
            if repo_wants_remote || local_build_guard.blocked =>
        {
            let forced = !repo_wants_remote && local_build_guard.blocked;
            if let Some((place, failed_default, from_fallback_list)) = pick_devbox() {
                return Some(RemotePick {
                    place,
                    failed_default,
                    from_fallback_list,
                    forced_by_build_guard: forced,
                });
            }
            first_cloud().map(|place| RemotePick {
                place,
                failed_default: primary_default,
                from_fallback_list: false,
                forced_by_build_guard: forced,
            })
        }
        _ => None,
    }
}

/// Build the structured `_acpmux/place_chat` response for an explicit `prefer: "local"` manifest.
pub fn repo_manifest_local_decision(hint: &RepoPlacementHint, targets: usize) -> Value {
    let mut reason = serde_json::Map::new();
    reason.insert("code".into(), json!("repo_manifest"));
    if let Some(prefer) = hint.prefer {
        reason.insert("prefer".into(), json!(prefer.as_str()));
    }
    if hint.local_git_fetch_restricted {
        reason.insert("localGitFetchRestricted".into(), json!(true));
    }
    json!({
        "placement": Placement::Here,
        "reason": Value::Object(reason),
        "why": "repo .cmux/setup.json prefers local",
        "targets": targets,
    })
}

/// Build the structured `_acpmux/place_chat` response for a remote pick.
pub fn remote_placement_decision(
    pick: &RemotePick<'_>,
    hint: Option<&RepoPlacementHint>,
    local_build_guard: &LocalBuildGuard,
    targets: usize,
) -> Value {
    let mut reason = serde_json::Map::new();
    if let Some(failed_default) = pick.failed_default {
        reason.insert("code".into(), json!("default_machine_offline_failover"));
        reason.insert("defaultMachine".into(), json!(failed_default));
        if pick.from_fallback_list {
            reason.insert("fromFallbackMachines".into(), json!(true));
        }
        if let Some(prefer) = hint.and_then(|h| h.prefer) {
            reason.insert("prefer".into(), json!(prefer.as_str()));
        }
        if hint.is_some_and(|h| h.local_git_fetch_restricted) {
            reason.insert("localGitFetchRestricted".into(), json!(true));
        }
        if local_build_guard.blocked {
            reason.insert("localBuildsBlocked".into(), json!(true));
            if let Some(source) = local_build_guard.source {
                reason.insert("source".into(), json!(source));
            }
            if let Some(detail) = local_build_guard.reason.as_deref() {
                reason.insert("detail".into(), json!(detail));
            }
        }
    } else if pick.forced_by_build_guard {
        reason.insert("code".into(), json!("local_builds_blocked"));
        if let Some(source) = local_build_guard.source {
            reason.insert("source".into(), json!(source));
        }
        if let Some(detail) = local_build_guard.reason.as_deref() {
            reason.insert("detail".into(), json!(detail));
        }
        if let Some(prefer) = hint.and_then(|h| h.prefer) {
            reason.insert("prefer".into(), json!(prefer.as_str()));
        }
    } else {
        reason.insert("code".into(), json!("repo_manifest"));
        if let Some(hint) = hint {
            if let Some(prefer) = hint.prefer {
                reason.insert("prefer".into(), json!(prefer.as_str()));
            }
            if hint.local_git_fetch_restricted {
                reason.insert("localGitFetchRestricted".into(), json!(true));
            }
            if let Some(dm) = hint.default_machine.as_deref() {
                reason.insert("defaultMachine".into(), json!(dm));
            }
        }
        if pick.from_fallback_list {
            reason.insert("fromFallbackMachines".into(), json!(true));
        }
        if local_build_guard.blocked {
            reason.insert("localBuildsBlocked".into(), json!(true));
        }
    }
    json!({
        "placement": Placement::There(pick.place.to_owned()),
        "reason": Value::Object(reason),
        "why": remote_placement_why(pick, hint, local_build_guard),
        "targets": targets,
    })
}

fn remote_placement_why(
    pick: &RemotePick<'_>,
    hint: Option<&RepoPlacementHint>,
    local_build_guard: &LocalBuildGuard,
) -> String {
    let place = pick.place;
    if let Some(failed) = pick.failed_default {
        if pick.from_fallback_list {
            return format!(
                "defaultMachine {failed} unavailable; failed over via .cmux/setup.json fallbackMachines to {place}"
            );
        }
        if local_build_guard.blocked {
            return format!(
                "defaultMachine {failed} unavailable and local builds are blocked; failed over to {place}"
            );
        }
        return format!("defaultMachine {failed} unavailable; failed over to {place}");
    }
    if pick.forced_by_build_guard {
        if let Some(detail) = local_build_guard.reason.as_deref() {
            return format!("local builds are blocked on this host ({detail}); steered to {place}");
        }
        return format!("local builds are blocked on this host; steered to {place}");
    }
    let Some(hint) = hint else {
        return format!("steered placement to {place}");
    };
    match hint.prefer {
        Some(PlacementPreference::Local) => "repo .cmux/setup.json prefers local".into(),
        Some(PlacementPreference::Devbox) if is_cloud_place(place) => format!(
            "repo .cmux/setup.json restricts local git fetch (prefers devbox; picked {place})"
        ),
        Some(PlacementPreference::Cloud) if !is_cloud_place(place) => format!(
            "repo .cmux/setup.json restricts local git fetch (prefers cloud; picked {place})"
        ),
        Some(prefer) if hint.local_git_fetch_restricted => format!(
            "repo .cmux/setup.json prefers {} and restricts local git fetch (picked {place})",
            prefer.as_str()
        ),
        Some(prefer) => {
            format!("repo .cmux/setup.json prefers {} (picked {place})", prefer.as_str())
        }
        None if hint.local_git_fetch_restricted => {
            format!("repo .cmux/setup.json restricts local git fetch (picked {place})")
        }
        None if hint.default_machine.is_some() => {
            format!("repo .cmux/setup.json prefers defaultMachine (picked {place})")
        }
        None if pick.from_fallback_list => {
            format!("repo .cmux/setup.json fallbackMachines picked {place}")
        }
        None => format!("repo .cmux/setup.json steered placement (picked {place})"),
    }
}

#[cfg(test)]
#[path = "repo_manifest_tests.rs"]
mod tests;

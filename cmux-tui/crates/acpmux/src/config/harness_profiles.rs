//! Harness profiles, family selection, and permission policy.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::Path;

fn is_default_kind(k: &HarnessKind) -> bool {
    *k == HarnessKind::Acp
}

/// How acpmux talks to the agent process.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum HarnessKind {
    /// Agent Client Protocol over stdio (default).
    #[default]
    Acp,
    /// Claude Code's own `-p --input-format stream-json` protocol.
    ClaudeStdio,
    /// A CLI or TUI without ACP (`protocol = "terminal"` in a profile file): listed, but run in a
    /// terminal tab (`cmux harness run`), never as an acpmux session.
    Terminal,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessProfile {
    #[serde(default, skip_serializing_if = "is_default_kind")]
    pub kind: HarnessKind,
    pub argv: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Profile to move a session onto when this one's account reports a
    /// usage or rate limit mid-turn. Discovery never sets one; the user names it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback: Option<String>,
    /// Model family this profile belongs to (`claude`, `codex`, `opencode`,
    /// `pi`, `gemini`). Derived from the kind and argv when absent. Family
    /// names are what `defaults` and `-u FAMILY` resolve against.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// Models this harness can run, declared here when the harness reports
    /// none over ACP (or reports too many): shown in pickers and `daemon
    /// models` ahead of the reported catalog. A string or `{id, name}`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<DeclaredModel>,
    /// Defaults for this profile, the same as a `defaults` entry named
    /// after it; kept inline so one block describes a harness completely.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
}

/// A model in a profile's `models` list: `"id"` or `{"id": …, "name": …}`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum DeclaredModel {
    Id(String),
    Full {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
}

impl DeclaredModel {
    pub fn id(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, .. } => id,
        }
    }
    pub fn name(&self) -> &str {
        match self {
            DeclaredModel::Id(s) => s,
            DeclaredModel::Full { id, name } => name.as_deref().unwrap_or(id),
        }
    }
}

impl HarnessProfile {
    /// The hex SHA-256 of what starts the harness: its argv and env, never its name, models,
    /// defaults or kind (how acpmux speaks to it, which an adopted agent's host answers for
    /// itself). A session keeps the digest its agent started from (`SessionMeta::launch_digest`),
    /// and a profile reload that changes it respawns the agent at its turn end
    /// (`hub/profile_respawn.rs`). A hash, so the env's values are not kept.
    pub fn launch_digest(&self) -> String {
        // A list and a BTreeMap of strings: the JSON is stable.
        let launch = serde_json::json!({"argv": self.argv, "env": self.env});
        crate::sha256::sha256_hex(launch.to_string().as_bytes())
    }
}

/// Session defaults for a family or a single profile (`defaults` in
/// config.json). Precedence at `session/new`: explicit request, then the
/// profile's own entry, then its family's entry, then the daemon defaults.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionDefaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<PermissionPolicy>,
    /// Profiles to use, in order, when a session asks for this family:
    /// `["claude-cr", "claude"]` sends `-m claude` to the CodeRouter route
    /// first. Absent: the family's only profile, else the profile named
    /// like the family, else the request is refused.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub prefer: Vec<String>,
    /// Extra environment for every process in the family (an API base URL,
    /// a router key variable). The profile's own `env` wins on conflicts.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// `permissionMode`: the permission mode a new chat of this family or
    /// profile starts in, over the daemon-wide `defaultPermissionMode`
    /// (`hub/start_mode.rs`): `fullAccess` (alias `yolo`), `standard` or `ask`.
    #[serde(default, alias = "permission_mode", skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

impl SessionDefaults {
    pub fn overlay(&mut self, top: &SessionDefaults) {
        if top.model.is_some() {
            self.model = top.model.clone();
        }
        if top.effort.is_some() {
            self.effort = top.effort.clone();
        }
        if top.policy.is_some() {
            self.policy = top.policy;
        }
        if !top.prefer.is_empty() {
            self.prefer = top.prefer.clone();
        }
        for (k, v) in &top.env {
            self.env.insert(k.clone(), v.clone());
        }
        if top.permission_mode.is_some() {
            self.permission_mode = top.permission_mode.clone();
        }
    }
    pub fn is_empty(&self) -> bool {
        *self == SessionDefaults::default()
    }
}

/// The family a profile belongs to: its explicit `family`, else derived
/// from the harness kind and the argv basenames, else the first word of
/// the profile name (`claude-sr` → `claude`, `fake-pool` → `fake`).
pub fn derive_family(name: &str, profile: &HarnessProfile) -> String {
    if let Some(f) = &profile.family {
        return f.clone();
    }
    // A registry profile without an explicit family would otherwise be
    // grouped with GitHub CLI accounts by its first word.
    if name == "github-copilot-cli"
        && crate::registry::copilot_login_argv(name, &profile.argv).is_some()
    {
        return name.to_owned();
    }
    program_agent(profile).map(str::to_owned).unwrap_or_else(|| name_agent(name))
}

/// The agent a profile's harness kind or argv basenames name, if any.
fn program_agent(profile: &HarnessProfile) -> Option<&'static str> {
    if profile.kind == HarnessKind::ClaudeStdio {
        return Some("claude");
    }
    let words: Vec<String> = profile
        .argv
        .iter()
        .map(|a| {
            Path::new(a).file_name().map(|f| f.to_string_lossy().to_lowercase()).unwrap_or_default()
        })
        .collect();
    // A fork is its own family (omp, prime): `-m pi` never lands on one.
    for (needle, family) in [
        ("codex", "codex"),
        ("opencode", "opencode"),
        ("gemini", "gemini"),
        ("pi-acp", "pi"),
        ("omp", "omp"),
        ("prime-agent", "prime"),
        ("claude", "claude"),
    ] {
        if words.iter().any(|w| w.contains(needle)) {
            return Some(family);
        }
    }
    if words.iter().any(|w| {
        matches!(w.as_str(), "agy" | "agy.exe")
            || w.starts_with("agy_acp_server")
            || w.starts_with("agy-acp")
    }) {
        return Some("antigravity");
    }
    None
}

/// Whether `family` is a numbered Antigravity account profile family (`antigravity-1`, `antigravity-6`).
pub fn numbered_antigravity_family(family: &str) -> bool {
    family
        .strip_prefix("antigravity-")
        .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
}

/// Normalizes a numbered Antigravity account family (`antigravity-6`) to `"antigravity"`.
pub fn canonical_antigravity_agent(name: &str) -> &str {
    if numbered_antigravity_family(name) { "antigravity" } else { name }
}

/// The agent program a profile runs, whatever `family` it declares for itself (`claude-router`
/// declares `claude-router` and runs Claude Code; `antigravity-6` runs Antigravity): its kind,
/// else its argv basenames, else its store family. Where a moved chat lands on another machine
/// (`hub/transfer_in.rs`): that machine's profile for the same agent, under the owner's login there.
pub fn base_agent(name: &str, profile: &HarnessProfile) -> String {
    program_agent(profile).map(str::to_owned).unwrap_or_else(|| store_family(name, profile))
}

/// The agent a harness name says by its first word (`claude-router` -> `claude`), for a machine
/// that knows only the name.
pub fn name_agent(name: &str) -> String {
    name.split(['-', '_', '.']).next().unwrap_or(name).to_lowercase()
}

/// The harness store a profile's conversations live in, which adopt reads (`adopt::find`):
/// its family when that names one, else `claude` for any Claude Code profile (`claude-sr2`,
/// a router's), whatever family it declares. All of those run Claude Code on one store layout.
pub fn store_family(name: &str, profile: &HarnessProfile) -> String {
    let family = derive_family(name, profile);
    if !crate::adopt::has_store(&family) && profile.kind == HarnessKind::ClaudeStdio {
        return "claude".into();
    }
    // Numbered Antigravity accounts declare a separate family for routing.
    // They use the same store layout. Never infer this from a launch argument.
    if profile.kind == HarnessKind::Acp
        && profile.family.as_deref().is_some_and(numbered_antigravity_family)
    {
        return "antigravity".into();
    }
    family
}

/// Which agent store a fork through an earlier turn copies (`hub/fork_at.rs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnCut {
    /// Claude Code's transcript (`claude -p`, Claude Code's own protocol).
    Claude,
    /// Codex's rollout (codex-acp, which forks a thread only at its end).
    Codex,
}

/// How profile `name` forks through an earlier turn; None when its agent
/// forks only at a chat's end.
pub fn turn_cut(name: &str, profile: &HarnessProfile) -> Option<TurnCut> {
    match profile.kind {
        HarnessKind::ClaudeStdio => Some(TurnCut::Claude),
        HarnessKind::Acp if derive_family(name, profile) == "codex" => Some(TurnCut::Codex),
        _ => None,
    }
}

/// Permission policy applied when no attached client answers. Read from config.json through
/// `FromStr`: a value this build does not know (one a newer build added and saved, read after a
/// rollback) reads as `ask` rather than failing the whole config, which stopped the daemon.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum PermissionPolicy {
    /// Ask attached clients; wait without limit when none is attached.
    #[default]
    Ask,
    ApproveAll,
    ApproveReads,
    /// Reads plus edits auto-approved; shell, delete and move still ask.
    /// Claude Code's "accept edits" without needing Claude's own mode.
    ApproveEdits,
    DenyAll,
    /// A reviewer's read-only shell: what approve-reads approves runs unasked (reads, searches
    /// and read-only shell commands such as `git log`, `git diff`, `grep`, `rg`, `ls`, `cat`,
    /// `sed -n`, `hub/shell_readonly.rs`), and every other tool call is denied at once, so a
    /// session with no person to ask never waits.
    Review,
}

impl std::str::FromStr for PermissionPolicy {
    type Err = String;
    fn from_str(s: &str) -> std::result::Result<Self, Self::Err> {
        match s {
            "ask" => Ok(Self::Ask),
            "approve-all" | "yolo" => Ok(Self::ApproveAll),
            "approve-reads" => Ok(Self::ApproveReads),
            "approve-edits" | "accept-edits" => Ok(Self::ApproveEdits),
            "deny-all" => Ok(Self::DenyAll),
            "review" => Ok(Self::Review),
            other => Err(format!("unknown permission policy: {other}")),
        }
    }
}

impl<'de> Deserialize<'de> for PermissionPolicy {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        let text = String::deserialize(d)?;
        Ok(text.parse().unwrap_or_else(|_| {
            tracing::warn!("permission policy {text:?} is not one this build knows; using ask");
            Self::Ask
        }))
    }
}

impl std::fmt::Display for PermissionPolicy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let s = match self {
            Self::Ask => "ask",
            Self::ApproveAll => "approve-all",
            Self::ApproveReads => "approve-reads",
            Self::ApproveEdits => "approve-edits",
            Self::DenyAll => "deny-all",
            Self::Review => "review",
        };
        f.write_str(s)
    }
}

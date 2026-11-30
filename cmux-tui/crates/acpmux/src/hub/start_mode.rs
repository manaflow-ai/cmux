//! Part of `Hub`; see `hub/mod.rs`. The permission mode a new chat starts
//! in (cx-wx93i; Lawrence 2026-10-14: "by default all chats should be in
//! skip permission mode, that user can switch back"):
//!
//! 0. the value MDM or the team policy forces for the cmux setting
//!    `agents.defaultPermissionMode`, which the app pushes
//!    (`start_mode_state.rs`): an administrator's choice beats everything
//!    below. A forced value this build does not know is `standard`, never
//!    full access;
//! 1. acpmux config.json `defaults.<harness>.permissionMode` for that family or
//!    profile (`acpmux config --set permissions.codex=ask`), then
//!    `defaultPermissionMode` (`acpmux config --set permissions.default=yolo`;
//!    acpmux without the app,
//!    tests), else the cmux setting `agents.defaultPermissionMode` (the
//!    settings file, `user_settings.rs`, else the value the app pushed):
//!    `fullAccess` (the default), `standard` (the harness's own start mode:
//!    acpmux sets nothing) or `ask` (the mode that asks before each change,
//!    `web_modes::ASKING_MODES`, else `ask`);
//! 2. full access: the harness's own mode that skips every approval
//!    (`FULL_ACCESS_MODES`: Claude Code `bypassPermissions`, the Codex
//!    bridge `agent-full-access` = approval never + danger-full-access,
//!    `yolo` where a harness names it so). A harness with no such mode starts
//!    in its family's stand-in ([`FULL_ACCESS_STANDINS`]: Antigravity `auto`),
//!    its mode that asks least, and acpmux answers the plain tool asks it still
//!    raises there (`permissions.rs` `full_access_allow`), so full access means
//!    no prompts on that harness too. A harness with neither keeps its own start
//!    mode.
//!
//! A mode picked in a chat holds for that chat only; new chats keep starting
//! in the default (Leo 2026-10-21: "i think starting in full access is ok cuz
//! the default for new chats != whatever u just temp set in an existing
//! running chat"). The default changes only where it is set: Settings, the
//! settings file, MDM or the team policy, or config.json. A
//! `lastPermissionMode` an older build saved in config.json is ignored.
//!
//! acpmux sets it with `session/set_mode` once the harness is up. Like the
//! start model it is soft: a refusal is logged (`start_default_skipped`)
//! and the chat runs the harness's own mode. Not for: a remote-origin
//! (Web) session (the remote guard settles its mode,
//! `server/remote_guard.rs`), a preset's chat (but see below), a folder profile's chat, an
//! adopted conversation, and a profile that pins its mode in its argv
//! (`profile_sets_mode`).
//!
//! A built-in Chief subagent preset that names no mode (`optchat-sub-<home id>`,
//! `config/chief_builtins.rs`) is not a preset's chat here: its chat starts as a plain one
//! (`plain_for_mode`, cmux#27847). The Chief host starts every subagent from it, and as a
//! preset's chat each ran in its harness's asking mode, which every chat it started then
//! inherited. It widens nothing a plain `acpmux new` cannot: its env is acpmux's own
//! definition or the person's (`hub/person.rs`), its args only take capabilities away, and its
//! policy is one any unix socket client may name. Chief's turn and compactor presets keep their
//! harness's own mode.
//!
//! Only the person widens a mode later (`hub/person.rs`), with two exceptions
//! ([`Hub::may_move_without_person`]), from the unix socket or the local app: a running chat may
//! move to the full-access mode new chats of its profile start in now
//! ([`Hub::is_start_full_access`]), and a Claude chat to Claude Code's own Auto
//! (`claude_stdio::OWN_MODE`) while new chats start in full access or the harness's own mode. The
//! person already chose that level for every new chat (Lawrence 2026-11-04: "set EVERY running
//! ACP chat ... to bypass permissions (yolo) now, not only new sessions"; 2026-11-05, workers stuck
//! in Manual: "u gotta fix this this is huge blocker"); no other mode that does not ask.
//!
//! Inherit (Leo 2026-10-25: "shouldn't sub-agents just inherit the bypass
//! permission situation?"): a chat an agent starts, by `session/new` from
//! its shell (`acpmux new|run`, a local `_acpmux/dispatch`) or as its
//! sub-session (`start_session`, `acpmux new --parent`), runs at its
//! starter's level, not at the person's start level. The starter is the
//! session the connection proved with its caller token (`Conn::caller`,
//! `start_gate.rs`), never the person, a peer, a Web connection or a request
//! value, and never a session a remote connection started (`remote_origin`:
//! its chats keep the rule below, a caller that asks keeps the harness's own
//! mode); a start with none is unchanged. A `session/new` start (not a
//! sub-session) inherits only from a starter in full access, or from any
//! starter under `holdAgentStartsToStarter` (off by default, user 2026-11-03:
//! "make sure cmux agent open by default will be in yolo mode"); else it runs
//! the person's configured default as a start with none does. A starter's
//! limits never bound an agent that drops its caller token anyway. Each field
//! the start leaves out is inherited on its own:
//!
//! - no policy: the defaults' (family or preset) when no wider than the
//!   starter's effective policy, else the starter's own. A starter with no
//!   policy of its own gives none (the daemon default it runs too): the
//!   daemon default as the child's own would move its mode to an asking one
//!   (`policy_mode.rs`);
//! - no mode: a policy narrower than approve-all chooses it (`policy_mode.rs`);
//!   else, on the starter's own family, the starter's exact mode (not a
//!   toggle such as `plan`, and not full access while
//!   `sessions.allowFullAccess` is off); on another family, the starter's
//!   level mapped onto the child's modes: full access to its full-access
//!   mode, a starter that asks (or reports no mode) to its asking mode, and
//!   any other to the harness's own mode (the asking one when the person's
//!   level is `ask`).
//!
//! Its harness never asks less than its starter: once its mode is set it is
//! held to the starter as the starter is then (`Hub::hold_mode`): moved to an
//! asking mode, else refused and closed (a family with no mode that asks
//! under a starter that asks). A mode the start names is held by
//! `start_gate.rs` (a mode that does not ask needs the starter's exact mode
//! or the person), and a sub-session by `subsession_guard.rs`. A policy the
//! start names is held to the starter unless the starter runs in full access
//! (`full_access_children.rs`).

use super::*;
use cmux_json::JsonSet as _;

/// The mark on a watchers' harness-feed payload that is a start-mode notice.
pub(crate) const START_MODE_NOTE: &str = "startModeChanged";

/// The cmux setting that chooses the start mode of a new chat.
pub const SETTING: &str = "agents.defaultPermissionMode";

/// Harness mode ids that skip every approval, in preference order.
pub(crate) const FULL_ACCESS_MODES: [&str; 4] =
    ["bypassPermissions", "agent-full-access", "full-access", "yolo"];

/// Full-access stand-in for a family with none of [`FULL_ACCESS_MODES`]: its least-asking
/// mode, keyed by `family_of`, not mode id or `agentInfo` (Claude Code's `auto` is a
/// classifier; dropping `bypassPermissions` as root is deliberate). Antigravity's `auto` asks
/// before every MCP call (`cmux_exec` too), no "always", so acpmux answers
/// ([`Hub::is_start_standin`]). Add a row per such harness after reading its mode.
pub(crate) const FULL_ACCESS_STANDINS: [(&str, &str); 1] = [("antigravity", "auto")];

/// Mode ids that are a temporary toggle, never inherited by a sub-session.
const TOGGLE_MODES: [&str; 1] = ["plan"];

pub(crate) fn is_toggle(mode: &str) -> bool {
    TOGGLE_MODES.contains(&mode)
}

/// `agents.defaultPermissionMode`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DefaultMode {
    /// The harness mode that skips every approval (the default).
    FullAccess,
    /// The harness's own start mode.
    Standard,
    /// The mode that asks before each change.
    Ask,
}

impl DefaultMode {
    /// Aliases: `yolo`, `full-access`, `bypassPermissions`.
    fn parse(value: &str) -> Option<Self> {
        match crate::config::normalize_permission_mode(value)? {
            "fullAccess" => Some(Self::FullAccess),
            "standard" => Some(Self::Standard),
            _ => Some(Self::Ask),
        }
    }

    /// config.json, else settings file, else `pushed` (team/MDM default), else
    /// full access, with its `Source`. Unreadable or unknown is `Standard`, so an
    /// opt-out never becomes full access.
    pub(crate) fn resolve(configured: Option<&str>, pushed: Option<&str>) -> (Self, Source) {
        if let Some(value) = configured {
            let level = Self::parse(value).unwrap_or_else(|| {
                tracing::warn!(value, "config.json defaultPermissionMode: unknown value; new chats keep the harness's own mode");
                Self::Standard
            });
            return (level, Source::Config);
        }
        let unset = || match pushed {
            None => (Self::FullAccess, Source::Default),
            Some(value) => {
                let level = Self::parse(value).unwrap_or_else(|| {
                    tracing::warn!(
                        value,
                        "{SETTING}: unknown pushed value; new chats keep the harness's own mode"
                    );
                    Self::Standard
                });
                (level, Source::Settings)
            }
        };
        match crate::user_settings::read() {
            crate::user_settings::Settings::Missing => unset(),
            crate::user_settings::Settings::Unreadable(why) => {
                tracing::warn!(
                    "{SETTING}: the settings file cannot be read ({why}); new chats keep the harness's own mode"
                );
                (Self::Standard, Source::Settings)
            }
            crate::user_settings::Settings::Parsed(doc) => {
                match crate::user_settings::value(&doc, SETTING) {
                    None | Some(Value::Null) => unset(),
                    Some(v) => {
                        let level = v.as_str().and_then(Self::parse).unwrap_or_else(|| {
                            tracing::warn!(
                                "{SETTING}: unknown value {v}; new chats keep the harness's own mode"
                            );
                            Self::Standard
                        });
                        (level, Source::Settings)
                    }
                }
            }
        }
    }
}

/// What chose a start level (full access if nothing).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Source {
    Managed,
    Harness,
    Config,
    Settings,
    Default,
}

impl Source {
    fn as_str(self) -> &'static str {
        match self {
            Self::Managed => "managed",
            Self::Harness => "harness",
            Self::Config => "config",
            Self::Settings => "settings",
            Self::Default => "default",
        }
    }
}

/// Setting as JSON to spot changes (`start_mode_state.rs`); None if absent,
/// marker if unreadable.
pub(crate) fn setting_snapshot() -> Option<String> {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Missing => None,
        crate::user_settings::Settings::Unreadable(_) => Some("\u{0}unreadable".to_owned()),
        crate::user_settings::Settings::Parsed(doc) => {
            match crate::user_settings::value(&doc, SETTING) {
                None | Some(Value::Null) => None,
                Some(value) => Some(value.to_string()),
            }
        }
    }
}

/// New chat's start level: `managed`, else `DefaultMode::resolve`.
fn start_level(
    managed: Option<&str>,
    harness: Option<&str>,
    configured: Option<&str>,
    pushed: Option<&str>,
    allowed: bool,
) -> (DefaultMode, Source) {
    let (level, source) = if managed.is_none()
        && let Some(value) = harness
    {
        let level = DefaultMode::parse(value).unwrap_or_else(|| {
            tracing::warn!(
                value,
                "defaults permissionMode: unknown value; new chats keep the harness's own mode"
            );
            DefaultMode::Standard
        });
        (level, Source::Harness)
    } else if let Some(value) = managed {
        let level = DefaultMode::parse(value).unwrap_or_else(|| {
            tracing::warn!(
                value,
                "{SETTING}: unknown managed value; new chats keep the harness's own mode"
            );
            DefaultMode::Standard
        });
        (level, Source::Managed)
    } else {
        DefaultMode::resolve(configured, pushed)
    };
    // `sessions.allowFullAccess` off.
    if level == DefaultMode::FullAccess && !allowed {
        return (DefaultMode::Standard, source);
    }
    (level, source)
}

/// Settings > Agents > Agent Sessions, "Allow Full-Access Modes".
pub const ALLOW_FULL_ACCESS: &str = "sessions.allowFullAccess";

/// Yes unless `sessions.allowFullAccess` is off; an unreadable file is no. MDM
/// can lower it (`Hub::full_access_allowed`).
pub(super) fn file_allows_full_access() -> bool {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Missing => true,
        crate::user_settings::Settings::Unreadable(_) => false,
        // `workspaceWrite` sandbox: no mode drops it (`agent_sandbox.rs`).
        crate::user_settings::Settings::Parsed(doc) => {
            !matches!(
                crate::user_settings::value(&doc, ALLOW_FULL_ACCESS),
                Some(Value::Bool(false))
            ) && crate::agent_sandbox::Sandbox::from_doc(&doc).mode
                != crate::agent_sandbox::Mode::WorkspaceWrite
        }
    }
}

pub(crate) use crate::web_modes::is_full_access;

/// The saved mode, unless it skips approvals and full access isn't `allowed`.
pub(crate) fn resumable_mode(saved: String, fallback: &str, allowed: bool) -> String {
    if is_full_access(&saved) && !allowed { fallback.to_owned() } else { saved }
}

/// `session/set_mode` to a full-access mode, or `set_config_option` of any option to one.
pub(crate) fn requests_full_access(m: &str, params: &Value) -> bool {
    let value = match m {
        method::SESSION_SET_MODE => params.get("modeId"),
        method::SESSION_SET_CONFIG_OPTION => params.get("value"),
        _ => None,
    };
    value.and_then(Value::as_str).is_some_and(is_full_access)
}

/// Refusal when full access is off or sandboxed.
pub(crate) fn full_access_off() -> RpcError {
    RpcError::new(
        -32000,
        "full-access modes are turned off in cmux Settings (sessions.allowFullAccess, agents.sandbox.mode)",
    )
    .with_data(json!({"reason": "full_access_off"}))
}

/// Whether to set a start mode (module docs; `plain`: not preset, folder
/// profile or adopted), for `session/new`, `_acpmux/start_mode`.
pub(super) fn mode_eligible(
    plain: bool,
    remote: bool,
    keep_harness_mode: bool,
    profile: &HarnessProfile,
) -> bool {
    plain && !remote && !keep_harness_mode && !profile_sets_mode(profile)
}

/// No preset, or a built-in Chief subagent preset naming no mode.
pub(super) fn plain_for_mode(preset: Option<&str>, cfg: &crate::config::Config) -> bool {
    preset.is_none_or(|name| {
        crate::config::chief_builtins::parse(name).is_some_and(|b| b.is_subagent())
            && cfg.presets.get(name).is_some_and(|p| p.mode.is_none())
    })
}

/// For `policy_mode.rs`.
pub(super) fn offered_ids(meta: &crate::store::SessionMeta) -> Vec<String> {
    available(meta)
}

/// The mode ids a session's harness offers.
fn available(meta: &crate::store::SessionMeta) -> Vec<String> {
    offered(meta).into_iter().map(|(id, _)| id).collect()
}

/// The modes a session's harness offers: id and name.
fn offered(meta: &crate::store::SessionMeta) -> Vec<(String, Option<String>)> {
    meta.modes
        .as_ref()
        .and_then(|m| m.get("availableModes"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let id = m.get("id").and_then(Value::as_str)?;
            Some((id.to_owned(), m.get("name").and_then(Value::as_str).map(str::to_owned)))
        })
        .collect()
}

/// The full-access mode among `available`, if the harness has one.
pub(crate) fn full_access_mode(available: &[String]) -> Option<String> {
    FULL_ACCESS_MODES.iter().find(|m| available.iter().any(|a| a == *m)).map(|m| (*m).to_owned())
}

/// [`FULL_ACCESS_STANDINS`] entry, if no full-access mode.
pub(crate) fn full_access_standin(family: &str, available: &[String]) -> Option<String> {
    if full_access_mode(available).is_some() {
        return None;
    }
    FULL_ACCESS_STANDINS
        .iter()
        .find(|(f, m)| *f == family && available.iter().any(|a| a == m))
        .map(|(_, m)| (*m).to_owned())
}

/// Local asking modes (remote: `web_modes`).
fn local_asking_modes(family: &str) -> &'static [&'static str] {
    // Gemini CLI packages/cli/src/acp/acpUtils.ts buildAvailableModes:
    // default asks, autoEdit approves edits, yolo all.
    if family == "gemini" {
        return &["default"];
    }
    crate::web_modes::ASKING_MODES
        .iter()
        .find(|(f, _)| *f == family)
        .map(|(_, modes)| *modes)
        .unwrap_or(&[])
}

/// Family's asking default, else `ask`.
pub(super) fn asking_mode(family: &str, available: &[String]) -> Option<String> {
    local_asking_modes(family)
        .iter()
        .chain(std::iter::once(&"ask"))
        .find(|m| available.iter().any(|a| a == *m))
        .map(|m| (*m).to_owned())
}

/// Where a chat leaving full access goes.
pub(crate) fn mode_below_full_access(family: &str, available: &[String]) -> Option<String> {
    asking_mode(family, available)
        .or_else(|| available.iter().find(|m| !is_full_access(m)).cloned())
}

/// What `access` gives a harness of `family` offering `available`.
fn mode_for(access: DefaultMode, family: &str, available: &[String]) -> Option<String> {
    match access {
        DefaultMode::FullAccess => {
            full_access_mode(available).or_else(|| full_access_standin(family, available))
        }
        DefaultMode::Standard => None,
        DefaultMode::Ask => asking_mode(family, available),
    }
}

/// Whether argv picks the mode (Claude `--permission-mode`, Gemini
/// `--approval-mode`, Codex `--sandbox`, `-a`, `-c approval_policy=`...).
pub(super) fn profile_sets_mode(profile: &HarnessProfile) -> bool {
    argv_sets_mode(&profile.argv)
}

/// `profile_sets_mode` of an argv (a session's recorded `harness_argv`).
pub(super) fn argv_sets_mode(argv: &[String]) -> bool {
    const FLAGS: [&str; 10] = [
        "--permission-mode",
        "--approval-mode",
        "--dangerously-skip-permissions",
        "--dangerously-bypass-approvals-and-sandbox",
        "--yolo",
        "--full-auto",
        "--sandbox",
        "-s",
        "--ask-for-approval",
        "-a",
    ];
    argv.iter().enumerate().any(|(i, a)| {
        FLAGS.iter().any(|f| a == f || a.starts_with(&format!("{f}=")))
            || ((a == "-c" || a == "--config")
                && argv.get(i + 1).is_some_and(|v| {
                    let v = v.trim_start();
                    v.starts_with("approval_policy") || v.starts_with("sandbox_mode")
                }))
    })
}

/// Codex-bridge-only asking modes (`start_gate.rs`); codex-acp's `read-only`
/// writes unasked (`web_modes::NON_ASKING_MODES`).
pub(super) const NARROW_MODES: [&str; 2] = ["ask", "read-only"];

/// `mode`'s level on `family`: full access, asking (`asking`: the merged table's row), or own.
fn level_of(mode: &str, family: &str, asking: &[String]) -> DefaultMode {
    if FULL_ACCESS_MODES.contains(&mode) {
        return DefaultMode::FullAccess;
    }
    let reviewed = local_asking_modes(family).contains(&mode);
    if reviewed || asking.iter().any(|m| m == mode) || NARROW_MODES.contains(&mode) {
        DefaultMode::Ask
    } else {
        DefaultMode::Standard
    }
}

/// Whether `mode` asks (or only reads).
pub(super) fn asks(mode: &str, family: &str) -> bool {
    asks_in(mode, family, &[])
}

/// `asks`, plus `asking` (`webAskingModes`).
pub(super) fn asks_in(mode: &str, family: &str, asking: &[String]) -> bool {
    level_of(mode, family, asking) == DefaultMode::Ask
}

/// Policy inherited from the starter ("Inherit"): `defaults` unless wider than its
/// own-else-`daemon` policy, then its own.
pub(super) fn inherited_policy(
    defaults: Option<PermissionPolicy>,
    own: Option<PermissionPolicy>,
    daemon: PermissionPolicy,
) -> Option<PermissionPolicy> {
    let theirs = own.unwrap_or(daemon);
    match defaults {
        Some(d) if super::person::breadth(d) <= super::person::breadth(theirs) => Some(d),
        _ => own,
    }
}

impl DefaultMode {
    fn as_str(self) -> &'static str {
        match self {
            Self::FullAccess => "fullAccess",
            Self::Standard => "standard",
            Self::Ask => "ask",
        }
    }
}

impl Hub {
    /// Whether `mode` is the full-access mode new chats on `meta`'s profile start in now; a
    /// running chat may move to it unasked. Never a remote-started chat.
    pub(super) async fn is_start_full_access(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        !meta.remote_origin
            && self.full_access_allowed()
            && full_access_mode(&available(meta)).as_deref() == Some(mode)
            && self.start_level(&meta.harness).await.0 == DefaultMode::FullAccess
    }

    /// Whether a plain new chat of `agent` (no folder profile, unpinned mode) starts in
    /// full-access `mode` now (`known_modes`). Granted by `start_gate.rs` `names_start_level`;
    /// `is_start_full_access` rechecks.
    pub(super) async fn plain_start_is(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        folder: bool,
        mode: &str,
    ) -> bool {
        let ids: Vec<String> =
            self.known_modes(agent, profile).into_iter().map(|(id, _)| id).collect();
        !folder
            && !profile_sets_mode(profile)
            && self.full_access_allowed()
            && full_access_mode(&ids).as_deref() == Some(mode)
            && self.start_level(agent).await.0 == DefaultMode::FullAccess
    }

    /// Whether a plain new Claude Code chat of `agent` (no folder profile, unpinned mode) may
    /// start in Auto (`claude_stdio::OWN_MODE`) unasked under a full-access or `standard` start
    /// level. Granted by `names_start_level` (Lawrence 2026-11-20: "we need to support auto
    /// mode for cloud mode for claude harness").
    pub(super) async fn plain_own_start_is(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        folder: bool,
        mode: &str,
    ) -> bool {
        if folder || profile_sets_mode(profile) || mode != crate::claude_stdio::OWN_MODE {
            return false;
        }
        let ids: Vec<String> =
            self.known_modes(agent, profile).into_iter().map(|(id, _)| id).collect();
        let claude = crate::config::derive_family(agent, profile) == "claude"
            || crate::claude_stdio::MODES.iter().all(|(id, ..)| ids.iter().any(|m| m == id));
        claude
            && ids.iter().any(|m| m == mode)
            && matches!(
                self.start_level(agent).await.0,
                DefaultMode::FullAccess | DefaultMode::Standard
            )
    }

    /// `plain_own_start_is` for a started chat: own mode, movable unasked, argv unpinned.
    pub(super) async fn plain_own_session_is(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        mode == crate::claude_stdio::OWN_MODE
            && !argv_sets_mode(&meta.harness_argv)
            && self.may_move_without_person(meta, mode).await
    }

    /// Whether `meta` runs `mode` as a stand-in ([`FULL_ACCESS_STANDINS`]; no full-access
    /// mode offered): cmux set it (`mode_set_by_cmux`), full access is the allowed start
    /// level, argv unpinned, not remote-started. Feeds `permissions.rs` `full_access_allow`.
    pub(super) async fn is_start_standin(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        !meta.remote_origin
            && !argv_sets_mode(&meta.harness_argv)
            && self.full_access_allowed()
            && meta.mode_set_by_cmux.as_deref() == Some(mode)
            && full_access_standin(&crate::web_modes::family_of(meta), &available(meta)).as_deref()
                == Some(mode)
            && self.start_level(&meta.harness).await.0 == DefaultMode::FullAccess
    }

    /// `plain_start_is` for a started chat: `is_start_full_access` and argv unpinned.
    pub(super) async fn plain_session_is(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        !argv_sets_mode(&meta.harness_argv) && self.is_start_full_access(meta, mode).await
    }

    /// Whether a running chat may move to `mode` unasked: its full-access start mode
    /// (`is_start_full_access`), or Auto (`claude_stdio::OWN_MODE`) under a full-access or
    /// `standard` start level. Never a remote-started chat.
    pub(super) async fn may_move_without_person(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        if self.is_start_full_access(meta, mode).await {
            return true;
        }
        // Claude by family or by its mode list.
        let offered = available(meta);
        let claude = crate::web_modes::family_of(meta) == "claude"
            || crate::claude_stdio::MODES.iter().all(|(id, ..)| offered.iter().any(|m| m == id));
        if meta.remote_origin
            || mode != crate::claude_stdio::OWN_MODE
            || !claude
            || !offered.iter().any(|m| m == mode)
        {
            return false;
        }
        // A narrower policy keeps its mode.
        let default = self.config.read().await.permission_policy;
        if super::policy_mode::narrow_policy(meta, default).is_some() {
            return false;
        }
        match self.start_level(&meta.harness).await.0 {
            DefaultMode::FullAccess | DefaultMode::Standard => true,
            DefaultMode::Ask => false,
        }
    }

    /// Start mode; `None` keeps the harness's.
    pub(super) async fn start_mode(&self, session: &Session) -> Option<String> {
        self.start_mode_of(&session.meta()).await
    }

    /// `start_mode` over `claude_stdio::MODES`, passed as `--permission-mode`; `None` if a
    /// mode is set or Claude's own stays. Set after spawn, it waited out boot: full-access
    /// `session/new` took 849-958 ms vs 114-145 ms (Linux lane VM).
    pub(super) async fn claude_spawn_start_mode(&self, session: &Session) -> Option<String> {
        let mut meta = session.meta();
        if crate::web_modes::mode_of(&meta).is_some() {
            return None;
        }
        let modes: Vec<Value> = crate::claude_stdio::MODES
            .iter()
            .map(|(id, ..)| serde_json::json!({"id": id}))
            .collect();
        meta.modes = Some(serde_json::json!({ "availableModes": modes }));
        self.start_mode_of(&meta).await
    }

    async fn start_mode_of(&self, meta: &crate::store::SessionMeta) -> Option<String> {
        let offered = available(meta);
        if offered.is_empty() {
            return None;
        }
        // A narrower own policy keeps its mode, not the start level.
        let default = self.config.read().await.permission_policy;
        let mode = match Self::mode_for_policy(meta, &offered, default) {
            Some(mode) => mode,
            None => {
                let (level, _) = self.start_level(&meta.harness).await;
                mode_for(level, &crate::web_modes::family_of(meta), &offered)
            }
        };
        mode.filter(|m| crate::web_modes::mode_of(meta).as_deref() != Some(m.as_str()))
    }

    /// `start_mode` at proven `starter`'s level ("Inherit"); none or gone: `start_mode`.
    pub(super) async fn start_mode_for(
        &self,
        session: &Session,
        starter: Option<&str>,
    ) -> Option<String> {
        let theirs = starter.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id));
        let Some(theirs) = theirs.map(|s| s.meta()) else { return self.start_mode(session).await };
        let meta = session.meta();
        let offered = available(&meta);
        if offered.is_empty() {
            return None;
        }
        let default = self.config.read().await.permission_policy;
        let mode = match Self::mode_for_policy(&meta, &offered, default) {
            Some(mode) => mode,
            None => self.inherited_mode(&theirs, &meta, &offered).await,
        };
        mode.filter(|m| crate::web_modes::mode_of(&meta).as_deref() != Some(m.as_str()))
    }

    /// Mode `meta` inherits from `theirs`.
    async fn inherited_mode(
        &self,
        theirs: &crate::store::SessionMeta,
        meta: &crate::store::SessionMeta,
        offered: &[String],
    ) -> Option<String> {
        let family = crate::web_modes::family_of(meta);
        let allowed = self.full_access_allowed();
        if crate::web_modes::family_of(theirs) == family
            && let Some(mode) = crate::web_modes::mode_of(theirs)
            && offered.contains(&mode)
            && !TOGGLE_MODES.contains(&mode.as_str())
            && (allowed || !is_full_access(&mode))
        {
            return Some(mode);
        }
        let access = self.caller_access(theirs);
        if access == super::subsession_guard::Access::Full && allowed {
            return full_access_mode(offered);
        }
        let asks = access == super::subsession_guard::Access::Asks
            || self.start_level(&meta.harness).await.0 == DefaultMode::Ask;
        if !asks {
            return None;
        }
        // Reviewed mode, else `webAskingModes`.
        let table = self.web_modes();
        asking_mode(&family, offered)
            .or_else(|| table.modes(&family).iter().find(|m| offered.contains(m)).cloned())
    }

    /// Inherited full access is cmux's (`full_access_by_cmux`) only if the starter's is.
    pub(super) fn inherited_full_access_is_cmux_only_if_theirs(
        &self,
        session: &Session,
        starter: Option<&str>,
    ) {
        let Some(theirs) = starter.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id))
        else {
            return;
        };
        if super::trust_wait::full_access_by_cmux(&theirs.meta()) {
            return;
        }
        {
            let mut m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if !m.mode_set_by_cmux.as_deref().is_some_and(is_full_access) {
                return;
            }
            m.mode_set_by_cmux = None;
        }
        self.save_meta(session);
    }

    /// Own policy (none: default); unparsable is `ask`.
    pub(super) fn own_policy(&self, id: &str) -> Option<PermissionPolicy> {
        let s = self.resolve(id).ok().filter(|s| s.id == id)?;
        let own = s.read_meta(|m| m.permission_policy.clone())?;
        Some(own.parse().unwrap_or(PermissionPolicy::Ask))
    }

    /// A resumed chat back in full access while `sessions.allowFullAccess` is off moves to
    /// `mode_below_full_access`, else `full_access_off` (caller stops the agent).
    pub(super) async fn leave_full_access_if_off(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        off: &super::full_access_bound::OffLatch,
    ) -> Result<(), RpcError> {
        let meta = session.meta();
        let Some(current) = crate::web_modes::mode_of(&meta) else { return Ok(()) };
        if !is_full_access(&current) || off.allows_full_access() {
            return Ok(());
        }
        let family = crate::web_modes::family_of(&meta);
        let (Some(sid), Some(mode)) =
            (meta.agent_session_id.clone(), mode_below_full_access(&family, &available(&meta)))
        else {
            tracing::warn!(session = %session.id, "resume: full access is off and {current} offers no other mode");
            return Err(full_access_off());
        };
        if let Err(e) =
            child.request(method::SESSION_SET_MODE, json!({"sessionId": sid, "modeId": mode})).await
        {
            tracing::warn!(session = %session.id, "resume: leaving {current}: {}", e.message);
            return Err(full_access_off());
        }
        tracing::info!(session = %session.id, "resume: full access is off; {current} runs as {mode}");
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_set_by_cmux =
            Some(mode.clone());
        self.write_mode_state(session, [ModeWrite::CurrentMode(json!(mode))]);
        Ok(())
    }

    /// `leave_full_access_if_off` at start: full access stops the agent, chat stays idle.
    /// Pinned modes (`--yolo`) stay, bar a narrower policy (`hold_policy_mode`).
    pub(super) async fn cap_full_access(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        profile: &HarnessProfile,
        off: &super::full_access_bound::OffLatch,
    ) -> Result<(), RpcError> {
        let mut refused = None;
        if !profile_sets_mode(profile)
            && let Err(e) = self.leave_full_access_if_off(session, child, off).await
        {
            refused = Some(e);
        }
        // MDM off (#23322): full access in any form acpmux sees is refused.
        if refused.is_none() && self.managed_off_runs_full_access(off, session) {
            refused = Some(full_access_off());
        }
        // Uses the start's one read of `off`, taken before the await (review 2 of #26257).
        if let Some(e) = refused {
            self.stop_full_access_agent(session, off.off()).await;
            return Err(e);
        }
        // A narrower policy beats a pinned mode; failing it stops the start.
        if let Err(e) = self.hold_policy_mode(session, child, profile_sets_mode(profile)).await {
            let record = super::policy_mode::refusal_record(&e);
            self.stop_started_agent(session, false, "policy_refused", record).await;
            return Err(e);
        }
        Ok(())
    }

    /// Stops a full-access agent the setting forbids; the chat idles until its next prompt.
    /// `managed`: MDM's off.
    pub(super) async fn stop_full_access_agent(&self, session: &Arc<Session>, managed: bool) {
        self.stop_started_agent(session, managed, "full_access_refused", json!({})).await;
    }

    /// For any refusal; logs `event`/`record` once ended.
    pub(super) async fn stop_started_agent(
        &self,
        session: &Arc<Session>,
        managed: bool,
        event: &str,
        record: Value,
    ) {
        // Lock not held while it ends; under MDM's off it is retired under it
        // (`end_managed_full_access`), dropping queued reports.
        let started = {
            let mut slot = session.child.lock().await;
            let started = slot.take();
            if let Some(started) = started.as_ref().filter(|_| managed) {
                session.floor.retired_through.fetch_max(started.generation, Ordering::SeqCst);
            }
            started
        };
        if managed && started.is_some() {
            let _m = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            session.floor.report_epoch.fetch_add(1, Ordering::SeqCst);
            session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        }
        if let Some(started) = started {
            // A stalled host is ended by nonce below (review 31 of #23322).
            let grace = super::shutdown::SHUTDOWN_GRACE;
            if tokio::time::timeout(grace * 2, started.terminate(grace)).await.is_err() {
                tracing::warn!(session = %session.id, "its full-access agent did not end in time; its host is ended");
            }
        }
        // A host that outlived the grace would be re-adopted, still in full access.
        if Self::host_record_live(&session.id) {
            self.end_unadopted_host(session).await;
        }
        self.set_status(session, NotWaiting::Idle);
        self.append(session, "mux", event, record);
    }

    /// Whether the person's new `harness` chats start in full access; remote starts
    /// carry it (`full_access_children.rs`).
    pub(super) async fn person_starts_full_access(&self, harness: &str) -> bool {
        self.start_level(harness).await.0 == DefaultMode::FullAccess
    }

    /// The level new chats on profile `harness` start at now, and what chose it.
    async fn start_level(&self, harness: &str) -> (DefaultMode, Source) {
        let (state, own, configured) = {
            let cfg = self.config.read().await;
            let path = super::start_mode_state::state_file(&cfg);
            (
                self.update_start_mode_state(path.as_deref(), |_| {}).1,
                cfg.defaults_for(harness).permission_mode,
                cfg.default_permission_mode.clone(),
            )
        };
        start_level(
            state.managed.as_deref(),
            own.as_deref(),
            configured.as_deref(),
            state.pushed.as_deref(),
            self.full_access_allowed(),
        )
    }

    /// `_acpmux/start_mode` (read-only): a plain new chat's mode on `harness`/preset in `cwd`,
    /// per `new_session` (`mode_eligible`, `start_level`, `mode_for`). `modeId` null: remote,
    /// ineligible, harness's own kept, or modes unknown. `fullAccess: "managed"`: MDM/team off.
    pub async fn start_mode_answer(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: Option<std::path::PathBuf>,
        remote: bool,
    ) -> Result<Value, RpcError> {
        // Remote: answered before resolving anything, so no folders, profiles or settings leak.
        if remote {
            return Ok(
                json!({"harness": null, "modeId": null, "name": null, "level": null, "source": null}),
            );
        }
        // As session/new: harness discovery and launcher checks finish first.
        self.wait_startup().await;
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        // Managed off marks every answer.
        let managed_off = self.full_access_managed_off();
        let mark = |mut answer: Value| {
            if managed_off {
                answer.set("fullAccess", json!("managed"));
            }
            answer
        };
        let (agent, profile, eligible, policy) = {
            let cfg = self.config.read().await;
            let r = self.resolve_new(&cfg, harness, &preset, None, remote, cwd.as_deref())?;
            let plain = plain_for_mode(r.preset_name.as_deref(), &cfg) && r.folder_root.is_none();
            let terminal = r.profile.kind == crate::config::HarnessKind::Terminal;
            let eligible = !terminal && mode_eligible(plain, remote, false, &r.profile);
            // Preset/defaults policy, else the default (deny-all).
            let policy = (!terminal)
                .then(|| super::policy_mode::narrower(r.defaults.policy, cfg.permission_policy))
                .flatten();
            (r.agent, r.profile, eligible, policy)
        };
        let none =
            json!({"harness": agent, "modeId": null, "name": null, "level": null, "source": null});
        let family = crate::config::derive_family(&agent, &profile);
        let modes = self.known_modes(&agent, &profile);
        let ids: Vec<String> = modes.iter().map(|(id, _)| id.clone()).collect();
        let name_of = |mode: &Option<String>| {
            mode.as_ref()
                .and_then(|m| modes.iter().find(|(id, _)| id == m))
                .and_then(|(_, n)| n.clone())
        };
        // A narrower policy chooses the mode on every chat, eligible or not.
        if let Some(policy) = policy {
            let mode = super::policy_mode::policy_mode(policy, &family, &ids);
            if mode.is_none() {
                return Ok(mark(none));
            }
            return Ok(mark(json!({
                "harness": agent,
                "modeId": mode,
                "name": name_of(&mode),
                "level": DefaultMode::Ask.as_str(),
                "source": "policy",
            })));
        }
        if !eligible {
            return Ok(mark(none));
        }
        let (level, source) = self.start_level(&agent).await;
        let mode = mode_for(level, &family, &ids);
        Ok(mark(json!({
            "harness": agent,
            "modeId": mode,
            "name": name_of(&mode),
            "level": level.as_str(),
            "source": source.as_str(),
        })))
    }

    /// `agent`'s modes per its newest chat, else our Claude backend's.
    fn known_modes(&self, agent: &str, profile: &HarnessProfile) -> Vec<(String, Option<String>)> {
        let all: Vec<Arc<Session>> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect();
        let of_agent: Vec<Arc<Session>> = all
            .into_iter()
            .filter(|s| s.meta.lock().unwrap_or_else(|e| e.into_inner()).harness == agent)
            .collect();
        let reported = newest_first(of_agent)
            .iter()
            .map(|s| {
                let meta = s.meta.lock().unwrap_or_else(|e| e.into_inner());
                // Its permission modes, as the composer shows them (`permission_modes.rs`).
                if super::permission_modes::of_session(&meta).is_none() {
                    Vec::new()
                } else {
                    offered(&meta)
                }
            })
            .find(|m| !m.is_empty());
        reported.unwrap_or_else(|| {
            if profile.kind == crate::config::HarnessKind::ClaudeStdio {
                crate::claude_stdio::MODES
                    .iter()
                    .map(|(id, name, _)| ((*id).to_owned(), Some((*name).to_owned())))
                    .collect()
            } else {
                Vec::new()
            }
        })
    }

    /// `_acpmux/harnesses` `reported` for `agent`: modes and config options
    /// (`session/set_config_option`) from its newest chat, else `probed_choices`, else our Claude
    /// backend's modes; pickers before any chat (New Task). Definitions only; None if unknown.
    pub(super) fn reported_options(&self, agent: &str, profile: &HarnessProfile) -> Option<Value> {
        let all: Vec<Arc<Session>> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect();
        let of_agent: Vec<Arc<Session>> = all
            .into_iter()
            .filter(|s| s.meta.lock().unwrap_or_else(|e| e.into_inner()).harness == agent)
            .collect();
        let newest = newest_first(of_agent);
        let mode_row = |m: &Value| -> Option<Value> {
            let id = m.get("id").and_then(Value::as_str)?;
            let mut row = json!({"id": id});
            for key in ["name", "description"] {
                if let Some(text) = m.get(key).and_then(Value::as_str) {
                    row.set(key, json!(text));
                }
            }
            Some(row)
        };
        let mode_rows = |modes: Option<&Value>| -> Option<Vec<Value>> {
            let list: Vec<Value> = modes
                .and_then(|m| m.get("availableModes"))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(mode_row)
                .collect();
            (!list.is_empty()).then_some(list)
        };
        // Probe's `session/new` (`model_probe.rs`) before any chat reports (Pi: options only,
        // `permission_modes.rs`).
        let probed =
            self.probed_choices.lock().unwrap_or_else(|e| e.into_inner()).get(agent).cloned();
        let modes: Vec<Value> = newest
            .iter()
            .find_map(|s| {
                mode_rows(
                    super::permission_modes::of_session(
                        &s.meta.lock().unwrap_or_else(|e| e.into_inner()),
                    )
                    .as_ref(),
                )
            })
            .or_else(|| {
                probed.as_ref().and_then(|(modes, options)| {
                    mode_rows(
                        super::permission_modes::permission_modes(modes.as_ref(), options.as_ref())
                            .as_ref(),
                    )
                })
            })
            .unwrap_or_else(|| {
                if profile.kind == crate::config::HarnessKind::ClaudeStdio {
                    crate::claude_stdio::MODES
                        .iter()
                        .map(|(id, name, about)| json!({"id": id, "name": name, "description": about}))
                        .collect()
                } else {
                    Vec::new()
                }
            });
        let option_defs = |options: Option<&Value>| -> Option<Vec<Value>> {
            let list: Vec<Value> = options
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|o| o.get("id").and_then(Value::as_str).is_some())
                .map(|o| {
                    let mut o = o.clone();
                    let id = o.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
                    if let Some(map) = o.as_object_mut() {
                        map.remove("currentValue");
                        // Remote-settable (`web_modes::FREE_CONFIG_IDS`).
                        map.insert(
                            "remoteSettable".into(),
                            json!(crate::web_modes::FREE_CONFIG_IDS.contains(&id.as_str())),
                        );
                    }
                    o
                })
                .collect();
            (!list.is_empty()).then_some(list)
        };
        let options: Vec<Value> = newest
            .iter()
            .find_map(|s| {
                option_defs(
                    s.meta.lock().unwrap_or_else(|e| e.into_inner()).config_options.as_deref(),
                )
            })
            .or_else(|| probed.as_ref().and_then(|(_, options)| option_defs(options.as_ref())))
            .unwrap_or_default();
        if modes.is_empty() && options.is_empty() {
            return None;
        }
        let mut reported = json!({"modes": modes, "configOptions": options});
        // Probe's own start mode (Antigravity's `default`), for the Mode chip when acpmux sets
        // none.
        if let Some(own) = probed
            .as_ref()
            .and_then(|(modes, _)| {
                modes.as_ref()?.get("currentModeId")?.as_str().map(str::to_owned)
            })
            .filter(|own| modes.iter().any(|m| m.get("id").and_then(Value::as_str) == Some(own)))
        {
            reported.set("startModeId", json!(own));
        }
        Some(reported)
    }

    /// Notes watchers (`_acpmux/start_mode_changed`) to re-ask; rides `server/harness_admin.rs`
    /// `watch_note`.
    pub(super) fn start_mode_changed(&self) {
        self.send_harness_change(json!({ (START_MODE_NOTE): true }));
    }
}

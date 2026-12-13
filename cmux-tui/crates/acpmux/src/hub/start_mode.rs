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
//!    in its family's stand-in ([`FULL_ACCESS_STANDINS`]: Antigravity `auto`, else
//!    `accept-edits`, else `default`),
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

/// The backing mode for synthetic full access on a harness family that offers none of
/// [`FULL_ACCESS_MODES`]: its mode that asks least, keyed by the family from cmux's config
/// (`family_of`), never by the mode id alone or the agent's own `agentInfo`. A mode id means
/// what its harness says: Claude Code's `auto` is its classifier, and a Claude Code that drops
/// `bypassPermissions` (as root) refused full access on purpose. Antigravity's `auto` approves
/// edits and safe commands but asks before irreversible actions and MCP tool calls (cmux's own
/// `cmux_exec` included), and Antigravity offers no full-access mode over ACP. cmux adds a
/// synthetic [`SYNTHETIC_FULL_ACCESS_ID`] (`full-access`) entry to its `availableModes`: selecting
/// it runs the harness in its backing mode (`auto`) while acpmux answers plain tool asks
/// (`permissions.rs` `full_access_allow`), and selecting `auto` itself runs the harness's real
/// Auto mode without overriding its asks. Add a row for each harness that offers no full-access
/// mode, after reading what its mode allows.
///
/// Each family lists its backing modes in preference order, so Full access works whatever the
/// harness offers this session (cmux#74355): an `agy` without Auto (its account not loaded yet,
/// or "Auto mode is not available: it needs the OS terminal sandbox") runs Full access on Accept
/// edits, else Default, and acpmux answers every plain tool ask there all the same.
pub(crate) const FULL_ACCESS_STANDINS: [(&str, &[&str]); 1] =
    [("antigravity", &["auto", "accept-edits", "default"])];

/// The first backing mode of `family` ([`FULL_ACCESS_STANDINS`]) among `offered`.
fn standin_among(family: &str, offered: &[String]) -> Option<&'static str> {
    FULL_ACCESS_STANDINS
        .iter()
        .find(|(f, _)| *f == family)
        .and_then(|(_, modes)| modes.iter().find(|m| offered.iter().any(|a| a == *m)))
        .copied()
}

/// The synthetic full-access mode added to families in [`FULL_ACCESS_STANDINS`].
pub(crate) const SYNTHETIC_FULL_ACCESS_ID: &str = "full-access";
const SYNTHETIC_FULL_ACCESS_NAME: &str = "Full access";
const SYNTHETIC_FULL_ACCESS_DESCRIPTION: &str = "Run actions without asking.";

/// Mode ids that are a temporary toggle, never inherited by a sub-session.
const TOGGLE_MODES: [&str; 1] = ["plan"];

/// Whether `mode` is a temporary toggle ([`TOGGLE_MODES`]), which a sub-session never inherits.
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
    /// `fullAccess` (also `yolo`, `full-access`, `bypassPermissions`), `standard` or `ask`
    /// (`config::normalize_permission_mode`).
    fn parse(value: &str) -> Option<Self> {
        match crate::config::normalize_permission_mode(value)? {
            "fullAccess" => Some(Self::FullAccess),
            "standard" => Some(Self::Standard),
            _ => Some(Self::Ask),
        }
    }

    /// acpmux config.json's `defaultPermissionMode` when it names one, else
    /// the setting as the settings file holds it now, and which of them
    /// chose. No file or no key is the value the app pushed for it (a team
    /// default or an MDM recommended value, `pushed`), else full access
    /// (Lawrence's default). A file
    /// that does not parse, or a value this build does not know, is
    /// `Standard`: a person's opt-out that acpmux cannot read never becomes
    /// full access.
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

/// What chose a start level: a value policy forces, the harness's own
/// `defaults.<harness>.permissionMode`, config.json, the cmux setting, or
/// nothing (full access).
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

/// The cmux setting as the settings file holds it now, to see a change
/// (`start_mode_state.rs`): its value as compact JSON, `None` with no file or
/// no key, and a marker for a file that cannot be read.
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

/// The level a new chat starts at (module docs): the forced value
/// (`managed`), else `DefaultMode::resolve` (with `pushed`). With
/// `sessions.allowFullAccess` off, full access starts as Standard, whatever
/// chose it.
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
    // `sessions.allowFullAccess` off: no chat starts in a mode that skips every approval.
    if level == DefaultMode::FullAccess && !allowed {
        return (DefaultMode::Standard, source);
    }
    (level, source)
}

/// The cmux setting that allows the modes that skip every approval (Settings > Agents > Agent
/// Sessions, "Allow Full-Access Modes").
pub const ALLOW_FULL_ACCESS: &str = "sessions.allowFullAccess";

/// Whether the settings file lets a mode that skips every approval run: yes unless it turns
/// `sessions.allowFullAccess` off. A settings file that cannot be read fails closed (no). The
/// effective answer is `Hub::full_access_allowed` (`full_access_bound.rs`), which MDM can lower.
pub(super) fn file_allows_full_access() -> bool {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Missing => true,
        crate::user_settings::Settings::Unreadable(_) => false,
        // `agents.sandbox.mode` `workspaceWrite` keeps every agent in its workspace: no mode
        // that drops the sandbox runs (`agent_sandbox.rs`).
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

/// The mode a resumed chat runs in: its saved mode, or the harness default (`fallback`) when the
/// saved one skips every approval and `sessions.allowFullAccess` is off (`allowed`).
pub(crate) fn resumable_mode(saved: String, fallback: &str, allowed: bool) -> String {
    if is_full_access(&saved) && !allowed { fallback.to_owned() } else { saved }
}

/// Whether a session request switches into a full-access mode: `session/set_mode` to one, or
/// `session/set_config_option` of any option whose value is one (not only the `mode` option).
pub(crate) fn requests_full_access(m: &str, params: &Value) -> bool {
    let value = match m {
        method::SESSION_SET_MODE => params.get("modeId"),
        method::SESSION_SET_CONFIG_OPTION => params.get("value"),
        _ => None,
    };
    value.and_then(Value::as_str).is_some_and(is_full_access)
}

/// The refusal of a full-access mode while `sessions.allowFullAccess` is off or
/// `agents.sandbox.mode` is `workspaceWrite`.
pub(crate) fn full_access_off() -> RpcError {
    RpcError::new(
        -32000,
        "full-access modes are turned off in cmux Settings (sessions.allowFullAccess, agents.sandbox.mode)",
    )
    .with_data(json!({"reason": "full_access_off"}))
}

/// Whether acpmux sets a start mode on a new chat at all (module docs):
/// `plain` is a chat that is not an adopted conversation, a preset's or a
/// folder profile's; never a remote-origin chat, a handoff that keeps the
/// harness's mode, or a profile that pins its mode. `session/new` and
/// `_acpmux/start_mode` both decide with this.
pub(super) fn mode_eligible(
    plain: bool,
    remote: bool,
    keep_harness_mode: bool,
    profile: &HarnessProfile,
) -> bool {
    plain && !remote && !keep_harness_mode && !profile_sets_mode(profile)
}

/// Whether a chat from `preset` (none: no preset) starts in the start mode as a plain chat does
/// (module docs): no preset, or a built-in Chief subagent preset that names no mode.
pub(super) fn plain_for_mode(preset: Option<&str>, cfg: &crate::config::Config) -> bool {
    preset.is_none_or(|name| {
        crate::config::chief_builtins::parse(name).is_some_and(|b| b.is_subagent())
            && cfg.presets.get(name).is_some_and(|p| p.mode.is_none())
    })
}

/// The mode ids a session's harness offers, for the policy modes (`policy_mode.rs`).
pub(super) fn offered_ids(meta: &crate::store::SessionMeta) -> Vec<String> {
    available(meta)
}

/// The mode ids a session's harness offers.
fn available(meta: &crate::store::SessionMeta) -> Vec<String> {
    offered(meta).into_iter().map(|(id, _)| id).collect()
}

/// The modes a session's harness offers: id and name.
fn offered(meta: &crate::store::SessionMeta) -> Vec<(String, Option<String>)> {
    meta.modes.as_ref().map(super::permission_modes::offered_from).unwrap_or_default()
}

/// The full-access mode among `available`, if the harness has one.
pub(crate) fn full_access_mode(available: &[String]) -> Option<String> {
    FULL_ACCESS_MODES.iter().find(|m| available.iter().any(|a| a == *m)).map(|m| (*m).to_owned())
}

/// The stand-in for full access of `family` among `available` ([`FULL_ACCESS_STANDINS`]), only
/// when the harness offers no full-access mode.
pub(crate) fn full_access_standin(family: &str, available: &[String]) -> Option<String> {
    if full_access_mode(available).is_some() {
        return None;
    }
    standin_among(family, available).map(str::to_owned)
}

/// Appends the synthetic [`SYNTHETIC_FULL_ACCESS_ID`] row to `modes["availableModes"]` when
/// `family` is in [`FULL_ACCESS_STANDINS`], offers its backing mode, and offers no native
/// full-access mode.
pub(crate) fn augment_standin_modes(family: &str, modes: &mut Value) {
    let Some(list) = modes.get_mut("availableModes").and_then(Value::as_array_mut) else {
        return;
    };
    let ids: Vec<String> = list
        .iter()
        .filter_map(|m| m.get("id").and_then(Value::as_str).map(str::to_owned))
        .collect();
    if full_access_standin(family, &ids).is_none() {
        return;
    }
    list.push(json!({
        "id": SYNTHETIC_FULL_ACCESS_ID,
        "name": SYNTHETIC_FULL_ACCESS_NAME,
        "description": SYNTHETIC_FULL_ACCESS_DESCRIPTION,
    }));
}

/// The wire mode id to send to the child agent for `mode_id` when `mode_id` is cmux's synthetic
/// [`SYNTHETIC_FULL_ACCESS_ID`] on a [`FULL_ACCESS_STANDINS`] family (e.g. Antigravity's `auto`).
/// Returns `None` when `mode_id` should be sent as-is.
pub(crate) fn standin_wire_mode(
    family: &str,
    meta: &crate::store::SessionMeta,
    mode_id: &str,
) -> Option<&'static str> {
    if mode_id != SYNTHETIC_FULL_ACCESS_ID {
        return None;
    }
    standin_among(family, &available(meta))
}

/// Local harness modes that ask before changes. Remote eligibility remains in `web_modes`.
fn local_asking_modes(family: &str) -> &'static [&'static str] {
    // Gemini CLI, packages/cli/src/acp/acpUtils.ts buildAvailableModes:
    // default prompts for approval, autoEdit approves edits, yolo approves everything.
    // Antigravity (`agy acp`): default asks before edits and commands.
    // Do not infer remote eligibility from a local permission-mode mapping.
    if family == "gemini" || family == "antigravity" {
        return &["default"];
    }
    crate::web_modes::ASKING_MODES
        .iter()
        .find(|(f, _)| *f == family)
        .map(|(_, modes)| *modes)
        .unwrap_or(&[])
}

/// The mode that asks before each change among `available`: the family's
/// local asking default, else a mode named `ask`.
pub(super) fn asking_mode(family: &str, available: &[String]) -> Option<String> {
    local_asking_modes(family)
        .iter()
        .chain(std::iter::once(&"ask"))
        .find(|m| available.iter().any(|a| a == *m))
        .map(|m| (*m).to_owned())
}

/// The mode a chat that must leave full access moves to: the family's asking mode, else the first
/// offered mode that does not skip approvals.
pub(crate) fn mode_below_full_access(family: &str, available: &[String]) -> Option<String> {
    asking_mode(family, available)
        .or_else(|| available.iter().find(|m| !is_full_access(m)).cloned())
}

/// What `access` gives a harness of `family` offering `available`.
fn mode_for(access: DefaultMode, family: &str, available: &[String]) -> Option<String> {
    match access {
        DefaultMode::FullAccess => full_access_mode(available).or_else(|| {
            full_access_standin(family, available).map(|_| SYNTHETIC_FULL_ACCESS_ID.to_owned())
        }),
        DefaultMode::Standard => None,
        DefaultMode::Ask => asking_mode(family, available),
    }
}

/// Whether a profile chooses its permission mode in its own argv (Claude
/// Code `--permission-mode`, Gemini `--approval-mode` or a skip flag, Codex `--sandbox`, `-s`,
/// `--ask-for-approval`, `-a`, a full-auto or bypass flag, or `-c
/// approval_policy=` / `sandbox_mode=`). Then no start mode is set over it.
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

/// Modes that ask (or only read) on harnesses the asking table leaves out:
/// the Codex bridge's `ask` and `read-only`. The start gate takes them on the
/// bridge alone (`start_gate.rs`): the codex-acp adapter's `read-only` writes
/// in the workspace without asking (`web_modes::NON_ASKING_MODES`).
pub(super) const NARROW_MODES: [&str; 2] = ["ask", "read-only"];

/// The level of mode `mode` on a harness of `family`: a full-access mode,
/// a mode that asks before each change (`asking`: the merged asking table's
/// row for the family), or any other (the harness's own).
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

/// Whether mode `mode` of a harness of `family` asks before each change (or only reads).
pub(super) fn asks(mode: &str, family: &str) -> bool {
    asks_in(mode, family, &[])
}

/// `asks`, also counting `asking`: the configured asking modes of `family` (`webAskingModes`).
pub(super) fn asks_in(mode: &str, family: &str, asking: &[String]) -> bool {
    level_of(mode, family, asking) == DefaultMode::Ask
}

/// The policy a chat that names none inherits from its starter (module docs, "Inherit"):
/// `defaults` (its family's or preset's) when no wider than the starter's effective policy (its
/// own, else `daemon`), else the starter's own (none: the daemon default, as the starter runs).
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
    /// Whether `mode` is the full-access mode a new chat on `meta`'s profile starts in now (module
    /// docs): the start level is full access, full access is allowed here, and `mode` is the
    /// harness's own full-access mode. A running chat may move to it without the person. Never a
    /// chat a remote connection started: the start mode never applies to one (module docs).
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

    /// Whether a plain new chat of profile `agent` (no folder profile, a profile that does not
    /// pin its mode) would start in `mode` now (module docs): the start level is full access, full
    /// access is allowed here, and `mode` is the full-access mode the harness offers as its chats
    /// report it (`known_modes`). The start gate grants a request that names it
    /// (`start_gate.rs` `names_start_level`); the started session is checked again with
    /// `is_start_full_access`.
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

    /// Whether a plain new chat of Claude Code profile `agent` (no folder profile, a profile that
    /// does not pin its mode) may start in `mode` without the person because it is Claude Code's own
    /// mode (`claude_stdio::OWN_MODE`, Auto) and the person's start level covers it: full access or
    /// the harness's own (`standard`), as `may_move_without_person` lets a running chat move to it.
    /// Auto asks less than Manual and more than full access. The start gate grants a request that
    /// names it (`start_gate.rs` `names_start_level`; a Cloud start the person picked Auto for,
    /// Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness"); the
    /// started session is checked again with `may_move_without_person`.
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

    /// `plain_own_start_is` for a chat that started: Claude Code's own mode, which the chat may
    /// move to without the person (`may_move_without_person`), and the argv it started with does
    /// not pin its mode.
    pub(super) async fn plain_own_session_is(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        mode == crate::claude_stdio::OWN_MODE
            && !argv_sets_mode(&meta.harness_argv)
            && self.may_move_without_person(meta, mode).await
    }

    /// `plain_start_is` for a chat that started: the mode is the full-access one it offers and
    /// its profile's chats start in (`is_start_full_access`), and the argv it started with does
    /// not pin its mode.
    pub(super) async fn plain_session_is(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        !argv_sets_mode(&meta.harness_argv) && self.is_start_full_access(meta, mode).await
    }

    /// The synthetic Full access mode for a chat saved in `mode` when `mode` is its family's
    /// stand-in backing ([`FULL_ACCESS_STANDINS`], Antigravity's `auto`) and the chat may move to
    /// Full access without the person (`is_start_full_access`, its argv pins no mode). Before the
    /// synthetic row (cmux#69088) that backing mode was Antigravity's full access, so its chats sat
    /// in it; afterwards they asked again. Leo 2026-12-01: "make the gemini all on turbo mode".
    pub(super) async fn standin_to_full_access(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> Option<&'static str> {
        let family = crate::web_modes::family_of(meta);
        let backing = standin_wire_mode(&family, meta, SYNTHETIC_FULL_ACCESS_ID)?;
        (mode == backing && self.plain_session_is(meta, SYNTHETIC_FULL_ACCESS_ID).await)
            .then_some(SYNTHETIC_FULL_ACCESS_ID)
    }

    /// Whether a running chat may move to `mode` without the person (module docs): the
    /// full-access mode its profile's new chats start in now (`is_start_full_access`), or Claude
    /// Code's own start mode (`claude_stdio::OWN_MODE`, Auto) while new chats start at a level no
    /// narrower than it: full access (allowed here) or the harness's own (`standard`). Auto asks
    /// less than Manual but more than full access, so either level the person picked already
    /// covers it; under `ask` it stays the person's. Never a chat a remote connection started.
    pub(super) async fn may_move_without_person(
        &self,
        meta: &crate::store::SessionMeta,
        mode: &str,
    ) -> bool {
        if self.is_start_full_access(meta, mode).await {
            return true;
        }
        // A Claude chat: its family, or (a profile under another name) Claude Code's own modes.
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
        // A chat whose policy is narrower than approve-all keeps the mode that holds it
        // (`policy_mode.rs`).
        let default = self.config.read().await.permission_policy;
        if super::policy_mode::narrow_policy(meta, default).is_some() {
            return false;
        }
        match self.start_level(&meta.harness).await.0 {
            DefaultMode::FullAccess | DefaultMode::Standard => true,
            DefaultMode::Ask => false,
        }
    }

    /// The mode a new chat on `session` starts in (module docs), or `None`
    /// to keep the harness's own.
    pub(super) async fn start_mode(&self, session: &Session) -> Option<String> {
        self.start_mode_of(&session.meta()).await
    }

    /// The start mode a fresh Claude Code chat on `session` spawns in (`--permission-mode`), by
    /// the rules of `start_mode` over Claude Code's own mode list (`claude_stdio::MODES`), or
    /// `None` when it has a mode already or keeps Claude Code's own. Set after the spawn, the
    /// mode was a `set_permission_mode` that Claude Code answers only once it has booted: every
    /// full-access start (a Cloud chat's) waited that boot out in `session/new` (849 to 958 ms
    /// on a Linux lane VM, where an asking start, spawned in its mode, took 114 to 145 ms).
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

    /// The mode a fresh Claude Code chat whose `session/new` names one (`StartModeAsk`) spawns in
    /// (`--permission-mode`), or `None` to start as before and let `start_in_mode` set it. Only
    /// a mode `start_in_mode` would then grant as is: one of Claude Code's own, full access only
    /// where it is allowed, none a narrower policy refuses (`refuse_wider_mode`), and without the
    /// person only what `start_mode_check` grants. Set after the spawn, it was a
    /// `set_permission_mode` that Claude Code answers only once booted: every Cloud start names its
    /// mode, and its `session/new` waited that boot out (1.1 to 1.4 s here, 2 to 9 s on a VM).
    pub(super) async fn claude_spawn_asked_mode(
        &self,
        session: &Session,
        ask: &super::person::StartModeAsk,
    ) -> Option<String> {
        let mut meta = session.meta();
        if crate::web_modes::mode_of(&meta).is_some() {
            return None;
        }
        let mode = ask.start.mode.as_str();
        if !crate::claude_stdio::MODES.iter().any(|(id, ..)| *id == mode) {
            return None;
        }
        if is_full_access(mode) && !self.full_access_allowed() {
            return None;
        }
        let modes: Vec<Value> = crate::claude_stdio::MODES
            .iter()
            .map(|(id, ..)| serde_json::json!({"id": id}))
            .collect();
        meta.modes = Some(serde_json::json!({ "availableModes": modes }));
        if self.wider_mode_policy(&meta, mode, false).await.is_some() {
            return None;
        }
        if !ask.person {
            let family = crate::web_modes::family_of(&meta);
            let target = super::start_gate::LevelTarget::Session(&meta);
            self.start_mode_check(ask.caller.as_deref(), &family, target, false, &ask.start)
                .await
                .ok()?;
        }
        Some(mode.to_owned())
    }

    async fn start_mode_of(&self, meta: &crate::store::SessionMeta) -> Option<String> {
        let offered = available(meta);
        if offered.is_empty() {
            return None;
        }
        // A chat with its own policy narrower than approve-all runs in the mode that keeps it
        // (`policy_mode.rs`), never in the start level.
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

    /// `start_mode` for a chat an agent started: at its starter's level (module docs, "Inherit"),
    /// read now. `starter`: the proven caller session; none (or one that is gone) is `start_mode`.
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

    /// The mode chat `meta` (offering `offered`) inherits from starter `theirs` (module docs).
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
        // The family's reviewed asking mode, else one the person's `webAskingModes` names.
        let table = self.web_modes();
        asking_mode(&family, offered)
            .or_else(|| table.modes(&family).iter().find(|m| offered.contains(m)).cloned())
    }

    /// A chat that inherited full access from `starter` (`start_mode_for`) holds it as cmux's own
    /// (`trust_wait.rs` `full_access_by_cmux`) only when the starter's is cmux's own too.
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

    /// Session `id`'s own policy (none: it runs the daemon default); one acpmux cannot parse
    /// counts as `ask`.
    pub(super) fn own_policy(&self, id: &str) -> Option<PermissionPolicy> {
        let s = self.resolve(id).ok().filter(|s| s.id == id)?;
        let own = s.read_meta(|m| m.permission_policy.clone())?;
        Some(own.parse().unwrap_or(PermissionPolicy::Ask))
    }

    /// A respawned ACP chat that came back in full access (its harness restored the mode on
    /// load) while `sessions.allowFullAccess` is off: moved to a mode that asks
    /// (`mode_below_full_access`). A resumed chat never runs above the setting: when the harness
    /// offers no lower mode or refuses the switch, the answer is `full_access_off` and the caller
    /// stops the agent.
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

    /// `leave_full_access_if_off` for a chat just started (cold or from the pool): when it would
    /// run in full access, the agent stops and the chat stays open and idle. A profile that pins
    /// its mode in its argv (`--yolo`) is left alone, as acpmux sets no mode over it anywhere else,
    /// except for a narrower policy, which the chat's mode then keeps (`hold_policy_mode`).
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
        // MDM forces full access off (#23322): a start still in it by any form acpmux sees (a
        // config option, a mode its harness reports without declaring modes) is refused too.
        if refused.is_none() && self.managed_off_runs_full_access(off, session) {
            refused = Some(full_access_off());
        }
        // Whether MDM's off stops it is the start's one read of the off (`off`), taken before the
        // mode change above awaited: an unset that landed meanwhile does not make it the person's
        // own off (review 2 of #26257).
        if let Some(e) = refused {
            self.stop_full_access_agent(session, off.off()).await;
            return Err(e);
        }
        // A narrower policy holds over a pinned mode too (`policy_mode.rs`). An agent that cannot
        // keep it is stopped and the start fails.
        if let Err(e) = self.hold_policy_mode(session, child, profile_sets_mode(profile)).await {
            let record = super::policy_mode::refusal_record(&e);
            self.stop_started_agent(session, false, "policy_refused", record).await;
            return Err(e);
        }
        Ok(())
    }

    /// Stops `session`'s agent, which runs in a full access the setting does not allow; the chat
    /// stays open and idle, and its next prompt starts an agent under the setting. `managed`: MDM's
    /// off stops it (now, or one that held as the agent started).
    pub(super) async fn stop_full_access_agent(&self, session: &Arc<Session>, managed: bool) {
        self.stop_started_agent(session, managed, "full_access_refused", json!({})).await;
    }

    /// `stop_full_access_agent` for any refused start or run: logs `event` with `record` once the
    /// agent ended.
    pub(super) async fn stop_started_agent(
        &self,
        session: &Arc<Session>,
        managed: bool,
        event: &str,
        record: Value,
    ) {
        // Taken first: the child slot's lock is not held while the agent ends. Under MDM's off it
        // is retired under that lock, as MDM's end retires one (`end_managed_full_access`): a mode
        // or option report it still has queued is not applied to the agent after it, and none it
        // sent is counted. With MDM unset nothing changes.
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
            // Bounded: a host whose link stopped reading never takes the terminate; it is then
            // ended by its nonce below (review 31 of #23322).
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

    /// Whether the person's own new chats on profile `harness` start in full access now (the
    /// start level, which `sessions.allowFullAccess` and MDM already bound): what a start the
    /// person sends to another machine carries (`full_access_children.rs`).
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

    /// `_acpmux/start_mode`: the mode a plain new chat on `harness` (or the
    /// preset) in `cwd` would start in, by the rules `new_session` applies
    /// (`mode_eligible`, `start_level`, `mode_for`), for a connection of
    /// this origin (`remote`: a remote-origin chat gets none). Read only.
    /// `modeId` is null when acpmux would set no mode: the chat is not
    /// eligible, the level keeps the harness's own mode, or the harness's
    /// modes are not known yet (no chat of it in this daemon, and not
    /// acpmux's own Claude backend). `fullAccess: "managed"` while MDM or the team policy forces
    /// `sessions.allowFullAccess` off.
    pub async fn start_mode_answer(
        &self,
        harness: Option<String>,
        preset: Option<String>,
        cwd: Option<std::path::PathBuf>,
        remote: bool,
    ) -> Result<Value, RpcError> {
        // A remote-origin connection's chats get no start mode: it is told so
        // before its cwd, preset or harness is resolved, so the answer never
        // reveals this Mac's folders, profiles or settings.
        if remote {
            return Ok(
                json!({"harness": null, "modeId": null, "name": null, "level": null, "source": null}),
            );
        }
        // As session/new: harness discovery and launcher checks finish first.
        self.wait_startup().await;
        self.rediscover_head(harness.as_deref(), preset.as_deref()).await;
        // MDM or the team policy forces full access off: every answer says so, for the mode menu.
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
            // The policy the new chat would hold (`policy_mode.rs`): its preset's or defaults',
            // else deny-all as the default policy.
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

    /// The modes harness profile `agent` offers, as its newest chat in this daemon reported them
    /// (with any synthetic full-access row), else startup probe, else ClaudeStdio's list.
    fn known_modes(&self, agent: &str, profile: &HarnessProfile) -> Vec<(String, Option<String>)> {
        let of_agent: Vec<Arc<Session>> = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .filter(|s| s.meta.lock().unwrap_or_else(|e| e.into_inner()).harness == agent)
            .cloned()
            .collect();
        let reported = newest_first(of_agent).iter().find_map(|s| {
            let meta = s.meta.lock().unwrap_or_else(|e| e.into_inner());
            let rows =
                super::permission_modes::offered_from(&super::permission_modes::of_session(&meta)?);
            (!rows.is_empty()).then_some(rows)
        });
        reported
            .or_else(|| {
                let p = self
                    .probed_choices
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(agent)
                    .cloned()?;
                let fam = crate::config::derive_family(agent, profile);
                let rows = super::permission_modes::offered_from(
                    &super::permission_modes::of_probed(&fam, p.0.as_ref(), p.1.as_ref())?,
                );
                (!rows.is_empty()).then_some(rows)
            })
            .unwrap_or_else(|| {
                if profile.kind == crate::config::HarnessKind::ClaudeStdio {
                    crate::claude_stdio::MODES
                        .iter()
                        .map(|(id, n, _)| ((*id).to_owned(), Some((*n).to_owned())))
                        .collect()
                } else {
                    Vec::new()
                }
            })
    }

    /// Every chat in this daemon by its harness, newest first: one walk of the chats for a whole
    /// `_acpmux/harnesses` reply. `reported_options` walked, locked and sorted all of them once per
    /// harness (29 harnesses: 80-107 ms per reply on the nightly 4776397360201).
    pub(super) fn sessions_by_harness(&self) -> HashMap<String, Vec<Arc<Session>>> {
        #[cfg(test)]
        super::harness_view::SESSION_WALKS.with(|w| w.set(w.get() + 1));
        let all: Vec<Arc<Session>> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect();
        let mut by: HashMap<String, Vec<Arc<Session>>> = HashMap::new();
        for s in newest_first(all) {
            let harness = s.meta.lock().unwrap_or_else(|e| e.into_inner()).harness.clone();
            by.entry(harness).or_default().push(s);
        }
        by
    }

    /// What harness profile `agent`'s chats report about the choices a new chat has, for a
    /// `_acpmux/harnesses` row's `reported`: its modes (`id`, `name`, `description`) and its
    /// config options (`session/set_config_option`: effort, fast mode, the agent's own), from
    /// its newest chat in this daemon that reported each, else what the harness's startup probe's
    /// `session/new` answered (`probed_choices`), else acpmux's own Claude backend's modes. A client draws a new chat's Mode and option pickers from it before any chat of
    /// that agent is open (the phone's New Task). Definitions only: a chat's current values
    /// stay with that chat. None when nothing is known.
    /// `newest`: `agent`'s chats newest first (`sessions_by_harness`, one walk for a whole reply).
    pub(super) fn reported_options(
        &self,
        newest: &[Arc<Session>],
        agent: &str,
        profile: &HarnessProfile,
    ) -> Option<Value> {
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
        // What the harness's startup probe's `session/new` answered (`model_probe.rs`), for a
        // harness no chat of has reported in this daemon yet: a first New Tab on it knows its
        // choices (Pi: options only; its `modes` copy its thinking levels, `permission_modes.rs`).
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
                        // Whether a remote device may set it (the remote guard's rule,
                        // `web_modes::FREE_CONFIG_IDS`): a phone offers only these.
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
        // The mode the harness's own `session/new` starts a chat in when acpmux sets none (its
        // startup probe sets nothing; a chat's current mode is that chat's): Antigravity's
        // `default`, which a new chat's Mode chip names where acpmux has no start mode for it.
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

    /// Tells local watchers a new chat's start mode may have changed
    /// (`_acpmux/start_mode_changed`), so a pending chat asks again. It
    /// rides the watchers' harness feed (`server/harness_admin.rs`
    /// `watch_note`), marked `START_MODE_NOTE`.
    pub(super) fn start_mode_changed(&self) {
        self.send_harness_change(json!({ (START_MODE_NOTE): true }));
    }
}

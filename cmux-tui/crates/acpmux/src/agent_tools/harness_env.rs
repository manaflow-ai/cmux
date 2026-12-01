//! The harness identity a chat's commands carry (split from `agent_tools.rs`, which sits at the
//! NEXT file-size limit).

/// The *harness* session id (Claude Code's own session id, Codex's thread id), as opposed to
/// [`super::AGENT_SESSION_ENV`], which is this daemon's chat id. It is the first name
/// `agent-identity` looks in, so a command that carries it is attributable without asking the
/// daemon anything: hq `tools/remote-agents/agent_identity.py` (`detect_session`) reads
/// `CMUX_AGENT_SESSION_ID`, then the harness's own variables, and only then shells out to
/// `acpmux info`. A background task (`bg_start`) inherits none of the harness's own variables,
/// because the harness sets those only for its own tool calls, so that shell-out was its only
/// route; when it failed the task saw "no agent session in this environment" and every
/// `cmux-ci test` dispatch from a task refused, since hq `scripts/lib/testbox_test.py` signs each
/// fast-checks snapshot with an `Agent-Session` trailer and will not dispatch unsigned
/// (2026-11-02 huge-blue, 2026-11-23 big-red). The daemon has the id in hand
/// ([`crate::store::SessionMeta::agent_session_id`]), so it hands it over instead.
pub const HARNESS_SESSION_ENV: &str = "CMUX_AGENT_SESSION_ID";
/// The family that [`HARNESS_SESSION_ENV`]'s id belongs to (`claude`, `codex`, ...), from
/// [`crate::store::SessionMeta::agent_session_family`], which records it with the id rather than
/// inferring it. Without it a reader has an id and no way to know whose it is.
pub const HARNESS_FAMILY_ENV: &str = "CMUX_AGENT_HARNESS";

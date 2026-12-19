//! Agent hosts: one `__agent-host` process per running agent session, so an
//! agent outlives the acpmux daemon that started it (an update, a crash, a
//! restart) and a new daemon adopts it. The same model as cmux terminal hosts
//! (plans/cmux-next/durable-sessions.md section 2).
//!
//! The host owns the harness process group, its stdio pipes and, for Claude
//! stream-json harnesses, the translator, so every host speaks plain ACP to
//! its controller. It numbers every line it moves (`hseq`) and keeps each
//! entry until the controller acknowledges that the entry is in the session
//! log, so a controller that dies mid-turn loses nothing: its successor
//! resumes after the last entry it logged.
//!
//! Wire (`agent-host/1`): length-prefixed JSON frames (`u32` big-endian length,
//! then one JSON object with a `t` tag) on a 0600 Unix socket. The controller
//! opens with [`ControllerFrame::Hello`]; the host answers
//! [`HostFrame::HostHello`] or [`HostFrame::Incompatible`]. Discovery records
//! are JSON files next to the socket, written atomically, with a liveness
//! lock file the host holds for its whole life.

#[cfg(unix)]
pub mod host;
/// Windows port: the agent host process comes in a later landing.
#[cfg(not(unix))]
pub mod host {
    pub fn main() -> anyhow::Result<()> {
        Err(crate::platform::unsupported("the agent host"))
    }
}
#[cfg(unix)]
pub mod custody;
pub mod link;
#[cfg(all(test, acpmux_tests_rest, unix))]
mod persisted_format_tests;
#[cfg(unix)]
pub(crate) mod proc_table;
pub mod program_wait;
#[cfg(test)]
pub(crate) mod record_loads;
#[cfg(unix)]
pub(crate) mod record_watch;
#[cfg(all(test, acpmux_tests_rest, unix))]
mod record_write_tests;
pub(crate) mod scope;
pub(crate) mod scope_kill;
pub mod sweep;
#[cfg(unix)]
pub(crate) mod tree;
pub(crate) mod unresolved;
mod wait;
pub use wait::{
    HostTimeout, QUERY_BUDGET, dead, death_watches, host_dead_now, wait_dead_async,
    wait_dead_within, within, within_on,
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::{Path, PathBuf};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Oldest and newest host protocol this build speaks.
pub const PROTOCOL_MIN: u16 = 1;
pub const PROTOCOL_MAX: u16 = 3;
/// The protocol from which a `line` may ask for a receipt (`WRITTEN_METHOD`).
pub const RECEIPT_VERSION: u16 = 2;
/// The protocol from which a host logs each line that asks for a receipt (`QUEUED_METHOD`), so
/// a next daemon can tell from the log which of them its harness may not have yet.
pub const QUEUED_VERSION: u16 = 3;
/// The receipt for a `line` (protocol 2): a `tap` entry (`dir = out`) carrying this
/// notification, `{receipt, written}`, once its lines are written to the harness (`written:
/// true`) or can never be (its stdin closed: `false`). An entry, not a frame of its own, so it
/// is retained until acknowledged, replayed to the next controller, and known to every build.
pub const WRITTEN_METHOD: &str = "_acpmux/host_written";
/// A `line` that asks for a receipt, as its host took it (protocol 3): a `tap` entry (`dir =
/// out`) carrying this notification, `{receipt}`, before any line of it is queued for the
/// harness. A log that has it and no `WRITTEN_METHOD` for the same receipt can not prove the
/// harness has that line: the next daemon holds it again (`link::adopt_receipt`).
pub const QUEUED_METHOD: &str = "_acpmux/host_queued";
/// Discovery record schema this build writes and reads.
pub const RECORD_VERSION: u32 = 1;
/// What a host of this build does that a host of an older one does not, and that a running chat
/// should not wait for: the daemon moves a chat whose host is below it onto the installed build
/// at its next idle point (`hub/host_level.rs`), however soon the chat works again. A daemon
/// update swaps the daemon only; each host it adopts keeps the binary it started from until its
/// chat hibernates, which a chat at work never does. Raise it only for such a change: each raise
/// restarts every live chat's agent once (`claude --resume`), whose next turn reads its context
/// again uncached.
///
/// 1: Claude Code suggests a next prompt only after a person's own turn
/// (`claude_stdio/prompt_suggestions.rs`); a host before it lets Claude Code suggest one after
/// every turn, about $0.10 each (sr2 audit 2026-11-21: 1,100 an hour from such hosts).
/// 2: a process no person started asks Claude Code for no suggestions at all
/// (`hub/host_level.rs` `start_params`): level 1's per-turn pause is honoured only under a
/// server-side flag of Claude Code's, off by default.
pub const HOST_LEVEL: u32 = 2;
/// Largest frame either side accepts.
pub const MAX_FRAME: usize = 64 << 20;
/// Bytes of unacknowledged entries a host keeps before it stops reading the
/// harness's stdout. Back-pressure, never a drop.
pub const DEFAULT_BUFFER_CAP: usize = 64 << 20;
/// Argument that selects the host mode of the acpmux binary.
pub const HOST_ARG: &str = "__agent-host";

/// Controller to host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ControllerFrame {
    Hello {
        min: u16,
        max: u16,
        /// Owner token from the record, lowercase hex.
        token: String,
        controller_build: String,
    },
    /// Send every retained entry after `after`, then live entries.
    Resume { after: u64 },
    /// One ACP message for the harness. The host translates it when the
    /// harness speaks Claude stream-json, writes it, and echoes the written
    /// lines as `tap` entries. `receipt` (protocol 2): the host logs its
    /// receipt (`WRITTEN_METHOD`) once every line of it is written to the harness.
    Line {
        msg: Value,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        receipt: Option<u64>,
    },
    /// Entries up to `h` are in the controller's log; the host may drop them.
    Ack { h: u64 },
    /// End the harness process group: SIGTERM, then SIGKILL after `grace_ms`.
    Terminate { grace_ms: u64 },
    /// The controller is going away; the host answers `detach_ack` after
    /// every prior frame and keeps the harness running.
    Detach,
    /// Ask for the translator's state (Claude stream-json harnesses).
    Query {
        id: u64,
        /// Compare the host cursor and interrupt generation in the same
        /// turn of its event loop. Older hosts ignore this optional field
        /// and answer an ordinary query, leaving the harness alone.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        interrupt_text: Option<TextInterrupt>,
    },
    /// The agent holder (`custody.rs`): on a connection of its own, instead of `Hello`. The
    /// host answers with its spawn spec and dups of the harness's stdio, its output ring and
    /// pidfd over `SCM_RIGHTS`, then closes the connection.
    Custody { token: String },
}

/// The launch credential's variables (`agent_credentials::launched_with`), said only to the
/// owner that proved its token. Its `Debug` shows names, never a value.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct LaunchCredential(pub Vec<(String, String)>);

impl LaunchCredential {
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl std::fmt::Debug for LaunchCredential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.0.iter().map(|(k, _)| k)).finish()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TextInterrupt {
    pub session_id: String,
    pub turn_id: String,
    pub through: u64,
}

/// Host to controller.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum HostFrame {
    HostHello {
        version: u16,
        host_build: String,
        incarnation: String,
        harness_pid: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        harness_start: Option<u64>,
        /// Last entry sequence assigned.
        last_h: u64,
        /// Last entry the controller acknowledged.
        acked_h: u64,
        /// Largest numeric JSON-RPC request id the controller sent the
        /// harness through this host, so a new controller never reuses one.
        max_out_id: i64,
        /// The harness exit code once it exited (`Some(None)` = killed).
        exited: Option<Option<i32>>,
        /// The launch credential its harness was started with (cmux#52399): the new daemon holds
        /// it again for the agent's next start, without reading the agent's own env, which a
        /// wrapper may have cleaned. Empty from a host of an older build, or with none.
        #[serde(default, skip_serializing_if = "LaunchCredential::is_empty")]
        launch_credential: LaunchCredential,
    },
    Incompatible {
        min: u16,
        max: u16,
        host_build: String,
    },
    Entry {
        h: u64,
        e: Entry,
        /// The output ring's offset after the stdout line this entry is the last of (the agent
        /// holder, `custody.rs`): a replacement host reads the ring again from there.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        o: Option<u64>,
    },
    DetachAck,
    TerminateAck,
    /// Another owner connection took over this host.
    Superseded,
    /// Answer to `query`; all fields are null for a native ACP harness.
    QueryReply {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        interrupted: Option<bool>,
        claude_session_id: Option<String>,
        modes: Option<Value>,
        config_options: Option<Value>,
    },
}

/// One retained, numbered event. Each entry becomes exactly one record in
/// the controller's session log (`hostSeq = h`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "k", rename_all = "snake_case")]
pub enum Entry {
    /// Log only: a line written to the harness (`dir = out`) or a raw Claude
    /// line kept beside its translation (`dir = in`).
    Tap { dir: TapDir, msg: Value },
    /// An ACP message from the harness: logged, then dispatched.
    In { msg: Value },
    /// One stderr line.
    Err { line: String },
    /// The harness process group ended.
    Exit { code: Option<i32> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TapDir {
    In,
    Out,
}

impl Entry {
    /// Retained size, for the buffer cap.
    pub fn weight(&self) -> usize {
        match self {
            Entry::Tap { msg, .. } | Entry::In { msg } => msg.to_string().len() + 32,
            Entry::Err { line } => line.len() + 32,
            Entry::Exit { .. } => 32,
        }
    }
}

/// What the controller asks the host to run. Sent once on the private
/// bootstrap pipe; never written to disk (it carries the environment), but
/// for the caller token the host keeps in its record (`HostRecord::caller_token`).
#[derive(Clone, Serialize, Deserialize)]
pub struct SpawnSpec {
    pub session_id: String,
    pub program: String,
    pub args: Vec<String>,
    /// The complete environment of the harness (the host clears its own).
    pub env: Vec<(String, String)>,
    pub cwd: PathBuf,
    /// Present when the harness speaks Claude stream-json.
    pub translator: Option<TranslatorSpec>,
    /// The harness is `codex app-server`, bridged in the host
    /// (`codex_app_server.rs`). Decided from the profile's command line
    /// before its CODEX_PATH picks the binary, whatever that binary is named.
    #[serde(default)]
    pub codex_bridge: bool,
    /// The daemon's effective prompt suggestion setting for this Codex start. A host has
    /// its own environment and may not see the settings file selected by the daemon.
    #[serde(default)]
    pub codex_prompt_suggestions: bool,
    /// A cache grant resolved by the daemon from its own settings before launching the host.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_broker_cache: Option<String>,
    /// Directory for the record, socket fallback aside.
    pub hosts_dir: PathBuf,
    pub socket: PathBuf,
    /// Bytes of unacknowledged entries before back-pressure.
    pub buffer_cap: usize,
    /// The folder the harness must exec in, by identity: a sub-session's checked folder
    /// (`cwd_pin.rs`). The host's harness spawn fails when `cwd` leads elsewhere by then.
    #[serde(default)]
    pub cwd_pin: Option<crate::cwd_pin::CwdPin>,
    /// When the host ends on its own while no daemon controls it (`host.rs`, `orphan_step`).
    /// None: never (a daemon whose idle hibernation is off, or one that predates it).
    #[serde(default)]
    pub orphan_exit: Option<OrphanExit>,
    /// The `agents.promptSuggestions` MDM or the team policy forces, as the daemon holds it when it
    /// starts this host (`claude_stdio::prompt_suggestions::managed`): the host is its own process,
    /// so without it a forced value never reached the translator it builds. None: nothing forced
    /// (or a daemon that predates it).
    #[serde(default)]
    pub prompt_suggestions_managed: Option<bool>,
    /// The agent holder (`custody.rs`): the host keeps an output ring and hands custody of the
    /// harness's stdio to its daemon, or (`adopt`) takes over a harness whose host died. None:
    /// neither (the holder off, or a daemon that predates it).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub holder: Option<HolderSpec>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub copilot_scratch: Option<CopilotScratch>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_chatgpt_expiry: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_kimi_expiry: Option<i64>,
}

/// On the private host pipe only. The grant is used to redact output, never exported.
#[derive(Clone, Serialize, Deserialize)]
pub struct CopilotScratch {
    pub path: PathBuf,
    pub redaction: String,
}

impl SpawnSpec {
    fn launch_key(&self, index: Option<usize>) -> Option<&str> {
        self.copilot_scratch
            .as_ref()
            .map(|scratch| scratch.redaction.as_str())
            .or_else(|| index.and_then(|index| self.env.get(index).map(|(_, key)| key.as_str())))
    }

    /// The per-launch key's index in the existing environment, for output redaction.
    fn launch_key_index(&self) -> Option<usize> {
        if let Some(index) = self.local_launch_key_index() {
            return Some(index);
        }
        let name = self
            .env
            .iter()
            .find(|(name, _)| name == crate::agent_credentials::MARKER)
            .map_or(crate::byo_endpoint::OPENAI_KEY_ENV, |(_, name)| name.as_str());
        if !crate::agent_credentials::NAMES.contains(&name) {
            return None;
        }
        self.env.iter().position(|(key, value)| key == name && !value.is_empty())
    }

    fn local_launch_key_index(&self) -> Option<usize> {
        let (_, name) =
            self.env.iter().find(|(name, _)| name == crate::agent_credentials::LOCAL_REDACTION)?;
        self.env.iter().position(|(key, value)| key == name && !value.is_empty())
    }
}

impl std::fmt::Debug for SpawnSpec {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SpawnSpec")
            .field("session_id", &self.session_id)
            .field("env_names", &self.env.iter().map(|(name, _)| name).collect::<Vec<_>>())
            .finish_non_exhaustive()
    }
}

/// `SpawnSpec::holder`: the host keeps an output ring and hands custody to its daemon.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HolderSpec {
    /// A replacement host: the harness runs already, and its descriptors come inherited.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopt: Option<Adopt>,
}

/// What a replacement host continues from (`custody::respawn`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Adopt {
    pub harness_pid: u32,
    /// The harness's start time (macOS: its identity with the pid; Linux has the pidfd).
    #[serde(default)]
    pub harness_start: Option<u64>,
    pub incarnation: String,
    pub owner_token: String,
    #[serde(default)]
    pub caller_token: Option<String>,
    /// The last entry the daemon logged: the replacement numbers on after it.
    pub last_h: u64,
    pub max_out_id: i64,
    /// The ring offset after the last stdout line the daemon logged.
    pub replay_from: u64,
    /// A pidfd comes as the fifth descriptor.
    pub pidfd: bool,
    /// The start nonce the harness was started with (its `HOST_MARK`): what it started is found
    /// by it, whatever host holds it now.
    #[serde(default)]
    pub harness_mark: Option<String>,
}

/// A host's own end once no daemon controls it (`SpawnSpec::orphan_exit`). Hosts outlive their
/// daemon on purpose (an update, a crash, a restart, the app's Quit), but one whose daemon never
/// comes back ran forever. It ends its harness group, as `Terminate` does, once no controller
/// was connected for `idle_ms` and its agent is idle by everything the host can see: no request
/// either side sent waits for its answer, no fenced line waits for its receipt, every entry a
/// next daemon needs was logged, no subagent (Claude Code or ACP/Antigravity) or background shell runs, and nothing
/// but the harness and its MCP servers runs under it (the idle pass's census,
/// `hub/idle_census.rs`). What it cannot tell keeps it running. That is the end the daemon's
/// own idle hibernation (`hub/idle.rs`) gives an idle agent: the next prompt resumes it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OrphanExit {
    /// How long the host waits with no controller before it looks.
    pub idle_ms: u64,
    /// The MCP servers the harness's configs named just before it started, as the daemon read
    /// them (`LaunchServers::read`): never read again, so a config edited later changes nothing.
    #[serde(default)]
    pub servers: Vec<crate::sidecar_census::Sidecar>,
    /// The harness's `PATH`, for the servers its sessions name by command.
    #[serde(default)]
    pub path: String,
    /// The harness's folder, for the servers its sessions name by a relative path.
    #[serde(default)]
    pub cwd: std::path::PathBuf,
}

/// How long a host waits with no controller before an idle agent ends ([`OrphanExit`]): longer
/// than the daemon's own idle hibernation (`hub::IDLE_CHILD`, 2 min), so an idle agent ends no
/// sooner than a running daemon would have hibernated it, and far longer than a daemon restart
/// or update takes to reconnect (seconds), which starts the wait again.
pub const ORPHAN_IDLE: std::time::Duration = std::time::Duration::from_secs(10 * 60);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatorSpec {
    pub acp_session_id: String,
    pub mode: String,
    pub model: String,
    pub effort: String,
    /// Claude Code's fast mode at spawn (the session's `fast-mode` option).
    #[serde(default)]
    pub fast: bool,
    /// The chat's prompt suggestions at spawn (its `prompt-suggestions` option, on unless off).
    #[serde(default = "suggestions_default")]
    pub prompt_suggestions: bool,
    /// The chat's session recap choice at spawn (its `session-recap` option).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recap: Option<String>,
    /// Claude's own session id when it is known at spawn.
    pub claude_session_id: Option<String>,
    /// The process resumes a turn a move cut, by itself (`claude_stdio/resume_cut.rs`): its
    /// translator owes that turn's prompt from the start.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub resumes_cut_turn: bool,
    /// Register the repeated-stop callback for this session’s Claude stop condition.
    #[serde(default)]
    pub stop_condition: bool,
}

fn suggestions_default() -> bool {
    true
}

impl SpawnSpec {
    /// The session's caller token in the harness env, which the host keeps in its record.
    pub fn caller_token(&self) -> Option<String> {
        let key = crate::person_tokens::CALLER_TOKEN_ENV;
        self.env.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone())
    }
}

/// The host's answer on the bootstrap pipe.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
#[allow(clippy::large_enum_variant, reason = "one reply per host start, read once off its pipe")]
pub enum BootstrapReply {
    Ready { record: HostRecord },
    SpawnFailed { message: String },
}

/// Discovery record `<hosts_dir>/<session id>.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostRecord {
    pub record_version: u32,
    pub session_id: String,
    pub incarnation: String,
    pub host_pid: u32,
    /// Random per process; names the liveness lock file.
    pub start_nonce: String,
    pub harness_pid: Option<u32>,
    pub owner_token: String,
    /// The session's caller token its harness started with (`hub/person.rs`
    /// (a)): the next daemon run that adopts this host knows the agent and
    /// its MCP servers by it. Owner-only like `owner_token`, which grants
    /// more (the harness's own stdio). None: a host of an older build.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caller_token: Option<String>,
    pub protocol_min: u16,
    pub protocol_max: u16,
    pub host_build: String,
    pub socket: PathBuf,
    /// The host runs Claude Code's translator (`SpawnSpec::translator`), which registers the
    /// `cmux-repo-sync` PreToolUse callback for every tool, as a direct one does
    /// (`hub/repo_sync.rs`). False for a host of an older build: its chat waits for the whole
    /// checkout, as before.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub claude_translator: bool,
    /// [`HOST_LEVEL`] of the build that wrote it; 0 for a host of an older build, which never
    /// says.
    #[serde(default)]
    pub host_level: u32,
    /// Whether the host keeps an agent holder (`custody.rs`), so a daemon may ask it for custody.
    /// Only a harness that speaks ACP itself gets one: a translated (Claude) or bridged (Codex)
    /// harness says `Some(false)`, and its daemon does not ask. None: a host of an older build,
    /// which may hold one; it is asked as before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub holder: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_chatgpt_expiry: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_kimi_expiry: Option<i64>,
}

impl SpawnSpec {
    /// Whether its host keeps an agent holder (`custody.rs`): asked for one, and a harness that
    /// speaks ACP itself. A translator's (Claude) or the Codex bridge's state is the host's own,
    /// and a replacement host could not take it over, so neither gets one.
    pub fn keeps_holder(&self) -> bool {
        self.holder.is_some() && self.translator.is_none() && !self.codex_bridge
    }
}

impl HostRecord {
    /// Whether a daemon should ask this host for custody of its harness (`custody.rs`).
    pub fn may_hold(&self) -> bool {
        self.holder != Some(false) && !self.claude_translator
    }
}

/// A record file that this build cannot read, and what it could parse.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnreadableRecord {
    pub session_id: String,
    pub path: PathBuf,
    pub record_version: Option<u64>,
    pub host_pid: Option<u32>,
    pub harness_pid: Option<u32>,
    /// `start_nonce` when it is lowercase hex: it names the live lock.
    pub start_nonce: Option<String>,
    pub reason: String,
}

/// Hosts directory of this acpmux home.
pub fn hosts_dir() -> PathBuf {
    crate::config::home().join("hosts")
}

pub fn record_path(dir: &Path, session_id: &str) -> PathBuf {
    dir.join(format!("{session_id}.json"))
}

fn live_path(dir: &Path, session_id: &str, nonce: &str) -> PathBuf {
    dir.join(format!("{session_id}.{nonce}.live"))
}

/// Where host `record`'s live lock may be: the pool, then the hosts directory (a pooled host's
/// lock moves there when a session takes it, so a move between the two is not missed), then its
/// socket's directory, its own when the path was short enough.
pub fn live_lock_dirs(record: &HostRecord) -> Vec<PathBuf> {
    let hosts = hosts_dir();
    let mut dirs = vec![pool_dir(&hosts), hosts];
    if let Some(own) = record.socket.parent().filter(|d| !dirs.iter().any(|x| x == d)) {
        dirs.push(own.to_path_buf());
    }
    dirs
}

/// Whether host incarnation `nonce` of `session_id` keeps its live lock in `dir`.
pub fn live_lock_exists(dir: &Path, session_id: &str, nonce: &str) -> bool {
    live_path(dir, session_id, nonce).exists()
}

/// Socket for one host: next to the record when the path is short enough for
/// `sun_path`, else in the private per-user directory acpmux already uses.
#[cfg(unix)]
pub fn socket_path(dir: &Path, session_id: &str) -> PathBuf {
    let preferred = dir.join(format!("{session_id}.sock"));
    if preferred.as_os_str().len() < 100 {
        return preferred;
    }
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in dir.to_string_lossy().bytes() {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    PathBuf::from(format!("/tmp/acpmux-{uid}")).join(format!("{hash:016x}-{session_id}.sock"))
}
/// Windows port: host sockets are `cmux::local_socket` paths there, with
/// their own length rule (a later landing).
#[cfg(not(unix))]
pub fn socket_path(dir: &Path, session_id: &str) -> PathBuf {
    dir.join(format!("{session_id}.sock"))
}

/// Create `dir` mode 0700 and check that only this user can enter it.
#[cfg(unix)]
pub fn ensure_private_dir(dir: &Path) -> Result<()> {
    crate::config::private_state_dir(dir)
}
/// Windows: an owner-only access list, made or checked (`owner_only.rs`).
#[cfg(windows)]
pub fn ensure_private_dir(dir: &Path) -> Result<()> {
    Ok(crate::owner_only::private_dir(dir)?)
}

/// Random lowercase hex; an error when the OS random generator fails.
pub fn random_hex(bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; bytes];
    getrandom::fill(&mut buf).map_err(|e| anyhow!("the OS random generator: {e}"))?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}

/// Every record in `dir`: those this build reads, and those it cannot.
pub fn load_records(dir: &Path) -> Result<(Vec<(PathBuf, HostRecord)>, Vec<UnreadableRecord>)> {
    #[cfg(test)]
    record_loads::count();
    // Debug builds only: while the file `ACPMUX_TEST_HOST_RECORDS_FAIL_FILE` names exists, the
    // records cannot be read, as on a disk that fails, so the daemon's integration tests can drive
    // that path. Release builds have no seam.
    #[cfg(debug_assertions)]
    if let Some(flag) = std::env::var_os("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE")
        && Path::new(&flag).exists()
    {
        anyhow::bail!("the agent host records could not be read");
    }
    let mut good = Vec::new();
    let mut bad = Vec::new();
    match std::fs::symlink_metadata(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((good, bad)),
        Err(e) => return Err(e.into()),
        Ok(_) => crate::config::private_state_dir(dir)?,
    }
    let entries = match std::fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((good, bad)),
        Err(e) => return Err(e.into()),
    };
    for entry in entries {
        let entry = entry?;
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let Some(session_id) = path.file_stem().and_then(|s| s.to_str()).map(str::to_owned) else {
            continue;
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let kind = entry.file_type()?;
            let metadata = entry.metadata()?;
            // SAFETY: getuid has no preconditions.
            let uid = unsafe { libc::getuid() };
            if !kind.is_file() || metadata.uid() != uid || metadata.mode() & 0o077 != 0 {
                bad.push(UnreadableRecord {
                    session_id,
                    path,
                    record_version: None,
                    host_pid: None,
                    harness_pid: None,
                    start_nonce: None,
                    reason: "record is not an owner-only regular file".into(),
                });
                continue;
            }
        }
        let bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => {
                bad.push(UnreadableRecord {
                    session_id,
                    path,
                    record_version: None,
                    host_pid: None,
                    harness_pid: None,
                    start_nonce: None,
                    reason: format!("unreadable: {e}"),
                });
                continue;
            }
        };
        let loose = serde_json::from_slice::<Value>(&bytes).ok();
        let field = |name: &str| loose.as_ref().and_then(|v| v.get(name)?.as_u64());
        let mut expected_sockets = vec![socket_path(dir, &session_id)];
        // Taking a pooled host moves its record and liveness lock into the
        // main hosts directory, but its already-bound socket stays in pool/.
        if dir.file_name().and_then(|name| name.to_str()) != Some(POOL_DIR_NAME) {
            expected_sockets.push(socket_path(&pool_dir(dir), &session_id));
        }
        let expected_socket =
            |path: &Path| expected_sockets.iter().any(|expected| expected == path);
        let identity_ok = loose.as_ref().is_some_and(|value| {
            value.get("session_id").and_then(Value::as_str) == Some(session_id.as_str())
                && value
                    .get("socket")
                    .and_then(Value::as_str)
                    .map(Path::new)
                    .is_some_and(expected_socket)
        });
        let reason = match serde_json::from_slice::<HostRecord>(&bytes) {
            Ok(r)
                if r.record_version == RECORD_VERSION
                    && r.session_id == session_id
                    && expected_socket(&r.socket) =>
            {
                good.push((path, r));
                continue;
            }
            Ok(r) if r.session_id != session_id => "record names another session".to_owned(),
            Ok(r) if !expected_socket(&r.socket) => "record names another socket".to_owned(),
            Ok(r) => format!("record version {}", r.record_version),
            Err(e) => format!("undecodable: {e}"),
        };
        let start_nonce = if identity_ok {
            loose
                .as_ref()
                .and_then(|v| v.get("start_nonce")?.as_str())
                .filter(|n| {
                    !n.is_empty()
                        && n.len() <= 128
                        && n.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
                })
                .map(str::to_owned)
        } else {
            None
        };
        bad.push(UnreadableRecord {
            session_id,
            path,
            record_version: field("record_version"),
            host_pid: identity_ok
                .then(|| field("host_pid"))
                .flatten()
                .and_then(|p| u32::try_from(p).ok()),
            harness_pid: identity_ok
                .then(|| field("harness_pid"))
                .flatten()
                .and_then(|p| u32::try_from(p).ok()),
            start_nonce,
            reason,
        });
    }
    good.sort_by(|a, b| a.0.cmp(&b.0));
    bad.sort_by(|a, b| a.path.cmp(&b.path));
    Ok((good, bad))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Liveness {
    Live,
    Dead,
    Unknown,
}

/// Probe the lock the host holds for its whole life. `Dead` is proof tied
/// to this incarnation even when the PID has been reused.
#[cfg(unix)]
pub fn liveness(dir: &Path, session_id: &str, start_nonce: &str) -> Liveness {
    liveness_of(&live_path(dir, session_id, start_nonce))
}

/// [`liveness`] of any lock file a process holds for its life (a background task's runner,
/// `bg_run.rs`).
#[cfg(unix)]
pub fn liveness_of(path: &Path) -> Liveness {
    use std::os::fd::AsRawFd;
    let file = match crate::home_fs::OpenOptions::new().read(true).write(true).open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Liveness::Dead,
        Err(_) => return Liveness::Unknown,
    };
    loop {
        // SAFETY: flock on a descriptor this function owns.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            // SAFETY: same descriptor; release the probe at once.
            unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
            return Liveness::Dead;
        }
        match std::io::Error::last_os_error().raw_os_error() {
            Some(libc::EINTR) => continue,
            Some(code) if code == libc::EWOULDBLOCK || code == libc::EAGAIN => {
                return Liveness::Live;
            }
            _ => return Liveness::Unknown,
        }
    }
}
/// Windows port: the host's liveness lock is `LockFileEx` there (a later
/// landing); no host runs yet, so nothing is proven.
#[cfg(not(unix))]
pub fn liveness(_dir: &Path, _session_id: &str, _start_nonce: &str) -> Liveness {
    Liveness::Unknown
}

/// End a host without speaking its protocol: the path for a host this build
/// cannot adopt, frozen across versions. Signals the host only with proof
/// that the recorded PID is this session's live host: the exact lock its
/// record names (`<session>.<start nonce>.live`) is held. A host ends its
/// harness group on SIGTERM while that group is still its own (it alone knows
/// whether the leader was reaped), then exits. If it does not exit within
/// `TERM_GRACE` it is killed, and the processes that ran under it (taken by
/// pid and start time before the kill) are killed too; the dropped lock is
/// the death proof. `Ok(true)` when no such host runs any more. Blocks up to
/// about twice `TERM_GRACE` plus two process-table reads: call it off the
/// async runtime.
#[cfg(unix)]
pub fn terminate_unadoptable(
    dir: &Path,
    session_id: &str,
    start_nonce: Option<&str>,
    host_pid: Option<u32>,
) -> Result<bool> {
    const TERM_GRACE: std::time::Duration = std::time::Duration::from_secs(3);
    let Some(nonce) = start_nonce else { return Ok(false) };
    if liveness(dir, session_id, nonce) == Liveness::Dead {
        return Ok(true);
    }
    let Some(pid) = host_pid else { return Ok(false) };
    let pid = i32::try_from(pid).context("pid")?;
    // The death proof: the host's lock drops when it exits. A watch that
    // starts after the exit takes the free lock at once, so none is missed;
    // waits on one host share one watch thread.
    let dead_within = |budget| wait_dead_within(dir, session_id, nonce, budget);
    if liveness(dir, session_id, nonce) != Liveness::Live {
        return Ok(liveness(dir, session_id, nonce) == Liveness::Dead);
    }
    // SAFETY: the held lock proves `pid` is this session's live host.
    unsafe { libc::kill(pid, libc::SIGTERM) };
    if dead_within(TERM_GRACE) {
        return Ok(true);
    }
    if liveness(dir, session_id, nonce) == Liveness::Live {
        // A host that does not end on SIGTERM (wedged or stopped) cannot end
        // its harness: take the processes under it (by pid and start time)
        // while the lock still proves `pid` is the host, and end them after
        // it, so no harness runs on without an owner.
        let under = tree::descendants(&[pid as u32]);
        // SAFETY: as above, re-proven just now.
        unsafe { libc::kill(pid, libc::SIGKILL) };
        let dead = dead_within(TERM_GRACE);
        tree::kill_still_running(&under);
        return Ok(dead);
    }
    Ok(dead_within(TERM_GRACE))
}
/// Windows port: hosts come in a later landing.
#[cfg(not(unix))]
pub fn terminate_unadoptable(
    _dir: &Path,
    _session_id: &str,
    _start_nonce: Option<&str>,
    _host_pid: Option<u32>,
) -> Result<bool> {
    Err(crate::platform::unsupported("agent hosts"))
}

/// The environment variable a host starts its harness with, set to its `start_nonce`. Every
/// process under the harness inherits it, a helper that left the group with setsid too, so what
/// a host killed outright left running is still found once its parent link is gone
/// (`end_left_behind`).
pub const HOST_MARK: &str = "ACPMUX_HOST_NONCE";

/// SIGKILL what still runs from the host incarnation `start_nonce`: the processes that carry its
/// `HOST_MARK`. For a host proven dead, which can no longer end its harness and what it started.
/// The nonce is random per host, and each process is signalled only while it still runs with the
/// start time it had when found.
#[cfg(unix)]
pub fn end_left_behind(start_nonce: &str) {
    tree::kill_still_running(&tree::marked(HOST_MARK, start_nonce));
}
/// Windows port: hosts come in a later landing.
#[cfg(not(unix))]
pub fn end_left_behind(_start_nonce: &str) {}

/// Remove a dead host's record, lock and socket. The record and socket only while the record
/// still names that host (`names_this_host`): a newer host of the same chat (a prompt started one
/// while adoption came to this stale record) owns them then, and its record watch would end it
/// once its record went. Its own lock always goes: its name holds its nonce.
pub fn remove_artifacts(dir: &Path, record: &HostRecord) {
    let path = record_path(dir, &record.session_id);
    if names_this_host(&path, &record.start_nonce) {
        let _ = crate::home_fs::remove_file(&path);
        let _ = crate::home_fs::remove_file(&record.socket);
    }
    let _ = crate::home_fs::remove_file(live_path(dir, &record.session_id, &record.start_nonce));
}

/// Whether the record file at `path` names the host incarnation `nonce`. A
/// record that exists but cannot be read counts as this host's (never end
/// or delete on a doubt); a missing one does not.
pub fn names_this_host(path: &Path, nonce: &str) -> bool {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice::<HostRecord>(&bytes)
            .ok()
            .is_none_or(|record| record.start_nonce == nonce),
        Err(e) => e.kind() != std::io::ErrorKind::NotFound,
    }
}

/// A host's own exit: its record and socket only while the record still
/// names it (a newer host of the same session owns them then), and its lock
/// last. A daemon takes the missing lock file as the death proof
/// (`terminate_unadoptable`) and may then start a fresh host under the same
/// session id at once: by then this host touches none of its files.
pub fn remove_own_artifacts(dir: &Path, record: &HostRecord) {
    let path = record_path(dir, &record.session_id);
    if names_this_host(&path, &record.start_nonce) && path.exists() {
        let _ = crate::home_fs::remove_file(&path);
        let _ = crate::home_fs::remove_file(&record.socket);
    }
    let _ = crate::home_fs::remove_file(live_path(dir, &record.session_id, &record.start_nonce));
}

/// Hosts of pooled sessions (hidden sessions nobody took yet,
/// `hub/pool/`) keep their record, lock and socket in this subdirectory, so
/// no reader of the hosts directory (adoption, `live_host_sessions`, the
/// quit census) sees them. A daemon that starts ends every host left here.
pub const POOL_DIR_NAME: &str = "pool";

/// The pooled-host directory under `hosts`.
pub fn pool_dir(hosts: &Path) -> PathBuf {
    hosts.join(POOL_DIR_NAME)
}

/// A session took a pooled host: move its lock, then its record, from the
/// pool directory `from` into the hosts directory `to`, where adoption finds
/// it. The host keeps its lock (`flock` follows the open file, not the name)
/// and its socket (the record names it).
pub fn promote(from: &Path, to: &Path, record: &HostRecord) -> Result<()> {
    ensure_private_dir(to)?;
    let id = &record.session_id;
    crate::home_fs::rename(
        live_path(from, id, &record.start_nonce),
        live_path(to, id, &record.start_nonce),
    )
    .context("move the pooled host's lock")?;
    crate::home_fs::rename(record_path(from, id), record_path(to, id))
        .context("move the pooled host's record")?;
    Ok(())
}

/// A host started in the pool directory `dir` may have been promoted: end
/// the promoted record when it is still this host's, then the promoted lock
/// (last, as in [`remove_own_artifacts`]: its absence is the death proof).
pub fn remove_promoted(dir: &Path, record: &HostRecord) {
    if dir.file_name().and_then(|n| n.to_str()) != Some(POOL_DIR_NAME) {
        return;
    }
    let Some(hosts) = dir.parent() else { return };
    let path = record_path(hosts, &record.session_id);
    let ours = std::fs::read(&path)
        .ok()
        .and_then(|b| serde_json::from_slice::<HostRecord>(&b).ok())
        .is_some_and(|r| r.start_nonce == record.start_nonce);
    if ours {
        let _ = crate::home_fs::remove_file(&path);
    }
    let _ = crate::home_fs::remove_file(live_path(hosts, &record.session_id, &record.start_nonce));
}

/// Write `value` to `path` through a temporary file and a rename.
///
/// The temporary file is named by the record's start nonce, random per host process: a pid
/// comes back after a restart or a wrap, and a file that a writer killed before its rename left
/// under that pid's name made the next record write fail (`create_new`), so that chat's agent
/// never started.
#[cfg(unix)]
pub fn write_record_atomic(path: &Path, record: &HostRecord) -> Result<()> {
    use std::io::Write;
    let tmp = path.with_extension(format!("tmp-{}-{}", std::process::id(), record.start_nonce));
    let mut f = crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("create {}", tmp.display()))?;
    let written = (|| -> Result<()> {
        f.write_all(&serde_json::to_vec(record)?)?;
        f.sync_all()?;
        crate::home_fs::rename(&tmp, path)?;
        Ok(())
    })();
    if written.is_err() {
        let _ = crate::home_fs::remove_file(&tmp);
    }
    crate::dead_temps::remove_beside(path);
    written
}
/// Windows port: host records are owner-only files there (a later landing).
#[cfg(not(unix))]
pub fn write_record_atomic(_path: &Path, _record: &HostRecord) -> Result<()> {
    Err(crate::platform::unsupported("agent host records"))
}

/// `frame` as the bytes `write_frame` writes (length prefix and JSON), encoded once so
/// it can be sent and kept without another copy. None when it is over the limit.
pub fn encode_frame<T: Serialize>(frame: &T) -> Option<std::sync::Arc<[u8]>> {
    encode_frame_within(frame, MAX_FRAME)
}

/// [`encode_frame`] with a body of at most `max` bytes.
pub(crate) fn encode_frame_within<T: Serialize>(
    frame: &T,
    max: usize,
) -> Option<std::sync::Arc<[u8]>> {
    let body = serde_json::to_vec(frame).ok()?;
    if body.len() > max {
        return None;
    }
    let len = u32::try_from(body.len()).ok()?;
    let mut buf = Vec::with_capacity(body.len().saturating_add(4));
    buf.extend_from_slice(&len.to_be_bytes());
    buf.extend_from_slice(&body);
    Some(buf.into())
}

/// An entry frame serialized from a borrowed entry: the same bytes as
/// `HostFrame::Entry { h, e }`, without copying the entry first.
#[derive(Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub(crate) enum EntryFrame<'a> {
    Entry {
        h: u64,
        e: &'a Entry,
        #[serde(skip_serializing_if = "Option::is_none")]
        o: Option<u64>,
    },
}

pub async fn write_frame<W: AsyncWriteExt + Unpin, T: Serialize>(
    w: &mut W,
    frame: &T,
) -> Result<()> {
    let body = serde_json::to_vec(frame)?;
    if body.len() > MAX_FRAME {
        bail!("frame of {} bytes is over the limit", body.len());
    }
    let mut buf = Vec::with_capacity(body.len() + 4);
    buf.extend_from_slice(&(body.len() as u32).to_be_bytes());
    buf.extend_from_slice(&body);
    w.write_all(&buf).await?;
    w.flush().await?;
    Ok(())
}

/// Next frame, or `None` on a clean end of stream.
pub async fn read_frame<R: AsyncReadExt + Unpin, T: for<'de> Deserialize<'de>>(
    r: &mut R,
) -> Result<Option<T>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len).await {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    let len = u32::from_be_bytes(len) as usize;
    if len > MAX_FRAME {
        return Err(anyhow!("frame of {len} bytes is over the limit"));
    }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body).await?;
    Ok(Some(serde_json::from_slice(&body)?))
}

/// Pick the highest protocol version both sides speak.
pub fn negotiate(min: u16, max: u16) -> Option<u16> {
    let low = min.max(PROTOCOL_MIN);
    let high = max.min(PROTOCOL_MAX);
    (low <= high).then_some(high)
}

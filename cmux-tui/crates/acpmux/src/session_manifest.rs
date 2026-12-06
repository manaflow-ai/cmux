//! A session's namespace manifest (RFD 0181 B7, after Plan 9's per-process namespace): what the
//! session sees, recorded once at its first start and carried in its metadata, so a move (the
//! bundle carries `session.json`) and a fork (its meta copies its parent's) read it instead of
//! deriving it again on the other side.
//!
//! This first step holds the folder and the tools: whether its cmux server lists every tool
//! (`agent_tools::lists_all_tools`, which reads the folder's and the Claude home's settings
//! files) and the names of the MCP servers its agent was given. Step 3 adds Codex's answer for
//! the person's own `cmux` entry (`codex mcp get cmux`, up to 2 s a start), kept with a digest of
//! everything it depends on and reused only while the digest is the same ([`CodexRecord`]).
//! Step 4 adds the names of the env its agent started with ([`SessionManifest::env`]), never a
//! value: a key or token stays on the machine that has it, and each start resolves its values
//! from its own profile, preset and login env as before. A later start (after a move, or a fork's
//! first) that lacks a recorded name is logged with the names it lacks and counted
//! ([`env_missing`]), so a move to a machine without the chat's key shows up at its start, not as
//! an agent that fails its first turn. Step 5 adds the loopback ports its processes served
//! ([`SessionManifest::ports`], each found when a preview first shows: `hub/process_preview.rs`),
//! numbers only. A later start whose machine has one of them taken by something other than the
//! session's own running processes logs it and counts it ([`ports_taken`]): a moved dev server's
//! port held by another program on the target shows at the start, not when it fails to bind.
//! Step 7: a move asks its target about the recorded env names before it freezes anything
//! ([`env_to_ask`], [`env_lacking`]): the target builds the env a start of the chat would get
//! there and names what it lacks, and the move says so before it begins.
//! Step 19 adds the session's working set ([`SessionManifest::prefetched`], RFD 0181 T9): the
//! files in its folder a turn's prefetch attached (`hub/prefetch.rs`), as paths relative to the
//! folder, so a move or same-folder fork carries which files the chat works on instead of
//! learning them again from later prompts. Kept as each turn attaches them ([`keep_prefetched`]);
//! `_acpmux/info` shows the count only ([`prefetched_shown`]).
//! Step 20: the first turn a daemon runs of the chat (a move's target, a same-folder fork, a
//! restart) attaches that set again ([`arrival_set`], `hub/prefetch_arrival.rs`), counted in
//! `_acpmux/info`'s `manifestArrival` ([`arrival_shown`]): files attached, re-reads saved.
//!
//! Off unless [`SWITCH_ENV`] is `1`: then the record is kept and read. Off, nothing is recorded
//! and every start derives as before; the counter still counts, so the before number is the same
//! code's.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `1` turns the manifest on for this daemon: recorded at a start, read at later ones.
pub const SWITCH_ENV: &str = "ACPMUX_SESSION_MANIFEST";

/// What a session sees, as its first start found it.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionManifest {
    /// The folder the record holds for. A move rebinds it to the chat's folder on the target
    /// when its folder plan says that folder is the chat's own (`transfer_in.rs`, [`rebind`],
    /// `cli/session_move_plan.rs` `same_folder`); a fork into another folder does not keep it.
    pub folder: PathBuf,
    /// Its cmux server lists every tool, not code mode.
    pub all_tools: bool,
    /// The names of the MCP servers its agent was given, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub servers: Vec<String>,
    /// Codex's answer for the person's own `cmux` entry, with the digest it holds for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex: Option<CodexRecord>,
    /// The names of the env its agent started with, sorted, without the hub's own markers
    /// ([`env_names`]). Names only: no value is ever kept here, secret or not.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub env: Vec<String>,
    /// The loopback ports its processes served (a preview's port), sorted, at most
    /// [`MAX_PORTS`]; kept as each shows ([`keep_port`]).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ports: Vec<u16>,
    /// The files in its folder a turn's prefetch attached, relative to the folder, sorted, at
    /// most [`MAX_PREFETCHED`]; kept as each turn attaches them ([`keep_prefetched`]).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub prefetched: Vec<String>,
}

/// The most working-set files a manifest keeps: the files a chat keeps naming, not a file list.
pub const MAX_PREFETCHED: usize = 32;

/// The most ports a manifest keeps: a chat that serves more is not one whose port plan helps.
pub const MAX_PORTS: usize = 16;

/// The person's own `cmux` entry as Codex answered it (`codex_cmux_entry::CmuxEntry`), only the
/// answers that are sure: no answer and doubt are never kept.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum RecordedEntry {
    None,
    Stdio { command: String, args: Vec<String> },
    Http,
}

/// Codex's answer and the digest of what it depends on (`codex_cmux_entry::fingerprint`: the
/// program, its config arguments, the folder, the env it finds its config with, every config
/// file). A start reads it only when its own digest is the same; else it asks Codex.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CodexRecord {
    pub key: String,
    pub entry: RecordedEntry,
}

impl CodexRecord {
    /// The record of `entry` asked under `key`; none for no answer or doubt (skip on doubt,
    /// `codex_cmux_entry.rs`): those are asked again.
    pub fn of(key: String, entry: &crate::codex_cmux_entry::CmuxEntry) -> Option<Self> {
        use crate::codex_cmux_entry::CmuxEntry;
        let entry = match entry {
            CmuxEntry::None => RecordedEntry::None,
            CmuxEntry::Stdio { command, args } => {
                RecordedEntry::Stdio { command: command.clone(), args: args.clone() }
            }
            CmuxEntry::Http => RecordedEntry::Http,
            CmuxEntry::Unknown | CmuxEntry::Doubt(_) => return None,
        };
        Some(Self { key, entry })
    }

    /// The answer as Codex gave it.
    pub fn entry(&self) -> crate::codex_cmux_entry::CmuxEntry {
        use crate::codex_cmux_entry::CmuxEntry;
        match &self.entry {
            RecordedEntry::None => CmuxEntry::None,
            RecordedEntry::Stdio { command, args } => {
                CmuxEntry::Stdio { command: command.clone(), args: args.clone() }
            }
            RecordedEntry::Http => CmuxEntry::Http,
        }
    }
}

/// The switch, as this daemon's env sets it.
pub fn on() -> bool {
    std::env::var(SWITCH_ENV).is_ok_and(|v| v.trim() == "1")
}

static DERIVED: AtomicU64 = AtomicU64::new(0);

/// How many times this process derived a session's tool listing instead of reading it from a
/// manifest: the measure of B7 ("moves/forks re-deriving setup → 0").
pub fn derived() -> u64 {
    DERIVED.load(Ordering::Relaxed)
}

static CODEX_ASKED: AtomicU64 = AtomicU64::new(0);

/// How many times this process asked Codex for the person's own `cmux` entry
/// (`agent_tools::persons_cmux_entry`): the same measure for the Codex answer.
pub fn codex_asked() -> u64 {
    CODEX_ASKED.load(Ordering::Relaxed)
}

static RECORDED: AtomicU64 = AtomicU64::new(0);

/// How many times this process recorded a session's manifest anew ([`to_record`]): a start that
/// found none holding for its folder. A moved or forked chat whose manifest still holds records
/// none, so with [`derived`] and [`codex_asked`] it is the third count of B7's measure.
pub fn recorded() -> u64 {
    RECORDED.load(Ordering::Relaxed)
}

/// This daemon's derive counts since it started, for `_acpmux/info`'s `manifestDerives` (step
/// 14): the tool listing derived ([`derived`]), Codex asked ([`codex_asked`]) and a folder
/// recorded anew ([`recorded`]). Counts only, no name or value; none while the switch is off.
/// A move's live check reads them on the target around the move: re-deriving setup there → 0.
pub fn derives_shown() -> Option<Value> {
    derives_shown_with(on())
}

/// [`derives_shown`] with the switch given.
pub fn derives_shown_with(on: bool) -> Option<Value> {
    on.then(|| {
        serde_json::json!({
            "toolListing": derived(),
            "codexAsked": codex_asked(),
            "folderRecorded": recorded(),
        })
    })
}

/// Counts one `codex mcp get cmux` (`agent_tools::persons_cmux_entry`), switch on or off.
pub fn count_codex_ask() {
    CODEX_ASKED.fetch_add(1, Ordering::Relaxed);
}

/// The marker the hub sets in a start's or a fork's profile env ([`mark`]): the manifest's
/// [`CodexRecord`] as JSON, which `agent_tools::persons_cmux_entry` takes out ([`take_codex`])
/// and reads in place of asking Codex when its digest is the same. Never in an agent's env
/// (`agent/command.rs`) or a pool key (`hub/pool`).
pub const CODEX_ENV: &str = "ACPMUX_MANIFEST_CODEX_ENTRY";

/// Takes [`CODEX_ENV`] out of `env`: the record it carries, none for no marker or one that does
/// not parse.
pub fn take_codex(env: &mut BTreeMap<String, String>) -> Option<CodexRecord> {
    env.remove(CODEX_ENV).and_then(|v| serde_json::from_str(&v).ok())
}

/// Keeps this start's fresh `codex` record in `manifest` when the switch is on and the manifest
/// holds for `cwd` (`hub/idle_census.rs` `note_launch`): a later start reads it while its digest
/// is the same. A start that asked nothing, or got no sure answer, leaves the manifest as it is.
pub fn keep_codex(
    on: bool,
    manifest: &mut Option<SessionManifest>,
    cwd: &Path,
    codex: Option<CodexRecord>,
) {
    if on
        && let Some(m) = manifest.as_mut().filter(|m| m.folder == cwd)
        && let Some(codex) = codex
    {
        m.codex = Some(codex);
    }
}

/// Whether the session's cmux server lists every tool: the manifest's answer when the switch is
/// on and the manifest holds for `cwd`, else `derive()` (counted).
pub fn all_tools_with(
    on: bool,
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    derive: impl FnOnce() -> bool,
) -> bool {
    if on && let Some(m) = manifest.filter(|m| m.folder == cwd) {
        return m.all_tools;
    }
    DERIVED.fetch_add(1, Ordering::Relaxed);
    derive()
}

/// [`all_tools_with`] under this daemon's switch.
pub fn all_tools(
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    derive: impl FnOnce() -> bool,
) -> bool {
    all_tools_with(on(), manifest, cwd, derive)
}

/// The marker the hub sets in a Claude Code start's profile env (`hub/spawn.rs`, [`mark`]): `1`
/// or `0`, the manifest's tool listing, for the command build (`agent_tools.rs`
/// `claude_args_and_hooks_for`), which reads it in place of the settings files. The build
/// removes it from the agent's env (`agent/command.rs`).
pub const RECORDED_ENV: &str = "ACPMUX_MANIFEST_ALL_TOOLS";

/// [`mark`] under an explicit switch.
pub fn mark_with(
    on: bool,
    env: &mut BTreeMap<String, String>,
    manifest: Option<&SessionManifest>,
    cwd: &Path,
) {
    env.remove(RECORDED_ENV);
    env.remove(CODEX_ENV);
    if on && let Some(m) = manifest.filter(|m| m.folder == cwd) {
        env.insert(RECORDED_ENV.to_owned(), if m.all_tools { "1" } else { "0" }.to_owned());
        if let Some(json) = m.codex.as_ref().and_then(|c| serde_json::to_string(c).ok()) {
            env.insert(CODEX_ENV.to_owned(), json);
        }
    }
}

/// Sets [`RECORDED_ENV`] (and [`CODEX_ENV`] when it keeps Codex's answer) in a start's or a
/// fork's profile env when the switch is on and the manifest holds for `cwd`; else no marker (a
/// profile's own is removed), and the command build derives, and Codex is asked.
pub fn mark(env: &mut BTreeMap<String, String>, manifest: Option<&SessionManifest>, cwd: &Path) {
    mark_with(on(), env, manifest, cwd)
}

/// Whether a Claude Code command line lists every cmux tool: [`RECORDED_ENV`]'s answer when the
/// hub marked one, else `derive()` (counted).
pub fn claude_all_tools(env: &BTreeMap<String, String>, derive: impl FnOnce() -> bool) -> bool {
    if let Some(v) = env.get(RECORDED_ENV) {
        return v.trim() == "1";
    }
    DERIVED.fetch_add(1, Ordering::Relaxed);
    derive()
}

/// The names in an ACP `mcpServers` array.
pub fn server_names(servers: Option<&Value>) -> Vec<String> {
    servers
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

/// The manifest a start records: none when the switch is off or one already holds for `cwd`
/// (recorded once; a later start reads it), else what this start used.
pub fn to_record(
    on: bool,
    kept: Option<&SessionManifest>,
    cwd: &Path,
    all_tools: bool,
    servers: Option<&Value>,
) -> Option<SessionManifest> {
    if !on || kept.is_some_and(|m| m.folder == cwd) {
        return None;
    }
    RECORDED.fetch_add(1, Ordering::Relaxed);
    Some(SessionManifest {
        folder: cwd.to_path_buf(),
        all_tools,
        servers: server_names(servers),
        codex: None,
        env: Vec::new(),
        ports: Vec::new(),
        prefetched: Vec::new(),
    })
}

/// The names in a start's env the manifest keeps: every one but the hub's own markers
/// ([`RECORDED_ENV`], [`CODEX_ENV`]), which say what the manifest held, not what the agent needs.
pub fn env_names(env: &BTreeMap<String, String>) -> Vec<String> {
    env.keys().filter(|k| *k != RECORDED_ENV && *k != CODEX_ENV).cloned().collect()
}

/// Keeps the names of this start's `env` in `manifest` when the switch is on, the manifest holds
/// for `cwd` and has none yet (recorded once, at the first start that has them:
/// `hub/idle_census.rs` `note_launch`). No env (this daemon started no agent) leaves it as it is.
pub fn keep_env(
    on: bool,
    manifest: &mut Option<SessionManifest>,
    cwd: &Path,
    env: Option<&BTreeMap<String, String>>,
) {
    if on
        && let Some(m) = manifest.as_mut().filter(|m| m.folder == cwd && m.env.is_empty())
        && let Some(env) = env
    {
        m.env = env_names(env);
    }
}

static ENV_MISSING: AtomicU64 = AtomicU64::new(0);

/// How many starts in this process lacked a name their manifest recorded ([`check_env_with`]).
pub fn env_missing() -> u64 {
    ENV_MISSING.load(Ordering::Relaxed)
}

/// The recorded names this start's `env` lacks, when the switch is on and the manifest holds for
/// `cwd`; a start that lacks any is counted ([`env_missing`]). Empty while off, for another
/// folder, or with nothing recorded.
pub fn check_env_with(
    on: bool,
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    env: &BTreeMap<String, String>,
) -> Vec<String> {
    let Some(m) = manifest.filter(|m| on && m.folder == cwd) else { return Vec::new() };
    let missing: Vec<String> = m.env.iter().filter(|k| !env.contains_key(*k)).cloned().collect();
    if !missing.is_empty() {
        ENV_MISSING.fetch_add(1, Ordering::Relaxed);
    }
    missing
}

/// [`check_env_with`] under this daemon's switch.
pub fn check_env(
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    env: &BTreeMap<String, String>,
) -> Vec<String> {
    check_env_with(on(), manifest, cwd, env)
}

static ENV_LACKING_AT_MOVE: AtomicU64 = AtomicU64::new(0);

/// How many move preflights in this process found a target lacking a recorded name
/// ([`env_lacking`]).
pub fn env_lacking_at_move() -> u64 {
    ENV_LACKING_AT_MOVE.load(Ordering::Relaxed)
}

// fleet-only-ok: names acpmux sets on every start, for every user; left out so a move never warns
/// The sr2 person mark, the cmux tools answer, the display mark, cmux-harness's store folders and
/// the chat's store home: names each start sets from its own machine and the chat's own state,
/// never from the person's setup there. A target never lacks one, so a move never asks.
pub const SET_BY_EACH_START: [&str; 8] = [
    crate::sr2_priority::PERSON_ENV,
    crate::agent_tools::TOOLS_ANSWER_ENV,
    crate::agent_displays::WORKSPACE_KEY,
    "CMUX_HARNESS_SESSION_DIR",
    "CMUX_HARNESS_SESSION_STORE_DIR",
    "CLAUDE_CONFIG_DIR",
    "CODEX_HOME",
    "XDG_DATA_HOME",
];

/// The recorded names a move asks its target about (`cli/run/session_move_target_ask.rs`): the
/// manifest's for `cwd`, without those the chat carries itself (`carried`, its session env,
/// which `session.json` takes along) and those every start sets ([`SET_BY_EACH_START`]). Empty
/// while off, for another folder, or with nothing recorded.
pub fn env_to_ask_with(
    on: bool,
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    carried: &BTreeMap<String, String>,
) -> Vec<String> {
    let Some(m) = manifest.filter(|m| on && m.folder == cwd) else { return Vec::new() };
    m.env
        .iter()
        .filter(|k| !carried.contains_key(*k) && !SET_BY_EACH_START.contains(&k.as_str()))
        .cloned()
        .collect()
}

/// [`env_to_ask_with`] under this daemon's switch.
pub fn env_to_ask(
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    carried: &BTreeMap<String, String>,
) -> Vec<String> {
    env_to_ask_with(on(), manifest, cwd, carried)
}

/// The `asked` names a start's env here (`has`, as `Hub::spawn_profile_for` builds it from this
/// machine's profile, defaults and preset) lacks: what a move's target answers before the source
/// freezes anything (`hub/transfer_env_ask.rs`). A preflight that finds any is counted
/// ([`env_lacking_at_move`]). Names only, never a value.
pub fn env_lacking(asked: &[String], has: &BTreeMap<String, String>) -> Vec<String> {
    let mut lacking: Vec<String> = asked
        .iter()
        .filter(|k| !has.contains_key(*k) && !SET_BY_EACH_START.contains(&k.as_str()))
        .cloned()
        .collect();
    lacking.sort();
    lacking.dedup();
    if !lacking.is_empty() {
        ENV_LACKING_AT_MOVE.fetch_add(1, Ordering::Relaxed);
    }
    lacking
}

/// Adds `port`, a preview one of the session's processes served, to `manifest` when the switch is
/// on, the manifest holds for `cwd` and has room ([`MAX_PORTS`]). True when it was added, so the
/// caller saves the meta once per new port, never per preview.
pub fn keep_port(on: bool, manifest: &mut Option<SessionManifest>, cwd: &Path, port: u16) -> bool {
    let Some(m) = manifest.as_mut().filter(|m| on && m.folder == cwd) else { return false };
    match m.ports.binary_search(&port) {
        Ok(_) => false,
        Err(_) if m.ports.len() >= MAX_PORTS => false,
        Err(at) => {
            m.ports.insert(at, port);
            true
        }
    }
}

static PORTS_TAKEN: AtomicU64 = AtomicU64::new(0);

/// How many starts in this process found a recorded port taken ([`check_ports_with`]).
pub fn ports_taken() -> u64 {
    PORTS_TAKEN.load(Ordering::Relaxed)
}

/// The recorded ports that are `taken` on this machine and not in `own` (the ports the session's
/// own running processes serve: a restart beside its dev server is not a conflict), when the
/// switch is on and the manifest holds for `cwd`; a start with any is counted ([`ports_taken`]).
pub fn check_ports_with(
    on: bool,
    manifest: Option<&SessionManifest>,
    cwd: &Path,
    own: &[u16],
    taken: impl Fn(u16) -> bool,
) -> Vec<u16> {
    let Some(m) = manifest.filter(|m| on && m.folder == cwd) else { return Vec::new() };
    let held: Vec<u16> =
        m.ports.iter().copied().filter(|p| !own.contains(p) && taken(*p)).collect();
    if !held.is_empty() {
        PORTS_TAKEN.fetch_add(1, Ordering::Relaxed);
    }
    held
}

/// Whether something on this machine listens on loopback `port`: binding it fails. The probe
/// listener closes at once.
pub fn loopback_taken(port: u16) -> bool {
    std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).is_err()
}

/// [`check_ports_with`] under this daemon's switch, probing loopback ([`loopback_taken`]).
pub fn check_ports(manifest: Option<&SessionManifest>, cwd: &Path, own: &[u16]) -> Vec<u16> {
    check_ports_with(on(), manifest, cwd, own, loopback_taken)
}

/// The ports a manifest holds, for `_acpmux/info`'s `manifestPorts` (step 17): how many the
/// session's previews recorded ([`keep_port`]) and how many starts in this daemon found a recorded
/// one taken ([`ports_taken`]). Counts only, never a port number; none while the switch is off. A
/// live check reads them to tell a fork or move carried the ports and its start checked them.
pub fn ports_shown(manifest: Option<&SessionManifest>) -> Option<Value> {
    ports_shown_with(on(), manifest)
}

/// [`ports_shown`] with the switch given.
pub fn ports_shown_with(on: bool, manifest: Option<&SessionManifest>) -> Option<Value> {
    on.then(|| {
        serde_json::json!({
            "recorded": manifest.map_or(0, |m| m.ports.len()),
            "takenAtStart": ports_taken(),
        })
    })
}

/// Adds `files`, the canonical paths a turn's prefetch attached, to `manifest`'s working set when
/// the switch is on and the manifest holds for `cwd`: only files under `folder` (the canonical
/// form of `cwd`), kept relative to it, so a move that rebinds the folder keeps them valid; a file
/// outside the folder (its git root above it, the home folder) is never kept. Up to
/// [`MAX_PREFETCHED`]. True when one was added, so the caller saves the meta only then.
pub fn keep_prefetched(
    on: bool,
    manifest: &mut Option<SessionManifest>,
    cwd: &Path,
    folder: &Path,
    files: &[PathBuf],
) -> bool {
    let Some(m) = manifest.as_mut().filter(|m| on && m.folder == cwd) else { return false };
    let mut added = false;
    for file in files {
        let Some(rel) = file.strip_prefix(folder).ok().and_then(Path::to_str) else { continue };
        if rel.is_empty() {
            continue;
        }
        match m.prefetched.binary_search_by(|p| p.as_str().cmp(rel)) {
            Ok(_) => {}
            Err(_) if m.prefetched.len() >= MAX_PREFETCHED => {}
            Err(at) => {
                m.prefetched.insert(at, rel.to_owned());
                added = true;
            }
        }
    }
    added
}

/// The working set a manifest holds, for `_acpmux/info`'s `manifestPrefetch` (step 19): how many
/// files its turns' prefetch attached ([`keep_prefetched`]). A count only, never a path; none
/// while the switch is off. A live check reads it to tell a fork or move carried the working set.
pub fn prefetched_shown(manifest: Option<&SessionManifest>) -> Option<Value> {
    prefetched_shown_with(on(), manifest)
}

/// [`prefetched_shown`] with the switch given.
pub fn prefetched_shown_with(on: bool, manifest: Option<&SessionManifest>) -> Option<Value> {
    on.then(|| serde_json::json!({"recorded": manifest.map_or(0, |m| m.prefetched.len())}))
}

/// The working set a chat's first turn on this daemon attaches (step 20): its manifest's files
/// when the switch is on and the manifest holds for `cwd` (a move rebinds it, a same-folder fork
/// keeps it); none otherwise, so a fork into another folder attaches nothing of its parent's.
pub fn arrival_set(on: bool, manifest: Option<&SessionManifest>, cwd: &Path) -> Vec<String> {
    manifest.filter(|m| on && m.folder == cwd).map(|m| m.prefetched.clone()).unwrap_or_default()
}

static ARRIVAL_ATTACHED: AtomicU64 = AtomicU64::new(0);
static ARRIVAL_SAVED: AtomicU64 = AtomicU64::new(0);

/// `n` carried files a first turn here attached ([`arrival_set`]).
pub fn note_arrival_attached(n: usize) {
    ARRIVAL_ATTACHED.fetch_add(n as u64, Ordering::Relaxed);
}

/// `n` carried files the turn that attached them did not read again: the re-reads saved.
pub fn note_arrival_saved(n: usize) {
    ARRIVAL_SAVED.fetch_add(n as u64, Ordering::Relaxed);
}

/// This daemon's arrival counts, for `_acpmux/info`'s `manifestArrival` (step 20): carried
/// working-set files attached at a chat's first turn here, and those not read again. Counts
/// only, never a path; none while the switch is off.
pub fn arrival_shown() -> Option<Value> {
    arrival_shown_with(on())
}

/// [`arrival_shown`] with the switch given.
pub fn arrival_shown_with(on: bool) -> Option<Value> {
    on.then(|| {
        serde_json::json!({
            "attached": ARRIVAL_ATTACHED.load(Ordering::Relaxed),
            "rereadsSaved": ARRIVAL_SAVED.load(Ordering::Relaxed),
        })
    })
}

/// A fork's manifest: its parent's while it works in the same folder; a fork into another
/// folder derives its own at its first start.
pub fn for_fork(parent: Option<&SessionManifest>, cwd: &Path) -> Option<SessionManifest> {
    parent.filter(|m| m.folder == cwd).cloned()
}

/// The tool settings a manifest holds, for `_acpmux/info`'s `manifestTools` (step 13): the folder
/// it holds for, whether its cmux server lists every tool, its MCP server names, and which kind of
/// answer Codex gave for the person's own `cmux` entry (`none`, `stdio`, `http`; never its command
/// or arguments). No env name or value, no port: a read for comparing two machines' records, so a
/// move's live check can tell the tools arrived unchanged. None while the switch is off.
pub fn tools_shown(manifest: Option<&SessionManifest>) -> Option<Value> {
    tools_shown_with(on(), manifest)
}

/// [`tools_shown`] with the switch given.
pub fn tools_shown_with(on: bool, manifest: Option<&SessionManifest>) -> Option<Value> {
    let m = manifest.filter(|_| on)?;
    let codex = m.codex.as_ref().map(|c| match c.entry {
        RecordedEntry::None => "none",
        RecordedEntry::Stdio { .. } => "stdio",
        RecordedEntry::Http => "http",
    });
    Some(serde_json::json!({
        "folder": m.folder,
        "allTools": m.all_tools,
        "servers": m.servers,
        "codex": codex,
    }))
}

/// A moved chat's `session.json` (as JSON) with its manifest bound to `cwd`, its folder on this
/// machine, for a move whose folder plan made it the chat's own: the same branch checked out with
/// nothing left behind, or its files carried, so the same namespace (Plan 9's `bind`).
pub fn rebind(meta: &mut Value, cwd: &str) {
    if let Some(m) = meta.get_mut("manifest").and_then(Value::as_object_mut) {
        m.insert("folder".into(), Value::String(cwd.to_owned()));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_manifest_tests.rs"]
mod tests;

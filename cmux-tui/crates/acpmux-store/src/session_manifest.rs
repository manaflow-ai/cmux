use serde::{Deserialize, Serialize};
use std::path::PathBuf;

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


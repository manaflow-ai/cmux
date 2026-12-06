//! The state `Mux.agent_transfers` holds for guarded chat moves (`agent-transfer-v1`): the
//! receives, moves, landed and askable chats, agent CLI updates and tail-first moves. The verbs
//! that read and change it are in `server/agent_transfer.rs` and its submodules; the state sits
//! below `server` so `Mux` names no server type (RFD 0174 slice 5, breaking cmux-tui-core's cycle
//! at `server`).

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::time::Instant;

use serde::{Deserialize, Serialize};

/// What machine this daemon takes chats on, as the binary reads it at start
/// (never from a request).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentTransferHost {
    /// A cmux Cloud host (the `fs-v1` test): chats arrive under
    /// `$HOME/work`, controlled by the peer that sent them.
    pub cloud: bool,
    /// This user's home.
    pub home: PathBuf,
}

/// The host and the receives and moves running through this daemon.
#[derive(Default)]
pub struct AgentTransfers {
    pub host: RwLock<Option<AgentTransferHost>>,
    pub receives: Mutex<HashMap<String, Receive>>,
    /// Receives a finish ended: only a receive-abort still names them.
    pub settled: Mutex<HashMap<String, Settled>>,
    pub moves: Mutex<HashMap<String, Move>>,
    /// Serialize source RPCs and share settlement for a chat. In particular, an abort must
    /// release its snapshot before a following begin can reserve a new one.
    pub source_operations: Mutex<HashMap<String, Weak<Mutex<()>>>>,
    /// Chats a finish here landed (`landed.rs`).
    pub landed: Landed,
    /// Receives a receive-abort may still name after a restart (`askable.rs`).
    pub askable: Askable,
    pub calls: AtomicUsize,
    /// Update Everything's agent CLI updates (`agent_update.rs`).
    pub updates: AgentUpdates,
    /// Tail-first moves' prepares, stages and owed histories (`history_later.rs`).
    pub history_later: HistoryLater,
}

/// A guarded receive: what its finish uses.
pub struct Receive {
    pub cwd: String,
    /// The move and chat its manifest names (what a forget drops).
    pub moved: Moved,
    pub epoch: u64,
    pub touched: Instant,
    /// A finish of it is running: whether the chat lands is not known yet.
    pub finishing: bool,
}

/// A receive its finish ended (it landed, or it never can).
pub struct Settled {
    pub moved: Moved,
    pub touched: Instant,
}

/// A move's id and its chat's session id, from a receive's manifest.
#[derive(Clone)]
pub struct Moved {
    pub transfer_id: String,
    pub session_id: String,
}

/// A move's listed bundle paths, each with the scrubbed bytes served for it
/// (none: read from acpmux).
pub type BundleFiles = HashMap<String, Option<Arc<Vec<u8>>>>;

/// A move out begun through this daemon.
pub struct Move {
    /// Every bundle path its begin manifest listed, with the scrubbed bytes
    /// served for `manifest.json` and `session.json`.
    pub files: BundleFiles,
    pub epoch: u64,
    pub touched: Instant,
    /// Set after begin freezes the source. A prepared prefix leaves its chat running.
    pub moving_session: Option<String>,
}

// MARK: Landed chats (`server/agent_transfer/landed.rs`)

#[derive(Clone, Serialize, Deserialize)]
pub struct LandedChat {
    pub session: String,
    pub landed_at_ms: u64,
}

/// The landed chats, read from the file on first use (`None` until then).
#[derive(Default)]
pub struct Landed {
    pub chats: Mutex<Option<Vec<LandedChat>>>,
}

// MARK: Askable receives (`server/agent_transfer/askable.rs`)

#[derive(Clone, Serialize, Deserialize)]
pub struct AskableReceive {
    pub receive: String,
    pub transfer: String,
    pub session: String,
    pub at_ms: u64,
}

/// The askable receives, read from the file on first use (`None` until then).
#[derive(Default)]
pub struct Askable {
    pub receives: Mutex<Option<Vec<AskableReceive>>>,
}

// MARK: Agent CLI updates (`server/agent_transfer/agent_update.rs`)

/// Replaces this machine's acpmux with the installed binary's build, keeping
/// its agents running for the new one to adopt (blocking).
pub type AcpmuxHandoff = Arc<dyn Fn() -> Result<(), String> + Send + Sync>;

/// The binary's acpmux handoff, and whether an apply runs.
#[derive(Default)]
pub struct AgentUpdates {
    pub handoff: Mutex<Option<AcpmuxHandoff>>,
    pub applying: AtomicBool,
}

// MARK: Tail-first moves (`server/agent_transfer/history_later.rs`)

/// What the daemon holds for tail-first moves.
#[derive(Default)]
pub struct HistoryLater {
    /// Prepares made here (source), by `prepareId`.
    pub prefixes: Mutex<HashMap<String, Prefix>>,
    /// Stages made here (target), by `stageId`.
    pub stages: Mutex<HashMap<String, Stage>>,
    /// Moves begun here whose history is still on this machine, by
    /// `transferId` (kept past the commit).
    pub owed: Mutex<HashMap<String, Owed>>,
}

#[derive(Clone)]
pub struct Prefix {
    pub session: String,
    pub after_seq: u64,
    pub history_later: bool,
    pub touched: Instant,
}

pub struct Stage {
    pub touched: Instant,
}

pub struct Owed {
    pub session: String,
    pub through_seq: u64,
    pub touched: Instant,
}

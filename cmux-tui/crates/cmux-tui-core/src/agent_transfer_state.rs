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
pub(crate) struct AgentTransfers {
    pub(crate) host: RwLock<Option<AgentTransferHost>>,
    pub(crate) receives: Mutex<HashMap<String, Receive>>,
    /// Receives a finish ended: only a receive-abort still names them.
    pub(crate) settled: Mutex<HashMap<String, Settled>>,
    pub(crate) moves: Mutex<HashMap<String, Move>>,
    /// Serialize source RPCs and share settlement for a chat. In particular, an abort must
    /// release its snapshot before a following begin can reserve a new one.
    pub(crate) source_operations: Mutex<HashMap<String, Weak<Mutex<()>>>>,
    /// Chats a finish here landed (`landed.rs`).
    pub(crate) landed: Landed,
    /// Receives a receive-abort may still name after a restart (`askable.rs`).
    pub(crate) askable: Askable,
    pub(crate) calls: AtomicUsize,
    /// Update Everything's agent CLI updates (`agent_update.rs`).
    pub(crate) updates: AgentUpdates,
    /// Tail-first moves' prepares, stages and owed histories (`history_later.rs`).
    pub(crate) history_later: HistoryLater,
}

/// A guarded receive: what its finish uses.
pub(crate) struct Receive {
    pub(crate) cwd: String,
    /// The move and chat its manifest names (what a forget drops).
    pub(crate) moved: Moved,
    pub(crate) epoch: u64,
    pub(crate) touched: Instant,
    /// A finish of it is running: whether the chat lands is not known yet.
    pub(crate) finishing: bool,
}

/// A receive its finish ended (it landed, or it never can).
pub(crate) struct Settled {
    pub(crate) moved: Moved,
    pub(crate) touched: Instant,
}

/// A move's id and its chat's session id, from a receive's manifest.
#[derive(Clone)]
pub(crate) struct Moved {
    pub(crate) transfer_id: String,
    pub(crate) session_id: String,
}

/// A move's listed bundle paths, each with the scrubbed bytes served for it
/// (none: read from acpmux).
pub(crate) type BundleFiles = HashMap<String, Option<Arc<Vec<u8>>>>;

/// A move out begun through this daemon.
pub(crate) struct Move {
    /// Every bundle path its begin manifest listed, with the scrubbed bytes
    /// served for `manifest.json` and `session.json`.
    pub(crate) files: BundleFiles,
    pub(crate) epoch: u64,
    pub(crate) touched: Instant,
    /// Set after begin freezes the source. A prepared prefix leaves its chat running.
    pub(crate) moving_session: Option<String>,
}

// MARK: Landed chats (`server/agent_transfer/landed.rs`)

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct LandedChat {
    pub(crate) session: String,
    pub(crate) landed_at_ms: u64,
}

/// The landed chats, read from the file on first use (`None` until then).
#[derive(Default)]
pub(crate) struct Landed {
    pub(crate) chats: Mutex<Option<Vec<LandedChat>>>,
}

// MARK: Askable receives (`server/agent_transfer/askable.rs`)

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct AskableReceive {
    pub(crate) receive: String,
    pub(crate) transfer: String,
    pub(crate) session: String,
    pub(crate) at_ms: u64,
}

/// The askable receives, read from the file on first use (`None` until then).
#[derive(Default)]
pub(crate) struct Askable {
    pub(crate) receives: Mutex<Option<Vec<AskableReceive>>>,
}

// MARK: Agent CLI updates (`server/agent_transfer/agent_update.rs`)

/// Replaces this machine's acpmux with the installed binary's build, keeping
/// its agents running for the new one to adopt (blocking).
pub type AcpmuxHandoff = Arc<dyn Fn() -> Result<(), String> + Send + Sync>;

/// The binary's acpmux handoff, and whether an apply runs.
#[derive(Default)]
pub(crate) struct AgentUpdates {
    pub(crate) handoff: Mutex<Option<AcpmuxHandoff>>,
    pub(crate) applying: AtomicBool,
}

// MARK: Tail-first moves (`server/agent_transfer/history_later.rs`)

/// What the daemon holds for tail-first moves.
#[derive(Default)]
pub(crate) struct HistoryLater {
    /// Prepares made here (source), by `prepareId`.
    pub(crate) prefixes: Mutex<HashMap<String, Prefix>>,
    /// Stages made here (target), by `stageId`.
    pub(crate) stages: Mutex<HashMap<String, Stage>>,
    /// Moves begun here whose history is still on this machine, by
    /// `transferId` (kept past the commit).
    pub(crate) owed: Mutex<HashMap<String, Owed>>,
}

#[derive(Clone)]
pub(crate) struct Prefix {
    pub(crate) session: String,
    pub(crate) after_seq: u64,
    pub(crate) history_later: bool,
    pub(crate) touched: Instant,
}

pub(crate) struct Stage {
    pub(crate) touched: Instant,
}

pub(crate) struct Owed {
    pub(crate) session: String,
    pub(crate) through_seq: u64,
    pub(crate) touched: Instant,
}

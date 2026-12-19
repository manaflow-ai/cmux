//! Wire frames and journal entries shared by the host and its controller.

use super::*;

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

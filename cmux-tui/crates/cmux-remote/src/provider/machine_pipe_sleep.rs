//! Whether machine M, reached through this machine's acpmux ([`super::MachinePipeDialer`]), is
//! paused: that acpmux knows, because M tells it on their kept circuit just before it pauses
//! (acpmux `far_rest.rs`). It is asked over its local socket (`_acpmux/machine_rest`), and
//! nothing goes to M, which any packet would wake.
//!
//! An acpmux that predates the method, or that does not answer, reads as awake: the link then
//! behaves as it did without this.

use std::path::PathBuf;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::net::UnixStream;

use super::MAX_REPLY_BYTES;
use crate::connection::SleepGate;

/// The acpmux method that says whether a machine is paused.
pub const MACHINE_REST_METHOD: &str = "_acpmux/machine_rest";
/// How long one read waits for the local acpmux.
const READ_BOUND: Duration = Duration::from_secs(1);
/// How often an idle link reads, and how soon it sees a machine someone else woke.
const LOOK: Duration = Duration::from_secs(10);

/// The [`SleepGate`] of a link through `machine`'s pipe.
#[derive(Debug, Clone)]
pub struct MachinePipeSleep {
    socket: PathBuf,
    machine: String,
}

impl MachinePipeSleep {
    /// `socket` and `machine` as the link's [`super::MachinePipeDialer`] takes them.
    pub fn new(socket: PathBuf, machine: String) -> Self {
        Self { socket, machine }
    }

    async fn read(&self) -> Option<bool> {
        let mut stream = UnixStream::connect(&self.socket).await.ok()?;
        let request = json!({
            "jsonrpc": "2.0", "id": 1, "method": MACHINE_REST_METHOD,
            "params": {"machine": self.machine},
        });
        stream.write_all(format!("{request}\n").as_bytes()).await.ok()?;
        let mut lines = BufReader::new(stream.take(MAX_REPLY_BYTES as u64)).lines();
        // Past anything the daemon says to every new connection.
        while let Some(line) = lines.next_line().await.ok()? {
            let reply: Value = serde_json::from_str(&line).ok()?;
            if reply.get("id").and_then(Value::as_u64) == Some(1) {
                return reply.pointer("/result/resting").and_then(Value::as_bool);
            }
        }
        None
    }
}

#[async_trait]
impl SleepGate for MachinePipeSleep {
    fn look(&self) -> Duration {
        LOOK
    }

    async fn asleep(&self) -> bool {
        tokio::time::timeout(READ_BOUND, self.read()).await.ok().flatten().unwrap_or(false)
    }

    /// A local read, so before every probe: a machine paused seconds after the last keystroke
    /// gets none.
    fn read_while_busy(&self) -> bool {
        true
    }
}

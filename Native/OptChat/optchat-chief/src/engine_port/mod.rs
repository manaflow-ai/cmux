//! The Chief over the cmux engine (the agent server the app runs as a
//! sidecar): `EnginePort`, its `AgentPort` in place of acpmux.
//!
//! - `wire`: the engine's RPC wire (Effect RPC JSON over a WebSocket);
//! - `discovery`: where the Chief finds the engine and its token;
//! - `translate`: the engine's thread events as the acpmux event log the
//!   Chief folds;
//! - `port`: `EnginePort` itself.

pub mod discovery;
pub mod port;
pub mod translate;
pub mod wire;

use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

pub use discovery::Source;
pub use port::{EnginePort, harness_catalog_of};

/// The engine's providers as an `_acpmux/harnesses` answer, on a connection
/// of its own (the host reads it before its link runs, as `query_harnesses`).
pub fn query_catalog(source: &Source) -> Result<serde_json::Value, String> {
    let endpoint = source.read()?;
    let (closed_tx, _closed_rx) = channel();
    let conn = wire::Connection::open(&endpoint, closed_tx)?;
    let config = conn.call("server.getConfig", serde_json::json!({}));
    conn.close();
    let providers = config?["providers"].as_array().cloned().unwrap_or_default();
    Ok(harness_catalog_of(&providers))
}

/// The first wait between two tries of [`wait_for_catalog`]; it doubles up to [`WAIT_MAX`].
const WAIT_FIRST: Duration = Duration::from_millis(250);
const WAIT_MAX: Duration = Duration::from_secs(5);
/// How often an unchanged wait is logged again.
const WAIT_REMIND: Duration = Duration::from_secs(300);

/// [`query_catalog`], tried again until the engine answers: a host can start
/// before the app's engine is ready (no endpoint file yet, or a file whose
/// engine is not listening yet), and nothing starts it again when the file
/// appears. Each try reads the endpoint again; the wait between tries
/// doubles from 250 ms to 5 s. It logs what it waits for when that changes
/// and every 5 minutes. There is no deadline: a stop signal ends the host
/// (`host::watch_stop_signals`), and the app's next engine writes the file
/// this host is waiting for.
pub fn wait_for_catalog(source: &Source, log: &dyn Fn(&str)) -> serde_json::Value {
    let started = Instant::now();
    let mut wait = WAIT_FIRST;
    let mut said: Option<(String, Instant)> = None;
    loop {
        let missing = source.file_missing().map(std::path::Path::to_path_buf);
        let tried = match &missing {
            Some(path) => Err(format!(
                "waiting for the cmux engine's endpoint file {} (the app writes it when its engine is ready)",
                path.display()
            )),
            None => query_catalog(source)
                .map_err(|e| format!("waiting for the cmux engine at {}: {e}", source.describe())),
        };
        match tried {
            Ok(answer) => {
                if said.is_some() {
                    log(&format!(
                        "the cmux engine answered after {:.1} s",
                        started.elapsed().as_secs_f64()
                    ));
                }
                return answer;
            }
            Err(why) => {
                let repeat = said
                    .as_ref()
                    .is_some_and(|(said, at)| *said == why && at.elapsed() < WAIT_REMIND);
                if !repeat {
                    log(&why);
                    said = Some((why, Instant::now()));
                }
            }
        }
        // A bounded retry delay for a file another process writes, not a
        // synchronization: the endpoint has no signal this host can wait on.
        std::thread::sleep(wait);
        wait = (wait * 2).min(WAIT_MAX);
    }
}

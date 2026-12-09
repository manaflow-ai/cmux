//! Transient guest OS-opener requests. URLs never enter the session journal or
//! notification ledger. A live frontend explicitly subscribes to its terminal
//! projections, claims each request, then acknowledges actual browser delivery.
//!
//! A program on this machine may ask for a page as often as it likes; each
//! terminal gets at most [`RATE_LIMIT`] requests to the frontend per
//! [`RATE_WINDOW`] (Remote Spaces S10). Past it a request answers
//! `opened: false` at once and the frontend never sees it. The frontend keeps
//! its own limit too: a changed daemon on this machine can skip this one.

use crate::panic_free::RecoverPoison;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{Command, MessageWriter, Mux, Response, send_response};
use crate::resource::TerminalPublicId;

const DEADLINE: Duration = Duration::from_secs(5);
/// The longest terminal list one subscribe carries (input validation of one request).
const MAX_TERMINALS: usize = 256;
/// Each open request's waiter is a thread that sleeps in `recv_timeout` for at most
/// [`DEADLINE`]; a small stack keeps its cost constant, so the count is not capped.
const WAIT_STACK_BYTES: usize = 128 * 1024;
/// The most requests one terminal sends to the frontend in [`RATE_WINDOW`].
const RATE_LIMIT: usize = 6;
const RATE_WINDOW: Duration = Duration::from_secs(60);
/// Terminals whose recent requests are kept; past it the quiet ones go first.
const RATE_TERMINALS: usize = 1024;

struct Subscriber {
    terminals: HashSet<String>,
    writer: MessageWriter,
}

struct Pending {
    client: u64,
    deadline: Instant,
    claimed: bool,
    reply: mpsc::SyncSender<bool>,
}

#[derive(Default)]
struct State {
    subscribers: BTreeMap<u64, Subscriber>,
    pending: HashMap<String, Pending>,
    /// When each terminal's recent requests went to the frontend, oldest first.
    recent: HashMap<String, VecDeque<Instant>>,
}

impl State {
    /// Whether `terminal` may send one more request at `now`; a request that
    /// may is counted.
    fn admit(&mut self, terminal: &str, now: Instant) -> bool {
        if self.recent.len() >= RATE_TERMINALS && !self.recent.contains_key(terminal) {
            self.recent.retain(|_, times| {
                times.back().is_some_and(|at| now.saturating_duration_since(*at) < RATE_WINDOW)
            });
            if self.recent.len() >= RATE_TERMINALS {
                return false;
            }
        }
        let times = self.recent.entry(terminal.to_owned()).or_default();
        while times.front().is_some_and(|at| now.saturating_duration_since(*at) >= RATE_WINDOW) {
            times.pop_front();
        }
        if times.len() >= RATE_LIMIT {
            return false;
        }
        times.push_back(now);
        true
    }
}

#[derive(Default)]
pub(super) struct URLRequests(Mutex<State>);

impl URLRequests {
    pub(super) fn subscribe(
        &self,
        client: u64,
        terminals: Vec<String>,
        writer: MessageWriter,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(terminals.len() <= MAX_TERMINALS, "too many URL opener terminals");
        for terminal in &terminals {
            TerminalPublicId::parse(terminal.clone())?;
        }
        let mut state = self.0.lock().recover_poison();
        state
            .subscribers
            .insert(client, Subscriber { terminals: terminals.into_iter().collect(), writer });
        Ok(())
    }

    fn prepare(&self, terminal: &str, url: &str) -> Option<(String, mpsc::Receiver<bool>)> {
        let (id, writer, receiver) = {
            let mut state = self.0.lock().recover_poison();
            let mut candidates = state.subscribers.iter().filter(|(_, subscriber)| {
                subscriber.terminals.contains(terminal) && subscriber.writer.is_open()
            });
            let (&client, subscriber) = candidates.next()?;
            // A shared terminal has no reliable physical-Mac origin. Never
            // send its authentication URL to an arbitrary other frontend.
            if candidates.next().is_some() {
                return None;
            }
            let writer = subscriber.writer.clone();
            if !state.admit(terminal, Instant::now()) {
                return None;
            }
            // An unguessable capability lets a frontend acknowledge on another
            // connection through the same authenticated mux tunnel.
            let id = crate::workspace_registry::new_uuid_v4();
            let (sender, receiver) = mpsc::sync_channel(1);
            state.pending.insert(
                id.clone(),
                Pending {
                    client,
                    deadline: Instant::now() + DEADLINE,
                    claimed: false,
                    reply: sender,
                },
            );
            (id, writer, receiver)
        };
        if writer.send_url_open(&id, terminal, url).is_err() {
            self.cancel(&id);
            return None;
        }
        Some((id, receiver))
    }

    /// A buffered event cannot open a stale auth URL after its caller timed out.
    pub(super) fn claim(&self, id: &str) -> bool {
        let mut state = self.0.lock().recover_poison();
        let Some(pending) = state.pending.get_mut(id) else {
            return false;
        };
        if pending.claimed || Instant::now() >= pending.deadline {
            return false;
        }
        pending.claimed = true;
        true
    }

    pub(super) fn complete(&self, id: &str, opened: bool) -> bool {
        let mut state = self.0.lock().recover_poison();
        let Some(pending) = state.pending.get(id) else {
            return false;
        };
        if !pending.claimed || Instant::now() >= pending.deadline {
            return false;
        }
        state.pending.remove(id).is_some_and(|pending| pending.reply.try_send(opened).is_ok())
    }

    fn cancel(&self, id: &str) {
        self.0.lock().recover_poison().pending.remove(id);
    }

    pub(super) fn disconnect(&self, client: u64) {
        let mut state = self.0.lock().recover_poison();
        state.subscribers.remove(&client);
        state.pending.retain(|_, pending| pending.client != client);
    }
}

impl MessageWriter {
    fn send_url_open(&self, request_id: &str, terminal_id: &str, url: &str) -> std::io::Result<()> {
        self.send_control(&json!({
            "event": "url-open", "request_id": request_id, "terminal_id": terminal_id, "url": url,
        }))
    }
}

/// The frontend side: `url-open-subscribe`, `url-open-claim` and
/// `url-open-result`.
pub(super) fn handle(
    mux: &Mux,
    client: u64,
    cmd: Command,
    writer: &MessageWriter,
) -> anyhow::Result<Value> {
    let opens = &mux.control_clients().url_opens;
    match cmd {
        Command::UrlOpenSubscribe { terminal_ids } => {
            opens.subscribe(client, terminal_ids, writer.clone())?;
            Ok(json!({"url_open_ready": true}))
        }
        Command::UrlOpenClaim { request_id } => Ok(json!({"claimed": opens.claim(&request_id)})),
        Command::UrlOpenResult { request_id, opened } => {
            Ok(json!({"accepted": opens.complete(&request_id, opened)}))
        }
        _ => anyhow::bail!("not a URL opener command"),
    }
}

pub(super) fn validate_url(raw: &str) -> bool {
    raw.len() <= 16_384
        && !raw.chars().any(|c| c.is_control() || c.is_whitespace())
        && url::Url::parse(raw)
            .is_ok_and(|url| matches!(url.scheme(), "http" | "https") && url.host_str().is_some())
}

/// Only this bounded wait leaves the normal command dispatcher; ack/claim and
/// disconnect are independent control messages and never wait on the opener.
pub(super) fn start(
    mux: &Arc<Mux>,
    client: u64,
    id: Option<Value>,
    terminal: String,
    url: String,
    writer: &MessageWriter,
) -> bool {
    let terminal_id = TerminalPublicId::parse(terminal.clone()).ok();
    let valid = mux.control_clients().is_unix(client)
        && validate_url(&url)
        && terminal_id.as_ref().and_then(|id| mux.resource_surface_for_terminal(id)).is_some();
    let pending = valid.then(|| mux.control_clients().url_opens.prepare(&terminal, &url)).flatten();
    let Some((request_id, receiver)) = pending else {
        return respond(writer, id, false);
    };
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let worker_id = id.clone();
    let cleanup_id = request_id.clone();
    let spawned = std::thread::Builder::new()
        .name("mux-url-open".into())
        .stack_size(WAIT_STACK_BYTES)
        .spawn(move || {
            let opened = receiver.recv_timeout(DEADLINE).unwrap_or(false);
            worker_mux.control_clients().url_opens.cancel(&request_id);
            respond(&worker_writer, worker_id, opened);
        });
    if spawned.is_err() {
        mux.control_clients().url_opens.cancel(&cleanup_id);
        return respond(writer, id, false);
    }
    true
}

fn respond(writer: &MessageWriter, id: Option<Value>, opened: bool) -> bool {
    send_response(
        writer,
        Response {
            id,
            ok: true,
            data: Some(json!({"opened": opened})),
            error: None,
            error_code: None,
            error_delivery: None,
        },
    )
}

#[cfg(test)]
#[path = "url_open_tests.rs"]
mod tests;

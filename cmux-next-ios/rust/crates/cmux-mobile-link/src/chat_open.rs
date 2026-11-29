//! Opening a chat on the `acpmux` channel: `initialize`, `_acpmux/watch` and
//! `_acpmux/attach`, and the first page of the chat in the attach reply.
//!
//! Serial (the default): `initialize` and the watch go out together, and the
//! attach only once both are answered. First content costs two round trips on the
//! channel, one for the pair and one for the attach.
//!
//! Pipelined (`CMUX_PIPELINED_CHAT_OPEN=1`, off by default): all three go out in
//! one flight right after the channel opens, so first content costs one round
//! trip. acpmux answers a connection's requests in order, so the attach is
//! answered after `initialize`. The iOS app's Swift hub already sends its chats'
//! attaches in this burst (`AcpmuxHub.pipelineAttaches`); this is the same order
//! for Rust clients, and for the ios-mac bench to measure.
//!
//! A refused `initialize` is handled the same way in both modes, so the two
//! differ only in the round trip. Whatever went out with it is dropped and its
//! replies are ignored. After [`RETRY_BACKOFF`], the whole open is sent once more
//! in the same mode, under new ids (`init.retry`, `watch.retry`,
//! `attach.retry`), so a late reply to the first try is never taken for the
//! retry's. A second refusal fails the open. There is one retry and no loop.
//!
//! The requests go through the caller's [`ChatRpc`], so a link and a bench's fake
//! share this sequence.

use std::future::Future;
use std::time::Duration;

use serde_json::Value;

/// The environment variable that turns pipelining on ("1", "on" or "true").
pub const PIPELINED_CHAT_OPEN_ENV: &str = "CMUX_PIPELINED_CHAT_OPEN";

/// The wait before the one retry after a refused `initialize`.
pub const RETRY_BACKOFF: Duration = Duration::from_millis(200);

/// Whether a value of [`PIPELINED_CHAT_OPEN_ENV`] turns pipelining on: "1",
/// "on" or "true", in any case and with surrounding spaces. Off when unset or
/// anything else.
pub fn pipelined_flag(value: Option<&str>) -> bool {
    value.is_some_and(|value| matches!(value.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true"))
}

/// [`pipelined_flag`] of the process environment.
pub fn pipelined_from_env() -> bool {
    pipelined_flag(std::env::var(PIPELINED_CHAT_OPEN_ENV).ok().as_deref())
}

/// JSON-RPC over one `acpmux` channel, as the opener needs it.
pub trait ChatRpc {
    /// Send one request with this `id`.
    fn post(&mut self, id: &str, method: &str, params: Value) -> impl Future<Output = Result<(), String>>;
    /// The reply to `id` (a `result` or an `error` object), whatever order replies
    /// arrive in.
    fn answer(&mut self, id: &str) -> impl Future<Output = Result<Value, String>>;
}

/// What the three requests carry.
#[derive(Clone, Debug)]
pub struct ChatOpenRequests {
    pub initialize: Value,
    pub watch: Value,
    pub attach: Value,
}

/// The replies an open ended with.
#[derive(Clone, Debug)]
pub struct ChatOpened {
    pub initialize: Value,
    pub watch: Value,
    pub attach: Value,
    /// The id the attach reply answered: `attach`, or `attach.retry` after a
    /// refused `initialize`.
    pub attach_id: &'static str,
    /// `initialize` was refused once and the open went through on the retry.
    pub retried: bool,
}

struct Ids {
    init: &'static str,
    watch: &'static str,
    attach: &'static str,
}

const FIRST: Ids = Ids { init: "init", watch: "watch", attach: "attach" };
const RETRY: Ids = Ids { init: "init.retry", watch: "watch.retry", attach: "attach.retry" };

enum Attempt {
    Opened(ChatOpened),
    /// `initialize` was refused; the error.
    Refused(String),
}

fn refusal(id: &str, reply: &Value) -> Option<String> {
    reply.get("error").map(|error| format!("{id}: {error}"))
}

async fn checked<R: ChatRpc>(rpc: &mut R, id: &str) -> Result<Value, String> {
    let reply = rpc.answer(id).await?;
    match refusal(id, &reply) {
        Some(error) => Err(error),
        None => Ok(reply),
    }
}

async fn attempt<R: ChatRpc>(
    rpc: &mut R,
    requests: &ChatOpenRequests,
    pipelined: bool,
    ids: &Ids,
) -> Result<Attempt, String> {
    rpc.post(ids.init, "initialize", requests.initialize.clone()).await?;
    rpc.post(ids.watch, "_acpmux/watch", requests.watch.clone()).await?;
    if pipelined {
        rpc.post(ids.attach, "_acpmux/attach", requests.attach.clone()).await?;
    }
    let initialize = rpc.answer(ids.init).await?;
    if let Some(error) = refusal(ids.init, &initialize) {
        return Ok(Attempt::Refused(error));
    }
    let watch = checked(rpc, ids.watch).await?;
    if !pipelined {
        rpc.post(ids.attach, "_acpmux/attach", requests.attach.clone()).await?;
    }
    let attach = checked(rpc, ids.attach).await?;
    Ok(Attempt::Opened(ChatOpened { initialize, watch, attach, attach_id: ids.attach, retried: false }))
}

/// Open the chat, serial or pipelined (see the module docs).
pub async fn open_chat<R: ChatRpc>(
    rpc: &mut R,
    requests: &ChatOpenRequests,
    pipelined: bool,
) -> Result<ChatOpened, String> {
    if let Attempt::Opened(opened) = attempt(rpc, requests, pipelined, &FIRST).await? {
        return Ok(opened);
    }
    tokio::time::sleep(RETRY_BACKOFF).await;
    match attempt(rpc, requests, pipelined, &RETRY).await? {
        Attempt::Opened(opened) => Ok(ChatOpened { retried: true, ..opened }),
        Attempt::Refused(error) => Err(error),
    }
}

#[cfg(test)]
#[path = "chat_open_tests.rs"]
mod tests;

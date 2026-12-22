//! The two local buses stay separate. The app supplies reciprocal socket addresses at launch.
//! A client can neither choose a socket nor pass a caller credential to the other bus. Only
//! the default Chief inbox is addressable. Its replies are pinned to sessions that wrote to it.
//! The originating outbox owns retries and status. The recipient runs normal prompt admission.

use crate::config::chief_builtins;
use crate::hub::{Session, desktop_bridge, register};
use crate::no_panic::{JsonExt, LockExt};
use crate::rpc::RpcError;
use crate::server::{Conn, ConnAuth, Hub, Origin, SocketPeer, method, outbox, str_param};
use crate::store::SessionStatus;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub(in crate::server) const METHOD: &str = "_acpmux/chief_message";
pub(super) const ROUTE: &str = "chiefRoute";
const CHIEF: &str = "chief";
const LIFETIME: Duration = Duration::from_secs(3600);

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
struct Address {
    name: String,
    id: String,
    created: u64,
}

#[derive(Default)]
struct Replies(Mutex<HashMap<String, (Instant, Address)>>);

/// The daemon's reply book. Process-wide, as the bus it answers on is: [`paired`] reads it from
/// this process's environment, so one daemon has one chief bus and one book.
fn replies() -> &'static Replies {
    static REPLIES: std::sync::OnceLock<Replies> = std::sync::OnceLock::new();
    REPLIES.get_or_init(Replies::default)
}

impl Replies {
    fn remember(&self, sender: Address) {
        let mut replies = self.0.lock_or_recover();
        replies.retain(|_, (at, _)| at.elapsed() < LIFETIME);
        replies.insert(sender.name.clone(), (Instant::now(), sender));
    }

    fn get(&self, name: &str) -> Option<Address> {
        self.0
            .lock_or_recover()
            .get(name)
            .filter(|(at, _)| at.elapsed() < LIFETIME)
            .map(|(_, address)| address.clone())
    }
}

enum Bus {
    App,
    Chief(PathBuf),
}

fn paired() -> Option<(Bus, PathBuf)> {
    if !cfg!(unix) {
        return None;
    }
    let (bus, path) = match (
        std::env::var_os("ACPMUX_CHIEF_BUS_SOCKET"),
        std::env::var_os("ACPMUX_APP_BUS_SOCKET"),
    ) {
        (Some(socket), None) if chief_builtins::chief_home().is_none() => (Bus::App, socket),
        (None, Some(socket)) => {
            let home = chief_builtins::chief_home()?;
            if crate::config::home() != home.join("acpmux") {
                return None;
            }
            (Bus::Chief(home), socket)
        }
        _ => return None,
    };
    let path = PathBuf::from(path);
    (path.is_absolute() && path != crate::config::socket_path()).then_some((bus, path))
}

fn unavailable() -> RpcError {
    RpcError::not_found("no authorized local Chief message route")
        .with_data(json!({"reason":"no_session"}))
}

// Before queueing there is no target to retry. Afterwards the outbox keeps
// the original addresses and prompt ID through a transport interruption.
fn interrupted() -> RpcError {
    RpcError::internal("local Chief message connection interrupted")
        .with_data(json!({"retryable":true}))
}

/// A missing field reads as null, without an indexing panic path.
fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    static NULL: Value = Value::Null;
    value.get(key).unwrap_or(&NULL)
}

// No mesh fallback, move or unpin, even if the other socket closes.
pub(super) fn failure(error: RpcError) -> (String, outbox::Next) {
    let retry = error.data.as_ref().and_then(|d| field(d, "retryable").as_bool()) == Some(true);
    (error.message, if retry { outbox::Next::Retry } else { outbox::Next::Fail })
}

fn exchange_error(error: anyhow::Error) -> RpcError {
    if error.is::<crate::client::TransportClosed>()
        || error.downcast_ref::<crate::client::DaemonError>().is_some_and(|e| {
            e.0.data.as_ref().and_then(|d| field(d, "retryable").as_bool()) == Some(true)
        })
    {
        return interrupted();
    }
    unavailable()
}

fn address(session: &Session) -> Result<Address, RpcError> {
    session.read_meta(|m| {
        if m.status == SessionStatus::Closed
            || m.name.is_empty()
            || m.name.starts_with('@')
            || m.name.contains('/')
            || m.name.trim() != m.name
            || m.name.chars().any(char::is_control)
            || m.name.chars().count() > crate::prompt_provenance::MAX_FROM_AGENT_CHARS
        {
            return Err(unavailable());
        }
        Ok(Address { id: m.id.clone(), name: m.name.clone(), created: m.created_at })
    })
}

fn live_tag<'a>(m: &'a crate::store::SessionMeta, key: &str) -> Option<&'a str> {
    let tag = m.tags.get(key)?;
    if tag.expires_at.is_some_and(|expires| expires <= crate::store::now_ms()) {
        return None;
    }
    Some(tag.value.as_str())
}

fn inbox(session: &Session) -> bool {
    session.read_meta(|m| {
        m.name == CHIEF
            && m.harness == CHIEF
            && m.session_env.get("CMUX_CHIEF_PARTICIPANT").is_some_and(|v| v == "agent_mux")
            && live_tag(m, "cmux.chief.inbox") == Some("agent_mux")
    })
}

fn chief_sender(session: &Session, home: &std::path::Path) -> bool {
    inbox(session)
        || session.read_meta(|m| {
            let tag = |k: &str| live_tag(m, k);
            m.session_env.contains_key("OPTCHAT_TURN_SEAL")
                && tag("cmux.chief.role") == Some("turn")
                && tag("cmux.chief.participant") == Some("agent_mux")
                && tag("session.reply_to") == Some(CHIEF)
                && m.preset
                    .as_deref()
                    .and_then(chief_builtins::parse)
                    .is_some_and(|preset| preset.default_turn(home))
        })
}

fn local(hub: &Hub, name: &str) -> bool {
    hub.resolve(name).is_ok_and(|s| s.read_meta(|m| m.name == name || m.id == name))
}

fn route(hub: &Hub, conn: &Conn, name: &str) -> Option<(Bus, PathBuf)> {
    if conn.origin != Origin::Local || !matches!(conn.socket_peer, SocketPeer::Pid(_)) {
        return None;
    }
    let (bus, socket) = paired()?;
    match &bus {
        Bus::App if name == CHIEF && !local(hub, name) => {}
        Bus::Chief(home) if replies().get(name).is_some() => {
            // Only Chief's reply follows its pinned correspondent through a local name
            // collision. An unrelated chat still addresses its own bus as usual.
            if local(hub, name)
                && !conn
                    .caller()
                    .and_then(|id| hub.resolve(id).ok())
                    .is_some_and(|s| chief_sender(&s, home))
            {
                return None;
            }
        }
        _ => return None,
    }
    Some((bus, socket))
}

pub(in crate::server) fn local_attempt(conn: &Conn, m: &str, params: &Value) -> bool {
    m == method::SESSION_PROMPT
        && matches!(conn.socket_peer, SocketPeer::Outbox)
        && params.get("chiefRecipient").is_some()
}

pub(in crate::server) fn check_target(
    session: Option<&Session>,
    params: &Value,
) -> Result<(), RpcError> {
    let session = session.ok_or_else(unavailable)?;
    if json!(address(session)?) != *field(params, "chiefRecipient")
        || *field(params, "sessionId") != session.id
    {
        return Err(unavailable());
    }
    Ok(())
}

pub(in crate::server) fn reserved(hub: &Hub, conn: &Conn, m: &str, params: &Value) -> bool {
    local_attempt(conn, m, params)
        || (m == method::MUX_SEND_QUEUE
            && params
                .pointer("/request/sessionId")
                .and_then(Value::as_str)
                .is_some_and(|name| route(hub, conn, name).is_some()))
}

// The caller token or the same live registration and process ancestry as a local send.
// Neither --from nor the client's tags grant a route.
async fn sender(
    hub: &Hub,
    conn: &Conn,
    bus: &Bus,
    request: Option<&Value>,
) -> Result<Address, RpcError> {
    let SocketPeer::Pid(pid) = conn.socket_peer else { return Err(unavailable()) };
    let mut probe = json!({"_meta":{"acpmux":{}}});
    let id = if let Some(caller) = conn.caller() {
        caller
    } else {
        if !matches!(bus, Bus::App) {
            return Err(unavailable());
        }
        if request.is_none() {
            hub.stamp_bridged_sender(&mut probe, Some(pid), false, false).await;
        }
        desktop_bridge::bridged_sender(request.unwrap_or(&probe)).ok_or_else(unavailable)?
    };
    let s = hub.resolve(id).map_err(|_| unavailable())?;
    if s.id != id || Hub::web_turn(&s) || (conn.caller().is_none() && !register::is_registered(&s))
    {
        return Err(unavailable());
    }
    let from = address(&s)?;
    match bus {
        Bus::App if from.name != CHIEF => Ok(from),
        Bus::Chief(home) if chief_sender(&s, home) => Ok(from),
        _ => Err(unavailable()),
    }
}

#[cfg(unix)]
async fn connect(path: &std::path::Path) -> Result<(crate::local_stream::Stream, u32), RpcError> {
    // timeout: a full local listen backlog must not hold a reciprocal PID check indefinitely.
    let stream = tokio::time::timeout(Duration::from_secs(2), crate::local_stream::connect(path))
        .await
        .map_err(|_| interrupted())?
        .map_err(|_| interrupted())?;
    let cred = stream.peer_cred().map_err(|_| unavailable())?;
    // SAFETY: geteuid has no preconditions.
    if cred.uid() != unsafe { libc::geteuid() } {
        return Err(unavailable());
    }
    let pid = cred.pid().and_then(|p| u32::try_from(p).ok()).ok_or_else(unavailable)?;
    if pid == std::process::id() {
        return Err(unavailable());
    }
    Ok((stream, pid))
}

#[cfg(not(unix))]
async fn connect(_: &std::path::Path) -> Result<(crate::local_stream::Stream, u32), RpcError> {
    Err(unavailable())
}

async fn lookup(
    path: &std::path::Path,
    bus: &Bus,
    name: &str,
) -> Result<(Arc<crate::client::Client>, Address, Value), RpcError> {
    let expected = match bus {
        Bus::App if name == CHIEF => None,
        Bus::Chief(_) => Some(replies().get(name).ok_or_else(unavailable)?),
        _ => return Err(unavailable()),
    };
    let (stream, _) = connect(path).await?;
    // timeout: lookup reads a live local inbox only. A stalled daemon must release the CLI
    // without queuing a message or trying another destination.
    tokio::time::timeout(Duration::from_secs(4), async {
        let client = crate::client::Client::from_socket(path, stream)
            .initialize(false)
            .await
            .map_err(exchange_error)?;
        let result =
            client.request(METHOD, json!({"recipient":expected})).await.map_err(exchange_error)?;
        let recipient: Address =
            serde_json::from_value(field(&result, "address").clone()).map_err(|_| unavailable())?;
        if recipient.name != name || expected.is_some_and(|a| a != recipient) {
            return Err(unavailable());
        }
        Ok((client, recipient, field(&result, "status").clone()))
    })
    .await
    .map_err(|_| interrupted())?
}

pub(in crate::server) async fn resolve(
    hub: &Hub,
    conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    let names_hosts = conn.auth != ConnAuth::ReadOnlyDevice && conn.origin != Origin::Peer;
    let exact = params.get("exactSessionId").and_then(Value::as_bool) == Some(true);
    let query = if exact {
        str_param(params, "sessionId")
            .or_else(|| str_param(params, "query"))
            .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?
    } else {
        str_param(params, "query").ok_or_else(|| RpcError::invalid_params("query is required"))?
    };
    let bead = params.get("bead").and_then(Value::as_bool) == Some(true);
    if conn.origin == Origin::Peer {
        return hub.locate_owner(Hub::validate_owner_selector(query)?, bead, exact, names_hosts);
    }
    if exact {
        return hub.locate_exact(query, names_hosts);
    }
    if !bead && let Some((bus, path)) = route(hub, conn, query) {
        sender(hub, conn, &bus, None).await?;
        let (_, to, status) = lookup(&path, &bus, query).await.map_err(|_| unavailable())?;
        let card = json!({"sessionId":to.id,"name":to.name,"createdAt":to.created,
            "host":"local","qualifiedSessionId":query,"status":status});
        return Ok(json!({"session":card,"matches":[card],"link":null}));
    }
    hub.locate(query, bead, names_hosts)
}

pub(super) async fn prepare(
    hub: &Hub,
    conn: &Conn,
    request: &mut Value,
    target: &str,
    hop: bool,
) -> Result<bool, RpcError> {
    if let Some(obj) = request.as_object_mut() {
        obj.remove(ROUTE);
        obj.remove("chiefRecipient");
    }
    let Some((bus, path)) = route(hub, conn, target) else { return Ok(false) };
    if hop {
        return Err(unavailable());
    }
    let from = sender(hub, conn, &bus, Some(request)).await?;
    let (_, to, _) = lookup(&path, &bus, target).await.map_err(|_| unavailable())?;
    *request = text_prompt(request)?;
    request.set("sessionId", json!(target));
    request.set(ROUTE, json!({"from":from,"to":to}));
    Ok(true)
}

// Reconstruct text blocks. Never carry caller tokens, user provenance, notices,
// file references, target selectors or arbitrary metadata across the boundary.
fn text_prompt(request: &Value) -> Result<Value, RpcError> {
    let bad = || RpcError::invalid_params("Chief messages require text");
    let blocks = field(request, "prompt").as_array().filter(|v| !v.is_empty()).ok_or_else(bad)?;
    let mut text = Vec::new();
    for block in blocks {
        if *field(block, "type") != "text" {
            return Err(bad());
        }
        text.push(json!({"type":"text","text":field(block, "text").as_str().ok_or_else(bad)?}));
    }
    let mut meta = serde_json::Map::new();
    for key in [
        "class",
        "topic",
        "promptId",
        "messageId",
        "resend",
        "steer",
        crate::prompt_class::WITHIN_META,
    ] {
        if let Some(value) = request.pointer("/_meta/acpmux").and_then(|m| m.get(key))
            && (value.is_string() || value.is_number() || value.is_boolean())
        {
            meta.insert(key.to_owned(), value.clone());
        }
    }
    Ok(json!({"prompt":text,"_meta":{"acpmux":meta}}))
}

pub(super) async fn deliver(hub: &Hub, request: &Value) -> Result<Value, RpcError> {
    let (bus, path) = paired().ok_or_else(unavailable)?;
    let from: Address = serde_json::from_value(field(field(request, ROUTE), "from").clone())
        .map_err(|_| unavailable())?;
    let s = hub.resolve(&from.id).map_err(|_| unavailable())?;
    if address(&s)? != from || Hub::web_turn(&s) {
        return Err(unavailable());
    }
    if let Bus::Chief(home) = &bus
        && !chief_sender(&s, home)
    {
        return Err(unavailable());
    }
    let target = field(request, "sessionId").as_str().ok_or_else(unavailable)?;
    let (client, to, _) = lookup(&path, &bus, target).await?;
    if json!(to) != *field(field(request, ROUTE), "to") {
        return Err(unavailable());
    }
    let params = json!({"recipient":to,"sender":from,"message":text_prompt(request)?});
    let receipt = tokio::time::timeout(Duration::from_secs(120), client.request(METHOD, params))
        .await
        .map_err(|_| interrupted())?
        .map_err(exchange_error)?;
    if matches!(bus, Bus::App) {
        replies().remember(from);
    }
    Ok(receipt)
}

// A delivery itself serves an outbox connection. Erase this future at the
// dispatch boundary so proving the connection is Send does not require itself.
pub(in crate::server) fn receive<'a>(
    hub: &'a Arc<Hub>,
    conn: &'a Conn,
    params: &'a Value,
) -> futures::future::BoxFuture<'a, Result<Value, RpcError>> {
    Box::pin(receive_local(hub, conn, params))
}

async fn receive_local(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let SocketPeer::Pid(pid) = conn.socket_peer else { return Err(unavailable()) };
    if conn.origin != Origin::Local || conn.caller().is_some() {
        return Err(unavailable());
    }
    let (bus, path) = paired().ok_or_else(unavailable)?;
    // A normal CLI, an agent and another build all have the same uid. Only
    // our configured counterpart can also own the listening socket.
    if connect(&path).await?.1 != pid {
        return Err(unavailable());
    }
    let session = match &bus {
        Bus::Chief(_) => {
            let s = hub.resolve(CHIEF).map_err(|_| unavailable())?;
            if !inbox(&s) {
                return Err(unavailable());
            }
            s
        }
        Bus::App => {
            let expected: Address = serde_json::from_value(field(params, "recipient").clone())
                .map_err(|_| unavailable())?;
            if replies().get(&expected.name).as_ref() != Some(&expected) {
                return Err(unavailable());
            }
            let s = hub.resolve(&expected.id).map_err(|_| unavailable())?;
            if address(&s)? != expected || Hub::web_turn(&s) {
                return Err(unavailable());
            }
            s
        }
    };
    let to = address(&session)?;
    let Some(message) = params.get("message") else {
        return Ok(json!({"address":to,"status":session.status().as_str()}));
    };
    if *field(params, "recipient") != json!(to) {
        return Err(unavailable());
    }
    let from: Address =
        serde_json::from_value(field(params, "sender").clone()).map_err(|_| unavailable())?;
    let mut prompt = text_prompt(message)?;
    prompt.set("sessionId", json!(to.id));
    prompt.set("chiefRecipient", json!(to));
    let meta = prompt.pointer_mut("/_meta/acpmux").ok_or_else(unavailable)?;
    meta.set("sessionCreatedAt", json!(to.created));
    meta.set(
        "fromAgent",
        match bus {
            Bus::App => json!(CHIEF),
            Bus::Chief(_) => json!(from.name),
        },
    );
    let accepted =
        outbox::attempt_once(hub, Some(outbox::Caller::NotTerminal), prompt, Origin::Local)
            .await
            .map_err(|(_, next)| match next {
            outbox::Next::Retry => interrupted(),
            _ => unavailable(),
        })?;
    if matches!(bus, Bus::Chief(_)) {
        replies().remember(from);
    }
    let mut receipt = serde_json::Map::new();
    for key in ["inbox", "held", "steer", "queued", "duplicate", "dueAt", "class", "promptId"] {
        if let Some(v) = accepted.get(key) {
            receipt.insert(key.to_owned(), v.clone());
        }
    }
    Ok(Value::Object(receipt))
}

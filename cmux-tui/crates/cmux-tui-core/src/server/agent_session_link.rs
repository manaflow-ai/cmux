//! One newline-delimited JSON-RPC connection from the daemon to this
//! machine's acpmux unix socket, for one attached agent tab
//! (`agent_session_attach.rs`). The daemon is a local (unix socket) acpmux
//! client; it sends only the typed calls the attach verbs make and never a
//! frame from its own client.
//!
//! Bounds: a line from acpmux is at most [`MAX_LINE_BYTES`] (a longer one
//! ends the link), and every call has a deadline. Any number of calls may
//! wait for a reply: each is one map entry and one one-slot channel, with its
//! caller's thread blocked on it. Notifications go to one handler on the reader
//! thread, which may block (backpressure): acpmux then fills its own bounded
//! per-connection queue and reports `_acpmux/lagged`.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, SyncSender, sync_channel};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::server::MuxClientRegistryExt as _;
use serde_json::{Value, json};

#[path = "agent_message_acpmux.rs"]
mod agent_message_acpmux;
pub(crate) use agent_message_acpmux::MuxAcpPromptExt;
#[path = "chat_marks.rs"]
pub(crate) mod chat_marks;

#[path = "agent_session_list_gate.rs"]
pub(crate) mod list_gate;
#[cfg(test)]
#[path = "agent_session_list_gate_tests.rs"]
mod list_gate_tests;
#[cfg(all(test, unix))]
#[path = "agent_session_list_scan_tests.rs"]
mod list_scan_tests;
#[path = "agent_session_list_source.rs"]
pub(crate) mod list_source;
#[cfg(test)]
#[path = "agent_session_list_source_tests.rs"]
mod list_source_tests;
#[cfg(all(test, unix))]
#[path = "agent_session_phone_lane_tests.rs"]
mod phone_lane_tests;
#[cfg(test)]
#[path = "agent_session_link_tests.rs"]
mod tests;

/// Declared by the Mac's mobile host on a paired phone's daemon lane, with the phone's link id
/// (`set-client-info {remote, device_id, capabilities}`, before any line of the phone's): links
/// this daemon opens to acpmux for that connection's agent verbs name the phone
/// ([`AcpmuxSocket::for_client`]). Sticky, as every capability is.
pub const PHONE_LANE_CAPABILITY: &str = "phone-lane-v1";

/// acpmux's first line naming the phone a link serves (acpmux `server/phone_lane.rs`).
const PHONE_LANE_METHOD: &str = "_acpmux/phone_lane";

/// This machine's acpmux socket, and the paired phone a link to it serves, if any (T45: an
/// approved phone has the Mac app's rights, and its Full-access switch on the Mac decides how its
/// agent chats run). A link for a phone's daemon lane names the phone on its first line, so acpmux
/// serves it by that phone's own pairing record: Full access on as its unix socket (the Mac app's
/// rights), off under the Web's rules, removed refused. Every other link is the daemon's own.
/// Not a path: a link for a client's request is opened from one made for that client
/// ([`AcpmuxSocket::for_client`]), so no such request reaches acpmux as the daemon's own.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct AcpmuxSocket {
    path: PathBuf,
    /// The phone's link id, from the mobile host's stamp on the connection (never a request).
    phone: Option<String>,
}

impl AcpmuxSocket {
    /// The daemon's own link (no client's request), or a trusted local client's.
    pub(crate) fn local(path: PathBuf) -> Self {
        Self { path, phone: None }
    }

    /// The link for `client`'s requests: a paired phone's daemon lane
    /// ([`PHONE_LANE_CAPABILITY`]) names its phone, any other client none.
    pub(crate) fn for_client(mux: &crate::mux::Mux, client: u64, path: PathBuf) -> Self {
        Self { path, phone: mux.control_clients().phone_lane_device(client) }
    }

    /// [`AcpmuxSocket::for_client`] on this machine's acpmux socket; `None` when it has none.
    pub(crate) fn of_client(mux: &crate::mux::Mux, client: u64) -> Option<Self> {
        let path = mux.control_clients().agent_sessions.socket()?;
        Some(Self::for_client(mux, client, path))
    }

    /// The daemon's own link to this machine's acpmux socket (no client's agent verb: a credential
    /// update only the owner's own app reaches); `None` when it has none.
    pub(crate) fn own(mux: &crate::mux::Mux) -> Option<Self> {
        mux.control_clients().agent_sessions.socket().map(Self::local)
    }

    /// The link for what a phone's daemon lane sent earlier (`phone`, as the daemon recorded it
    /// then: an agent message, a review), or the daemon's own.
    pub(crate) fn for_phone(path: PathBuf, phone: Option<String>) -> Self {
        Self { path, phone }
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    /// The phone a link to this socket serves, if any.
    pub(crate) fn phone(&self) -> Option<&str> {
        self.phone.as_deref()
    }

    /// Whether acpmux serves a link to this socket as the Mac app, and why not when it does not
    /// ([`NotMac`]): the daemon's own, or a phone's while its Full access is on. A phone held to
    /// the Web's rules, a removed one, one this acpmux cannot serve, and a socket that does not
    /// answer are not.
    pub(crate) fn serves_as_the_mac(&self) -> Result<(), NotMac> {
        let Some(phone) = self.phone() else { return Ok(()) };
        let asked = UnixStream::connect(&self.path).and_then(|mut stream| {
            stream.set_write_timeout(Some(CONNECT_TIMEOUT))?;
            name_phone(&mut stream, phone)
        });
        match asked {
            Ok(true) => Ok(()),
            Ok(false) => Err(NotMac::Refused),
            Err(error) => Err(match refused_lane(&error) {
                Some(LaneRefused::Removed | LaneRefused::Other) => NotMac::Refused,
                Some(LaneRefused::Outdated) => NotMac::Outdated,
                Some(LaneRefused::Pending) => NotMac::Pending,
                None => NotMac::Unavailable,
            }),
        }
    }
}

/// Why acpmux does not serve a client's links as the Mac app ([`mac_rules`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum NotMac {
    /// acpmux holds the phone's lane to the Web's rules, or the phone was removed: refused as any
    /// client acpmux does not serve as the Mac is (`*.not_trusted`).
    Refused,
    /// acpmux is older than the lane (`acpmux.outdated`): the app's update is still handing over
    /// to a new one; unavailable until it has, retryable.
    Outdated,
    /// The phone has no pairing record here yet (`device.pending`): unavailable, retryable.
    Pending,
    /// acpmux did not answer (down, or slower than [`CONNECT_TIMEOUT`]).
    Unavailable,
}

impl NotMac {
    /// Whether the answer is a refusal of the client (`not_trusted`), not an unavailable acpmux.
    pub(crate) fn refused(self) -> bool {
        self == Self::Refused
    }

    /// What the reply says.
    pub(crate) fn message(self) -> &'static str {
        match self {
            Self::Refused => "this needs the Mac app's rights on this Mac",
            Self::Outdated => PHONE_LANE_OUTDATED,
            Self::Pending => PHONE_LANE_PENDING,
            Self::Unavailable => "this Mac's agent service did not answer",
        }
    }

    /// The reply's `data` (its `reason`, and `retryable` for one that clears by itself).
    pub(crate) fn data(self) -> Option<Value> {
        match self {
            Self::Outdated => Some(reason_data("acpmux.outdated")),
            Self::Pending => Some(reason_data("device.pending")),
            Self::Refused | Self::Unavailable => None,
        }
    }
}

/// A refusal's `data`: its `reason`, with `retryable: true` for one that clears by itself in
/// seconds, which the phone asks again quietly: `device.pending` (the phone's pairing record is
/// on its way) and `acpmux.outdated` (the app's update is handing over to a new acpmux).
pub(crate) fn reason_data(reason: &str) -> Value {
    if matches!(reason, "device.pending" | "acpmux.outdated") {
        return json!({"reason": reason, "retryable": true});
    }
    json!({"reason": reason})
}

/// Whether `client`'s acpmux links are served as the Mac app: any connection but a phone's lane,
/// and a phone's while acpmux serves it with Full access ([`AcpmuxSocket::serves_as_the_mac`]).
/// What the daemon does for a client on its own link, not the client's (a Drive grant, an agent
/// transfer or update, a chat's added folder), reads it: a phone's lane held to the Web's rules,
/// or a removed phone's, is refused there as any client acpmux does not serve as the Mac is; an
/// acpmux that is older, not answering, or without the phone's record yet says so instead.
pub(crate) fn mac_rules(mux: &crate::mux::Mux, client: u64) -> Result<(), NotMac> {
    if mux.control_clients().phone_lane_device(client).is_none() {
        return Ok(());
    }
    AcpmuxSocket::of_client(mux, client).ok_or(NotMac::Unavailable)?.serves_as_the_mac()
}

/// Whether this Mac's pairing store holds `client`'s phone with its Full access on: a live
/// `phone` record under the phone's pairing name (acpmux `pairing::phone_record_name`) whose
/// `full_access` is true, read on the daemon's own link (`_acpmux/pair_list`). What an acpmux too
/// old to serve the phone's lane (`acpmux.outdated`) would serve it by. Anything else is no: no
/// record, a removed or off one, a list without the setting (an acpmux older still), no answer.
pub(crate) fn phone_on_in_the_store(mux: &crate::mux::Mux, client: u64) -> bool {
    let Some(device) = mux.control_clients().phone_lane_device(client) else { return false };
    let Some(own) = AcpmuxSocket::own(mux) else { return false };
    device_on_in_the_store(own.path(), &device)
}

/// [`phone_on_in_the_store`] for the phone `device` (its link id, as the daemon recorded it), read
/// on the daemon's own link to the acpmux socket at `path`.
pub(crate) fn device_on_in_the_store(path: &Path, device: &str) -> bool {
    let Ok(link) = AcpmuxLink::connect(path, |_| {}) else { return false };
    let Ok(list) = link.call("_acpmux/pair_list", json!({}), CONNECT_TIMEOUT) else { return false };
    let device = device.to_lowercase();
    let id = device.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(74);
    let name = format!("phone-{}", id.collect::<String>());
    let devices = list.get("devices").and_then(Value::as_array).into_iter().flatten();
    devices.filter(|d| d["name"] == name.as_str() && d["role"] == "phone").any(|d| {
        d["revoked_at"].is_null() && d.get("full_access").and_then(Value::as_bool) == Some(true)
    })
}

/// Largest acpmux line the daemon reads: an attach or events page of
/// records with big tool outputs stays under it (the daemon then trims the
/// page to `MAX_PAGE_BYTES` for its client); a longer line ends the link.
pub(super) const MAX_LINE_BYTES: usize = 32 << 20;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const THREAD_STACK_BYTES: usize = 256 * 1024;

/// The cheap request a long call asks beside itself to learn whether acpmux still answers
/// ([`AcpmuxLink::call_while_alive_until`]): acpmux serves each request of a connection on its own task,
/// so its status answers while a `session/new` is still starting a harness.
pub(crate) const LIVENESS_PROBE: &str = "_acpmux/status";

/// How a call on work of unknown length waits ([`AcpmuxLink::call_while_alive_until`]): it waits for its
/// answer while acpmux keeps answering, and fails only when acpmux went silent or the whole wait
/// passed a generous ceiling. A busy machine makes the call slower, never makes it fail.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Patience {
    /// How long the answer is waited for before acpmux is asked whether it still answers.
    pub(crate) quiet: Duration,
    /// How long that question ([`LIVENESS_PROBE`]) may take: no answer within it is a silent
    /// acpmux, and the call fails.
    pub(crate) probe: Duration,
    /// The longest the call waits in all, however alive acpmux stays.
    pub(crate) ceiling: Duration,
}

/// Why a call failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum LinkError {
    /// The socket is gone or never connected.
    Closed,
    Timeout,
    /// acpmux answered with an error: its message (for the daemon log
    /// only) and its `data` (`Null` without one).
    Rpc(String, Value),
    /// acpmux does not know the method (JSON-RPC -32601, an acpmux from
    /// before it): its message.
    MethodNotFound(String),
    /// A session list read whole (`call_whole_list`) could not be: a bad or
    /// repeated cursor, a page with no `sessions`, or a page after the first
    /// that failed. Why.
    BadList(String),
}

/// acpmux's session list order (`hub::session_pages::sort_session_summaries`): newest
/// `updatedAt` first, ties by `sessionId`, then this machine's row before a peer's copy.
fn sort_newest_first(rows: &mut [Value]) {
    fn updated(row: &Value) -> u64 {
        row.get("updatedAt").and_then(Value::as_u64).unwrap_or(0)
    }
    fn id(row: &Value) -> &str {
        row.get("sessionId").and_then(Value::as_str).unwrap_or("")
    }
    fn peer(row: &Value) -> Option<&str> {
        row.get("peer").and_then(Value::as_str)
    }
    rows.sort_by(|a, b| {
        updated(b)
            .cmp(&updated(a))
            .then_with(|| id(a).cmp(id(b)))
            .then_with(|| peer(a).cmp(&peer(b)))
    });
}

/// JSON-RPC's method-not-found code (acpmux `RpcError::method_not_found`).
const METHOD_NOT_FOUND: i64 = -32601;

/// Whether acpmux refused a phone's lane ([`AcpmuxLink::open`]): the phone was removed, has no
/// record here yet, or this acpmux cannot serve the lane. Never answered by starting acpmux or by
/// the daemon's own link. Read from the error's own type ([`LaneRefused`]), never its kind alone:
/// a socket that refuses the daemon's own connection is not a lane refusal.
pub(crate) fn lane_refused(error: &std::io::Error) -> bool {
    refused_lane(error).is_some()
}

/// acpmux's refusal of a phone's lane inside `error`, if that is what it is.
pub(crate) fn refused_lane(error: &std::io::Error) -> Option<LaneRefused> {
    error.get_ref()?.downcast_ref::<LaneRefused>().copied()
}

/// The refusal a reply carries when acpmux refused a phone's lane ([`lane_refused`]): a removed
/// phone's (`device.revoked`), one with no record yet (`device.pending`, retryable), an acpmux
/// older than this daemon's (`acpmux.outdated`), else not trusted. `None`: not a lane refusal.
pub(crate) fn lane_refusal(error: &std::io::Error) -> Option<super::Refusal> {
    Some(match refused_lane(error)? {
        LaneRefused::Removed => super::Refusal::PhoneRemoved,
        LaneRefused::Pending => super::Refusal::PhoneLanePending,
        LaneRefused::Outdated => super::Refusal::PhoneLaneOutdated,
        LaneRefused::Other => super::Refusal::NotTrusted,
    })
}

/// What a phone is told while this Mac's acpmux is older than its daemon and serves no phone lane:
/// the app's update is still handing over to a new acpmux (normally seconds), so the Mac needs no
/// update. hostd says the same of a daemon older than it (cmux-mobile-host `lane_mark.rs`
/// `daemon.updating`).
pub(crate) const PHONE_LANE_OUTDATED: &str = "cmux on this Mac is finishing an update";

/// What a phone is told in the seconds before this Mac's app gives it its pairing record.
pub(crate) const PHONE_LANE_PENDING: &str = "this Mac is still setting up this phone's access";

/// acpmux's refusal of a phone's lane, carried as the `io::Error`'s own error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LaneRefused {
    /// The phone was removed from this Mac (`device.revoked`).
    Removed,
    /// The phone has no pairing record here yet (`device.pending`).
    Pending,
    /// acpmux is older than the lane: its first line is an unknown method.
    Outdated,
    /// Any other error acpmux answered the lane's first line with.
    Other,
}

impl std::fmt::Display for LaneRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Removed => crate::mux::agent_message_pump::PHONE_REMOVED,
            Self::Pending => PHONE_LANE_PENDING,
            Self::Outdated => PHONE_LANE_OUTDATED,
            Self::Other => "acpmux refused this phone's lane",
        })
    }
}

impl std::error::Error for LaneRefused {}

/// The phone lane's first line on `stream` and acpmux's answer, read before the link's reader
/// starts (one short line, read byte by byte so nothing after it is taken): whether acpmux serves
/// the lane as the Mac app (`origin: local`, the phone's Full access on).
fn name_phone(stream: &mut UnixStream, phone: &str) -> std::io::Result<bool> {
    use std::io::{Error, ErrorKind, Read as _};
    let frame = json!({"jsonrpc": "2.0", "id": 0, "method": PHONE_LANE_METHOD,
        "params": {"device": phone}});
    stream.write_all(format!("{frame}\n").as_bytes())?;
    stream.set_read_timeout(Some(CONNECT_TIMEOUT))?;
    let mut line = Vec::new();
    let mut byte = [0u8; 1];
    while line.len() < 4096 {
        match stream.read(&mut byte)? {
            0 => break,
            _ if byte[0] == b'\n' => break,
            _ => line.push(byte[0]),
        }
    }
    stream.set_read_timeout(None)?;
    let answer: Value = serde_json::from_slice(&line).unwrap_or(Value::Null);
    if answer.get("result").is_some_and(Value::is_object) {
        return Ok(answer.pointer("/result/origin").and_then(Value::as_str) == Some("local"));
    }
    // No whole answer (acpmux ended the lane before it, or a line longer than any answer): acpmux
    // said nothing of the phone, as when it does not answer, so this is never a refusal of it.
    let Some(error) = answer.get("error").filter(|error| error.is_object()) else {
        return Err(Error::new(
            ErrorKind::UnexpectedEof,
            "acpmux ended the phone's lane unanswered",
        ));
    };
    let refused = match error.pointer("/data/reason").and_then(Value::as_str) {
        Some("device.revoked") => LaneRefused::Removed,
        Some("device.pending") => LaneRefused::Pending,
        _ if error["code"] == METHOD_NOT_FOUND => LaneRefused::Outdated,
        _ => LaneRefused::Other,
    };
    let kind = if refused == LaneRefused::Outdated {
        ErrorKind::Unsupported
    } else {
        ErrorKind::PermissionDenied
    };
    Err(Error::new(kind, refused))
}

/// What the reader thread hands the link's owner.
pub(crate) enum Inbound {
    /// A JSON-RPC notification: method and params.
    Notification(String, Value),
    /// The socket ended (EOF, an IO error, or an over-long line).
    Closed(&'static str),
}

type Pending = Mutex<HashMap<u64, SyncSender<Result<Value, LinkError>>>>;

pub(crate) struct AcpmuxLink {
    stream: Mutex<UnixStream>,
    pending: Arc<Pending>,
    next_id: AtomicU64,
    closed: Arc<AtomicBool>,
    /// A reply waited for past its call's timeout ([`AcpmuxLink::call_while_alive_or_late`]): `close`
    /// leaves the socket open for it, and the wait closes it when it ends.
    late: AtomicBool,
    /// The capability ids this acpmux serves, read once (`list_gate`'s `capabilities`).
    capabilities: OnceLock<Vec<String>>,
}

impl AcpmuxLink {
    /// Connects and starts the reader thread, which calls `on_inbound` for
    /// every notification and once for the close.
    pub(crate) fn connect(
        socket: &Path,
        on_inbound: impl FnMut(Inbound) + Send + 'static,
    ) -> std::io::Result<Arc<Self>> {
        let stream = UnixStream::connect(socket)?;
        stream.set_write_timeout(Some(CONNECT_TIMEOUT))?;
        Self::serve(stream, on_inbound)
    }

    /// [`AcpmuxLink::connect`] for whom `socket` says: a phone's lane names the phone first and
    /// is the phone's from then on. A removed phone's lane is refused
    /// ([`std::io::ErrorKind::PermissionDenied`]), as is one acpmux cannot serve so (an acpmux
    /// from before the lane: [`std::io::ErrorKind::Unsupported`]): never the daemon's own instead.
    pub(crate) fn open(
        socket: &AcpmuxSocket,
        on_inbound: impl FnMut(Inbound) + Send + 'static,
    ) -> std::io::Result<Arc<Self>> {
        let Some(phone) = socket.phone() else { return Self::connect(&socket.path, on_inbound) };
        let mut stream = UnixStream::connect(&socket.path)?;
        stream.set_write_timeout(Some(CONNECT_TIMEOUT))?;
        name_phone(&mut stream, phone)?;
        Self::serve(stream, on_inbound)
    }

    fn serve(
        stream: UnixStream,
        on_inbound: impl FnMut(Inbound) + Send + 'static,
    ) -> std::io::Result<Arc<Self>> {
        let reader = stream.try_clone()?;
        let link = Arc::new(Self {
            stream: Mutex::new(stream),
            pending: Arc::default(),
            next_id: AtomicU64::new(1),
            closed: Arc::new(AtomicBool::new(false)),
            late: AtomicBool::new(false),
            capabilities: OnceLock::new(),
        });
        let pending = link.pending.clone();
        let closed = link.closed.clone();
        std::thread::Builder::new()
            .name("mux-acpmux-link".into())
            .stack_size(THREAD_STACK_BYTES)
            .spawn(move || read_loop(reader, pending, closed, on_inbound))?;
        Ok(link)
    }

    /// Sends a request and waits up to `timeout` for its result.
    pub(crate) fn call(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, LinkError> {
        let (id, receiver) = self.send(method, params)?;
        let result = receiver.recv_timeout(timeout).unwrap_or(Err(LinkError::Timeout));
        self.forget(id);
        result
    }

    /// [`AcpmuxLink::call_while_alive_until`] for a request acpmux goes on with after the caller
    /// stops waiting (`session/new` spawns its agent whether or not anyone still reads the
    /// answer): a reply that comes after the call failed with [`LinkError::Timeout`], within
    /// `grace` more, goes to `late`, on a thread of its own, so what it made can be undone. The
    /// link stays open for that wait, a `close` meanwhile included, and closes when it ends.
    pub(crate) fn call_while_alive_or_late(
        self: &Arc<Self>,
        method: &str,
        params: Value,
        patience: Patience,
        until: Instant,
        grace: Duration,
        late: impl FnOnce(&AcpmuxLink, Value) + Send + 'static,
    ) -> Result<Value, LinkError> {
        let until = until.min(Instant::now() + patience.ceiling);
        let (id, receiver) = self.send(method, params)?;
        let result = self.wait_while_alive(&receiver, until, patience);
        if result != Err(LinkError::Timeout) {
            self.forget(id);
            return result;
        }
        self.late.store(true, Ordering::Release);
        let link = self.clone();
        let waited = std::thread::Builder::new()
            .name("mux-acpmux-late".into())
            .stack_size(THREAD_STACK_BYTES)
            .spawn(move || {
                if let Ok(Ok(reply)) = receiver.recv_timeout(grace) {
                    late(&link, reply);
                }
                link.forget(id);
                link.late.store(false, Ordering::Release);
                link.close();
            });
        if waited.is_err() {
            self.late.store(false, Ordering::Release);
            self.forget(id);
        }
        result
    }

    /// Sends a request whose work has no length known up front (a harness starting in a big
    /// folder, on a machine under load) and waits for its result as long as acpmux still answers:
    /// each time `patience.quiet` goes by with no result, acpmux is asked [`LIVENESS_PROBE`]
    /// beside it. Any answer to that (a refusal too) is a live acpmux and the wait goes on; no
    /// answer within `patience.probe`, a closed link, or `patience.ceiling` in all, and the call
    /// fails as [`LinkError::Timeout`] (or [`LinkError::Closed`]). A fixed wall clock failed the
    /// starts of big folders on a busy machine whose acpmux was still working (cmux#40385's
    /// matrix: `agent_session.timeout` on a 20,000-file folder).
    ///
    /// The ceiling is the earlier of `until` and the patience's own, so a run of calls can share
    /// one (a chat start's).
    pub(crate) fn call_while_alive_until(
        &self,
        method: &str,
        params: Value,
        patience: Patience,
        until: Instant,
    ) -> Result<Value, LinkError> {
        let until = until.min(Instant::now() + patience.ceiling);
        let (id, receiver) = self.send(method, params)?;
        let result = self.wait_while_alive(&receiver, until, patience);
        self.forget(id);
        result
    }

    fn wait_while_alive(
        &self,
        receiver: &Receiver<Result<Value, LinkError>>,
        until: Instant,
        patience: Patience,
    ) -> Result<Value, LinkError> {
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(LinkError::Timeout);
            }
            match receiver.recv_timeout(patience.quiet.min(left)) {
                Ok(result) => return result,
                Err(RecvTimeoutError::Disconnected) => return Err(LinkError::Closed),
                Err(RecvTimeoutError::Timeout) => {}
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(LinkError::Timeout);
            }
            match self.call(LIVENESS_PROBE, json!({}), patience.probe.min(left)) {
                // Answered or refused.
                Ok(_)
                | Err(LinkError::Rpc(..) | LinkError::MethodNotFound(_))
                | Err(LinkError::BadList(_)) => {}
                Err(LinkError::Closed) => {
                    // The answer may have come just before the close.
                    return receiver.try_recv().unwrap_or(Err(LinkError::Closed));
                }
                Err(LinkError::Timeout) => {
                    return receiver.try_recv().unwrap_or(Err(LinkError::Timeout));
                }
            }
        }
    }

    /// Writes a request and holds its reply slot: its id and the slot's receiver.
    fn send(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(u64, Receiver<Result<Value, LinkError>>), LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::Closed);
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = sync_channel(1);
        {
            let mut pending = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            pending.insert(id, sender);
        }
        let frame = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        if self.write(&frame).is_err() {
            self.forget(id);
            return Err(LinkError::Closed);
        }
        Ok((id, receiver))
    }

    /// A `_acpmux/sessions` or `_acpmux/watch` with no `limit`, its whole list: past
    /// acpmux's largest reply the list comes with a `nextCursor`, and the rest is read
    /// by `_acpmux/sessions` with the same params (no `enabled`) from that cursor
    /// (acpmux `Client::whole_list`). With a `limit` it is one plain call: the caller
    /// pages itself. A list that fits one reply has no cursor, so an older acpmux
    /// answers as before. `timeout` bounds each reply. The pages come in acpmux's
    /// byte-page order, so the joined rows are sorted newest first again; a cursor given
    /// twice or not a string, a page with no `sessions`, or a page after the first that
    /// fails, is [`LinkError::BadList`] instead of a loop or a list passing for whole.
    pub(crate) fn call_whole_list(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, LinkError> {
        if params.get("limit").is_some_and(|limit| !limit.is_null()) {
            return self.call(method, params, timeout);
        }
        let mut reply = self.call(method, params.clone(), timeout)?;
        let mut rest = params;
        if let Some(p) = rest.as_object_mut() {
            p.remove("enabled");
        }
        let bad = |why: String| LinkError::BadList(format!("{method}: {why}"));
        // Every acpmux answers `_acpmux/sessions` with its list; a watch from before
        // watches had one answers without.
        if method == "_acpmux/sessions" && !reply.get("sessions").is_some_and(Value::is_array) {
            return Err(bad("the reply lists no sessions".to_owned()));
        }
        let mut seen = std::collections::HashSet::new();
        while let Some(cursor) = reply.as_object_mut().and_then(|r| r.remove("nextCursor")) {
            let cursor = match cursor {
                Value::String(cursor) => cursor,
                Value::Null => break,
                other => return Err(bad(format!("acpmux gave the page cursor {other}"))),
            };
            if !seen.insert(cursor.clone()) {
                return Err(bad(format!("acpmux gave the page cursor {cursor:?} twice")));
            }
            let Some(p) = rest.as_object_mut() else {
                return Err(bad(format!(
                    "the params are not an object, so no page after {cursor:?}"
                )));
            };
            p.insert("cursor".into(), Value::String(cursor.clone()));
            // Past the first page the list is no whole one: a caller that took the
            // first page's error as it is would go on with the first page alone.
            let mut page = self
                .call("_acpmux/sessions", rest.clone(), timeout)
                .map_err(|e| bad(format!("the page after cursor {cursor:?} failed: {e:?}")))?;
            let (Some(Value::Array(rows)), Some(all)) = (
                page.get_mut("sessions").map(Value::take),
                reply.get_mut("sessions").and_then(Value::as_array_mut),
            ) else {
                return Err(bad(format!("the page after cursor {cursor:?} lists no sessions")));
            };
            all.extend(rows);
            if let Some((next, r)) =
                page.get_mut("nextCursor").map(Value::take).zip(reply.as_object_mut())
            {
                r.insert("nextCursor".into(), next);
            }
        }
        if !seen.is_empty()
            && let Some(rows) = reply.get_mut("sessions").and_then(Value::as_array_mut)
        {
            sort_newest_first(rows);
        }
        Ok(reply)
    }

    /// Sends a request whose reply is not waited for (it is read and
    /// dropped), so it holds no in-flight slot.
    pub(super) fn send_ignoring_reply(&self, method: &str, params: Value) -> Result<(), LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::Closed);
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.write(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .map_err(|_| LinkError::Closed)
    }

    /// Sends a request whose reply goes to `reply` (a closed link sends it `Closed`), and answers
    /// its id; the caller [`AcpmuxLink::forget`]s it once it stops listening, and a reply after
    /// that is dropped. Its caller bounds how many it holds
    /// (a prompt's, while it waits for `prompt_accepted`, `agent_session_attach::submit_prompt`).
    pub(super) fn send_replying_to(
        &self,
        method: &str,
        params: Value,
        reply: SyncSender<Result<Value, LinkError>>,
    ) -> Result<u64, LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::Closed);
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).insert(id, reply);
        if self
            .write(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .is_err()
        {
            self.forget(id);
            return Err(LinkError::Closed);
        }
        Ok(id)
    }

    /// Sends a request now and hands back its answer to wait for later ([`InFlight::wait`]), so a
    /// caller overlaps it with another call on this link instead of paying the two round trips in
    /// turn (a Cloud start's Auto move and its family read, `agent_session_start`).
    pub(super) fn begin(&self, method: &str, params: Value) -> Result<InFlight<'_>, LinkError> {
        let (id, receiver) = self.send(method, params)?;
        Ok(InFlight { link: self, id, receiver })
    }

    /// Sends a notification (no reply).
    pub(super) fn notify(&self, method: &str, params: Value) -> Result<(), LinkError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(LinkError::Closed);
        }
        self.write(&json!({"jsonrpc": "2.0", "method": method, "params": params}))
            .map_err(|_| LinkError::Closed)
    }

    /// Ends the socket; the reader thread reports the close. While a late reply is waited for
    /// ([`AcpmuxLink::call_while_alive_or_late`]) that wait ends it instead.
    pub(crate) fn close(&self) {
        if self.late.load(Ordering::Acquire) {
            return;
        }
        self.closed.store(true, Ordering::Release);
        let stream = self.stream.lock().unwrap_or_else(|e| e.into_inner());
        let _ = stream.shutdown(std::net::Shutdown::Both);
    }

    fn write(&self, frame: &Value) -> std::io::Result<()> {
        let mut line = serde_json::to_vec(frame)?;
        line.push(b'\n');
        let mut stream = self.stream.lock().unwrap_or_else(|e| e.into_inner());
        stream.write_all(&line)?;
        stream.flush()
    }

    pub(super) fn forget(&self, id: u64) {
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
    }
}

impl Drop for AcpmuxLink {
    fn drop(&mut self) {
        self.close();
    }
}

fn read_loop(
    stream: UnixStream,
    pending: Arc<Pending>,
    closed: Arc<AtomicBool>,
    mut on_inbound: impl FnMut(Inbound),
) {
    let mut reader = BufReader::new(stream);
    let mut line = Vec::new();
    let reason = loop {
        line.clear();
        match read_bounded_line(&mut reader, &mut line) {
            Ok(LineRead::Line) => {}
            Ok(LineRead::Eof) => break "acpmux_closed",
            Ok(LineRead::TooLong) => break "too_large",
            Err(_) => break "acpmux_closed",
        }
        let Ok(Value::Object(mut message)) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        if let Some(id) = message.get("id").and_then(Value::as_u64)
            && !message.contains_key("method")
        {
            let outcome = match message.remove("error") {
                Some(error) => {
                    let text = error.get("message").and_then(Value::as_str).unwrap_or("error");
                    Err(if error.get("code").and_then(Value::as_i64) == Some(METHOD_NOT_FOUND) {
                        LinkError::MethodNotFound(text.to_string())
                    } else {
                        LinkError::Rpc(
                            text.to_string(),
                            error.get("data").cloned().unwrap_or(Value::Null),
                        )
                    })
                }
                None => Ok(message.remove("result").unwrap_or(Value::Null)),
            };
            let sender = pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
            if let Some(sender) = sender {
                let _ = sender.try_send(outcome);
            }
            continue;
        }
        if let Some(Value::String(method)) = message.remove("method") {
            on_inbound(Inbound::Notification(method, message.remove("params").unwrap_or_default()));
        }
    };
    closed.store(true, Ordering::Release);
    for (_, sender) in pending.lock().unwrap_or_else(|e| e.into_inner()).drain() {
        let _ = sender.try_send(Err(LinkError::Closed));
    }
    on_inbound(Inbound::Closed(reason));
}

enum LineRead {
    Line,
    Eof,
    TooLong,
}

/// One line without its newline, never more than [`MAX_LINE_BYTES`].
fn read_bounded_line(reader: &mut impl BufRead, line: &mut Vec<u8>) -> std::io::Result<LineRead> {
    loop {
        let available = match reader.fill_buf() {
            Ok(available) => available,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if available.is_empty() {
            return Ok(LineRead::Eof);
        }
        let (taken, done) = match available.iter().position(|byte| *byte == b'\n') {
            Some(end) => (end + 1, true),
            None => (available.len(), false),
        };
        let content = if done { taken.saturating_sub(1) } else { taken };
        if line.len().saturating_add(content) > MAX_LINE_BYTES {
            return Ok(LineRead::TooLong);
        }
        line.extend_from_slice(available.get(..content).unwrap_or_default());
        reader.consume(taken);
        if done {
            return Ok(LineRead::Line);
        }
    }
}

/// How long a send waits for acpmux to name one session's workspace, and
/// for all of them.
const WORKSPACE_LOOKUP_TIMEOUT: Duration = Duration::from_secs(2);
const WORKSPACE_LOOKUP_BUDGET: Duration = Duration::from_secs(5);

/// `server`'s methods on [`Mux`] (RFD 0174 step 5c: another crate may not add inherent methods to
/// `Mux`, so they are a trait `server` implements).
pub(crate) trait MuxSessionWorkspaceExt {
    /// The workspace key each acpmux session runs in, for agent message
    /// policy: `_acpmux/info`'s `sessionEnv.CMUX_WORKSPACE_ID`, which acpmux
    /// gives a local unix-socket client only. Keys are lowercase hex without
    /// dashes. A session acpmux does not know, one without the variable, and
    /// every session while acpmux is not running map to `None`; acpmux is
    /// never started for this.
    fn acp_session_workspace_keys(&self, sessions: &[String]) -> HashMap<String, Option<String>>;
}

impl MuxSessionWorkspaceExt for crate::mux::Mux {
    fn acp_session_workspace_keys(&self, sessions: &[String]) -> HashMap<String, Option<String>> {
        let mut keys: HashMap<String, Option<String>> =
            sessions.iter().map(|session| (session.clone(), None)).collect();
        let Some(socket) = self.control_clients().agent_sessions.socket() else { return keys };
        if sessions.is_empty() {
            return keys;
        }
        let Ok(link) = AcpmuxLink::connect(&socket, |_| {}) else { return keys };
        let deadline = Instant::now() + WORKSPACE_LOOKUP_BUDGET;
        for session in sessions {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            // The session env is in the session list: no wait for the chat logs.
            let info = link.call(
                "_acpmux/info",
                agent_message_acpmux::info_params(session),
                left.min(WORKSPACE_LOOKUP_TIMEOUT),
            );
            let key = info.ok().and_then(|info| {
                let key = info.get("sessionEnv")?.get("CMUX_WORKSPACE_ID")?.as_str()?;
                Some(crate::state::agent_message_policy::workspace_key(key))
            });
            keys.insert(session.clone(), key);
        }
        link.close();
        keys
    }
}

/// A request [`AcpmuxLink::begin`] sent, its answer not yet read. Dropped unread, its slot is
/// forgotten, as a timed-out [`AcpmuxLink::call`]'s is.
pub(super) struct InFlight<'a> {
    link: &'a AcpmuxLink,
    id: u64,
    receiver: Receiver<Result<Value, LinkError>>,
}

impl InFlight<'_> {
    /// Waits up to `timeout` more for the answer.
    pub(super) fn wait(self, timeout: Duration) -> Result<Value, LinkError> {
        self.receiver.recv_timeout(timeout).unwrap_or(Err(LinkError::Timeout))
    }
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        self.link.forget(self.id);
    }
}

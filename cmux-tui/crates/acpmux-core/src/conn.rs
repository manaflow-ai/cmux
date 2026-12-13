//! One bounded v2 connection over any ordered byte stream.

use crate::hub::HubError;
use acpmux_list_types::resume::ResumeErrorClass;
mod list;
#[cfg(test)]
mod replay_gates;
use crate::wire::{
    Blob, Cursor, Frame, FrameError, FrameKind, Hello, HelloReply, Limits, Page, Sub,
};
pub use list::HubSource;
mod route;
pub use route::{Resolve, RouteSource};
use std::collections::VecDeque;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};

pub const MAX_SUBSCRIPTIONS: usize = crate::wire::MAX_SUBSCRIPTIONS;
pub use crate::wire::Request;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Role {
    Local,
    Peer,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Offer {
    Taken,
    NotFed,
    Dropped { sid: String, cursor: Cursor },
    UnknownSubscription,
}

mod state;
pub use state::{ConnectionMetrics, ConnectionState, FrameLease, SubscriptionControl};

#[derive(Debug, thiserror::Error)]
pub enum ConnError {
    #[error("frame error: {0}")]
    Frame(#[from] FrameError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("too many subscriptions")]
    TooManySubscriptions,
    #[error("duplicate subscription {0:?}")]
    DuplicateSubscription(String),
    #[error("unknown subscription {0:?}")]
    UnknownSubscription(String),
    #[error("reply queue budget exceeded")]
    ReplyBudget,
    #[error("invalid request: {0}")]
    InvalidRequest(String),
    #[error("hub error: {0}")]
    Hub(#[from] HubError),
    #[error("sid or id is longer than 256 UTF-8 bytes")]
    IdentifierTooLong,
    #[error("identity proof is larger than 64 bytes")]
    IdentityTooLarge,
    /// An error a source names by its code: `failed`, `stale_edition`, `mailbox_full`...
    #[error("{message}")]
    Coded { code: &'static str, message: String },
}

impl ConnError {
    pub fn coded(code: &'static str, message: impl Into<String>) -> Self {
        Self::Coded { code, message: message.into() }
    }

    /// What this error means to a resume (`acpmux_list_types::resume`), by
    /// variant, io kind and code, never by message text. Exhaustive on
    /// purpose: a new variant must be classified here.
    pub fn resume_class(&self) -> ResumeErrorClass {
        match self {
            ConnError::Io(error) => ResumeErrorClass::from_io_kind(error.kind()),
            ConnError::Hub(error) => error.resume_class(),
            ConnError::Coded { code, .. } => match *code {
                // The row id names another edition of the book: the stream it
                // followed was replaced, so resync from a window.
                "stale_edition" => ResumeErrorClass::GapTooOld,
                // The chat's mailbox is full for now; it drains.
                "mailbox_full" => ResumeErrorClass::Transient,
                _ => ResumeErrorClass::Unknown,
            },
            // Bad input and limits: the same request is refused the same way.
            ConnError::Frame(_)
            | ConnError::TooManySubscriptions
            | ConnError::DuplicateSubscription(_)
            | ConnError::UnknownSubscription(_)
            | ConnError::ReplyBudget
            | ConnError::InvalidRequest(_)
            | ConnError::IdentifierTooLong
            | ConnError::IdentityTooLarge => ResumeErrorClass::Unknown,
        }
    }
}

/// A request a source answers later, through a [`Reply`]: a chat's `page` and `blob`, which
/// its actor reads.
pub enum Later<'a> {
    Page(&'a Page),
    Blob(&'a Blob),
}

enum ReplyTo {
    Connection(Arc<std::sync::Mutex<ConnectionState>>, Held),
    Channel(std::sync::mpsc::Sender<Frame>),
}

/// The room a [`Reply`] answers into: a chat's held room, a relayed page's own (decision
/// 299), or none, for a relayed page that came while another was unanswered.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Held {
    Chat,
    Relay,
    Nothing,
}

/// Where the answer to a [`Later`] request goes. The connection holds the room the request
/// reserved until the answer is queued, by the budget-checked reply path. A reply dropped
/// unanswered (an actor that panicked) answers `error` with code `request_failed`.
pub struct Reply {
    to: Option<ReplyTo>,
    method: &'static str,
    sid: Option<String>,
    id: Option<String>,
}

impl Reply {
    fn new(
        state: Arc<std::sync::Mutex<ConnectionState>>,
        held: Held,
        method: &'static str,
        sid: Option<String>,
        id: Option<String>,
    ) -> Self {
        Self { to: Some(ReplyTo::Connection(state, held)), method, sid, id }
    }

    /// Whether the connection holds room for this reply to come later. False for a relayed
    /// page that came while another is unanswered: its source answers it at once, `busy` if
    /// it would have to wait (decision 299).
    pub fn may_wait(&self) -> bool {
        !matches!(self.to, Some(ReplyTo::Connection(_, Held::Nothing)))
    }

    /// A reply read from a channel, for a caller with no connection (tests, benches).
    pub fn channel(
        method: &'static str,
        sid: Option<String>,
        id: Option<String>,
    ) -> (Self, std::sync::mpsc::Receiver<Frame>) {
        let (tx, rx) = std::sync::mpsc::channel();
        (Self { to: Some(ReplyTo::Channel(tx)), method, sid, id }, rx)
    }

    pub fn answer(mut self, frame: Frame) {
        match self.to.take() {
            Some(ReplyTo::Connection(state, held)) => {
                if let Ok(mut state) = state.lock() {
                    let _ = match held {
                        Held::Chat => state.answer_held(frame),
                        Held::Relay => state.answer_relay(frame),
                        // On the request's own turn, in the room it reserved.
                        Held::Nothing => state.offer_reply(frame),
                    };
                }
            }
            Some(ReplyTo::Channel(tx)) => {
                let _ = tx.send(frame);
            }
            None => {}
        }
    }

    /// Answers `error` with `code`, naming the request's method and its `sid` or `id`.
    pub fn error(self, code: &str, message: &str) {
        match coded_error(self.method, self.sid.as_deref(), self.id.as_deref(), code, message) {
            Ok(frame) => self.answer(frame),
            Err(_) => self.disarm(),
        }
    }

    /// The source did not take the request.
    fn disarm(mut self) {
        self.to = None;
    }
}

impl Drop for Reply {
    fn drop(&mut self) {
        if self.to.is_some() {
            let reply = Reply {
                to: self.to.take(),
                method: self.method,
                sid: self.sid.take(),
                id: self.id.take(),
            };
            reply.error("request_failed", "the source ended before it answered");
        }
    }
}

/// The source's non-blocking sink. A source must treat `NotFed` as a cursor
/// boundary: it stops reading and calls `resume` after the connection signals
/// credit. No source task is allowed to await this method.
pub trait OfferSink: Send + Sync {
    fn offer(&self, sid: &str, frame: Frame, cursor: Cursor) -> Offer;
    /// End this generation with a bounded, correlated source_failed notice.
    fn fail(&self, sid: &str);
    /// End this generation with `dropped {sid, cursor}`, as a full queue does: the client
    /// resumes from its cursor. A chat whose actor stopped uses it.
    fn dropped(&self, sid: &str) {
        self.fail(sid);
    }
    fn control(&self, sid: &str) -> Option<Arc<SubscriptionControl>>;
    fn metrics(&self) -> Arc<ConnectionMetrics>;
}

/// A source owns its delivery tasks and the order of its frames. `subscribe`
/// offers its first frame before any of its deltas; readiness may be awaited in
/// the sid's task after subscribe returns. `NotFed` consumes
/// the offered frame: the source retains only its last taken cursor until resume.
pub type CloseFuture<'a> = std::pin::Pin<Box<dyn Future<Output = ()> + Send + 'a>>;

pub trait Source: Send + Sync + 'static {
    fn subscribe(
        &self,
        sub: &Sub,
        person: Option<&[u8]>,
        sink: Arc<dyn OfferSink>,
    ) -> Result<(), ConnError>;
    fn resume(&self, sid: &str, cursor: Cursor);
    fn page(&self, _page: &Page, _person: Option<&[u8]>) -> Result<Frame, ConnError> {
        Err(ConnError::InvalidRequest("page is not supported for this stream".into()))
    }
    /// A request this source answers later through `reply` (a chat's `page` and `blob`).
    /// `None`: the source took it, and answers it, at once or later. `Some(reply)`: it did not,
    /// and a `page` is answered in the call by [`Source::page`].
    fn later(&self, _request: Later<'_>, _person: Option<&[u8]>, reply: Reply) -> Option<Reply> {
        Some(reply)
    }
    fn end(&self, sid: &str);
    /// Join tasks released by end, including on a read or write error.
    fn close(&self) -> CloseFuture<'_> {
        Box::pin(std::future::ready(()))
    }
}

pub struct MissingChatSource;

impl Source for MissingChatSource {
    fn subscribe(
        &self,
        sub: &Sub,
        _identity: Option<&[u8]>,
        _sink: Arc<dyn OfferSink>,
    ) -> Result<(), ConnError> {
        if sub.stream.as_str().starts_with("chat:") {
            Err(ConnError::InvalidRequest("no such stream".into()))
        } else {
            Err(ConnError::InvalidRequest("unsupported stream".into()))
        }
    }
    fn resume(&self, _sid: &str, _cursor: Cursor) {}
    fn end(&self, _sid: &str) {}
}

#[derive(Clone)]
struct ConnectionSink {
    state: Arc<std::sync::Mutex<ConnectionState>>,
    control: Arc<SubscriptionControl>,
}
impl OfferSink for ConnectionSink {
    fn metrics(&self) -> Arc<ConnectionMetrics> {
        self.state
            .lock()
            .map_or_else(|_| Arc::new(ConnectionMetrics::default()), |state| state.metrics.clone())
    }
    fn offer(&self, sid: &str, frame: Frame, cursor: Cursor) -> Offer {
        self.state.lock().map_or(Offer::UnknownSubscription, |mut state| {
            state.offer_from(sid, &self.control, frame, cursor)
        })
    }
    fn fail(&self, sid: &str) {
        if let Ok(mut state) = self.state.lock() {
            state.fail_from(sid, &self.control);
        }
    }
    fn dropped(&self, sid: &str) {
        if let Ok(mut state) = self.state.lock() {
            state.drop_from(sid, &self.control);
        }
    }
    fn control(&self, sid: &str) -> Option<Arc<SubscriptionControl>> {
        self.state.lock().ok()?.control(sid).filter(|c| Arc::ptr_eq(c, &self.control))
    }
}
struct Cleanup {
    state: Arc<std::sync::Mutex<ConnectionState>>,
    source: Arc<dyn Source>,
}
impl Drop for Cleanup {
    fn drop(&mut self) {
        let sids = if let Ok(mut state) = self.state.lock() {
            let mut sids: Vec<_> = state.subscriptions.keys().cloned().collect();
            sids.extend(state.take_ended());
            for sid in &sids {
                state.unsubscribe(sid);
            }
            sids
        } else {
            Vec::new()
        };
        for sid in sids {
            self.source.end(&sid);
        }
    }
}

/// The only stream writer. Reads, source wakes and cancellation-safe partial
/// writes share one select. No subscription task lives in the connection.
pub async fn run<R, W>(
    reader: R,
    writer: W,
    source: Arc<dyn Source>,
    daemon_id: impl Into<String>,
    surfaces: &[String],
    role: Role,
) -> Result<(), ConnError>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let state = Arc::new(std::sync::Mutex::new(ConnectionState::default()));
    let cleanup = Cleanup { state: state.clone(), source: source.clone() };
    let result =
        run_connection(reader, writer, source.clone(), daemon_id.into(), surfaces, role, state)
            .await;
    drop(cleanup);
    source.close().await;
    result
}

async fn run_connection<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    mut reader: R,
    mut writer: W,
    source: Arc<dyn Source>,
    daemon_id: String,
    surfaces: &[String],
    role: Role,
    state: Arc<std::sync::Mutex<ConnectionState>>,
) -> Result<(), ConnError> {
    let wake = state.lock().map_err(|_| poisoned())?.wake.clone();
    let mut decoder = crate::wire::FrameDecoder::default();
    let mut buffer = [0_u8; 16 * 1024];
    let mut pending = VecDeque::<(Frame, Class)>::new();
    let mut writing: Option<WritingFrame> = None;
    let mut hello_seen = false;
    loop {
        let ended = {
            let mut state = state.lock().map_err(|_| poisoned())?;
            if state.broken() {
                return Err(ConnError::ReplyBudget);
            }
            state.take_ended()
        };
        for sid in ended {
            source.end(&sid);
        }
        if writing.is_none() {
            writing = state.lock().map_err(|_| poisoned())?.take().map(WritingFrame::new);
        }
        let can_process = if let Some((frame, class)) = pending.front() {
            let state = state.lock().map_err(|_| poisoned())?;
            // One chat `page` or `blob` waits for its answer at a time. A second waits here,
            // and the socket is not read, until the first is answered; offers go on meanwhile.
            // A relayed list page never waits here (decision 299).
            let waits = state.has_unanswered() && *class == Class::Later;
            !waits && (state.request_room() || (hello_seen && known_control(frame, &state)))
        } else {
            false
        };
        tokio::select! {
            // The default select is fair: a perpetually ready writer cannot
            // starve credit, and a request burst cannot starve a partial write.
            result = write_lease(&mut writer, writing.as_mut()), if writing.is_some() => {
                if result? && let Some(written) = writing.take() {
                    let mut state = state.lock().map_err(|_| poisoned())?;
                    if written.cancelled { state.abandon(&written.lease); }
                    else { state.written(&written.lease); }
                }
            }
            _ = wake.notified() => {}
            _ = std::future::ready(()), if can_process => {
                let Some((frame, class)) = pending.pop_front() else { continue };
                let control = {
                    let mut state = state.lock().map_err(|_| poisoned())?;
                    if hello_seen && known_control(&frame, &state) {
                        // Validate and apply under the SAME lock. A source drop
                        // cannot turn this reply-free control into an error
                        // after we chose to process it without a reply reserve.
                        match frame.decode_json::<Request>()? {
                            Request::Credit(credit) => {
                                let sid = credit.sid.clone();
                                Some(Control::Credit(sid, state.credit(credit)?))
                            }
                            Request::Unsub(unsub) => {
                                if state.unsubscribe(&unsub.sid) {
                                    Some(Control::End(unsub.sid))
                                } else {
                                    state.unsubscribe_ended(&unsub.sid);
                                    Some(Control::EndedHere)
                                }
                            }
                            _ => return Err(poisoned()),
                        }
                    } else if state.reserve_reply() { None }
                    else { pending.push_front((frame, class)); continue; }
                };
                if let Some(control) = control {
                    match control {
                        Control::Credit(sid, Some(cursor)) => source.resume(&sid, cursor),
                        Control::Credit(_, None) => {},
                        Control::End(sid) => source.end(&sid),
                        Control::EndedHere => {}
                    }
                    continue;
                }
                let result = process_frame(
                    &state,
                    source.clone(),
                    (&frame, class),
                    &mut hello_seen,
                    surfaces,
                    &daemon_id,
                    role,
                );
                if let Err(error) = result {
                    let reply = error_frame(&frame, &error)?;
                    state.lock().map_err(|_| poisoned())?.offer_reply(reply)?;
                }
                state.lock().map_err(|_| poisoned())?.release_reply();
            }
            read = reader.read(&mut buffer), if pending.is_empty() => {
                let read = read?;
                if read == 0 { return Ok(()); }
                // An invalid length loses framing: close, release the decoder,
                // and run Cleanup. Unknown kinds are valid frames, handled below.
                let frames = decoder.push(buffer.get(..read).ok_or_else(poisoned)?)?;
                pending.extend(frames.into_iter().map(|frame| {
                    let class = classify(&frame);
                    (frame, class)
                }));
            }
        }
    }
}
fn poisoned() -> ConnError {
    ConnError::InvalidRequest("connection state poisoned".into())
}
enum Control {
    Credit(String, Option<Cursor>),
    End(String),
    /// An unsub of a sid the connection ended itself: its source was ended then.
    EndedHere,
}

/// What a frame is, read once off the socket.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Class {
    /// A chat stream's `page` or `blob`: its source may answer it later, and it holds its
    /// reply's room until then.
    Later,
    /// A list `page` that names another origin (row 8b): a relay may answer it later, in room
    /// of its own (decision 299). It never waits for a chat's request, nor one for it.
    Relayed,
    Other,
}

fn classify(frame: &Frame) -> Class {
    #[derive(serde::Deserialize)]
    struct Head<'a> {
        #[serde(borrow)]
        method: std::borrow::Cow<'a, str>,
        #[serde(borrow, default)]
        params: Option<Params<'a>>,
    }
    // A request names its stream in its params, as `Request` reads it.
    #[derive(serde::Deserialize)]
    struct Params<'a> {
        #[serde(borrow, default)]
        stream: Option<std::borrow::Cow<'a, str>>,
        // Read only for a list page, so a chat request's params never fail to parse here.
        #[serde(borrow, default)]
        filter: Option<&'a serde_json::value::RawValue>,
        #[serde(borrow, default)]
        keys: Option<&'a serde_json::value::RawValue>,
    }
    // A filter or a row key, by the origin it names.
    #[derive(serde::Deserialize)]
    struct Named<'a> {
        #[serde(borrow, default)]
        origin: Option<std::borrow::Cow<'a, str>>,
    }
    let other = |named: &Named<'_>| named.origin.as_deref().is_some_and(|origin| origin != "local");
    if frame.kind != FrameKind::Request {
        return Class::Other;
    }
    let Ok(head) = serde_json::from_slice::<Head<'_>>(frame.payload()) else { return Class::Other };
    let Some(params) = head.params else { return Class::Other };
    match (head.method.as_ref(), params.stream.as_deref()) {
        ("page" | "blob", Some(stream)) if stream.starts_with("chat:") => Class::Later,
        ("page", Some("list"))
            if params.filter.is_some_and(|filter| {
                serde_json::from_str::<Named<'_>>(filter.get()).is_ok_and(|named| other(&named))
            }) || params.keys.is_some_and(|keys| {
                serde_json::from_str::<Vec<Named<'_>>>(keys.get())
                    .is_ok_and(|keys| keys.iter().any(other))
            }) =>
        {
            Class::Relayed
        }
        _ => Class::Other,
    }
}

fn known_control(frame: &Frame, state: &ConnectionState) -> bool {
    if frame.kind != FrameKind::Request {
        return false;
    }
    if !frame
        .decode_json::<serde_json::Value>()
        .is_ok_and(|value| validate_identifiers(&value).is_ok())
    {
        return false;
    }
    // A sid the connection ended itself is known too: its late credit or unsub is answered with
    // nothing, so it needs no reply room either.
    let known = |sid: &str| state.subscriptions.contains_key(sid) || state.ended_here(sid);
    match frame.decode_json::<Request>() {
        Ok(Request::Credit(credit)) => known(&credit.sid),
        Ok(Request::Unsub(unsub)) => known(&unsub.sid),
        _ => false,
    }
}
fn process_frame(
    state: &Arc<std::sync::Mutex<ConnectionState>>,
    source: Arc<dyn Source>,
    (frame, class): (&Frame, Class),
    hello_seen: &mut bool,
    surfaces: &[String],
    daemon_id: &str,
    role: Role,
) -> Result<(), ConnError> {
    if frame.kind != FrameKind::Request {
        return Err(ConnError::InvalidRequest("unknown request kind".into()));
    }
    let value: serde_json::Value = frame.decode_json()?;
    validate_identifiers(&value)?;
    let request: Request = frame.decode_json()?;
    if let Request::Act(act) = &request {
        act.validate().map_err(|message| ConnError::InvalidRequest(message.into()))?;
    }
    if role == Role::Peer {
        validate_peer_request(&request)?;
    }
    if !*hello_seen && !matches!(request, Request::Hello(_)) {
        return Err(ConnError::InvalidRequest("hello must be first".into()));
    }
    match &request {
        Request::Sub(sub) => require_surface(&sub.stream, surfaces)?,
        Request::Page(page) => require_surface(&page.stream, surfaces)?,
        Request::Blob(blob) => require_surface(&blob.stream, surfaces)?,
        Request::Act(act) => require_surface(&act.chat, surfaces)?,
        _ => {}
    }
    match request {
        Request::Hello(hello) => {
            let protocol = validate_hello(&hello)?;
            if *hello_seen {
                return Err(ConnError::InvalidRequest("hello was already received".into()));
            }
            let mut state = state.lock().map_err(|_| poisoned())?;
            state.set_identity(hello.identity.as_deref())?;
            let reply = Frame::json(
                FrameKind::Hello,
                &HelloReply {
                    daemon_id: daemon_id.to_owned(),
                    limits: Limits::default(),
                    protocol: Some(protocol),
                    capabilities: crate::wire::shared_capabilities(&hello.capabilities),
                },
            )?;
            state.offer_reply(reply)?;
            *hello_seen = true;
        }
        Request::Sub(mut sub) => {
            if sub.view == Some(crate::wire::ListView::Folders) {
                sub.cursor = None;
                sub.edition = None;
            }
            require_surface(&sub.stream, surfaces)?;
            let (identity, control, ended) = {
                let mut state = state.lock().map_err(|_| poisoned())?;
                state.subscribe_at(sub.sid.clone(), sub.cursor)?;
                let control = state.control(&sub.sid).ok_or_else(poisoned)?;
                state.begin_subscription_reply(control.clone());
                (state.identity().map(ToOwned::to_owned), control, state.take_ended())
            };
            for sid in ended {
                source.end(&sid);
            }
            let sink = Arc::new(ConnectionSink { state: state.clone(), control });
            if let Err(error) = source.subscribe(&sub, identity.as_deref(), sink) {
                source.end(&sub.sid);
                state.lock().map_err(|_| poisoned())?.unsubscribe(&sub.sid);
                return Err(error);
            }
        }
        Request::Credit(credit) => {
            let sid = credit.sid.clone();
            let cursor = state.lock().map_err(|_| poisoned())?.credit(credit)?;
            if let Some(cursor) = cursor {
                source.resume(&sid, cursor);
            }
        }
        Request::Unsub(unsub) => {
            let mut held = state.lock().map_err(|_| poisoned())?;
            if held.unsubscribe(&unsub.sid) {
                drop(held);
                source.end(&unsub.sid);
            } else if !held.unsubscribe_ended(&unsub.sid) {
                // A sid this connection ended itself was ended at its source then: only a sid
                // it never had is unknown.
                return Err(ConnError::UnknownSubscription(unsub.sid));
            }
        }
        Request::Page(page) => {
            require_surface(&page.stream, surfaces)?;
            if page.turns && class != Class::Later {
                return Err(ConnError::InvalidRequest("a page of turns is a chat's".into()));
            }
            if page.turns && page.fold.is_some() {
                return Err(ConnError::coded("bad_request", "a page of turns names no fold"));
            }
            if class == Class::Later {
                let identity = hold_reply(state)?;
                let reply =
                    Reply::new(state.clone(), Held::Chat, "page", Some(page.sid.clone()), None);
                let Some(reply) = source.later(Later::Page(&page), identity.as_deref(), reply)
                else {
                    return Ok(());
                };
                reply.disarm();
                state.lock().map_err(|_| poisoned())?.unhold_reply();
            }
            if class == Class::Relayed {
                // Its own room, up to its `max_bytes`, or none while another relayed page is
                // unanswered: then its source answers it at once (decision 299).
                let (held, identity) = {
                    let mut state = state.lock().map_err(|_| poisoned())?;
                    let held = state.hold_relay(page.max_bytes as usize);
                    (held, state.identity().map(ToOwned::to_owned))
                };
                let room = if held { Held::Relay } else { Held::Nothing };
                let reply = Reply::new(state.clone(), room, "page", Some(page.sid.clone()), None);
                let Some(reply) = source.later(Later::Page(&page), identity.as_deref(), reply)
                else {
                    return Ok(());
                };
                reply.disarm();
                if held {
                    state.lock().map_err(|_| poisoned())?.unhold_relay();
                }
            }
            let identity = state.lock().map_err(|_| poisoned())?.identity().map(ToOwned::to_owned);
            let frame = source.page(&page, identity.as_deref())?;
            state.lock().map_err(|_| poisoned())?.offer_reply(frame)?;
        }
        Request::Blob(blob) => {
            require_surface(&blob.stream, surfaces)?;
            if class != Class::Later {
                return Err(ConnError::InvalidRequest(
                    "blob is not supported for this stream".into(),
                ));
            }
            let identity = hold_reply(state)?;
            let reply = Reply::new(state.clone(), Held::Chat, "blob", None, Some(blob.id.clone()));
            if let Some(reply) = source.later(Later::Blob(&blob), identity.as_deref(), reply) {
                reply.disarm();
                state.lock().map_err(|_| poisoned())?.unhold_reply();
                return Err(ConnError::InvalidRequest(
                    "blob is not supported for this stream".into(),
                ));
            }
        }
        // The wire shape is additive, but execution remains explicitly
        // default-off until the action surface is wired to a daemon writer.
        Request::Act(_) => {
            return Err(ConnError::InvalidRequest("act is disabled".into()));
        }
    }
    Ok(())
}

/// Holds the request's room for a reply that may come later; the person it is asked for.
fn hold_reply(
    state: &Arc<std::sync::Mutex<ConnectionState>>,
) -> Result<Option<Vec<u8>>, ConnError> {
    let mut state = state.lock().map_err(|_| poisoned())?;
    state.hold_reply();
    Ok(state.identity().map(ToOwned::to_owned))
}

pub fn validate_peer_request(request: &Request) -> Result<(), ConnError> {
    match request {
        Request::Hello(_) | Request::Credit(_) | Request::Unsub(_) => Ok(()),
        Request::Sub(sub) => {
            if sub.stream.as_str() != "list"
                || sub.view != Some(crate::wire::ListView::Live)
                || sub.filter.is_some()
                || sub.anchor.as_ref().is_some_and(|anchor| *anchor != crate::wire::Anchor::End)
            {
                return Err(ConnError::InvalidRequest(
                    "request is not allowed on a peer link".into(),
                ));
            }
            Ok(())
        }
        Request::Blob(_) => {
            Err(ConnError::InvalidRequest("request is not allowed on a peer link".into()))
        }
        Request::Act(_) => {
            Err(ConnError::InvalidRequest("request is not allowed on a peer link".into()))
        }
        // Decision 266: the mirror's `live` walk, or this machine's rows by `all` or `keys`.
        Request::Page(page) => {
            if crate::hub::peer_page_shape(page).is_none() {
                return Err(ConnError::InvalidRequest(
                    "request is not allowed on a peer link".into(),
                ));
            }
            Ok(())
        }
    }
}

fn validate_identifiers(value: &serde_json::Value) -> Result<(), ConnError> {
    for id in [value.pointer("/params/sid"), value.pointer("/params/id"), value.get("id")]
        .into_iter()
        .flatten()
    {
        if id.as_str().is_some_and(|s| !crate::wire::identifier_fits(s)) {
            return Err(ConnError::IdentifierTooLong);
        }
    }
    Ok(())
}

fn error_frame(request: &Frame, error: &ConnError) -> Result<Frame, ConnError> {
    let value = request.decode_json::<serde_json::Value>().unwrap_or_default();
    let method = value
        .get("method")
        .and_then(serde_json::Value::as_str)
        .map(|s| s.chars().take(256).collect::<String>())
        .unwrap_or_else(|| format!("kind:{:?}", request.kind));
    let code = match error {
        ConnError::IdentifierTooLong => "identifier_too_long",
        ConnError::UnknownSubscription(_) => "unknown_sid",
        ConnError::DuplicateSubscription(_) => "duplicate_sid",
        ConnError::TooManySubscriptions => "subscription_limit",
        ConnError::Frame(_) => "invalid_request",
        ConnError::Hub(HubError::CursorGone) => "cursor_gone",
        ConnError::Hub(
            HubError::InvalidParams(_) | HubError::InvalidPage | HubError::InvalidWindow,
        ) => "invalid_params",
        ConnError::Coded { code, .. } => *code,
        _ => "request_failed",
    };
    let mut fields = serde_json::Map::new();
    fields.insert("method".into(), method.into());
    fields.insert("code".into(), code.into());
    fields.insert("message".into(), error.to_string().chars().take(512).collect::<String>().into());
    // An oversized identifier is never echoed or truncated. Both keys are omitted.
    if validate_identifiers(&value).is_ok() {
        if let Some(sid) = value.pointer("/params/sid").filter(|s| s.is_string()) {
            fields.insert("sid".into(), sid.clone());
        }
        if let Some(id) = value
            .pointer("/params/id")
            .or_else(|| value.get("id"))
            .filter(|id| id.is_number() || id.is_string())
        {
            fields.insert("id".into(), id.clone());
        }
    }
    Ok(Frame::json(FrameKind::Error, &fields)?)
}

/// An `error` frame a source sends by itself: a later reply's, or a chat's `not_ready`.
pub fn coded_error(
    method: &str,
    sid: Option<&str>,
    id: Option<&str>,
    code: &str,
    message: &str,
) -> Result<Frame, FrameError> {
    let mut fields = serde_json::Map::new();
    fields.insert("method".into(), method.into());
    fields.insert("code".into(), code.into());
    fields.insert("message".into(), message.chars().take(512).collect::<String>().into());
    if let Some(sid) = sid {
        fields.insert("sid".into(), sid.into());
    }
    if let Some(id) = id {
        fields.insert("id".into(), id.into());
    }
    Frame::json(FrameKind::Error, &fields)
}

fn require_surface(stream: &crate::wire::Stream, surfaces: &[String]) -> Result<(), ConnError> {
    let surface = if stream.as_str().starts_with("chat:") { "chat" } else { stream.as_str() };
    if surfaces.iter().any(|enabled| enabled == surface) {
        Ok(())
    } else {
        Err(ConnError::InvalidRequest("surface was not negotiated".into()))
    }
}

struct WritingFrame {
    lease: FrameLease,
    offset: usize,
    cancelled: bool,
}

impl WritingFrame {
    fn new(lease: FrameLease) -> Self {
        Self { lease, offset: 0, cancelled: false }
    }
}

// `write` is cancellation safe; `write_all` is not. Progress lives outside the
// select future so an inbound request cannot cause a frame prefix to be written twice.
async fn write_lease<W: AsyncWrite + Unpin>(
    writer: &mut W,
    writing: Option<&mut WritingFrame>,
) -> Result<bool, std::io::Error> {
    let Some(writing) = writing else { return std::future::pending().await };
    let control = writing.lease.control.clone();
    let count = std::future::poll_fn(|cx| {
        let _start = if writing.offset == 0 {
            control.as_ref().map(|control| {
                control.write_start.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
            })
        } else {
            None
        };
        if writing.offset == 0 && writing.lease.ended() {
            writing.cancelled = true;
            return std::task::Poll::Ready(Ok(0));
        }
        let Some(remaining) = writing.lease.bytes.get(writing.offset..) else {
            return std::task::Poll::Ready(Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "invalid write offset",
            )));
        };
        // poll_write cannot retain a lock across Pending. A drop that follows
        // this poll either frees an unstarted frame or lets its prefix finish.
        std::pin::Pin::new(&mut *writer).poll_write(cx, remaining)
    })
    .await?;
    if writing.cancelled {
        return Ok(true);
    }
    if count == 0 {
        return Err(std::io::Error::new(std::io::ErrorKind::WriteZero, "frame write stopped"));
    }
    writing.offset += count;
    Ok(writing.offset == writing.lease.bytes.len())
}

/// Checks a hello and returns the protocol the connection speaks: the newest one in both the
/// client's range and this build's, so a client a release ahead or behind still connects.
fn validate_hello(hello: &Hello) -> Result<u16, ConnError> {
    if hello.identity.as_ref().is_some_and(|identity| identity.len() > 64) {
        return Err(ConnError::IdentityTooLarge);
    }
    crate::wire::negotiate_protocol(hello.min_protocol, hello.protocol)
        .ok_or_else(|| ConnError::InvalidRequest("unsupported protocol".into()))
}

#[cfg(test)]
mod tests;

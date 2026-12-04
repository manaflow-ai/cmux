//! Cloud link (home-cloud-proxy.md, home-scale.md A7): lease, HTTP, shared
//! resuming sockets.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_cloud_wire::SnapshotBackoff;
use serde_json::{Value, json};

use super::CloudError;
use super::contract::{
    self, InboxOpRequest, MAX_PAGE, MAX_TAIL, OpRequest, Target, history_data, inbox_list_data,
    mutation_data, read_body, read_value, requests_list_data, require_agent, require_conversation,
    snapshot_data,
};
use super::session::{CloudSession, SessionParams};
use super::stream::{CloudEvent, StreamAction, StreamState};
use cmux_json::JsonSet as _;

/// One HTTP reply: the status and the JSON body (`Null` when not JSON).
#[derive(Debug, Clone, PartialEq)]
pub struct HttpReply {
    pub status: u16,
    pub body: Value,
}

/// One ranged read of a signed attachment URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RangeReply {
    pub status: u16,
    pub content_type: Option<String>,
    /// Total size (`Content-Range` or 200's).
    pub total: Option<u64>,
    pub body: Vec<u8>,
}

/// Small bytes, or a staged file of `len` streamed from disk (never in memory).
#[derive(Debug)]
pub enum PutBody {
    Bytes(Vec<u8>),
    File { file: std::fs::File, len: u64 },
}

impl PutBody {
    pub fn len(&self) -> u64 {
        match self {
            Self::Bytes(bytes) => bytes.len() as u64,
            Self::File { len, .. } => *len,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// A transport failure before a reply arrived.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransportError(pub String);

/// Why an upstream WebSocket could not open.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnectError {
    /// Handshake answered 401: the token is not accepted.
    Unauthenticated,
    /// Handshake answered 403 or 404: the owner refuses this principal.
    Forbidden,
    Unavailable(String),
}

/// What one receive on an upstream socket produced.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireRecv {
    Text(String),
    /// Nothing arrived within the timeout.
    Idle,
    Closed {
        code: Option<u16>,
    },
}

/// One open upstream WebSocket (`cmux.wire.v1`).
pub trait CloudWire: Send {
    fn send(&mut self, text: &str) -> Result<(), TransportError>;
    fn recv(&mut self, timeout: Duration) -> WireRecv;
    /// Ends a pending/next `recv` with `Idle` so writers don't wait; `None`: can't.
    fn interrupter(&self) -> Option<WireInterrupt> {
        None
    }
}

/// Wakes one wire's pending receive ([`CloudWire::interrupter`]).
pub type WireInterrupt = Arc<dyn Fn() + Send + Sync>;

/// Blocking HTTP/WS seam, off the request loop.
pub trait CloudBackend: Send + Sync {
    /// `POST` JSON with Bearer (`None`: tailnet self-host), opt. `x-cmux-client-version`.
    fn post(
        &self,
        url: &str,
        bearer: Option<&str>,
        client_version: Option<&str>,
        body: &Value,
    ) -> Result<HttpReply, TransportError>;
    /// Bearer `GET` for Chief runs and non-op routes; optional.
    fn get(
        &self,
        url: &str,
        bearer: Option<&str>,
        client_version: Option<&str>,
    ) -> Result<HttpReply, TransportError> {
        let _ = (url, bearer, client_version);
        Err(TransportError("this cloud backend sends no GET requests".into()))
    }
    /// Platform REST with the native app's install bearer; no redirects.
    fn platform(
        &self,
        method: &str,
        url: &str,
        bearer: &str,
        body: &Value,
    ) -> Result<HttpReply, TransportError> {
        let _ = (method, url, bearer, body);
        Err(TransportError("this cloud backend sends no platform requests".into()))
    }
    /// Raw `PUT`, no bearer: the upload URL is the credential.
    fn put(
        &self,
        url: &str,
        headers: &[(String, String)],
        body: PutBody,
    ) -> Result<HttpReply, TransportError> {
        let _ = (url, headers, body);
        Err(TransportError("this cloud backend sends no PUT requests".into()))
    }
    /// Mint one direct part URL using the slot credential, never the lease bearer.
    fn attachment_part_url(&self, url: &str, number: u64) -> Result<HttpReply, TransportError> {
        let _ = (url, number);
        Err(TransportError("direct attachment slots are unsupported".into()))
    }
    /// Upload to a presigned part URL and retain its response ETag.
    fn put_with_etag(
        &self,
        url: &str,
        headers: &[(String, String)],
        body: PutBody,
    ) -> Result<(HttpReply, Option<String>), TransportError> {
        let _ = (url, headers, body);
        Err(TransportError("direct attachment uploads are unsupported".into()))
    }
    /// Ranged `GET`, no bearer: the signed URL is the credential.
    fn get_range(&self, url: &str, offset: u64, length: u64) -> Result<RangeReply, TransportError> {
        let _ = (url, offset, length);
        Err(TransportError("this cloud backend reads no byte ranges".into()))
    }
    /// WebSocket `cmux.wire.v1`, bearer in `authorization` (cx-dgsp; legacy for old Worker).
    fn connect(
        &self,
        url: &str,
        bearer: Option<&str>,
        client_version: Option<&str>,
    ) -> Result<Box<dyn CloudWire>, ConnectError>;
}

/// One reserved cloud request slot, released on drop.
pub struct RequestPermit {
    inner: Arc<Inner>,
}

impl Drop for RequestPermit {
    fn drop(&mut self) {
        self.inner.requests_in_flight.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Receives every daemon event (the mux publishes it to subscribers).
pub type EventSink = Arc<dyn Fn(CloudEvent) + Send + Sync>;

/// Tunables; tests shorten the waits and fix the clock.
#[derive(Clone)]
pub struct ServiceOptions {
    /// How long a conversation socket stays open after its last subscriber.
    pub linger: Duration,
    pub backoff_min: Duration,
    pub backoff_max: Duration,
    /// Receive timeout between subscriber/lease checks.
    pub poll: Duration,
    /// HTTP concurrency cap; excess gets `cloud_unavailable`.
    pub max_concurrent_requests: usize,
    /// Unix milliseconds.
    pub now_ms: Arc<dyn Fn() -> u64 + Send + Sync>,
    /// How a stream asks again for a snapshot that did not decode.
    pub snapshot_backoff: SnapshotBackoff,
    /// Extra origins a non-app lease may use (`CMUX_CLOUD_API_ORIGINS`).
    pub api_origins: Vec<String>,
}

impl Default for ServiceOptions {
    fn default() -> Self {
        Self {
            linger: Duration::from_secs(60),
            backoff_min: Duration::from_secs(1),
            backoff_max: Duration::from_secs(30),
            poll: Duration::from_secs(1),
            max_concurrent_requests: 16,
            api_origins: named_api_origins(
                &std::env::var("CMUX_CLOUD_API_ORIGINS").unwrap_or_default(),
            ),
            snapshot_backoff: SnapshotBackoff::default(),
            now_ms: Arc::new(|| {
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|elapsed| elapsed.as_millis() as u64)
                    .unwrap_or(0)
            }),
        }
    }
}

/// Parses and egress-allows the listed origins.
fn named_api_origins(value: &str) -> Vec<String> {
    let origins: Vec<String> = value
        .split(',')
        .map(str::trim)
        .filter(|entry| !entry.is_empty())
        .map(str::to_string)
        .collect();
    for origin in &origins {
        // User-named; redirects still checked.
        cmux_egress::allow_named(origin);
    }
    origins
}

#[derive(Default)]
struct Lease {
    session: Option<CloudSession>,
    generation: u64,
    /// `expiring` was announced for this generation.
    expiring_sent: bool,
    /// A socket announced `expired` for this generation.
    expired_sent: bool,
    /// App-set lease (`cloud-lease-app-only-v1`): locked.
    app_held: bool,
}

struct Subscription {
    /// Driver id: a retired driver never cleans its successor.
    driver: u64,
    clients: BTreeSet<u64>,
    idle_since: Option<Instant>,
    /// The shared socket's current state, which a later subscriber is told.
    state: SocketState,
    /// Queued frames (`run.live.get`, `typing`).
    outbox: Vec<String>,
    /// Pending [`CloudConversations::resync`].
    resync: bool,
    /// Client with typing on: resent after reconnect, cleared when it disconnects.
    typing_by: Option<u64>,
    /// Clients viewing (person views if any): resent after reconnect, off when none remain.
    viewing: BTreeSet<u64>,
    /// Last presence while live; see [`CloudConversations::announce_state`].
    presence: Option<CloudEvent>,
}

/// State, reason and lease account.
#[derive(Debug, Clone, PartialEq, Eq)]
struct SocketState {
    state: &'static str,
    reason: Option<&'static str>,
    account: Option<String>,
}

impl SocketState {
    fn event(&self, target: &Target) -> CloudEvent {
        CloudEvent::SubscriptionState {
            target: target.clone(),
            state: self.state,
            reason: self.reason,
            account: self.account.clone(),
        }
    }

    /// The `cloud-*-subscribe` reply.
    fn reply(&self, target: &Target) -> Value {
        let mut reply = json!({"state": self.state});
        if let Some(reason) = self.reason {
            reply.set("reason", json!(reason));
        }
        if let Some(account) = &self.account {
            reply.set("account", json!(account));
        }
        if let Target::Conversation(id) = target {
            reply.set("conversation", json!(id));
        }
        reply
    }
}

struct Inner {
    backend: Arc<dyn CloudBackend>,
    options: ServiceOptions,
    lease: Mutex<Lease>,
    subscriptions: Mutex<BTreeMap<Target, Subscription>>,
    sink: Mutex<Option<EventSink>>,
    /// Bumped on any change so driver waits cancel.
    signal: Mutex<u64>,
    wake: Condvar,
    shutdown: AtomicBool,
    /// Cloud HTTP requests running now (bounded by `max_concurrent_requests`).
    requests_in_flight: AtomicUsize,
    /// Orders presence emits with cache changes (no replay after an empty or newer set).
    /// Taken before `subscriptions`.
    presence_order: Mutex<()>,
    /// The next [`Subscription::driver`].
    next_driver: AtomicU64,
}

/// The daemon's cloud link. Cheap to clone; all clones share one state.
#[derive(Clone)]
pub struct CloudConversations {
    inner: Arc<Inner>,
}

/// Pages `CloudConversations::inbox_list_all` reads at most (200 entries each).
pub const MAX_INBOX_PAGES: usize = 50;
/// `inbox_list_all` page budget: plus one 20 s page it ends inside the app's 30 s timeout,
/// so no slot outlives its caller.
pub const INBOX_ALL_BUDGET: Duration = Duration::from_secs(8);
/// The owner's longest `inbox.list` cursor (ops-home-inbox.ts).
const MAX_INBOX_CURSOR: usize = 256;

/// The refusal text of a lease change from a connection that is not the app.
const APP_ONLY_LEASE: &str = "the cloud session lease belongs to the verified cmux app connection; only it may set or clear it";

fn check_lease_holder(lease: &Lease, by_app: bool) -> Result<(), CloudError> {
    if by_app || !lease.app_held || lease.session.is_none() {
        return Ok(());
    }
    Err(CloudError::Rejected {
        code: "forbidden".into(),
        message: APP_ONLY_LEASE.into(),
        retryable: false,
    })
}

impl CloudConversations {
    pub fn new(backend: Arc<dyn CloudBackend>) -> Self {
        Self::with_options(backend, ServiceOptions::default())
    }

    pub fn with_options(backend: Arc<dyn CloudBackend>, options: ServiceOptions) -> Self {
        Self {
            inner: Arc::new(Inner {
                backend,
                options,
                lease: Mutex::new(Lease::default()),
                subscriptions: Mutex::new(BTreeMap::new()),
                sink: Mutex::new(None),
                signal: Mutex::new(0),
                wake: Condvar::new(),
                shutdown: AtomicBool::new(false),
                requests_in_flight: AtomicUsize::new(0),
                presence_order: Mutex::new(()),
                next_driver: AtomicU64::new(0),
            }),
        }
    }

    /// Where events go. Set once by the hosting mux.
    pub fn set_sink(&self, sink: EventSink) {
        *self.inner.sink.lock().unwrap_or_else(PoisonError::into_inner) = Some(sink);
    }

    /// `cloud-session-set`; sockets reconnect.
    pub fn set_session(&self, params: SessionParams) -> Result<Value, CloudError> {
        self.set_session_by(params, true)
    }

    /// `cloud-session-set`; an app-set lease refuses others until the app clears it.
    pub fn set_session_by(&self, params: SessionParams, by_app: bool) -> Result<Value, CloudError> {
        let reply = {
            let mut lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
            check_lease_holder(&lease, by_app)?;
            // Self-hosted: tailnet origin; others' bearer must be cmux Cloud.
            if !by_app && params.lease_auth()? == super::session::LeaseAuth::Bearer {
                super::session::check_known_origin(
                    &params.api_base_url,
                    &self.inner.options.api_origins,
                )?;
            }
            let session = CloudSession::new(params, lease.generation + 1)?;
            // New app lease (sign-in/switch): other clients relist.
            let fresh = by_app
                && !(lease.app_held
                    && lease.session.as_ref().is_some_and(|old| old.account == session.account));
            let fresh_account = fresh.then(|| session.account.clone());
            lease.generation = session.generation;
            lease.expiring_sent = false;
            lease.expired_sent = false;
            let reply = session.status("active");
            lease.session = Some(session);
            lease.app_held = by_app;
            (reply, fresh_account)
        };
        let (reply, fresh_account) = reply;
        self.inner.notify();
        if let Some(account) = fresh_account {
            self.inner.emit(CloudEvent::InboxReset { seq: 0, account });
        }
        Ok(reply)
    }

    /// `cloud-session-clear`.
    pub fn clear_session(&self) -> Value {
        self.clear_session_by(true).unwrap_or_else(|_| json!({"state": "signed_out"}))
    }

    /// `cloud-session-clear`; refused like `set_session_by`.
    pub fn clear_session_by(&self, by_app: bool) -> Result<Value, CloudError> {
        {
            let mut lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
            check_lease_holder(&lease, by_app)?;
            lease.session = None;
            lease.app_held = false;
            lease.generation += 1;
        }
        self.inner.notify();
        Ok(json!({"state": "signed_out"}))
    }

    /// App set the lease (`cloud-lease-app-only-v1`).
    pub fn app_holds_lease(&self) -> bool {
        let lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
        lease.app_held && lease.session.is_some()
    }

    /// `cloud-session-status`. Never returns the token.
    pub fn session_status(&self) -> Value {
        let now = (self.inner.options.now_ms)();
        let lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
        match &lease.session {
            None => json!({"state": "signed_out"}),
            Some(session) => {
                session.status(if session.is_expired(now) { "expired" } else { "active" })
            }
        }
    }

    /// Takes a request slot, or fails `cloud_unavailable` at once so threads never pile up.
    pub fn begin_request(&self) -> Result<RequestPermit, CloudError> {
        let limit = self.inner.options.max_concurrent_requests;
        self.inner
            .requests_in_flight
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |running| {
                (running < limit).then_some(running + 1)
            })
            .map_err(|_| {
                CloudError::Unavailable(format!("{limit} cloud requests are already running"))
            })?;
        Ok(RequestPermit { inner: self.inner.clone() })
    }

    /// `cloud-inbox-list`: one bounded page of `limit` (default 200) from `cursor`, with the
    /// owner's `next_cursor` (null at the end).
    pub fn inbox_list(
        &self,
        limit: Option<u32>,
        include_archived: bool,
        cursor: Option<&str>,
    ) -> Result<Value, CloudError> {
        self.inbox_page(limit.unwrap_or(MAX_PAGE), include_archived, cursor)
    }

    /// Every inbox page for `home-inbox` within `budget` (from start) and `MAX_INBOX_PAGES`.
    /// A repeated entry keeps its first spot; any page failure fails all; a limit returns the
    /// pages read, `next_cursor` marking the stop.
    pub fn inbox_list_all(
        &self,
        include_archived: bool,
        budget: Duration,
    ) -> Result<Value, CloudError> {
        let started = Instant::now();
        let mut entries: Vec<Value> = Vec::new();
        let mut seen: BTreeSet<String> = BTreeSet::new();
        let mut revision = Value::Null;
        let mut cursor: Option<String> = None;
        for page_index in 0..MAX_INBOX_PAGES {
            if page_index > 0 && started.elapsed() >= budget {
                break;
            }
            // Partial lists would drop rows; `unavailable` keeps the app's last.
            let page = self.inbox_page(MAX_PAGE, include_archived, cursor.as_deref())?;
            if page_index == 0 {
                revision = page.get("revision").cloned().unwrap_or(Value::String(String::new()));
            }
            for entry in page.get("entries").and_then(Value::as_array).into_iter().flatten() {
                let id = entry.get("conversation").and_then(Value::as_str).map(str::to_owned);
                if id.is_none_or(|id| seen.insert(id)) {
                    entries.push(entry.clone());
                }
            }
            match page.get("next_cursor").and_then(Value::as_str) {
                // A cursor that does not move would read the same page forever.
                Some(next) if Some(next) != cursor.as_deref() => cursor = Some(next.to_owned()),
                _ => {
                    return Ok(
                        json!({"entries": entries, "revision": revision, "next_cursor": null}),
                    );
                }
            }
        }
        Ok(json!({"entries": entries, "revision": revision, "next_cursor": cursor}))
    }

    fn inbox_page(
        &self,
        limit: u32,
        include_archived: bool,
        cursor: Option<&str>,
    ) -> Result<Value, CloudError> {
        if !(1..=MAX_PAGE).contains(&limit) {
            return Err(CloudError::BadRequest(format!("limit must be 1-{MAX_PAGE}")));
        }
        let mut params = json!({"limit": limit});
        if include_archived {
            params.set("include_archived", json!(true));
        }
        if let Some(cursor) = cursor {
            if cursor.len() > MAX_INBOX_CURSOR {
                return Err(CloudError::BadRequest(format!(
                    "cursor is over {MAX_INBOX_CURSOR} bytes"
                )));
            }
            params.set("cursor", json!(cursor));
        }
        let reply = self.post("/v1/read", &read_body("inbox.list", params))?;
        let (value, revision) = read_value(reply)?;
        inbox_list_data(value, revision)
    }

    /// `cloud-requests-list` (`home.requests.list`), bad ids dropped.
    pub fn requests_list(&self) -> Result<Value, CloudError> {
        let reply = self.post("/v1/read", &read_body("home.requests.list", json!({})))?;
        let (value, _revision) = read_value(reply)?;
        requests_list_data(value)
    }

    /// `cloud-conversation-snapshot`.
    pub fn snapshot(&self, conversation: &str, tail: u32) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        if !(1..=MAX_TAIL).contains(&tail) {
            return Err(CloudError::BadRequest(format!("tail must be 1-{MAX_TAIL}")));
        }
        let body =
            read_body("conversation.snapshot", json!({"conversation": conversation, "tail": tail}));
        let (value, _) = read_value(self.post("/v1/read", &body)?)?;
        snapshot_data(&value)
    }

    /// `cloud-conversation-history`.
    pub fn history(
        &self,
        conversation: &str,
        before_seq: u64,
        limit: u32,
    ) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        if !(1..=MAX_PAGE).contains(&limit) {
            return Err(CloudError::BadRequest(format!("limit must be 1-{MAX_PAGE}")));
        }
        let body = read_body(
            "conversation.history",
            json!({"conversation": conversation, "before_seq": before_seq, "limit": limit}),
        );
        let (value, _) = read_value(self.post("/v1/read", &body)?)?;
        history_data(value)
    }

    /// `cloud-conversation-thread`: owner's value as-is.
    pub fn thread(
        &self,
        conversation: &str,
        root: &str,
        after_seq: Option<u64>,
        limit: Option<u32>,
    ) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        if root.is_empty() || root.len() > 128 {
            return Err(CloudError::BadRequest("root must be a message id".into()));
        }
        let mut params = json!({"conversation": conversation, "root": root});
        if let Some(after_seq) = after_seq {
            params.set("after_seq", json!(after_seq));
        }
        if let Some(limit) = limit {
            if !(1..=MAX_PAGE).contains(&limit) {
                return Err(CloudError::BadRequest(format!("limit must be 1-{MAX_PAGE}")));
            }
            params.set("limit", json!(limit));
        }
        let (value, _) =
            read_value(self.post("/v1/read", &read_body("conversation.thread", params))?)?;
        Ok(value)
    }

    /// `cloud-participant-avatar-get`: owner's `participant.avatar.get`.
    pub fn participant_avatar(
        &self,
        participant: &str,
        conversation: Option<&str>,
    ) -> Result<Value, CloudError> {
        let valid = ["user_", "agent_"].iter().any(|prefix| {
            participant.strip_prefix(prefix).is_some_and(|rest| {
                (1..=64).contains(&rest.len())
                    && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            })
        });
        if !valid {
            return Err(CloudError::BadRequest(format!(
                "participant {participant:?} is not a person or Chief id"
            )));
        }
        let mut params = json!({"participant_id": participant});
        if let Some(conversation) = conversation {
            if !contract::valid_conversation_id(conversation) {
                return Err(CloudError::BadRequest(format!(
                    "conversation {conversation:?} is not a conversation id"
                )));
            }
            params.set("conversation", json!(conversation));
        }
        let body = read_body("participant.avatar.get", params);
        let (value, _) = read_value(self.post("/v1/read", &body)?)?;
        Ok(value)
    }

    /// Non-chief lease's JWT `sub` and `aud`: the Worker user id's inputs. Never the token.
    pub fn lease_person(&self) -> Option<(String, String)> {
        let lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
        let session = lease.session.as_ref()?;
        if session.agent.is_some() || session.is_tailscale() {
            return None;
        }
        Some((session.account.clone()?, session.audience.clone()?))
    }

    /// Self-host lease origin and user id (after `cloud-selfhost-info`), else `None`.
    pub fn lease_selfhost(&self) -> Option<(String, Option<String>)> {
        let lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
        let session = lease.session.as_ref().filter(|session| session.is_tailscale())?;
        Some((session.origin().to_string(), session.account.clone()))
    }

    /// `cloud-selfhost-info`: `GET /v1/selfhost/info` (unauthenticated: Tailscale identifies);
    /// its `user_id` becomes the lease account and sockets reconnect. `not_selfhost` for bearer.
    pub fn selfhost_info(&self) -> Result<Value, CloudError> {
        let session = self.inner.usable_session()?;
        if !session.is_tailscale() {
            return Err(CloudError::daemon_reject(
                "not_selfhost",
                "cloud-selfhost-info needs a self-hosted lease (auth \"tailscale\")",
            ));
        }
        let reply = self.get("/v1/selfhost/info")?;
        let not_selfhost =
            || CloudError::Unavailable("the server is not a cmux self-hosted server".into());
        if reply.status != 200 {
            return Err(match reply.status {
                404 => not_selfhost(),
                status => CloudError::Unavailable(format!("selfhost info answered HTTP {status}")),
            });
        }
        let body = &reply.body;
        let text = |name: &str| -> Option<String> {
            body.get(name)
                .and_then(Value::as_str)
                .filter(|value| value.len() <= 256)
                .map(str::to_string)
        };
        let user = text("user_id").filter(|user| valid_selfhost_user(user));
        let (Some("selfhost"), Some(user)) = (body.get("kind").and_then(Value::as_str), user)
        else {
            return Err(not_selfhost());
        };
        let mut info = json!({"kind": "selfhost", "user_id": user});
        for field in ["login", "display_name", "server_name"] {
            if let Some(value) = text(field) {
                info[field] = json!(value);
            }
        }
        let changed = {
            let mut lease = self.inner.lease.lock().unwrap_or_else(PoisonError::into_inner);
            let generation = lease.generation;
            match lease.session.as_mut() {
                Some(current)
                    if generation == session.generation
                        && current.is_tailscale()
                        && current.account.as_deref() != Some(user.as_str()) =>
                {
                    current.account = Some(user);
                    current.generation = generation + 1;
                    lease.generation = generation + 1;
                    true
                }
                _ => false,
            }
        };
        if changed {
            self.inner.notify();
        }
        Ok(info)
    }

    /// Chief wake queue (`cloud-mux-subscribe`) from the token's `agt`; refused for persons.
    pub fn mux_target(&self) -> Result<Target, CloudError> {
        self.lease_agent().map(Target::Mux)
    }

    fn lease_agent(&self) -> Result<String, CloudError> {
        let session = self.inner.usable_session()?;
        session.agent.ok_or_else(|| {
            CloudError::daemon_reject(
                "mux_needs_chief",
                "the wake queue needs a chief token (cloud-session-set with the chief's token)",
            )
        })
    }

    /// `cloud-mux-ack` (`mux.ack`): wakes to `seq` handled; key `<conversation>:<seq>` makes
    /// repeats replays. No `origin`: chief is the `agt` claim (cx-59n8.17).
    pub fn mux_ack(&self, conversation: &str, seq: u64) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        let agent = self.lease_agent()?;
        let body = json!({
            "op": "mux.ack",
            "params": {"agent": agent, "conversation": conversation, "seq": seq},
            "idempotency_key": format!("mux-ack:{conversation}:{seq}"),
        });
        mutation_data(self.post("/v1/ops", &body)?)
    }

    /// `cloud-conversation-op`: forwards one op; never retried here.
    pub fn op(&self, request: &OpRequest) -> Result<Value, CloudError> {
        let body = contract::op_body(request)?;
        mutation_data(self.post("/v1/ops", &body)?)
    }

    /// `cloud-inbox-op`: pin or mark unread (`inbox.pin`, `inbox.mark_unread`); no retry.
    pub fn inbox_op(&self, request: &InboxOpRequest) -> Result<Value, CloudError> {
        let body = contract::inbox_op_body(request)?;
        mutation_data(self.post("/v1/ops", &body)?)
    }

    /// One `appkv.set`/`appkv.delete` from the daemon outbox (apps/synced.rs); the caller retries
    /// `Unavailable` with the same key. Sent only if the lease is still `account`'s.
    pub fn appkv_op(
        &self,
        account: &str,
        app: &str,
        key: &str,
        value: Option<&Value>,
        idempotency_key: &str,
    ) -> Result<Value, CloudError> {
        let body = contract::appkv_op_body(app, key, value, idempotency_key)?;
        mutation_data(self.post_as(Some(account), "/v1/ops", &body)?)
    }

    /// One `appkv.list` page after `after_revision`.
    pub fn appkv_list(&self, after_revision: u64, limit: u32) -> Result<Value, CloudError> {
        if !(1..=500).contains(&limit) {
            return Err(CloudError::BadRequest("limit must be 1-500".into()));
        }
        let params = json!({"after_revision": after_revision, "limit": limit});
        let reply = self.post("/v1/read", &read_body("appkv.list", params))?;
        // The head revision the page was read at comes beside the value.
        let (mut value, revision) = read_value(reply)?;
        if value.get("revision").is_none() {
            value.set("revision", revision);
        }
        Ok(value)
    }

    /// Requests a snapshot once live; no-op without a subscription.
    pub fn resync(&self, target: &Target) {
        if let Some(subscription) =
            self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner).get_mut(target)
        {
            subscription.resync = true;
        }
        self.inner.notify();
    }

    /// The cloud user id (`sub`) of the current lease, if any.
    pub fn lease_account(&self) -> Option<String> {
        self.inner.lease_account()
    }

    /// Validates a `cloud-inbox-op` before it leaves the request loop.
    pub fn check_inbox_op(&self, request: &InboxOpRequest) -> Result<(), CloudError> {
        contract::inbox_op_body(request).map(|_| ())
    }

    /// Shape-checks early so only network work leaves the loop.
    pub fn check_op(&self, request: &OpRequest) -> Result<(), CloudError> {
        contract::op_body(request).map(|_| ())
    }

    /// `cloud-conversation-runs` (`GET /v1/chiefs/<agent>/runs`, members only), as-is.
    pub fn chief_runs(
        &self,
        agent: &str,
        conversation: &str,
        before: Option<u64>,
        limit: Option<u32>,
    ) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        require_agent(agent)?;
        let mut path = format!("/v1/chiefs/{agent}/runs?conversation={conversation}");
        if let Some(before) = before {
            path.push_str(&format!("&before={before}"));
        }
        if let Some(limit) = limit {
            if !(1..=100).contains(&limit) {
                return Err(CloudError::BadRequest("limit must be 1-100".into()));
            }
            path.push_str(&format!("&limit={limit}"));
        }
        let (value, _) = read_value(self.get(&path)?)?;
        Ok(value)
    }

    /// `cloud-conversation-run`: `GET /v1/chiefs/<agent>/runs/<run>` from `after_seq`.
    pub fn chief_run(
        &self,
        agent: &str,
        conversation: &str,
        run: &str,
        after_seq: Option<u64>,
    ) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        require_agent(agent)?;
        // CHIEF_BRAIN_PATH ids; no dot segments.
        let valid_run = run
            .strip_prefix("run_")
            .is_some_and(|n| (1..=15).contains(&n.len()) && n.bytes().all(|b| b.is_ascii_digit()));
        if !valid_run {
            return Err(CloudError::BadRequest("run must be a run id".into()));
        }
        let mut path = format!("/v1/chiefs/{agent}/runs/{run}?conversation={conversation}");
        if let Some(after_seq) = after_seq {
            path.push_str(&format!("&after_seq={after_seq}"));
        }
        let (value, _) = read_value(self.get(&path)?)?;
        Ok(value)
    }

    fn get(&self, path: &str) -> Result<HttpReply, CloudError> {
        let session = self.inner.usable_session()?;
        let reply = self
            .inner
            .backend
            .get(&session.http_url(path), session.bearer(), session.client_version.as_deref())
            .map_err(|TransportError(detail)| CloudError::Unavailable(detail))?;
        // Self-host refusal: no Stack lease helps.
        if reply.status == 401 && session.is_tailscale() {
            return Err(CloudError::Unauthenticated);
        }
        if reply.status == 401 {
            self.inner.emit(CloudEvent::SessionNeeded {
                reason: "unauthenticated",
                expires_at: Some(session.expires_at),
            });
            return Err(CloudError::Unauthenticated);
        }
        Ok(reply)
    }

    /// Lease origin, to check owner URLs.
    pub(crate) fn api_origin(&self) -> Result<String, CloudError> {
        Ok(self.inner.usable_session()?.http_url(""))
    }

    pub(crate) fn backend(&self) -> &Arc<dyn CloudBackend> {
        &self.inner.backend
    }

    pub(crate) fn post(&self, path: &str, body: &Value) -> Result<HttpReply, CloudError> {
        self.post_as(None, path, body)
    }

    /// [`Self::post`] only on `account`'s lease.
    fn post_as(
        &self,
        account: Option<&str>,
        path: &str,
        body: &Value,
    ) -> Result<HttpReply, CloudError> {
        let session = self.inner.usable_session()?;
        if let Some(account) = account
            && session.account.as_deref() != Some(account)
        {
            return Err(CloudError::Unavailable(
                "the cloud lease is no longer the account this write was made for".into(),
            ));
        }
        let reply = self
            .inner
            .backend
            .post(
                &session.http_url(path),
                session.bearer(),
                session.client_version.as_deref(),
                body,
            )
            .map_err(|TransportError(detail)| CloudError::Unavailable(detail))?;
        if reply.status == 401 && session.is_tailscale() {
            return Err(CloudError::Unauthenticated);
        }
        if reply.status == 401 {
            self.inner.emit(CloudEvent::SessionNeeded {
                reason: "unauthenticated",
                expires_at: Some(session.expires_at),
            });
            return Err(CloudError::Unauthenticated);
        }
        Ok(reply)
    }

    /// `cloud-inbox-subscribe` / `cloud-conversation-subscribe` for `client`.
    pub fn subscribe(&self, client: u64, target: Target) -> Result<Value, CloudError> {
        if let Target::Conversation(id) = &target {
            require_conversation(id)?;
        }
        // Starts `connecting`/`disconnected`; driver reports.
        let initial = self.inner.initial_state();
        let (start, reply) = {
            let mut subscriptions =
                self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(subscription) = subscriptions.get_mut(&target) {
                subscription.clients.insert(client);
                subscription.idle_since = None;
                (None, subscription.state.reply(&target))
            } else {
                // No cap: one thread+socket, ends `linger` after last.
                let reply = initial.reply(&target);
                let driver = self.inner.next_driver.fetch_add(1, Ordering::Relaxed);
                subscriptions.insert(
                    target.clone(),
                    Subscription {
                        driver,
                        clients: BTreeSet::from([client]),
                        idle_since: None,
                        state: initial,
                        outbox: Vec::new(),
                        resync: false,
                        typing_by: None,
                        viewing: BTreeSet::new(),
                        presence: None,
                    },
                );
                (Some(driver), reply)
            }
        };
        if let Some(driver) = start {
            let inner = self.inner.clone();
            let driver_target = target.clone();
            let spawned = std::thread::Builder::new()
                .name("mux-cloud-stream".into())
                .spawn(move || run_driver(&inner, driver_target, driver));
            if let Err(error) = spawned {
                self.inner
                    .subscriptions
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .remove(&target);
                return Err(CloudError::Unavailable(format!("stream thread: {error}")));
            }
        }
        Ok(reply)
    }

    /// `cloud-conversation-live` (`chief-live-v1`): a subscriber asks the owner for `run.live`
    /// (`run.live.get`), answered to all subscribers; waits while the socket is down.
    pub fn request_live(&self, client: u64, conversation: &str) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        let target = Target::Conversation(conversation.to_string());
        let mut subscriptions =
            self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(subscription) = subscriptions
            .get_mut(&target)
            .filter(|subscription| subscription.clients.contains(&client))
        else {
            return Err(CloudError::daemon_reject(
                "not_subscribed",
                "subscribe to the cloud conversation first",
            ));
        };
        let frame =
            json!({"t": "run.live.get", "type": "run.live.get", "conversation": conversation})
                .to_string();
        if !subscription.outbox.contains(&frame) {
            subscription.outbox.push(frame);
        }
        Ok(subscription.state.reply(&target))
    }

    /// `cloud-conversation-typing` (`cloud-conversation-typing-v1`): an ephemeral owner frame
    /// `typing {on, conversation}` (`onFrame`, conversation-do.ts), off when the socket closes.
    /// Any client may send while one subscribes (Chief brains use two connections), else
    /// `not_subscribed`. Newest wins; resent on reconnect; off when `client` closes.
    pub fn typing(&self, client: u64, conversation: &str, on: bool) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        let target = Target::Conversation(conversation.to_string());
        let mut subscriptions =
            self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(subscription) =
            subscriptions.get_mut(&target).filter(|subscription| !subscription.clients.is_empty())
        else {
            return Err(CloudError::daemon_reject(
                "not_subscribed",
                "subscribe to the cloud conversation first",
            ));
        };
        subscription.typing_by = on.then_some(client);
        queue_typing(subscription, conversation, on);
        Ok(subscription.state.reply(&target))
    }

    /// `cloud-conversation-presence-v1`: the owner's ephemeral
    /// `presence.set {conversation, viewing}` goes out only when whether any
    /// client views changes. Like `typing`: needs a subscriber (else
    /// `not_subscribed`), newest unsent state wins, resent on reconnect, off
    /// when the last viewer leaves.
    pub fn presence(
        &self,
        client: u64,
        conversation: &str,
        viewing: bool,
    ) -> Result<Value, CloudError> {
        require_conversation(conversation)?;
        let target = Target::Conversation(conversation.to_string());
        let mut subscriptions =
            self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(subscription) =
            subscriptions.get_mut(&target).filter(|subscription| !subscription.clients.is_empty())
        else {
            return Err(CloudError::daemon_reject(
                "not_subscribed",
                "subscribe to the cloud conversation first",
            ));
        };
        let was_viewing = !subscription.viewing.is_empty();
        if viewing {
            subscription.viewing.insert(client);
        } else {
            subscription.viewing.remove(&client);
        }
        let now_viewing = !subscription.viewing.is_empty();
        if was_viewing != now_viewing {
            queue_presence(subscription, conversation, viewing);
        }
        Ok(subscription.state.reply(&target))
    }

    /// Re-emits `target`'s socket state after a subscribe reply (events use
    /// another queue; a racing change could beat the reply), then the live
    /// socket's last presence set.
    pub fn announce_state(&self, target: &Target) {
        let _order = self.inner.presence_order.lock().unwrap_or_else(PoisonError::into_inner);
        let events = self
            .inner
            .subscriptions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(target)
            .map(|subscription| {
                // `presence_order` serializes this replay with the socket's end
                // (empty set) and newer owner sets.
                let live = subscription.state.state == "live";
                (subscription.state.event(target), subscription.presence.clone().filter(|_| live))
            });
        if let Some((state, presence)) = events {
            self.inner.emit(state);
            if let Some(presence) = presence {
                self.inner.emit(presence);
            }
        }
    }

    /// Last one out: socket lingers (conversation) or closes.
    pub fn unsubscribe(&self, client: u64, target: &Target) {
        {
            let mut subscriptions =
                self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(subscription) = subscriptions.get_mut(target) {
                if subscription.clients.remove(&client) && subscription.clients.is_empty() {
                    subscription.idle_since = Some(Instant::now());
                }
                stop_viewing(subscription, target, client);
            }
        }
        self.inner.notify();
    }

    /// Ends every interest of a closed connection.
    pub fn client_closed(&self, client: u64) {
        {
            let mut subscriptions =
                self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
            for (target, subscription) in subscriptions.iter_mut() {
                if subscription.clients.remove(&client) && subscription.clients.is_empty() {
                    subscription.idle_since = Some(Instant::now());
                }
                // Off now: others may keep the socket open.
                if subscription.typing_by == Some(client)
                    && let Target::Conversation(conversation) = target
                {
                    subscription.typing_by = None;
                    queue_typing(subscription, conversation, false);
                }
                stop_viewing(subscription, target, client);
            }
        }
        self.inner.notify();
    }

    /// While the verified cmux app (`is_app`) holds the lease, only it gets
    /// cloud events; otherwise every trusted local stream does (headless brain).
    pub fn delivers_to(&self, is_app: bool) -> bool {
        is_app || !self.app_holds_lease()
    }

    /// Whether `target` still has an upstream driver (tests and diagnostics).
    pub fn has_stream(&self, target: &Target) -> bool {
        self.inner.subscriptions.lock().unwrap_or_else(PoisonError::into_inner).contains_key(target)
    }

    /// Stops every driver; used when the daemon exits.
    pub fn shutdown(&self) {
        self.inner.shutdown.store(true, Ordering::SeqCst);
        self.inner.notify();
    }
}

impl Inner {
    fn emit(&self, event: CloudEvent) {
        let sink = self.sink.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Some(sink) = sink {
            sink(event);
        }
    }

    fn notify(&self) {
        *self.signal.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        self.wake.notify_all();
    }

    /// Waits up to `timeout` for a signal newer than `seen`.
    fn wait(&self, seen: u64, timeout: Duration) {
        let guard = self.signal.lock().unwrap_or_else(PoisonError::into_inner);
        if *guard != seen {
            return;
        }
        let _unused = self.wake.wait_timeout_while(guard, timeout, |signal| *signal == seen);
    }

    fn signal_now(&self) -> u64 {
        *self.signal.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The state a socket that has not run yet reports first.
    fn initial_state(&self) -> SocketState {
        let now = (self.options.now_ms)();
        let lease = self.lease.lock().unwrap_or_else(PoisonError::into_inner);
        match &lease.session {
            None => {
                SocketState { state: "disconnected", reason: Some("signed_out"), account: None }
            }
            Some(session) if session.is_expired(now) => SocketState {
                state: "disconnected",
                reason: Some("unauthenticated"),
                account: session.account.clone(),
            },
            Some(session) => {
                SocketState { state: "connecting", reason: None, account: session.account.clone() }
            }
        }
    }

    /// The account of the current lease, expired or not.
    fn lease_account(&self) -> Option<String> {
        self.lease
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .session
            .as_ref()
            .and_then(|session| session.account.clone())
    }

    fn generation(&self) -> u64 {
        self.lease.lock().unwrap_or_else(PoisonError::into_inner).generation
    }

    /// The lease for one call, announcing `expiring` once per lease.
    fn usable_session(&self) -> Result<CloudSession, CloudError> {
        let now = (self.options.now_ms)();
        let (result, event) = {
            let mut lease = self.lease.lock().unwrap_or_else(PoisonError::into_inner);
            match lease.session.clone() {
                None => (
                    Err(CloudError::SignedOut),
                    Some(CloudEvent::SessionNeeded { reason: "missing", expires_at: None }),
                ),
                Some(session) if session.is_expired(now) => (
                    Err(CloudError::SessionExpired),
                    Some(CloudEvent::SessionNeeded {
                        reason: "expired",
                        expires_at: Some(session.expires_at),
                    }),
                ),
                Some(session) => {
                    let event = (session.is_expiring(now) && !lease.expiring_sent).then(|| {
                        lease.expiring_sent = true;
                        CloudEvent::SessionNeeded {
                            reason: "expiring",
                            expires_at: Some(session.expires_at),
                        }
                    });
                    (Ok(session), event)
                }
            }
        };
        if let Some(event) = event {
            self.emit(event);
        }
        result
    }

    /// Socket lease: no `missing` (waits for sign-in); `expiring`/`expired`
    /// once per lease, not per poll.
    fn stream_session(&self) -> Result<CloudSession, &'static str> {
        let now = (self.options.now_ms)();
        let (result, event) = {
            let mut lease = self.lease.lock().unwrap_or_else(PoisonError::into_inner);
            match lease.session.clone() {
                None => (Err("signed_out"), None),
                Some(session) if session.is_expired(now) => {
                    let event = (!lease.expired_sent).then(|| {
                        lease.expired_sent = true;
                        CloudEvent::SessionNeeded {
                            reason: "expired",
                            expires_at: Some(session.expires_at),
                        }
                    });
                    (Err("unauthenticated"), event)
                }
                Some(session) => {
                    let event = (session.is_expiring(now) && !lease.expiring_sent).then(|| {
                        lease.expiring_sent = true;
                        CloudEvent::SessionNeeded {
                            reason: "expiring",
                            expires_at: Some(session.expires_at),
                        }
                    });
                    (Ok(session), event)
                }
            }
        };
        if let Some(event) = event {
            self.emit(event);
        }
        result
    }

    /// Stop `target`'s driver? Drops entries idle past `linger`.
    fn retire(&self, target: &Target) -> bool {
        if self.shutdown.load(Ordering::SeqCst) {
            return true;
        }
        let mut subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(subscription) = subscriptions.get(target) else { return true };
        let expired =
            subscription.idle_since.is_some_and(|since| since.elapsed() >= self.options.linger);
        if subscription.clients.is_empty() && expired {
            subscriptions.remove(target);
            return true;
        }
        false
    }

    /// Idle retire time ≤ `cap`; Unix ms (mirror's clock).
    fn now(&self) -> i64 {
        i64::try_from((self.options.now_ms)()).unwrap_or(i64::MAX)
    }

    fn idle_wait(&self, target: &Target, cap: Duration) -> Duration {
        let subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        match subscriptions.get(target).and_then(|subscription| subscription.idle_since) {
            Some(since) => self.options.linger.saturating_sub(since.elapsed()).min(cap),
            None => cap,
        }
    }

    /// New live socket: resend on typing and viewing (owner ended them).
    fn resend_ephemeral(&self, target: &Target) {
        let Target::Conversation(conversation) = target else { return };
        let mut subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(subscription) = subscriptions.get_mut(target) else { return };
        if subscription.typing_by.is_some() {
            queue_typing(subscription, conversation, true);
        }
        if !subscription.viewing.is_empty() {
            queue_presence(subscription, conversation, true);
        }
    }

    /// Keeps and emits the new owner set (`presence_order`); stale drivers
    /// show nothing.
    fn show_presence(&self, target: &Target, driver: u64, event: CloudEvent) {
        let _order = self.presence_order.lock().unwrap_or_else(PoisonError::into_inner);
        if self.keep_presence(target, driver, Some(event.clone())) == Kept::Mine {
            self.emit(event);
        }
    }

    /// Socket ended: clear the kept set, emit `ended` (`presence_order`). A
    /// replaced driver only empties clients if the replacement showed none.
    fn end_presence(&self, target: &Target, driver: u64, ended: Option<CloudEvent>) {
        let _order = self.presence_order.lock().unwrap_or_else(PoisonError::into_inner);
        if self.keep_presence(target, driver, None) == Kept::Replaced {
            return;
        }
        if let Some(event) = ended {
            self.emit(event);
        }
    }

    /// Keeps `target`'s last set if still `driver`'s (`None`: not live).
    fn keep_presence(&self, target: &Target, driver: u64, presence: Option<CloudEvent>) -> Kept {
        let mut subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        match subscriptions.get_mut(target) {
            Some(subscription) if subscription.driver == driver => {
                subscription.presence = presence;
                Kept::Mine
            }
            Some(subscription) if subscription.presence.is_some() => Kept::Replaced,
            _ => Kept::Gone,
        }
    }

    /// The frames clients asked to send on `target`'s socket, taken.
    fn take_outbox(&self, target: &Target) -> Vec<String> {
        let mut subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        subscriptions.get_mut(target).map(|s| std::mem::take(&mut s.outbox)).unwrap_or_default()
    }

    fn take_resync(&self, target: &Target) -> bool {
        let mut subscriptions = self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner);
        subscriptions.get_mut(target).is_some_and(|s| std::mem::take(&mut s.resync))
    }

    fn remove(&self, target: &Target) {
        self.subscriptions.lock().unwrap_or_else(PoisonError::into_inner).remove(target);
    }
}

/// [`Inner::keep_presence`]'s entry: own, replaced-with-a-set, or
/// neither.
#[derive(Debug, PartialEq, Eq)]
enum Kept {
    Mine,
    Replaced,
    Gone,
}

/// Caches and emits socket state changes.
struct StateReporter<'a> {
    inner: &'a Inner,
    target: Target,
    /// The driver it reports for ([`Subscription::driver`]).
    driver: u64,
    last: Option<SocketState>,
}

impl StateReporter<'_> {
    fn report(&mut self, state: &'static str, reason: Option<&'static str>, account: Option<&str>) {
        let next = SocketState { state, reason, account: account.map(str::to_string) };
        if self.last.as_ref() == Some(&next) {
            return;
        }
        if let Some(subscription) = self
            .inner
            .subscriptions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get_mut(&self.target)
        {
            subscription.state = next.clone();
        }
        self.inner.emit(next.event(&self.target));
        self.last = Some(next);
    }
}

/// How a connection ended.
enum Ended {
    Retired,
    Forbidden,
    /// Reconnect at once (the lease changed).
    Reconnect,
    /// Reconnect after the backoff.
    Dropped,
    /// Wait for a new lease (close code 4401).
    Unauthenticated,
}

/// Outbox keeps only the newest `typing`.
fn queue_typing(subscription: &mut Subscription, conversation: &str, on: bool) {
    subscription.outbox.retain(|frame| {
        !serde_json::from_str::<Value>(frame).is_ok_and(|frame| frame["t"] == "typing")
    });
    subscription
        .outbox
        .push(json!({"t": "typing", "on": on, "conversation": conversation}).to_string());
}

/// Outbox keeps only the newest `presence.set`.
fn queue_presence(subscription: &mut Subscription, conversation: &str, viewing: bool) {
    subscription.outbox.retain(|frame| {
        !serde_json::from_str::<Value>(frame).is_ok_and(|frame| frame["t"] == "presence.set")
    });
    subscription.outbox.push(
        json!({"t": "presence.set", "conversation": conversation, "viewing": viewing}).to_string(),
    );
}

/// Last viewer gone: person stops viewing (socket may stay open).
fn stop_viewing(subscription: &mut Subscription, target: &Target, client: u64) {
    if let Target::Conversation(conversation) = target
        && subscription.viewing.remove(&client)
        && subscription.viewing.is_empty()
    {
        queue_presence(subscription, conversation, false);
    }
}

fn run_driver(inner: &Arc<Inner>, target: Target, driver: u64) {
    let mut stream = StreamState::new(target.clone(), inner.options.snapshot_backoff);
    let mut reporter = StateReporter { inner, target: target.clone(), driver, last: None };
    let mut backoff = inner.options.backoff_min;
    let poll = inner.options.poll;
    loop {
        if inner.retire(&target) {
            break;
        }
        let seen = inner.signal_now();
        let session = match inner.stream_session() {
            Ok(session) => session,
            Err(reason) => {
                reporter.report("disconnected", Some(reason), inner.lease_account().as_deref());
                inner.wait(seen, inner.idle_wait(&target, poll));
                continue;
            }
        };
        let account = session.account.as_deref();
        reporter.report("connecting", None, account);
        let url = session.ws_url(&target.wire_path());
        let wire = inner.backend.connect(&url, session.bearer(), session.client_version.as_deref());
        let ended = match wire {
            Err(ConnectError::Forbidden) => Ended::Forbidden,
            Err(ConnectError::Unauthenticated) => Ended::Unauthenticated,
            Err(ConnectError::Unavailable(_)) => Ended::Dropped,
            Ok(mut wire) => {
                stream.on_connect();
                let ended = pump(
                    inner,
                    &target,
                    &mut stream,
                    &mut reporter,
                    wire.as_mut(),
                    &session,
                    &mut backoff,
                );
                // Only this socket would bring `off`.
                for event in stream.typing_ended() {
                    inner.emit(event.with_account(account));
                }
                // The owner sends who views again only to the next socket.
                inner.end_presence(
                    &target,
                    driver,
                    stream.presence_ended().map(|event| event.with_account(account)),
                );
                ended
            }
        };
        match ended {
            Ended::Retired => break,
            Ended::Forbidden => {
                reporter.report("closed", Some("forbidden"), account);
                inner.remove(&target);
                break;
            }
            Ended::Reconnect => {}
            // Self-hosted, login not admitted: retry after backoff.
            Ended::Unauthenticated if session.is_tailscale() => {
                reporter.report("disconnected", Some("unauthenticated"), account);
                let until = Instant::now() + backoff;
                while Instant::now() < until
                    && inner.generation() == session.generation
                    && !inner.retire(&target)
                {
                    let seen = inner.signal_now();
                    inner.wait(
                        seen,
                        inner.idle_wait(&target, until.saturating_duration_since(Instant::now())),
                    );
                }
                backoff = (backoff * 2).min(inner.options.backoff_max);
            }
            Ended::Unauthenticated => {
                inner.emit(CloudEvent::SessionNeeded {
                    reason: "unauthenticated",
                    expires_at: Some(session.expires_at),
                });
                reporter.report("disconnected", Some("unauthenticated"), account);
                // Only a new lease (or unsubscribe or shutdown) helps.
                while inner.generation() == session.generation && !inner.retire(&target) {
                    let seen = inner.signal_now();
                    inner.wait(seen, inner.idle_wait(&target, poll));
                }
            }
            Ended::Dropped => {
                reporter.report("disconnected", Some("unavailable"), account);
                let until = Instant::now() + backoff;
                while Instant::now() < until
                    && inner.generation() == session.generation
                    && !inner.retire(&target)
                {
                    let seen = inner.signal_now();
                    inner.wait(
                        seen,
                        inner.idle_wait(&target, until.saturating_duration_since(Instant::now())),
                    );
                }
                backoff = (backoff * 2).min(inner.options.backoff_max);
            }
        }
    }
}

fn pump(
    inner: &Inner,
    target: &Target,
    stream: &mut StreamState,
    reporter: &mut StateReporter<'_>,
    wire: &mut dyn CloudWire,
    session: &CloudSession,
    backoff: &mut Duration,
) -> Ended {
    let account = session.account.as_deref();
    loop {
        if inner.retire(target) {
            return Ended::Retired;
        }
        if inner.generation() != session.generation {
            return Ended::Reconnect;
        }
        // Announces `expiring` once per lease while a socket is open.
        if inner.stream_session().is_err() {
            return Ended::Reconnect;
        }
        // Outbox (`run.live.get`, `typing`, `presence.set`) sends once live;
        // failure drops the socket.
        if stream.is_live() {
            for frame in inner.take_outbox(target) {
                if wire.send(&frame).is_err() {
                    return Ended::Dropped;
                }
            }
            if inner.take_resync(target) {
                for action in stream.request_snapshot() {
                    if let StreamAction::Send(frame) = action
                        && wire.send(&frame).is_err()
                    {
                        return Ended::Dropped;
                    }
                }
            }
        }
        let now = inner.now();
        // A snapshot that did not decode is asked for again when its backoff ends.
        for action in stream.snapshot_retry_due(now) {
            if let StreamAction::Send(frame) = action
                && wire.send(&frame).is_err()
            {
                return Ended::Dropped;
            }
        }
        let mut wait = inner.idle_wait(target, inner.options.poll);
        if let Some(at) = stream.snapshot_retry_at() {
            let until = u64::try_from(at.saturating_sub(now)).unwrap_or(0);
            wait = wait.min(Duration::from_millis(until));
        }
        match wire.recv(wait) {
            WireRecv::Idle => {}
            WireRecv::Closed { code: Some(4401) } => return Ended::Unauthenticated,
            WireRecv::Closed { .. } => return Ended::Dropped,
            WireRecv::Text(text) => {
                for action in stream.on_text(&text, inner.now()) {
                    match action {
                        StreamAction::Send(frame) => {
                            if wire.send(&frame).is_err() {
                                return Ended::Dropped;
                            }
                        }
                        StreamAction::Emit(event) => {
                            let event = event.with_account(account);
                            if matches!(event, CloudEvent::Presence { .. }) {
                                inner.show_presence(target, reporter.driver, event);
                            } else {
                                inner.emit(event);
                            }
                        }
                        StreamAction::Live => {
                            reporter.report("live", None, account);
                            inner.resend_ephemeral(target);
                        }
                        StreamAction::Drop => return Ended::Dropped,
                        StreamAction::Forbidden => return Ended::Forbidden,
                    }
                }
                // Reset backoff only on delivered progress and no failing snapshot,
                // so bare welcomes slow down.
                if stream.take_progress() && stream.is_healthy() {
                    *backoff = inner.options.backoff_min;
                }
            }
        }
    }
}

/// Self-host id: `user_…`, 6-80 of `[A-Za-z0-9_.-]`.
fn valid_selfhost_user(user: &str) -> bool {
    (6..=80).contains(&user.len())
        && user.starts_with("user_")
        && user.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
}

#[path = "owner_wire.rs"]
mod owner_wire;
pub use owner_wire::{LeaseBearer, OwnerWire, OwnerWireError};

#[cfg(test)]
#[path = "service_presence_order_tests.rs"]
mod presence_order_tests;

#[cfg(test)]
#[path = "service_egress_tests.rs"]
mod egress_tests;

#[cfg(test)]
#[path = "service_appkv_account_tests.rs"]
mod appkv_account_tests;

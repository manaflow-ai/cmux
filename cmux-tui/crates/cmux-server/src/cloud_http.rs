//! Bounded JSON HTTP for the Cloud machine agent. Synchronous callers run off
//! async executors; an owned runtime cancels requests and bodies on expiry.

use std::sync::{Arc, LazyLock, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant, SystemTime};

use serde_json::Value;
use tokio::sync::watch;

use crate::url_check::check_url;

#[path = "cloud_http_deadline.rs"]
mod deadline;
pub use deadline::RequestDeadline;
#[path = "cloud_http_transport.rs"]
mod transport;
use transport::{Shape, Transport};

/// A request body: JSON, or bytes sent as `application/octet-stream`.
#[derive(Clone, Copy, Debug)]
pub enum Payload<'a> {
    Json(&'a Value),
    Bytes(&'a [u8]),
}

/// One authenticated request whose answer is read as bytes, with its own time and size bounds
/// ([`JsonPoster::request_raw`]): a route that holds its answer back, or one that carries bytes.
#[derive(Clone, Copy, Debug)]
pub struct RawRequest<'a> {
    pub method: &'a str,
    pub url: &'a str,
    pub payload: Option<Payload<'a>>,
    pub bearer: Option<&'a str>,
    pub headers: &'a [(&'a str, &'a str)],
    /// The whole request, its answer's body included, takes at most this long.
    pub within: Duration,
    /// The most bytes its answer's body may have.
    pub limit: usize,
}

/// A bounded Cloud response: its status, its `Retry-After` (at most 64
/// bytes, as sent) and its body (at most 1 MiB, or a raw request's own limit).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    pub status: u16,
    pub retry_after: Option<String>,
    pub bytes: Vec<u8>,
}

/// One poster's pool: its transport and that transport's idle keep-alive connections.
type Slot = Arc<Mutex<Option<Transport>>>;

pub struct JsonPoster {
    transport: Slot,
    allow_http: bool,
    network: watch::Receiver<u64>,
    gate: &'static Gate,
}

/// The guest's half of a pause (paused-vm-wake, cmux-platform's pre-pause step): Freestyle resumes a paused VM on
/// any inbound packet, and a pooled keep-alive's far-end close or a held request's late answer is one (wake_sockets
/// on cloud-wake-echo run 46233666118: `lastrcv` 4-20 ms before each wake, on the guest's own `:443` sockets). Told a
/// pause is coming, every poster's idle pool is closed now, while the guest still runs, so the far end's FIN and ACK
/// land before the pause; every request in flight fails at once; and until the resume (or the bound, so a pause that
/// never lands does not leave the host offline) no request opens a connection.
pub struct Gate {
    /// The quiet lasts until this wall-clock time: a guest's monotonic clock stands still while it is paused, so
    /// a long pause whose `Resumed` is late still ends the quiet at once. `None` when the machine is not pausing.
    quiet_until: Mutex<Option<SystemTime>>,
    /// Every live poster's pool, to close at a pause.
    pools: Mutex<Vec<Weak<Mutex<Option<Transport>>>>>,
}

impl Gate {
    pub const fn new() -> Gate {
        Gate { quiet_until: Mutex::new(None), pools: Mutex::new(Vec::new()) }
    }

    fn register(&self, slot: &Slot) {
        let mut pools = self.pools.lock().unwrap_or_else(PoisonError::into_inner);
        pools.retain(|pool| pool.strong_count() > 0);
        pools.push(Arc::downgrade(slot));
    }

    /// A pause is coming: see [`Gate`]. `network` is the address-change watch every request in flight selects on.
    /// Returns how many idle pools it closed.
    pub fn pausing(&self, network: &watch::Sender<u64>, bound: Duration) -> usize {
        *self.quiet_until.lock().unwrap_or_else(PoisonError::into_inner) =
            SystemTime::now().checked_add(bound);
        network.send_modify(|changes| *changes = changes.wrapping_add(1));
        let pools: Vec<_> = {
            let mut pools = self.pools.lock().unwrap_or_else(PoisonError::into_inner);
            pools.retain(|pool| pool.strong_count() > 0);
            pools.iter().filter_map(Weak::upgrade).collect()
        };
        let mut closed: usize = 0;
        for slot in pools {
            // A pool in use belongs to a request in flight: the bump above fails it, and it stops its own transport.
            if let Ok(mut slot) = slot.try_lock()
                && let Some(transport) = slot.take()
            {
                transport.stop();
                closed = closed.saturating_add(1);
            }
        }
        closed
    }

    /// The machine resumed: requests go out again, each on a fresh connection.
    pub fn resumed(&self) {
        *self.quiet_until.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// Whether a request now would wake the machine mid-pause.
    pub fn quiet(&self) -> bool {
        let mut until = self.quiet_until.lock().unwrap_or_else(PoisonError::into_inner);
        match *until {
            Some(at) if SystemTime::now() < at => true,
            Some(_) => {
                *until = None;
                false
            }
            None => false,
        }
    }
}

impl Default for Gate {
    fn default() -> Self {
        Gate::new()
    }
}

/// The machine's pause gate; see [`pausing`].
static PAUSE: Gate = Gate::new();

/// The longest a pause's quiet lasts with no resume: the platform's pause lands within seconds of its pre-pause step,
/// and a pause that never lands must not leave the host offline.
pub const PAUSE_QUIET_MAX: Duration = Duration::from_secs(60);

/// A pause is coming ([`Gate`]): every poster's idle connection is closed now, every request in flight fails, and no
/// request goes out until [`resumed`] or `bound` (at most [`PAUSE_QUIET_MAX`]). Returns how many idle pools it closed.
pub fn pausing(bound: Duration) -> usize {
    PAUSE.pausing(&NETWORK, bound.min(PAUSE_QUIET_MAX))
}

/// [`pausing`] for the longest quiet: a plain `fn()` for a hook (cmux-host's Auto mode socket hears the platform's
/// pre-pause `{"pausing":true}`).
pub fn pausing_now() {
    let _ = pausing(PAUSE_QUIET_MAX);
}

/// The machine resumed: the pause's quiet ends.
pub fn resumed() {
    PAUSE.resumed();
}

/// Counts the machine's address changes; see [`network_changed`].
static NETWORK: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::Sender::new(0));

/// The machine's addresses changed (a late network attach, a resume onto another host). A connection opened before
/// can be dead with nothing saying so, and a request on it hangs to its 20 s bound. Every poster's request in flight
/// fails at once, so its caller retries, and every pooled connection is dropped before its next request.
pub fn network_changed() {
    NETWORK.send_modify(|changes| *changes = changes.wrapping_add(1));
}

/// How many times the addresses changed so far: an attempt that failed after the count moved failed on the change,
/// and its retry can go at once.
pub fn network_changes() -> u64 {
    *NETWORK.borrow()
}

#[cfg(test)]
#[path = "cloud_http_tests.rs"]
mod tests;

#[cfg(all(test, any(target_os = "linux", target_vendor = "apple")))]
#[path = "cloud_http_elapsed_tests.rs"]
mod elapsed_tests;

impl JsonPoster {
    pub fn new() -> Result<JsonPoster, String> {
        JsonPoster::build(false)
    }

    /// Also accepts `http://`. Tests only.
    pub fn allowing_http() -> Result<JsonPoster, String> {
        JsonPoster::build(true)
    }

    fn build(allow_http: bool) -> Result<JsonPoster, String> {
        JsonPoster::watching(allow_http, NETWORK.subscribe(), &PAUSE)
    }

    /// Watches `network` and `gate` instead of the machine's. Tests only.
    #[cfg(test)]
    pub(crate) fn allowing_http_gated(
        network: &watch::Sender<u64>,
        gate: &'static Gate,
    ) -> Result<JsonPoster, String> {
        JsonPoster::watching(true, network.subscribe(), gate)
    }

    /// Watches `network` instead of the machine's address changes. Tests only.
    #[cfg(test)]
    pub(crate) fn allowing_http_on(network: &watch::Sender<u64>) -> Result<JsonPoster, String> {
        JsonPoster::watching(true, network.subscribe(), &PAUSE)
    }

    /// A poster like this one with a pool of its own: a request on it never
    /// queues behind one in flight on this poster.
    pub fn twin(&self) -> Result<JsonPoster, String> {
        JsonPoster::watching(self.allow_http, self.network.clone(), self.gate)
    }

    fn watching(
        allow_http: bool,
        network: watch::Receiver<u64>,
        gate: &'static Gate,
    ) -> Result<JsonPoster, String> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let epoch = *network.borrow();
        let transport = Transport::new(allow_http, epoch)?;
        let transport = Arc::new(Mutex::new(Some(transport)));
        gate.register(&transport);
        Ok(JsonPoster { transport, allow_http, network, gate })
    }

    /// An authenticated JSON GET with POST's HTTPS, size and 20 s bounds; a
    /// body that is not JSON reads as `{}`. Unlike
    /// [`JsonPoster::request_with_deadline`], this may carry a bearer: it is
    /// for the authenticated platform API, not policy or keyset reads.
    pub fn get(&self, url: &str, bearer: Option<&str>) -> Result<(u16, Value), String> {
        self.send("GET", url, None, bearer)
    }

    /// One authenticated platform API request with `method` (`GET`, `PUT`,
    /// ...) and an optional JSON body, under GET's bounds and as
    /// [`JsonPoster::post`] answers it.
    pub fn send(
        &self,
        method: &str,
        url: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
    ) -> Result<(u16, Value), String> {
        self.send_with_headers(method, url, body, bearer, &[])
    }

    /// [`JsonPoster::send`] with extra request headers (an `Idempotency-Key`).
    pub fn send_with_headers(
        &self,
        method: &str,
        url: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
        headers: &[(&str, &str)],
    ) -> Result<(u16, Value), String> {
        check_url(url, self.allow_http).map_err(|e| e.to_string())?;
        let verb = reqwest::Method::from_bytes(method.as_bytes())
            .map_err(|_| format!("bad method {method}"))?;
        let until = Instant::now()
            .checked_add(Duration::from_secs(20))
            .ok_or("Cloud request unavailable")?;
        let deadline = RequestDeadline::from_active(until).ok_or("Cloud request unavailable")?;
        let Response { status, bytes, .. } =
            self.transport_request(verb, url, Shape::json(body), bearer, headers, &deadline)?;
        let parsed =
            serde_json::from_slice(&bytes).unwrap_or_else(|_| Value::Object(Default::default()));
        Ok((status, parsed))
    }

    /// One authenticated platform API request whose answer comes back as it was sent: the
    /// status and the body's bytes, at most `request.limit` of them, within `request.within`.
    /// HTTPS only and no redirects, as every request here. Errors name neither the URL nor a
    /// body.
    pub fn request_raw(&self, request: &RawRequest<'_>) -> Result<Response, String> {
        check_url(request.url, self.allow_http).map_err(|_| "Cloud request unavailable")?;
        let verb = reqwest::Method::from_bytes(request.method.as_bytes())
            .map_err(|_| "Cloud request unavailable")?;
        let deadline = Instant::now()
            .checked_add(request.within)
            .and_then(RequestDeadline::from_active)
            .ok_or("Cloud request unavailable")?;
        let shape = Shape { payload: request.payload, limit: request.limit };
        self.transport_request(verb, request.url, shape, request.bearer, request.headers, &deadline)
    }

    /// `(status, body)`; a body that is not JSON reads as `{}`.
    pub fn post(
        &self,
        url: &str,
        body: &Value,
        bearer: Option<&str>,
    ) -> Result<(u16, Value), String> {
        let until = Instant::now()
            .checked_add(Duration::from_secs(20))
            .ok_or("Cloud request unavailable")?;
        let (status, bytes) = self.request_until(url, Some(body), bearer, until)?;
        let parsed =
            serde_json::from_slice(&bytes).unwrap_or_else(|_| Value::Object(Default::default()));
        Ok((status, parsed))
    }

    /// An authenticated POST without a request body. The carrier-ticket
    /// route distinguishes no body from the JSON object `{}`.
    pub fn post_empty(&self, url: &str, bearer: Option<&str>) -> Result<(u16, Value), String> {
        self.send("POST", url, None, bearer)
    }

    /// One original budget through authentication, policy and keyset reads.
    /// GETs never carry credentials. Errors contain neither URLs nor bodies.
    pub fn request_with_deadline(
        &self,
        url: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
        deadline: &RequestDeadline,
    ) -> Result<(u16, Vec<u8>), String> {
        self.request_with_deadline_headers(url, body, bearer, deadline)
            .map(|response| (response.status, response.bytes))
    }

    /// [`Self::request_with_deadline`], with the response's `Retry-After`.
    pub fn request_with_deadline_headers(
        &self,
        url: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
        deadline: &RequestDeadline,
    ) -> Result<Response, String> {
        check_url(url, self.allow_http).map_err(|_| "Cloud request unavailable")?;
        deadline.remaining().ok_or("Cloud request unavailable")?;
        if body.is_none() && bearer.is_some() {
            return Err("Cloud request unavailable".into());
        }
        let method = if body.is_some() { reqwest::Method::POST } else { reqwest::Method::GET };
        self.transport_request(method, url, Shape::json(body), bearer, &[], deadline)
    }

    fn transport_request(
        &self,
        method: reqwest::Method,
        url: &str,
        body: Shape<'_>,
        bearer: Option<&str>,
        headers: &[(&str, &str)],
        deadline: &RequestDeadline,
    ) -> Result<Response, String> {
        // Mid-pause a connection's far end would answer into the paused guest and wake it: nothing goes out.
        if self.gate.quiet() {
            return Err("Cloud request unavailable (pausing)".into());
        }
        // This synchronous owner is serial. Contention cannot queue a request
        // beyond its original budget.
        let mut slot = self.transport.try_lock().map_err(|_| "Cloud transport unavailable")?;
        let mut network = self.network.clone();
        let epoch = *network.borrow_and_update();
        // A pool from before the latest address change may hold a dead connection.
        if slot.as_ref().is_some_and(|transport| transport.epoch() != epoch)
            && let Some(stale) = slot.take()
        {
            stale.stop();
        }
        if slot.is_none() {
            *slot = Some(Transport::new(self.allow_http, epoch)?);
        }
        let result = slot.as_ref().ok_or("Cloud transport unavailable")?.request(
            method,
            url,
            body,
            transport::Sign { bearer, headers },
            deadline,
            &mut network,
        );
        if result.is_err()
            && let Some(transport) = slot.take()
        {
            // Dropping only the request future can leave a suspended connection
            // driver in this current-thread runtime. Stop it before returning.
            transport.stop();
        }
        result
    }

    /// Drops the pooled connection, so the next request dials a fresh one. After a pause the pool's connection is
    /// dead and nothing says so: a request on it would hang to its 20 s bound. A request in flight keeps its
    /// transport, and drops it itself if it fails.
    pub fn reset(&self) {
        if let Ok(mut slot) = self.transport.try_lock()
            && let Some(transport) = slot.take()
        {
            transport.stop();
        }
    }

    /// Compatibility for callers with an active-clock absolute deadline.
    pub fn request_until(
        &self,
        url: &str,
        body: Option<&Value>,
        bearer: Option<&str>,
        deadline: Instant,
    ) -> Result<(u16, Vec<u8>), String> {
        let deadline = RequestDeadline::from_active(deadline).ok_or("Cloud request unavailable")?;
        self.request_with_deadline(url, body, bearer, &deadline)
    }
}

impl Drop for JsonPoster {
    fn drop(&mut self) {
        let mut slot = self.transport.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(transport) = slot.take() {
            transport.stop();
        }
    }
}

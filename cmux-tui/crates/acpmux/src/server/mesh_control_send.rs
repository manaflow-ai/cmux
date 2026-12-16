//! The local socket's mesh lifecycle enqueue/receipt endpoint. A remote connection may not
//! borrow this daemon's allowlisted identity to control a third daemon.

use super::*;
use crate::mesh::{HubError, Sender};
use crate::mesh_control::{Command, ControlRequest, MeshControlRelay, Recipient};
use std::time::Duration;

fn recipient(value: &Value) -> Result<Recipient, RpcError> {
    let object =
        value.as_object().ok_or_else(|| RpcError::invalid_params("to must be an object"))?;
    let field = |name| object.get(name).and_then(Value::as_str).map(str::to_owned);
    match (field("sessionId"), field("name"), field("host"), field("daemonId"), object.len()) {
        (Some(session_id), None, None, None, 1) => Ok(Recipient::Session { session_id }),
        (None, Some(name), None, None, 1) => Ok(Recipient::Name { name, host: None }),
        (None, Some(name), Some(host), None, 2) => Ok(Recipient::Name { name, host: Some(host) }),
        (None, None, Some(host), None, 1) => Ok(Recipient::Host { host }),
        (None, None, None, Some(daemon_id), 1) => Ok(Recipient::Daemon { daemon_id }),
        _ => Err(RpcError::invalid_params("to must name one exact mesh recipient")),
    }
}

/// A start's `session/new` params, stamped with `answer`, this Mac's answer to cmux's tools: the
/// chat there follows it, never the caller's (`hub/cmux_tools_answer.rs`), as a `session/new`
/// forwarded to a peer does.
fn start_params(params: &Value, answer: &str) -> Result<serde_json::Map<String, Value>, RpcError> {
    let mut start = Value::Object(
        params
            .as_object()
            .cloned()
            .ok_or_else(|| RpcError::invalid_params("start requires params"))?,
    );
    crate::hub::cmux_tools_answer::stamp(&mut start, answer);
    match start {
        Value::Object(params) => Ok(params),
        _ => Err(RpcError::internal("start params are not an object")),
    }
}

fn error(error: HubError) -> RpcError {
    let code = error.code.as_deref().unwrap_or("mesh.unavailable");
    let mut data = json!({
        // A hub's 5xx or 429 passes too, as `mesh_retry::transient` says.
        "reason": code, "retryable": crate::mesh_retry::transient(&error, false),
    });
    // Only an ambiguous name has candidates; a `null` there read as "no machine fit"
    // (2026-11-29, `new --machine auto`).
    if let Some(candidates) = error.candidates {
        data.set("candidates", candidates);
    }
    RpcError::new(-32000, error.message.clone()).with_data(data)
}

/// What a `new` through the hub asked for: the machine it named, or `auto` and the pick's
/// choice (`autoPlace`, `cli/place.rs`). Read before the meta is stripped for the peer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Asked {
    pub(super) host: String,
    pub(super) auto: bool,
}

impl Asked {
    pub(super) fn of(params: &Value, host: &str) -> Self {
        let auto = params.pointer("/_meta/acpmux/autoPlace").and_then(Value::as_bool) == Some(true);
        Self { host: host.to_owned(), auto }
    }

    /// The field and value it matched on, worded as `dead_letters::asked_as` words a send's
    /// target (`machine `X``), so a refusal names what was asked for one way everywhere.
    fn asked_as(&self) -> String {
        if self.auto {
            format!("machine `auto` (the pick chose `{}`)", self.host)
        } else {
            format!("machine `{}`", self.host)
        }
    }

    fn json(&self) -> Value {
        if self.auto {
            json!({"machine": "auto", "picked": self.host})
        } else {
            json!({"machine": self.host})
        }
    }
}

/// A start through the hub that the hub did not pass on, worded so a caller can act: what was
/// asked (`asked`, `askedAs`), what it matched on (`matched`: a machine the mesh book reaches
/// only through the hub), why it failed, whether that is the team's hub and not the machine
/// (`teamWide`), and what would have taken it (`wouldTake`). Before, a hub outage read
/// `{"reason":"mesh.unavailable","retryable":true,"candidates":null}` and named nothing, for a
/// machine `machine ls` listed as connected (2026-11-29, four `new`s from a coordinator).
pub(super) fn start_error(e: HubError, asked: &Asked) -> RpcError {
    let host = asked.host.as_str();
    let code = e.code.clone().unwrap_or_else(|| "mesh.unavailable".to_owned());
    // The hub lists no machine `host` (`mesh.unknown_recipient`): the census listed it, but the
    // hub routes only to a machine a heartbeat listed, so a paused, restarting or between-beats
    // machine reads as unknown for a while (EAGAIN, as the outbox treats it), never as the
    // host's refusal. An automatic `new` moves on to the next candidate (`place::try_next`), and
    // the same `new` again leaves `host` out of the pick, so it is retryable. Before, it read
    // `retryable: false` with `candidates: null`, and a caller that trusted it stopped while
    // naming any idle listed machine worked (2026-11-29 10:14Z, fs-agent-lane-59).
    let unlisted = code == crate::place::HUB_UNLISTED;
    let retryable = unlisted || crate::mesh_retry::transient(&e, false);
    // A failure that passes (a 5xx, a 429, no answer) is the hub's: `host` was never asked, and
    // every machine reached only through the hub fails the same way until it answers.
    let team_wide = retryable && !unlisted;
    let matched = format!(
        "`{host}` is reached only through the mesh hub (`via: hub` in `acpmux machine ls`), so \
         the start went to the hub's start control for it"
    );
    let why = if team_wide {
        format!(
            "the mesh hub failed before it passed the start to `{host}` ({}); this is the team's \
             hub, not `{host}`: every machine reached only through it fails the same way until \
             it answers",
            e.message
        )
    } else if unlisted {
        format!(
            "the mesh hub lists no machine `{host}` right now ({code}: paused, restarting or \
             between heartbeats), so it never passed the start on; `{host}` did not refuse it"
        )
    } else {
        format!("the mesh hub refused the start for `{host}` ({code}): {}", e.message)
    };
    let mut would_take = vec![
        "`--machine local` (this machine)".to_owned(),
        "a machine linked directly (an `acpmux machine ls` row without `via: hub`)".to_owned(),
    ];
    if team_wide {
        would_take.push("this same `new` once the hub answers (it is retryable)".to_owned());
    }
    if unlisted {
        would_take.push(format!(
            "another connected machine by name (`acpmux machine ls`), or this same `new` \
             (the pick now leaves `{host}` out)"
        ));
    }
    let message = format!(
        "not started on {host}: {why}. Asked for {}; would take it: {}",
        asked.asked_as(),
        would_take.join(", ")
    );
    let mut data = json!({
        "reason": code, "peer": host, "via": "hub", "route": "hub",
        "asked": asked.json(), "askedAs": asked.asked_as(), "matched": matched, "why": why,
        "teamWide": team_wide, "wouldTake": would_take, "retryable": retryable,
    });
    if unlisted {
        data.set("hubListed", json!(false));
    }
    if let Some(status) = e.status {
        data.set("hubStatus", json!(status));
    }
    if let Some(candidates) = e.candidates {
        data.set("candidates", candidates);
    }
    RpcError::new(-32000, message).with_data(data)
}

/// Mesh controls come from this daemon's own local socket, never from a remote-controlled turn.
fn local_only(hub: &Hub, conn: &Conn) -> Result<(), RpcError> {
    if conn.origin != Origin::Local || conn.auth != ConnAuth::LocalSocket {
        return Err(RpcError::new(-32003, "mesh controls require this daemon's local socket")
            .with_data(json!({"reason": "mesh.local_only"})));
    }
    no_remote_caller(hub, conn)
}

/// Whether a `session/new` for a machine only the mesh hub reaches starts there through the
/// hub's start control (`start_through_hub`): from this daemon's own socket, as `acpmux session
/// start --machine` does, or from the app's pane, its "New Agent Chat on" a machine. The app's
/// start goes on marked `via: "app"` (`remote_guard::mark_forwarded`), so the daemon there holds
/// it to the folder-trust gate as a peer's forward of the app's start (`trust_gate::gated`).
/// Before, the app's pick of such a machine was refused as no peer (cmux#57593). A Web client,
/// a peer's forward and a gated start on the local socket (the phone's) still are.
pub(super) fn hub_start_admits(origin: Origin, auth: ConnAuth, params: &Value) -> bool {
    match origin {
        Origin::Local => auth == ConnAuth::LocalSocket && !super::trust_gate::gated(origin, params),
        // The app's pane, or a paired phone with Full access on (`pairing.rs` `origin_of`).
        Origin::LocalApp => matches!(auth, ConnAuth::LocalApp | ConnAuth::Device),
        Origin::Web | Origin::Peer => false,
    }
}

/// A start through the hub: one `hub_start_admits` lets through, from no remote-controlled turn.
fn start_admitted(hub: &Hub, conn: &Conn, params: &Value) -> Result<(), RpcError> {
    if !hub_start_admits(conn.origin, conn.auth, params) {
        return Err(RpcError::new(
            -32003,
            "a start through the mesh hub comes from this daemon's local socket or the app",
        )
        .with_data(json!({"reason": "mesh.local_only"})));
    }
    no_remote_caller(hub, conn)
}

fn no_remote_caller(hub: &Hub, conn: &Conn) -> Result<(), RpcError> {
    if let Some(caller) = conn.caller() {
        let caller = hub.resolve(caller)?;
        // This existing check detects both the current and last remote-controlled turn.
        if hub.subsession_attach_check(&caller).is_err() {
            return Err(RpcError::new(
                -32003,
                "a remote-controlled session cannot forward mesh controls",
            )
            .with_data(json!({"reason": "mesh.local_only"})));
        }
    }
    Ok(())
}

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
) -> Result<Value, RpcError> {
    local_only(hub, conn)?;
    let mesh =
        hub.mesh.get().ok_or_else(|| RpcError::new(-32000, "mesh relay is not configured"))?;
    if let Some(id) = params.get("receipt").and_then(Value::as_str) {
        if !crate::mesh::is_message_id(id) {
            return Err(RpcError::invalid_params("invalid mesh receipt id"));
        }
        return serde_json::to_value(mesh.receipt(id).await.map_err(error)?)
            .map_err(|e| RpcError::internal(e.to_string()));
    }
    let to = recipient(&params["to"])?;
    let command = match params["op"].as_str() {
        Some("start") => {
            let start = start_params(
                &params["params"],
                crate::hub::cmux_tools_answer::here_for(
                    crate::user_settings::text().as_deref(),
                    &params["params"],
                ),
            )?;
            // The person's start level, or a full-access caller's, as a start through an ssh
            // peer carries it (`hub/full_access_children.rs`): the machine serves the relay as a
            // peer daemon, so without it every such chat started asking there (hq#11835 row 4).
            let mut start = Value::Object(start);
            // A nested start has the same authority as session/new. The outer mesh method
            // must not let an asking agent name a wider policy on another machine.
            hub.person_check(
                conn.is_person(),
                false,
                conn.caller(),
                true,
                method::SESSION_NEW,
                &start,
            )
            .await?;
            let person = super::requests::person_start(conn, &start);
            hub.forward_start_policy(person, conn.caller(), &mut start).await;
            let Value::Object(params) = start else {
                return Err(RpcError::invalid_params("start requires params"));
            };
            Command::Start { params }
        }
        Some("resume") => Command::Resume,
        Some("stop") => Command::Stop,
        _ => return Err(RpcError::invalid_params("op must be start, resume or stop")),
    };
    let key = params["idempotencyKey"]
        .as_str()
        .ok_or_else(|| RpcError::invalid_params("idempotencyKey is required"))?;
    let request = ControlRequest::new(to, command, key.to_owned())
        .map_err(|e| RpcError::invalid_params(e.to_string()))?;
    let sender = Sender {
        name: conn.caller().map(|id| hub.session_name(id)),
        session_id: conn.caller().map(str::to_owned),
        host: Some(crate::pairing::mesh_host()),
        ..Sender::default()
    };
    let relay = MeshControlRelay::new(mesh.clone(), sender);
    let receipt = crate::mesh_control::submit(&relay, &request).await.map_err(error)?;
    let mut reply = serde_json::to_value(receipt).map_err(|e| RpcError::internal(e.to_string()))?;
    if let Some(reply) = reply.as_object_mut() {
        reply.insert("idempotencyKey".into(), json!(key));
    }
    Ok(reply)
}

/// How long a `new` started through the hub waits for the machine there to say it started.
// timeout: the start's receipt is kept; the caller reads it with `acpmux session receipt ID`.
const START_WAIT: Duration = Duration::from_secs(120);

/// A `session/new` for `host`, a machine only the mesh hub reaches (`hub/mesh_book.rs`): sent as
/// the hub's start control, as `acpmux session start NAME --machine HOST` sends it, and answered
/// as a peer's start is (`sessionId`, `peer`), with `via: "hub"`, once that machine started it.
/// Before, a placed `new` there was refused as no peer (a lane VM, 2026-11-24: every
/// fleet host was hub-only). Its prompts then go through the hub (`mesh_read.rs` `prompt`).
pub(super) async fn start_through_hub(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
    host: &str,
) -> Result<Value, RpcError> {
    let started = start_through(hub, conn, params, host).await;
    // A host that refuses starts leaves `machine pick` for a while (`placement/reach.rs`).
    crate::placement::reach::note_start_outcome(host, started.as_ref().err());
    started
}

async fn start_through(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
    host: &str,
) -> Result<Value, RpcError> {
    start_admitted(hub, conn, params)?;
    let mesh =
        hub.mesh.get().ok_or_else(|| RpcError::new(-32000, "mesh relay is not configured"))?;
    let asked = Asked::of(params, host);
    let mut p = params.clone();
    super::peer_forward::strip_new_meta(&mut p);
    // The app's start is held to the folder-trust gate there, as a direct peer holds it.
    if conn.origin == Origin::LocalApp {
        super::remote_guard::mark_forwarded(conn.origin, conn.auth, params, &mut p);
    }
    let meta = p.pointer("/_meta/acpmux");
    // A create key that fits the hub's key keeps a resent `new` from starting a second chat.
    let name = meta.and_then(|m| m.get("name")).and_then(Value::as_str).map(str::to_owned);
    // A named start that last failed in a way that may pass is resent with its key, so the hub
    // answers with that start's message and session, not a second chat (`unsettled`).
    let slot = name.as_deref().map(|n| unsettled::Slot::new(conn.caller(), host, n));
    // While it runs, a send to that name is kept for it, not refused as no session
    // (`send_check::route`); a start the machine refuses fails those sends now (`starting`).
    let _starting = name.as_deref().map(|n| starting::Start::new(host, n));
    let key = slot
        .as_ref()
        .and_then(unsettled::Slot::key)
        .or_else(|| {
            crate::hub::create_key::requested(meta)
                .ok()
                .flatten()
                .filter(|k| k.len() >= 8)
                .map(|k| format!("new:{k}"))
        })
        .unwrap_or_else(|| uuid::Uuid::now_v7().to_string());
    let answer =
        crate::hub::cmux_tools_answer::here_for(crate::user_settings::text().as_deref(), &p);
    let mut start = Value::Object(start_params(&p, answer)?);
    let person = super::requests::person_start(conn, params);
    hub.forward_start_policy(person, conn.caller(), &mut start).await;
    let Value::Object(start) = start else {
        return Err(RpcError::invalid_params("start requires params"));
    };
    let to = Recipient::Host { host: host.to_owned() };
    let request = ControlRequest::new(to, Command::Start { params: start }, key.clone())
        .map_err(|e| RpcError::invalid_params(e.to_string()))?;
    let sender = Sender {
        name: conn.caller().map(|id| hub.session_name(id)),
        session_id: conn.caller().map(str::to_owned),
        host: Some(crate::pairing::mesh_host()),
        ..Sender::default()
    };
    let relay = MeshControlRelay::new(mesh.clone(), sender);
    let until = tokio::time::Instant::now() + START_WAIT;
    let started = async {
        // The keyed send is safe to post again: the hub answers a resend with the same message.
        let receipt = crate::mesh_retry::ride_out(false, until, || {
            crate::mesh_control::submit(&relay, &request)
        })
        .await
        .map_err(|e| start_error(e, &asked))?;
        let receipt = settled(mesh.as_ref(), receipt, until, &asked).await?;
        check_inference_support(&receipt, host, meta)?;
        started(receipt, host, name.as_deref(), &key)
    }
    .await;
    if let Some(slot) = &slot {
        slot.note(&key, &started);
    }
    if let (Err(e), Some(name)) = (&started, name.as_deref()) {
        starting::refused(hub, host, name, e);
    }
    let started = started?;
    if let Some(id) = started.get("sessionId").and_then(Value::as_str) {
        hub.note_created_remote(host, id, name.as_deref());
    }
    Ok(started)
}

/// `receipt`, waited on through the hub until it is delivered, refused or expired, or `until`
/// passes.
///
/// A hub that fails to answer for a while (a 503 `mesh.unavailable`) is asked again until
/// `until`: the start may already be running there, so one failed read is not its answer.
/// Before, the first failed read failed the `new` although the session started (a lane host,
/// 2026-11-28: a caller's retries left 8 idle duplicates).
async fn settled(
    mesh: &dyn crate::mesh::MeshHub,
    mut receipt: crate::mesh::Receipt,
    until: tokio::time::Instant,
    asked: &Asked,
) -> Result<crate::mesh::Receipt, RpcError> {
    while !matches!(receipt.state.as_str(), "delivered" | "refused" | "expired") {
        let left = until.saturating_duration_since(tokio::time::Instant::now());
        if left.is_zero() {
            break;
        }
        let id = receipt.message_id.clone();
        let read = crate::mesh_retry::ride_out(false, until, || {
            let left = until.saturating_duration_since(tokio::time::Instant::now());
            mesh.answer(&id, left.min(Duration::from_secs(25)))
        })
        .await;
        match read {
            Ok(next) => receipt = next,
            // Out of time with the start unanswered: say it is pending, with its message id.
            Err(e) if crate::mesh_retry::transient(&e, false) => break,
            Err(e) => return Err(start_error(e, asked)),
        }
    }
    Ok(receipt)
}

/// Named starts through the hub running now, and what a refused one does to the sends that
/// waited for it. A `new` that answered `starting` (lane-b, 2026-11-29: `{"name":
/// "cmux-hosted-full-base-red","starting":true}`) left two sends to that name queued; the hub
/// refused each as `mesh.unknown_recipient` for 9 minutes, then each bounced as "unknown
/// recipient", which named neither the start nor why it never came.
pub(crate) mod starting {
    use super::*;
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};

    fn book() -> &'static Mutex<HashMap<(String, String), usize>> {
        static BOOK: OnceLock<Mutex<HashMap<(String, String), usize>>> = OnceLock::new();
        BOOK.get_or_init(Default::default)
    }

    /// One start of `host`'s session `name` that has not answered yet; dropped when it does.
    pub(crate) struct Start((String, String));

    impl Start {
        pub(crate) fn new(host: &str, name: &str) -> Self {
            let key = (host.to_owned(), name.to_owned());
            *book().lock().unwrap_or_else(|e| e.into_inner()).entry(key.clone()).or_default() += 1;
            Self(key)
        }
    }

    impl Drop for Start {
        fn drop(&mut self) {
            let mut book = book().lock().unwrap_or_else(|e| e.into_inner());
            if let Some(n) = book.get_mut(&self.0) {
                *n -= 1;
                if *n == 0 {
                    book.remove(&self.0);
                }
            }
        }
    }

    /// Whether `target` (`NAME` or `HOST/NAME`) names a session a start here is starting now.
    pub(crate) fn pending(target: &str) -> bool {
        let book = book().lock().unwrap_or_else(|e| e.into_inner());
        book.keys().any(|key| matches(key, target))
    }

    fn matches((host, name): &(String, String), target: &str) -> bool {
        target == name
            || target.split_once('/').is_some_and(|(h, n)| h == host.as_str() && n == name)
    }

    /// The start of `host`'s `name` ended with `e`. A failure (not a start still pending, which
    /// may come up yet) fails every unsettled send to that name now with the start's reason:
    /// each bounces once, saying why, instead of 9 minutes of `unknown_recipient`.
    pub(crate) fn refused(hub: &Hub, host: &str, name: &str, e: &RpcError) {
        // A start the machine has not answered yet may still bring it. Any other failure,
        // retryable or not, started nothing: a `new` again is a start of its own, and the sends
        // kept for this one say why they never arrived.
        let reason = e.data.as_ref().and_then(|d| d.get("reason")).and_then(Value::as_str);
        if reason == Some("mesh.start_pending") {
            return;
        }
        // Another start of the same name still runs: its answer decides.
        if still_running(host, name) {
            return;
        }
        let key = (host.to_owned(), name.to_owned());
        let failed = hub.outbox.fail_unsettled_to(
            |t| matches(&key, t),
            &format!("its session {host}/{name} was never started: {}", e.message),
        );
        if !failed.is_empty() {
            tracing::warn!(host, name, deliveries = failed.len(), "start refused: sends failed");
        }
    }

    /// More than this caller's own start of `host`'s `name` is running.
    fn still_running(host: &str, name: &str) -> bool {
        let book = book().lock().unwrap_or_else(|e| e.into_inner());
        book.get(&(host.to_owned(), name.to_owned())).is_some_and(|n| *n > 1)
    }
}

/// The keys of named starts through the hub that did not settle, so a `new` sent again for the
/// same caller, machine and name resends that start rather than starting another chat. A start
/// that settled (started or refused) leaves; a key is kept [`unsettled::KEPT`] at most.
mod unsettled {
    use super::*;
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};
    use std::time::Instant;

    /// How long a start that did not settle is resent rather than started again.
    // timeout: past it a `new` is a new start; the hub keeps the old one's receipt.
    pub(super) const KEPT: Duration = Duration::from_secs(15 * 60);
    /// At most this many unsettled starts are kept; the oldest leaves first.
    const MOST: usize = 256;

    type Book = HashMap<(String, String, String), (String, Instant)>;

    fn book() -> &'static Mutex<Book> {
        static BOOK: OnceLock<Mutex<Book>> = OnceLock::new();
        BOOK.get_or_init(Default::default)
    }

    pub(super) struct Slot((String, String, String));

    impl Slot {
        pub(super) fn new(caller: Option<&str>, host: &str, name: &str) -> Self {
            Self((caller.unwrap_or_default().to_owned(), host.to_owned(), name.to_owned()))
        }

        /// The key of this start's last unsettled send, if it is recent.
        pub(super) fn key(&self) -> Option<String> {
            let mut book = book().lock().unwrap_or_else(|e| e.into_inner());
            book.retain(|_, (_, at)| at.elapsed() < KEPT);
            book.get(&self.0).map(|(key, _)| key.clone())
        }

        /// Keep `key` when `outcome` may pass on a resend; forget it once the start settled.
        pub(super) fn note(&self, key: &str, outcome: &Result<Value, RpcError>) {
            let mut book = book().lock().unwrap_or_else(|e| e.into_inner());
            let unsettled = match outcome {
                Ok(_) => false,
                Err(e) => {
                    e.data.as_ref().and_then(|d| d.get("retryable")).and_then(Value::as_bool)
                        == Some(true)
                }
            };
            if !unsettled {
                book.remove(&self.0);
                return;
            }
            if book.len() >= MOST
                && !book.contains_key(&self.0)
                && let Some(oldest) =
                    book.iter().min_by_key(|(_, (_, at))| *at).map(|(k, _)| k.clone())
            {
                book.remove(&oldest);
            }
            book.insert(self.0.clone(), (key.to_owned(), Instant::now()));
        }
    }
}

/// A v1-only receiver refuses this start before dispatch. Keep the machine available for
/// ordinary starts and never retry this request without its privacy and billing choice.
fn check_inference_support(
    receipt: &crate::mesh::Receipt,
    host: &str,
    meta: Option<&Value>,
) -> Result<(), RpcError> {
    use crate::session_env::inference::FIELD;
    if receipt.state == "refused"
        && receipt.detail.as_deref() == Some(crate::hub::transfer_pull::OLD_VERSION_REFUSAL)
        && meta.is_some_and(|m| m.get(FIELD).is_some())
    {
        let why = format!("Update {host} to use the selected inference mode.");
        return Err(RpcError::invalid_params(why).with_data(json!({
            "reason": "peerFeature.unsupported", "peer": host, "via": "hub", "features": [FIELD]
        })));
    }
    Ok(())
}

/// The answer to a `session/new` started through the hub, from its start's `receipt`.
fn started(
    receipt: crate::mesh::Receipt,
    host: &str,
    name: Option<&str>,
    key: &str,
) -> Result<Value, RpcError> {
    let detail = receipt.detail.clone().unwrap_or_default();
    match receipt.state.as_str() {
        "delivered" if !detail.is_empty() => {
            let mut v = json!({"sessionId": detail, "peer": host, "via": "hub"});
            if let (Some(name), Some(fields)) = (name, v.as_object_mut()) {
                fields.insert("_meta".into(), json!({"acpmux": {"name": name}}));
            }
            Ok(v)
        }
        "refused" | "expired" => Err(RpcError::new(
            -32000,
            format!("{host} did not start it through the mesh hub ({}): {detail}", receipt.state),
        )
        .with_data(json!({"reason": "mesh.start_refused", "peer": host, "via": "hub"}))),
        state => Err(RpcError::new(
            -32000,
            format!(
                "{host} has not said it started the session through the mesh hub ({state}); \
                 read it with `acpmux session receipt {}` (idempotency key {key})",
                receipt.message_id
            ),
        )
        .with_data(json!({"reason": "mesh.start_pending", "peer": host, "via": "hub",
            "messageId": receipt.message_id, "retryable": true}))),
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "mesh_control_send_tests.rs"]
mod tests;

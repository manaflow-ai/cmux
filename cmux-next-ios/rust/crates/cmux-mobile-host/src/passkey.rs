//! `passkey-approval` (`passkey-approval-v1`): a passkey request of a browser tab on this Mac,
//! answered on the person's iPhone.
//!
//! The person clicks "Use iPhone" in the Mac's passkey dialog; the app hands hostd that one
//! request (`passkey_request`), hostd shows it to the approved phones that listen now, and the
//! first answer goes back to the app (`passkey_answer`), or a word saying why there is none
//! (`passkey_failed`). Nothing here holds a key: the phone makes the assertion, the browser
//! engine checks it again before the page sees it.
//!
//! What this file holds, whatever the app, the page or the phone sends:
//!
//! - **The person's switch.** `{"type":"passkey_approval","enabled":bool}`, off until that line.
//!   Off refuses the service and ends a live request. `version` lists [`CAPABILITY`] only while on.
//! - **Phones only.** A machine peer (another Mac, a Cloud VM) is never offered the service
//!   (`peer::need_for`), and no agent lane (`acpmux`, `daemon`, `browser`) reaches it. An agent
//!   may cause a request; only a person holding an approved iPhone can answer it.
//! - **A true request.** The origin is one the engine reported, `https` (or `localhost`), its RP
//!   ID is that host or a parent of it, and the page is not a cross-origin frame. Only the fields
//!   the phone needs go to it: no WebAuthn extension is forwarded.
//! - **A true answer.** Its client data names this request's challenge, origin and type, its
//!   authenticator data names the RP ID and a present (and, when asked, verified) person, and its
//!   credential is one the page allowed. Anything else ends the request.
//! - **One, once, briefly.** One request at a time, under an id the phone cannot guess, answered
//!   once, for at most [`MAX_WAIT`]. It ends when the tab lets it go (`passkey_cancel`), the
//!   phone declines, or the last phone that saw it leaves; each phone is told at once, so no
//!   sheet outlives its request.
//!
//! The link is end-to-end encrypted between this Mac and the approved phone. Challenges,
//! credentials and signatures are never logged.

use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, MutexGuard, OnceLock};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use bytes::Bytes;
use cmux_mobile_link::ChannelEvent;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::{Duration, timeout};

use crate::services::Refusal;

/// The service name.
pub const SERVICE: &str = "passkey-approval";
/// The `version` capability while the person's switch is on.
pub const CAPABILITY: &str = "passkey-approval-v1";
/// The longest a request waits for the phone, whatever the page asked for.
pub const MAX_WAIT: Duration = Duration::from_secs(120);
/// The most bytes of one request's options, or of one phone message (a line, however many link
/// frames carry it).
pub const MAX_BYTES: usize = 64 * 1024;
/// The longest message a phone sends: an answer holds the page's challenge in base64 twice.
pub const MAX_ANSWER_BYTES: usize = 96 * 1024;

/// The fields of the page's options a phone needs. Extensions are not among them: their results
/// (`prf`, `largeBlob`) are secrets this path does not carry.
const OPTION_FIELDS: &[&str] = &[
    "challenge",
    "rpId",
    "rp",
    "user",
    "pubKeyCredParams",
    "allowCredentials",
    "excludeCredentials",
    "authenticatorSelection",
    "userVerification",
    "attestation",
];

const FLAG_USER_PRESENT: u8 = 0x01;
const FLAG_USER_VERIFIED: u8 = 0x04;

/// Signing in with a passkey, or making one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Get,
    Create,
}

impl Kind {
    fn client_data_type(self) -> &'static str {
        match self {
            Self::Get => "webauthn.get",
            Self::Create => "webauthn.create",
        }
    }
}

/// The app's `passkey_request`: one request of a browser tab, as the engine reported it.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct FromApp {
    pub request: u64,
    pub kind: Kind,
    /// The requesting frame's origin, from the engine, never from the page's script.
    pub origin: String,
    pub rp_id: String,
    #[serde(default)]
    pub cross_origin: bool,
    /// `PublicKeyCredential{Request,Creation}OptionsJSON`.
    pub options: Value,
    /// How long the page waits, in milliseconds.
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

impl std::fmt::Debug for FromApp {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FromApp")
            .field("request", &self.request)
            .field("kind", &self.kind)
            .field("origin", &self.origin)
            .field("rp_id", &self.rp_id)
            .finish_non_exhaustive()
    }
}

/// Why a request ended without an answer (`passkey_failed` `reason`, and the phone's `cancel`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    /// The person turned the switch off on the Mac.
    Off,
    /// The request is not one a phone may answer (address, RP ID, frame, options).
    BadRequest,
    /// Another request waits.
    Busy,
    /// No approved phone listens.
    NoPhone,
    /// The person said no on the phone.
    Declined,
    /// The phone has no passkey for this site, or cannot make one.
    Unavailable,
    /// The phone's answer did not match the request.
    BadAnswer,
    /// Every phone that saw it left.
    PhoneGone,
    /// Nobody answered in time.
    Expired,
    /// The tab let the request go (navigation, closed, cancelled on the Mac).
    Cancelled,
    /// Another phone answered (told to phones only).
    Answered,
}

/// How a request ended.
#[derive(Clone, PartialEq, Eq)]
pub enum Outcome {
    /// The checked response JSON, and the phone that gave it.
    Answer {
        phone_device_id: String,
        response: Value,
    },
    Failed(Reason),
}

impl std::fmt::Debug for Outcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Answer { phone_device_id, .. } => write!(f, "Answer({phone_device_id})"),
            Self::Failed(reason) => write!(f, "Failed({reason:?})"),
        }
    }
}

/// What a true answer must say, kept from the request.
#[derive(Clone, PartialEq, Eq)]
struct Expected {
    kind: Kind,
    origin: String,
    rp_id: String,
    challenge: Vec<u8>,
    allowed: Vec<Vec<u8>>,
    verified: bool,
}

/// A phone's message.
#[derive(Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
enum FromPhone {
    Answer {
        id: String,
        response: Value,
    },
    Decline {
        id: String,
        #[serde(default)]
        unavailable: bool,
    },
}

struct Listener {
    device_id: String,
    out: mpsc::UnboundedSender<Value>,
}

struct Live {
    id: String,
    request: u64,
    expected: Expected,
    shown_to: HashSet<u64>,
    done: oneshot::Sender<Outcome>,
}

#[derive(Default)]
struct State {
    next_listener: u64,
    listeners: HashMap<u64, Listener>,
    live: Option<Live>,
}

struct Desk {
    state: Mutex<State>,
    enabled: watch::Sender<bool>,
    phones: watch::Sender<Vec<String>>,
}

fn desk() -> &'static Desk {
    static DESK: OnceLock<Desk> = OnceLock::new();
    DESK.get_or_init(|| Desk {
        state: Mutex::default(),
        enabled: watch::channel(false).0,
        phones: watch::channel(Vec::new()).0,
    })
}

impl Desk {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The approved phones that listen now, once each.
    fn publish_phones(&self, state: &State) {
        let mut phones: Vec<String> = state.listeners.values().map(|l| l.device_id.clone()).collect();
        phones.sort_unstable();
        phones.dedup();
        self.phones.send_if_modified(|current| {
            let changed = *current != phones;
            *current = phones;
            changed
        });
    }
}

impl State {
    /// Ends the live request: the app gets `outcome`, the phone that answered hears that its answer
    /// was taken, and every other phone that shows it is told to close its sheet.
    fn finish(&mut self, outcome: Outcome, answered_by: Option<u64>) {
        let Some(live) = self.live.take() else { return };
        let reason = match &outcome {
            Outcome::Answer { .. } => Reason::Answered,
            Outcome::Failed(reason) => *reason,
        };
        for listener in live.shown_to.iter().filter(|id| Some(**id) != answered_by) {
            if let Some(listener) = self.listeners.get(listener) {
                let _ = listener.out.send(json!({ "t": "cancel", "id": live.id, "reason": reason }));
            }
        }
        if let Some(phone) = answered_by.and_then(|id| self.listeners.get(&id)) {
            let _ = phone.out.send(json!({ "t": "accepted", "id": live.id }));
        }
        let _ = live.done.send(outcome);
    }

    fn hear(&mut self, listener: u64, data: &[u8]) {
        let Ok(message) = serde_json::from_slice::<FromPhone>(data) else {
            tracing::warn!("ignoring an unknown passkey message from the phone");
            return;
        };
        let id = match &message {
            FromPhone::Answer { id, .. } | FromPhone::Decline { id, .. } => id,
        };
        // A late, repeated or guessed id, or one this phone was not shown: not this request's.
        let Some(live) = self.live.as_ref().filter(|l| l.id == *id && l.shown_to.contains(&listener)) else {
            tracing::info!("ignoring a passkey message for no live request");
            return;
        };
        let outcome = match message {
            FromPhone::Decline { unavailable: true, .. } => Outcome::Failed(Reason::Unavailable),
            FromPhone::Decline { .. } => Outcome::Failed(Reason::Declined),
            FromPhone::Answer { response, .. } => match check_answer(&live.expected, response) {
                Ok(response) => Outcome::Answer {
                    phone_device_id: self
                        .listeners
                        .get(&listener)
                        .map(|l| l.device_id.clone())
                        .unwrap_or_default(),
                    response,
                },
                Err(why) => {
                    tracing::warn!(why, "the phone's passkey answer does not match the request");
                    Outcome::Failed(Reason::BadAnswer)
                }
            },
        };
        let answered = matches!(outcome, Outcome::Answer { .. }).then_some(listener);
        self.finish(outcome, answered);
    }
}

/// Whether phones may answer this Mac's passkey requests now.
pub fn enabled() -> bool {
    *desk().enabled.borrow()
}

/// The app's `passkey_approval` line. Off ends a live request and every phone's channel.
pub fn set_enabled(on: bool) {
    let desk = desk();
    desk.enabled.send_replace(on);
    if !on {
        desk.state().finish(Outcome::Failed(Reason::Off), None);
    }
}

/// What `version` lists: [`CAPABILITY`] while the switch is on and an app supervises hostd.
pub fn capabilities() -> &'static [&'static str] {
    if enabled() && crate::control::enabled() { &[CAPABILITY] } else { &[] }
}

/// The phones that would see a request now, and as they change (`passkey_phones`).
pub fn phones() -> watch::Receiver<Vec<String>> {
    desk().phones.subscribe()
}

/// The tab let `request` go (`passkey_cancel`).
pub fn cancel(request: u64) {
    let mut state = desk().state();
    if state.live.as_ref().is_some_and(|live| live.request == request) {
        state.finish(Outcome::Failed(Reason::Cancelled), None);
    }
}

/// Shows the app's request to the listening phones; the future says how it ends. The request is
/// live when this returns, so a `passkey_cancel` right after it is never lost.
pub fn ask(from_app: FromApp) -> impl Future<Output = Outcome> + Send + 'static {
    let shown = show(&from_app);
    async move {
        let (live, wait, ended) = match shown {
            Ok(shown) => shown,
            Err(reason) => return Outcome::Failed(reason),
        };
        // Dropped with this future too, so an abandoned request never stays live.
        let _live = live;
        match timeout(wait, ended).await {
            Ok(Ok(outcome)) => outcome,
            Ok(Err(_)) => Outcome::Failed(Reason::Cancelled),
            Err(_) => Outcome::Failed(Reason::Expired),
        }
    }
}

type Shown = (LiveGuard, Duration, oneshot::Receiver<Outcome>);

fn show(from_app: &FromApp) -> Result<Shown, Reason> {
    let desk = desk();
    if !enabled() {
        return Err(Reason::Off);
    }
    let (expected, options) = check_request(from_app).map_err(|why| {
        tracing::warn!(why, "refusing a passkey request");
        Reason::BadRequest
    })?;
    let wait = from_app.timeout_ms.map_or(MAX_WAIT, Duration::from_millis).min(MAX_WAIT);
    let id = uuid::Uuid::new_v4().to_string();
    let (done, ended) = oneshot::channel();
    {
        let mut state = desk.state();
        if state.live.is_some() {
            return Err(Reason::Busy);
        }
        let message = json!({
            "t": "request",
            "id": id,
            "kind": from_app.kind,
            "origin": expected.origin,
            "rp_id": expected.rp_id,
            "options": options,
            "expires_in_ms": u64::try_from(wait.as_millis()).unwrap_or(u64::MAX),
        });
        let shown_to: HashSet<u64> = state
            .listeners
            .iter()
            .filter(|(_, listener)| listener.out.send(message.clone()).is_ok())
            .map(|(id, _)| *id)
            .collect();
        if shown_to.is_empty() {
            return Err(Reason::NoPhone);
        }
        state.live = Some(Live { id: id.clone(), request: from_app.request, expected, shown_to, done });
    }
    Ok((LiveGuard(id), wait, ended))
}

struct LiveGuard(String);

impl Drop for LiveGuard {
    fn drop(&mut self) {
        let mut state = desk().state();
        if state.live.as_ref().is_some_and(|live| live.id == self.0) {
            state.finish(Outcome::Failed(Reason::Expired), None);
        }
    }
}

/// The request made safe to show: what a true answer must say, and the options for the phone.
fn check_request(request: &FromApp) -> Result<(Expected, Value), &'static str> {
    if request.cross_origin {
        return Err("a cross-origin frame");
    }
    let url = reqwest::Url::parse(&request.origin).map_err(|_| "origin")?;
    if url.origin().ascii_serialization() != request.origin {
        return Err("not an origin");
    }
    let host = url.host_str().ok_or("origin host")?;
    let local = host == "localhost" || host.ends_with(".localhost");
    if !(url.scheme() == "https" || (url.scheme() == "http" && local)) {
        return Err("origin scheme");
    }
    if !rp_id_covers(&request.rp_id, host) {
        return Err("RP ID");
    }
    let options = request.options.as_object().ok_or("options")?;
    if request.options.to_string().len() > MAX_BYTES {
        return Err("options size");
    }
    let named = match request.kind {
        Kind::Get => options.get("rpId"),
        Kind::Create => options.get("rp").and_then(|rp| rp.get("id")),
    };
    if named.is_some_and(|named| named.as_str() != Some(request.rp_id.as_str())) {
        return Err("options RP ID");
    }
    let challenge = decode(options.get("challenge")).filter(|c| !c.is_empty()).ok_or("challenge")?;
    let mut allowed = Vec::new();
    if request.kind == Kind::Get {
        for credential in options.get("allowCredentials").and_then(Value::as_array).into_iter().flatten() {
            allowed.push(decode(credential.get("id")).ok_or("allowCredentials")?);
        }
    }
    let verification = match request.kind {
        Kind::Get => options.get("userVerification"),
        Kind::Create => options.get("authenticatorSelection").and_then(|s| s.get("userVerification")),
    };
    let expected = Expected {
        kind: request.kind,
        origin: request.origin.clone(),
        rp_id: request.rp_id.clone(),
        challenge,
        allowed,
        verified: verification.and_then(Value::as_str) == Some("required"),
    };
    let shown: Map<String, Value> = options
        .iter()
        .filter(|(field, _)| OPTION_FIELDS.contains(&field.as_str()))
        .map(|(field, value)| (field.clone(), value.clone()))
        .collect();
    Ok((expected, Value::Object(shown)))
}

/// Whether a page on `host` may use `rp_id`: its own host or a parent domain that is not a
/// suffix many sites share. The engine checked the same with the whole public suffix list.
fn rp_id_covers(rp_id: &str, host: &str) -> bool {
    if rp_id == host {
        return true;
    }
    rp_id.contains('.')
        && !rp_id.starts_with('.')
        && !crate::site_data::is_shared_suffix(rp_id)
        && host.parse::<std::net::IpAddr>().is_err()
        && host.strip_suffix(rp_id).is_some_and(|rest| rest.ends_with('.'))
}

/// The phone's response if it answers the request, with only the fields the engine reads.
fn check_answer(expected: &Expected, response: Value) -> Result<Value, &'static str> {
    let Value::Object(mut answer) = response else { return Err("not an object") };
    if answer.get("type").and_then(Value::as_str) != Some("public-key") {
        return Err("type");
    }
    let id = decode(answer.get("rawId")).filter(|id| !id.is_empty()).ok_or("rawId")?;
    if decode(answer.get("id")).as_ref() != Some(&id) {
        return Err("id");
    }
    if !expected.allowed.is_empty() && !expected.allowed.contains(&id) {
        return Err("a credential the page did not allow");
    }
    let inner = answer.get("response").and_then(Value::as_object).ok_or("response")?;
    let client_data = decode(inner.get("clientDataJSON")).ok_or("clientDataJSON")?;
    let client_data: Value = serde_json::from_slice(&client_data).map_err(|_| "clientDataJSON")?;
    if client_data.get("type").and_then(Value::as_str) != Some(expected.kind.client_data_type()) {
        return Err("client data type");
    }
    if decode(client_data.get("challenge")).as_ref() != Some(&expected.challenge) {
        return Err("client data challenge");
    }
    if client_data.get("origin").and_then(Value::as_str) != Some(expected.origin.as_str()) {
        return Err("client data origin");
    }
    if client_data.get("crossOrigin").is_some_and(|cross| cross != &Value::Bool(false)) {
        return Err("client data crossOrigin");
    }
    let authenticator = decode(inner.get("authenticatorData")).ok_or("authenticatorData")?;
    if authenticator.len() < 37 {
        return Err("authenticatorData size");
    }
    if authenticator[..32] != Sha256::digest(expected.rp_id.as_bytes())[..] {
        return Err("RP ID hash");
    }
    let flags = authenticator[32];
    if flags & FLAG_USER_PRESENT == 0 {
        return Err("no user presence");
    }
    if expected.verified && flags & FLAG_USER_VERIFIED == 0 {
        return Err("no user verification");
    }
    let proof = match expected.kind {
        Kind::Get => "signature",
        Kind::Create => "attestationObject",
    };
    decode(inner.get(proof)).filter(|proof| !proof.is_empty()).ok_or("no proof")?;
    answer.retain(|field, _| matches!(field.as_str(), "id" | "rawId" | "type" | "response"));
    answer.insert("clientExtensionResults".into(), json!({}));
    answer.insert("authenticatorAttachment".into(), json!("cross-platform"));
    Ok(Value::Object(answer))
}

/// base64url without padding, as WebAuthn's JSON has its bytes.
fn decode(value: Option<&Value>) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(value?.as_str()?).ok()
}

/// A phone's place at the desk, given up when its channel ends.
struct Place(u64);

impl Drop for Place {
    fn drop(&mut self) {
        let desk = desk();
        let mut state = desk.state();
        state.listeners.remove(&self.0);
        let alone = state.live.as_mut().is_some_and(|live| {
            live.shown_to.remove(&self.0);
            live.shown_to.is_empty()
        });
        if alone {
            state.finish(Outcome::Failed(Reason::PhoneGone), None);
        }
        desk.publish_phones(&state);
    }
}

/// The `passkey-approval` service: requests and cancels to the phone, its answers back, until the
/// phone closes it or the person turns the switch off.
pub async fn serve(
    phone_device_id: &str,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    let off = || Refusal::new("off", "passkeys with iPhone are turned off on the Mac");
    let desk = desk();
    let mut switch = desk.enabled.subscribe();
    let (out, mut messages) = mpsc::unbounded_channel();
    let place = {
        let mut state = desk.state();
        if !*switch.borrow_and_update() {
            return Err(off());
        }
        state.next_listener += 1;
        let id = state.next_listener;
        state.listeners.insert(id, Listener { device_id: phone_device_id.to_owned(), out });
        desk.publish_phones(&state);
        Place(id)
    };
    // The link splits a long message into frames: each message is one line, both ways.
    let mut heard = Vec::new();
    loop {
        tokio::select! {
            message = messages.recv() => {
                let Some(message) = message else { return Ok(()) };
                if sender.send(Bytes::from(format!("{message}\n"))).await.is_err() {
                    return Ok(());
                }
            }
            changed = switch.changed() => {
                if changed.is_err() || !*switch.borrow_and_update() {
                    return Err(off());
                }
            }
            event = receiver.recv() => match event {
                Some(ChannelEvent::Data(data)) => {
                    heard.extend_from_slice(&data);
                    while let Some(end) = heard.iter().position(|byte| *byte == b'\n') {
                        let line: Vec<u8> = heard.drain(..=end).collect();
                        desk.state().hear(place.0, &line[..end]);
                    }
                    if heard.len() > MAX_ANSWER_BYTES {
                        return Err(Refusal::new("too_large", "a passkey message is too large"));
                    }
                }
                Some(ChannelEvent::Closed(_)) | None => return Ok(()),
            },
        }
    }
}

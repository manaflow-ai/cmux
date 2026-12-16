//! The Mac's half of the verbose session timeline (cmux-next-ios/docs/OBSERVABILITY.md
//! "Session timeline"): what this host saw of each phone's link, sent as
//! `timeline_event` records with `side: mac`, so one query shows both ends.
//!
//! **Who.** Nothing is recorded until the service says the Mac's account is
//! granted the timeline (`GET /v1/diagnostics/timeline`: a verified
//! manaflow.ai email, decided from the verified token, asked again every ten
//! minutes); the service refuses the upload of anyone else whatever this
//! process believes.
//!
//! **What.** Fixed words, numbers and flags, as on the phone
//! (`TimelineVocabulary`): a word is one of this crate's literals, a protocol
//! identifier ([`word`]), a classified reason ([`reason`]) or the SHA-256
//! prefix of an id ([`hash`]). `peer` is the phone's device id hashed, `mac`
//! this Mac's, `trace` the two together: the same three the phone computes.
//!
//! **Cost.** [`Event::emit`] takes one lock and returns. A background task
//! sends batches over HTTPS to the mobile API (never over a phone link),
//! under a byte budget per UTC day, and keeps the newest events in a ring
//! file beside the host's other state.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_mobile_link::api::ApiClient;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use crate::auth::Tokens;
use crate::config::HostConfig;

/// Events the ring holds.
const RING: usize = 4_000;
/// Events waiting to be sent; more than this drops the oldest.
const PENDING: usize = 2_000;
/// Estimated bytes sent per UTC day.
const DAILY_BYTES: usize = 4 * 1024 * 1024;
/// Records per upload (the service takes 100 and 64 KB).
const BATCH: usize = 80;
const SEND_EVERY: Duration = Duration::from_secs(15);
const ASK_EVERY: Duration = Duration::from_secs(600);

/// The prefix both ends hash ids with.
const HASH_PREFIX: &str = "cmux-timeline-v1:";

/// An id as 16 hex characters of its SHA-256 with the timeline's prefix
/// (`TimelineVocabulary.hash` on the phone).
#[must_use]
pub fn hash(id: &str) -> String {
    let digest = Sha256::digest(format!("{HASH_PREFIX}{id}").as_bytes());
    digest.iter().take(8).map(|byte| format!("{byte:02x}")).collect()
}

/// The join key of one phone and one Mac (`TimelineVocabulary.trace`).
#[must_use]
pub fn trace(phone: &str, mac: &str) -> String {
    hash(&format!("{phone}|{mac}"))
}

/// A protocol identifier as a catalog word: letters, digits, `.`, `_`, `-`
/// only and at most 40 characters, lowercased with every other character an
/// underscore. Anything else (a sentence, a path, a name) is `other`.
#[must_use]
pub fn word(raw: &str) -> String {
    let ok = !raw.is_empty()
        && raw.len() <= 40
        && raw.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
    if !ok {
        return "other".into();
    }
    let mut out = String::with_capacity(raw.len());
    let mut gap = false;
    for byte in raw.bytes() {
        if byte.is_ascii_alphanumeric() {
            if gap && !out.is_empty() {
                out.push('_');
            }
            gap = false;
            out.push(char::from(byte.to_ascii_lowercase()));
        } else {
            gap = true;
        }
    }
    if out.is_empty() { "unknown".into() } else { out }
}

/// Why something ended, as one of a fixed set of words. The text is read
/// here and never kept (`TimelineVocabulary.reason`, the same table).
#[must_use]
pub fn reason(text: &str) -> &'static str {
    const TABLE: &[(&str, &str)] = &[
        ("keepalive", "keepalive_timeout"),
        ("timed out", "timeout"),
        ("timeout", "timeout"),
        ("closed by peer", "peer_closed"),
        ("by the peer", "peer_closed"),
        ("peer closed", "peer_closed"),
        ("network changed", "network_changed"),
        ("roam", "roamed"),
        ("turn stream lost", "turn_lost"),
        ("no path", "no_path"),
        ("nopath", "no_path"),
        ("unpaired", "unpaired"),
        ("unavailable", "unavailable"),
        ("unauthorized", "unauthorized"),
        ("refused", "refused"),
        ("reset", "reset"),
        ("cancel", "cancelled"),
        ("background", "backgrounded"),
        ("reattach", "reattach"),
        ("replaced", "replaced"),
        ("signal", "signaling"),
        ("eof", "eof"),
        ("closed", "closed"),
        ("offline", "offline"),
        ("asleep", "asleep"),
    ];
    let lower = text.to_lowercase();
    if lower.is_empty() {
        return "none";
    }
    TABLE.iter().find(|(needle, _)| lower.contains(needle)).map_or("other", |(_, word)| word)
}

/// A link path as the catalog names it.
#[must_use]
pub fn path_word(debug: &str) -> &'static str {
    match debug.to_ascii_lowercase().replace(['-', '_'], "").as_str() {
        "direct" | "directlan" | "directinternet" => "direct",
        "directtailnet" | "tailnet" => "tailnet",
        "turn" => "turn",
        "turntls" => "turn_tls",
        "httpsrelay" | "relay" => "relay",
        "nopath" | "none" => "none",
        _ => "unknown",
    }
}

/// One step, being built. Only [`Event::emit`] records it, and only while
/// the service grants the timeline.
#[must_use]
pub struct Event {
    area: &'static str,
    name: &'static str,
    fields: Map<String, Value>,
}

impl Event {
    /// `area` and `name` are this crate's literals (the catalog's `area` list).
    pub fn new(area: &'static str, name: &'static str) -> Self {
        Self { area, name, fields: Map::new() }
    }

    /// The phone this step belongs to: `peer` and `trace` (hashes).
    pub fn phone(mut self, device_id: &str) -> Self {
        self.fields.insert("peer".into(), json!({ "code": hash(device_id) }));
        self.fields.insert("__phone".into(), Value::String(device_id.into()));
        self
    }

    /// A literal word.
    pub fn code(mut self, key: &'static str, value: &'static str) -> Self {
        self.fields.insert(key.into(), json!({ "code": value }));
        self
    }

    /// A protocol identifier ([`word`]).
    pub fn id(mut self, key: &'static str, value: &str) -> Self {
        self.fields.insert(key.into(), json!({ "code": word(value) }));
        self
    }

    /// An id, hashed ([`hash`]).
    pub fn hashed(mut self, key: &'static str, value: &str) -> Self {
        self.fields.insert(key.into(), json!({ "code": hash(value) }));
        self
    }

    /// A reason, classified ([`reason`]).
    pub fn reason(mut self, text: &str) -> Self {
        self.fields.insert("reason".into(), json!({ "code": reason(text) }));
        self
    }

    #[allow(clippy::cast_precision_loss)]
    pub fn num(mut self, key: &'static str, value: u64) -> Self {
        self.fields.insert(key.into(), json!(value as f64));
        self
    }

    pub fn flag(mut self, key: &'static str, value: bool) -> Self {
        self.fields.insert(key.into(), Value::Bool(value));
        self
    }

    /// Records the step, if the timeline is on.
    pub fn emit(self) {
        TIMELINE.record(self);
    }
}

struct State {
    granted: bool,
    mac: Option<String>,
    seq: u64,
    ring: VecDeque<Value>,
    pending: VecDeque<Value>,
    day: u64,
    sent_bytes: usize,
    withheld: u64,
    said_budget: bool,
}

/// This process's timeline.
pub struct Timeline {
    started: Instant,
    launch: String,
    state: Mutex<State>,
}

pub static TIMELINE: LazyLock<Timeline> = LazyLock::new(|| Timeline::new(&uuid::Uuid::new_v4().to_string()));

fn unix_millis() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis())
}

impl Timeline {
    #[must_use]
    pub fn new(launch: &str) -> Self {
        Self {
            started: Instant::now(),
            launch: launch
                .chars()
                .filter(char::is_ascii_alphanumeric)
                .take(8)
                .collect::<String>()
                .to_lowercase(),
            state: Mutex::new(State {
                granted: false,
                mac: None,
                seq: 0,
                ring: VecDeque::new(),
                pending: VecDeque::new(),
                day: 0,
                sent_bytes: 0,
                withheld: 0,
                said_budget: false,
            }),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// This Mac's device id (hashed into every event).
    pub fn set_mac(&self, device_id: &str) {
        self.lock().mac = Some(device_id.to_owned());
    }

    /// What the service said. Not granted: nothing is kept.
    pub fn set_granted(&self, granted: bool) {
        let mut state = self.lock();
        if state.granted == granted {
            return;
        }
        state.granted = granted;
        if !granted {
            state.ring.clear();
            state.pending.clear();
        }
    }

    #[must_use]
    pub fn is_on(&self) -> bool {
        self.lock().granted
    }

    /// The ring, oldest first, as the records that are sent.
    #[must_use]
    pub fn snapshot(&self) -> Vec<Value> {
        self.lock().ring.iter().cloned().collect()
    }

    fn record(&self, event: Event) {
        let now = unix_millis();
        let mut state = self.lock();
        if !state.granted {
            return;
        }
        let Event { area, name, mut fields } = event;
        let phone = fields.remove("__phone").and_then(|value| value.as_str().map(str::to_owned));
        if let Some(mac) = state.mac.clone() {
            fields.insert("mac".into(), json!({ "code": hash(&mac) }));
            if let Some(phone) = &phone {
                fields.insert("trace".into(), json!({ "code": trace(phone, &mac) }));
            }
        }
        state.seq += 1;
        fields.insert("side".into(), json!({ "code": "mac" }));
        fields.insert("area".into(), json!({ "code": area }));
        fields.insert("name".into(), json!({ "code": name }));
        fields.insert("launch".into(), json!({ "code": self.launch }));
        #[allow(clippy::cast_precision_loss)]
        {
            fields.insert("seq".into(), json!(state.seq as f64));
            fields.insert("t_ms".into(), json!(self.started.elapsed().as_millis() as f64));
        }
        let record = json!({
            "id": uuid::Uuid::new_v4().to_string(),
            "kind": "timeline_event",
            "at": iso8601(now),
            "fields": Value::Object(fields),
        });
        state.ring.push_back(record.clone());
        while state.ring.len() > RING {
            state.ring.pop_front();
        }
        // The day's budget, by UTC day: past it an event stays in the ring and is not sent.
        let day = u64::try_from(now / 86_400_000).unwrap_or(0);
        if day != state.day {
            state.day = day;
            state.sent_bytes = 0;
            state.withheld = 0;
            state.said_budget = false;
        }
        let size = record.to_string().len() + 2;
        if state.sent_bytes + size > DAILY_BYTES {
            state.withheld += 1;
            return;
        }
        state.sent_bytes += size;
        state.pending.push_back(record);
        while state.pending.len() > PENDING {
            state.pending.pop_front();
        }
    }

    /// Records `event` on this timeline (tests of other modules' events).
    #[cfg(test)]
    pub(crate) fn record_for_test(&self, event: Event) {
        self.record(event);
    }

    fn take_batch(&self) -> Vec<Value> {
        let mut state = self.lock();
        let count = state.pending.len().min(BATCH);
        state.pending.drain(..count).collect()
    }

    fn put_back(&self, batch: Vec<Value>) {
        let mut state = self.lock();
        for record in batch.into_iter().rev() {
            state.pending.push_front(record);
        }
        while state.pending.len() > PENDING {
            state.pending.pop_front();
        }
    }
}

/// `2026-12-10T07:44:02.123Z` from Unix milliseconds (civil-from-days, no dependency).
fn iso8601(millis: u128) -> String {
    let millis = u64::try_from(millis).unwrap_or(0);
    format!("{}.{:03}Z", civil_time(millis / 1000), millis % 1000)
}

/// `2026-12-10T07:44:02Z` from Unix seconds: what Swift's `.iso8601` date strategy reads
/// (it refuses fractional seconds), for the widget slice (`widget_push.rs`).
pub(crate) fn iso8601_seconds(secs: u64) -> String {
    format!("{}Z", civil_time(secs))
}

/// `2026-12-10T07:44:02` (UTC) from Unix seconds.
fn civil_time(secs: u64) -> String {
    let (days, rem) = (secs / 86_400, secs % 86_400);
    let (hour, minute, second) = (rem / 3600, rem % 3600 / 60, rem % 60);
    // Howard Hinnant's civil_from_days, for days since 1970-01-01 (never negative here).
    let z = days + 719_468;
    let era = z / 146_097;
    let doe = z % 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + u64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}")
}

/// The app channel of this host, from its state folder's bundle id (the
/// dataset still follows the backend, not this).
fn channel(state_dir: &std::path::Path) -> &'static str {
    let dir = state_dir.to_string_lossy().to_lowercase();
    if dir.contains("nightly") {
        "nightly"
    } else if dir.contains("debug") || dir.contains(".dev") {
        "dev"
    } else {
        "production"
    }
}

/// One record as a flat JSON object (`{"code": word}` opened up), the shape a dataset row has.
fn flat(record: &Value) -> Value {
    let mut row = serde_json::Map::new();
    if let Some(at) = record.get("at") {
        row.insert("at".into(), at.clone());
    }
    if let Some(Value::Object(fields)) = record.get("fields") {
        for (key, value) in fields {
            row.insert(key.clone(), value.get("code").cloned().unwrap_or_else(|| value.clone()));
        }
    }
    Value::Object(row)
}

/// Where the ring is written, beside the host's log.
fn ring_file(state_dir: &std::path::Path) -> PathBuf {
    state_dir.join("timeline.jsonl")
}

/// Asks the service whether this account has the timeline, and while it
/// does, sends what waits and writes the ring. Runs for the life of the host.
pub async fn run(config: HostConfig, tokens: Arc<Tokens>) {
    TIMELINE.set_mac(&config.device_id);
    // The install id is this Mac's device id hashed into a UUID's shape, so the raw id is not a column.
    let digest = Sha256::digest(format!("{HASH_PREFIX}install:{}", config.device_id).as_bytes());
    let install = uuid::Uuid::from_slice(digest.get(..16).unwrap_or(&[0; 16])).unwrap_or_default();
    let client = json!({
        "install_id": install.to_string(),
        "session_id": uuid::Uuid::new_v4().to_string(),
        "channel": channel(&config.state_dir),
        "app_version": env!("CARGO_PKG_VERSION"),
        "build": "0",
        "config": "MacHost",
        "simulator": false,
        "model": "Mac",
        "os": "macos",
    });
    let file = ring_file(&config.state_dir);
    // A development rig (`CMUX_MOBILE_MACHINE_ID`: tests and the pairing rig, config.rs) records without
    // asking and sends nothing: each event goes to the host's log instead, where the rig's evidence keeps it.
    let forced = config.machine_id_override.is_some();
    let mut asked: Option<Instant> = None;
    let mut written = 0u64;
    let mut tick = tokio::time::interval(SEND_EVERY);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tick.tick().await;
        let Ok(token) = tokens.access_token().await else { continue };
        let api = ApiClient::new(&config.base_url, &token).with_build_space(config.build_space.clone());
        if forced {
            if !TIMELINE.is_on() {
                TIMELINE.set_granted(true);
                tracing::info!("session timeline on: forced by a development rig (recording only)");
                Event::new("meta", "timeline_on").emit();
            }
        } else if asked.is_none_or(|at| at.elapsed() >= ASK_EVERY) {
            match api.timeline_granted().await {
                Ok(granted) => {
                    asked = Some(Instant::now());
                    let was = TIMELINE.is_on();
                    TIMELINE.set_granted(granted);
                    if granted && !was {
                        tracing::info!("session timeline on: the service granted it to this account");
                        Event::new("meta", "timeline_on").emit();
                    } else if !granted && was {
                        tracing::info!("session timeline off: the service no longer grants it");
                    }
                    if !granted {
                        let _ = tokio::fs::remove_file(&file).await;
                    }
                }
                // An older service (404) or a failure: off, asked again at the next tick.
                Err(_) => TIMELINE.set_granted(false),
            }
        }
        if !TIMELINE.is_on() {
            continue;
        }
        loop {
            let batch = TIMELINE.take_batch();
            if batch.is_empty() {
                break;
            }
            if forced {
                for record in &batch {
                    tracing::info!("session timeline (rig: logged here, no upload): {}", flat(record));
                }
                continue;
            }
            let body = json!({ "version": 1, "client": client, "records": batch });
            match api.post_telemetry(&body).await {
                Ok(()) => {}
                Err(cmux_mobile_link::api::ApiError::Status { status, .. })
                    if (400..500).contains(&status) && status != 429 =>
                {
                    // Refused as it is: sending it again cannot work.
                    tracing::debug!(status, "session timeline batch refused");
                }
                Err(_) => {
                    if let Value::Array(records) = body.get("records").cloned().unwrap_or_default() {
                        TIMELINE.put_back(records);
                    }
                    break;
                }
            }
        }
        // The ring on disk, for a later pull: rewritten when it moved.
        let seq = TIMELINE.lock().seq;
        if seq != written {
            written = seq;
            let lines: String = TIMELINE.snapshot().iter().map(|record| format!("{record}\n")).collect();
            let _ = tokio::fs::write(&file, lines).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hashes_match_the_phone() {
        // TimelineVocabulary.hash("phone-1") in CmuxTelemetryUplink (SessionTimelineTests pins the same value).
        assert_eq!(hash("phone-1"), PHONE_1);
        assert_eq!(trace("p", "m"), hash("p|m"));
        assert_eq!(hash("phone-1").len(), 16);
    }

    /// SHA-256("cmux-timeline-v1:phone-1"), first 8 bytes.
    const PHONE_1: &str = "8e8f00db2793d328";

    #[test]
    fn words_never_carry_text() {
        assert_eq!(word("daemon"), "daemon");
        assert_eq!(word("workspace.list"), "workspace_list");
        assert_eq!(word("TurnTls"), "turntls");
        assert_eq!(word("My Workspace"), "other");
        assert_eq!(word("/Users/me/project"), "other");
        assert_eq!(word(""), "other");
        assert_eq!(reason("signaling keepalive timed out"), "keepalive_timeout");
        assert_eq!(reason("TURN stream lost"), "turn_lost");
        assert_eq!(reason("could not read /Users/me/notes.md"), "other");
        assert_eq!(path_word("TurnTls"), "turn_tls");
        assert_eq!(path_word("HttpsRelay"), "relay");
        assert_eq!(path_word("NoPath"), "none");
        assert_eq!(path_word("direct-lan"), "direct");
    }

    #[test]
    fn nothing_is_kept_until_granted_and_everything_goes_when_it_ends() {
        let timeline = Timeline::new("abcd1234-ffff");
        timeline.set_mac("mac-1");
        timeline.record(Event::new("link", "up").phone("phone-1"));
        assert!(timeline.snapshot().is_empty());
        timeline.set_granted(true);
        timeline.record(
            Event::new("link", "up")
                .phone("phone-1")
                .id("path", "turn")
                .num("ms", 12)
                .reason("x at 10.0.0.7"),
        );
        let ring = timeline.snapshot();
        assert_eq!(ring.len(), 1);
        let fields = ring.first().and_then(|r| r.get("fields")).cloned().unwrap_or_default();
        assert_eq!(fields.pointer("/side/code"), Some(&json!("mac")));
        assert_eq!(fields.pointer("/peer/code"), Some(&json!(hash("phone-1"))));
        assert_eq!(fields.pointer("/mac/code"), Some(&json!(hash("mac-1"))));
        assert_eq!(fields.pointer("/trace/code"), Some(&json!(trace("phone-1", "mac-1"))));
        assert_eq!(fields.pointer("/reason/code"), Some(&json!("other")));
        assert_eq!(fields.pointer("/launch/code"), Some(&json!("abcd1234")));
        // The raw phone id is used for the hashes only.
        assert!(!ring.first().map(ToString::to_string).unwrap_or_default().contains("phone-1"));
        assert_eq!(timeline.take_batch().len(), 1);
        timeline.set_granted(false);
        assert!(timeline.snapshot().is_empty());
    }

    #[test]
    fn times_are_iso8601() {
        assert_eq!(iso8601(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso8601(1_796_888_642_123), "2026-12-10T07:44:02.123Z");
    }
}

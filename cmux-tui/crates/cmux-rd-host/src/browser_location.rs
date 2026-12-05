//! Location for web pages in `cmux-screen-sharing __browser-capture` (src/browser_capture.rs;
//! plans/cmux-next/browser-permissions-shared-helper.md §7.2): the helper, not cmux, runs
//! CoreLocation (src/mac/location.rs), so macOS asks for and charges the helper's own Location
//! Services grant, which a grant made later reaches with no restart (CoreLocation reports the new
//! status to the running worker). Chromium's system location source is process wide, so the
//! worker keeps one session per site (origin) the person allowed: CoreLocation runs only while
//! one is open, and a page's watch starts only then. Per site, not per tab: Chromium's Allow is a
//! one-time grant for the origin, which serves every tab that shows it until the last one closes
//! or navigates away, and the app closes the site's session then (the CEF shim's
//! location_sessions.h).
//!
//! SECURITY: a session opens only with the app's single-use consent for that tab and origin
//! (kind `location`, source `location`; [`Consent`]), minted when the person allowed it in cmux's
//! prompt bar (or cmux's site setting answered for them). macOS's prompt is shown only from an open
//! session. The last close stops CoreLocation.
//!
//! Lines, app to worker:
//!   {"location_open":{"id":N,"grant":"<32 hex>","browser":B,"origin":"https://..",
//!     "not_after_ms":T,"token":"<64 hex>"}} -> {"location":{"status":S,"services":bool}}
//!     (an open site answers its status again)
//!   {"location_close":{"origin":"https://.."}}
//!   {"location_watch":{"high_accuracy":bool}}  Chromium watches; fixes follow
//!   {"location_unwatch":{}}
//!   {"request_permission":{"kind":"location"}}  macOS's prompt (only while it never asked)
//! Worker to app: {"location":{"status":0|1|2,"services":bool}} on open and on every change
//! (0 not determined, 1 denied, 2 allowed; services: Location Services on), {"position":{
//! "latitude":..,"longitude":..,"accuracy":..,"altitude":..|null,"altitude_accuracy":..,
//! "heading":..,"speed":..,"timestamp_ms":..}}, {"location_error":{"code":1|2,"message":".."}}
//! (1 permission denied, 2 position unavailable), and {"location_refused":{"id":N,"browser":B
//! (each when the line had one),"reason":".."}} for a line it would not act on.

use crate::browser_capture::{Ask, Consent};
#[cfg(feature = "bench")]
use crate::mac::location::Fix;
use crate::mac::location::{Event, Location};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Arc;

/// Writes one line to the app.
pub type Emit = Arc<dyn Fn(&Value) + Send + Sync>;

/// The consent kind and source of a location session.
const KIND: &str = "location";

#[derive(Deserialize)]
struct Open {
    id: u64,
    grant: String,
    browser: i64,
    origin: String,
    not_after_ms: u64,
    token: String,
}

/// Where fixes come from.
enum Backend {
    Core(Location),
    /// Bench builds with `CMUX_RD_SYNTHETIC_LOCATION=1` (tests): allowed, and a fixed position on
    /// each watch. The Screen Sharing helper never has it (built without `bench`).
    #[cfg(feature = "bench")]
    Synthetic(Emit),
}

impl Backend {
    fn start(emit: &Emit) -> Result<Self, String> {
        #[cfg(feature = "bench")]
        if std::env::var_os("CMUX_RD_SYNTHETIC_LOCATION").is_some_and(|v| v == "1") {
            emit(&event_line(&synthetic_status()));
            return Ok(Self::Synthetic(emit.clone()));
        }
        let emit = emit.clone();
        Location::start(move |event| emit(&event_line(&event))).map(Self::Core)
    }

    fn status(&self) {
        match self {
            Self::Core(location) => location.status(),
            #[cfg(feature = "bench")]
            Self::Synthetic(emit) => emit(&event_line(&synthetic_status())),
        }
    }

    fn request(&self) {
        match self {
            Self::Core(location) => location.request(),
            #[cfg(feature = "bench")]
            Self::Synthetic(_) => {}
        }
    }

    fn watch(&self, high_accuracy: bool) {
        match self {
            Self::Core(location) => location.watch(high_accuracy),
            #[cfg(feature = "bench")]
            Self::Synthetic(emit) => {
                emit(&event_line(&Event::Position(synthetic_fix(high_accuracy))))
            }
        }
    }

    fn unwatch(&self) {
        match self {
            Self::Core(location) => location.unwatch(),
            #[cfg(feature = "bench")]
            Self::Synthetic(_) => {}
        }
    }
}

#[cfg(feature = "bench")]
fn synthetic_status() -> Event {
    Event::Status { status: 2, services: true }
}

/// A fixed point (accuracy 5 m when the page asked for high accuracy, else 100 m).
#[cfg(feature = "bench")]
fn synthetic_fix(high_accuracy: bool) -> Fix {
    let timestamp_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64() * 1000.0);
    Fix {
        latitude: 59.3293,
        longitude: 18.0686,
        accuracy: if high_accuracy { 5.0 } else { 100.0 },
        altitude: None,
        altitude_accuracy: -1.0,
        heading: -1.0,
        speed: -1.0,
        timestamp_ms,
    }
}

/// An event as the line the app reads.
pub fn event_line(event: &Event) -> Value {
    match event {
        Event::Status { status, services } => {
            json!({ "location": { "status": status, "services": services } })
        }
        Event::Position(fix) => json!({ "position": {
            "latitude": fix.latitude, "longitude": fix.longitude, "accuracy": fix.accuracy,
            "altitude": fix.altitude, "altitude_accuracy": fix.altitude_accuracy,
            "heading": fix.heading, "speed": fix.speed, "timestamp_ms": fix.timestamp_ms,
        } }),
        Event::Error { code, message } => {
            json!({ "location_error": { "code": code, "message": message } })
        }
    }
}

/// The sites' location sessions and CoreLocation while one is open.
pub struct PageLocation {
    emit: Emit,
    /// Origins with an open session.
    open: HashSet<String>,
    backend: Option<Backend>,
}

impl PageLocation {
    pub fn new(emit: Emit) -> Self {
        Self { emit, open: HashSet::new(), backend: None }
    }

    /// Acts on a location line; false when `verb` is not one.
    pub fn handle(&mut self, verb: &str, body: &Value, consent: &mut Consent, now_ms: u64) -> bool {
        match verb {
            "location_open" => self.open(body, consent, now_ms),
            "location_close" => match body.get("origin").and_then(Value::as_str) {
                Some(origin) => self.close(origin),
                None => self.refuse(None, None, "location_close needs an origin"),
            },
            "location_watch" => {
                let high = body.get("high_accuracy").and_then(Value::as_bool).unwrap_or(false);
                match self.backend.as_ref().filter(|_| !self.open.is_empty()) {
                    Some(backend) => backend.watch(high),
                    // Chromium watches with no page the person allowed: the page gets a denial.
                    None => (self.emit)(&event_line(&Event::Error {
                        code: 1,
                        message: "no page holds a location grant".into(),
                    })),
                }
            }
            "location_unwatch" => {
                if let Some(backend) = &self.backend {
                    backend.unwatch();
                }
            }
            "request_permission" if body.get("kind").and_then(Value::as_str) == Some(KIND) => {
                match self.backend.as_ref().filter(|_| !self.open.is_empty()) {
                    Some(backend) => backend.request(),
                    None => self.refuse(None, None, "no page holds a location grant"),
                }
            }
            _ => return false,
        }
        true
    }

    fn open(&mut self, body: &Value, consent: &mut Consent, now_ms: u64) {
        let id = body.get("id").and_then(Value::as_u64);
        let open = match Open::deserialize(body) {
            Ok(open) => open,
            Err(e) => {
                let browser = body.get("browser").and_then(Value::as_i64);
                return self.refuse(id, browser, &format!("location_open: {e}"));
            }
        };
        let ask = Ask {
            kind: KIND,
            source: KIND,
            grant: &open.grant,
            browser: open.browser,
            origin: &open.origin,
            not_after_ms: open.not_after_ms,
            token: &open.token,
        };
        if let Err(reason) = consent.check(&ask, now_ms) {
            eprintln!(
                "cmux-screen-sharing {}: location {} refused: {reason}",
                crate::browser_capture::MODE,
                open.id
            );
            return self.refuse(Some(open.id), Some(open.browser), reason);
        }
        match &self.backend {
            // A running CoreLocation answers with its status.
            Some(backend) => backend.status(),
            None => match Backend::start(&self.emit) {
                // A new one reports its status as its first event.
                Ok(backend) => self.backend = Some(backend),
                Err(e) => {
                    let reason = format!("location is unavailable: {e}");
                    return self.refuse(Some(open.id), Some(open.browser), &reason);
                }
            },
        }
        self.open.insert(open.origin);
    }

    /// Ends `origin`'s session; the last one stops CoreLocation.
    pub fn close(&mut self, origin: &str) {
        self.open.remove(origin);
        if self.open.is_empty() {
            // Dropping CoreLocation's thread stops updating first.
            self.backend = None;
        }
    }

    /// The worker ends: CoreLocation stops.
    pub fn end(&mut self) {
        self.open.clear();
        self.backend = None;
    }

    /// A line not acted on; the app tells the page of `browser` (the tab whose open it was).
    fn refuse(&self, id: Option<u64>, browser: Option<i64>, reason: &str) {
        let mut body = json!({ "reason": reason });
        if let Some(map) = body.as_object_mut() {
            if let Some(id) = id {
                map.insert("id".into(), json!(id));
            }
            if let Some(browser) = browser {
                map.insert("browser".into(), json!(browser));
            }
        }
        (self.emit)(&json!({ "location_refused": body }));
    }
}

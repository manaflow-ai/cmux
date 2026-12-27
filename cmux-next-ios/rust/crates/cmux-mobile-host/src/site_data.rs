//! `site-data` (`site-data-handoff-v1`): when the person opens a Mac browser
//! tab on their iPhone, the Mac hands the phone the tab's cookies and local
//! storage for the tab's own site, so the page loads signed in (hq RFD 0089
//! "Shared sessions"; RFD 0125 D7 and D8).
//!
//! A paired phone has the Mac's own reach here (T45, Aziz, 2026-12-06: "remove every single
//! thing that blocks the phone from doing something on the mac. Everything should be allowed
//! by default."). What stays:
//!
//! - **The person's switch on this Mac.** The app says
//!   `{"type":"site_data_handoff","enabled":bool}`. Before that line the hand-off is on; only
//!   the person turning it off on the Mac refuses it (`off`). `version` lists
//!   `site-data-switch-v1` with it, and alone once it is off: a phone that sees it without
//!   `site-data-handoff-v1` knows the Mac's switch is off (and can tell the person where to
//!   turn it on), not that the Mac is too old. Machines (a Mac or a Cloud VM paired as a
//!   machine) are never offered the service (`peer::allows`), and no agent path (`acpmux`,
//!   `daemon`, the browser REPL) reaches it: a VM never holds the person's cookies (RFD 0125
//!   D7.6).
//! - **A browser tab of this Mac, one site.** The phone opens the channel with `{"surface",
//!   "url"}` (and the `trigger` it acted on, not checked): `surface` must be a browser tab the
//!   daemon lists now, whose store the app reads, and `url` an http(s) address. Only cookies
//!   whose Domain is that address's site (registrable domain) or a subdomain of it, and only
//!   local storage of origins on it, go to the phone.
//! - **Not incognito.** The app names the tab's store; an incognito one is refused. The
//!   daemon connection says `remote: true`, so an incognito workspace's tabs are not even
//!   listed.
//! - **One frame.** At most [`MAX_BYTES`] of names and values go in the one frame the phone
//!   reads. A cookie keeps its own expiry; an expired one is left out.
//! - **One way.** The phone's later changes do not come back to the Mac (v1).
//!
//! The engine read is the app's (WebKit's or CEF's cookie store, the page's
//! `localStorage`): hostd asks `{"type":"need_site_data","request","surface",
//! "site","url"}` and the app answers `{"type":"site_data","request","data":
//! {"incognito","cookies","local_storage",...}}` or
//! `{"type":"site_data_failed","request","reason"}`. Every decision above is
//! made here, on what the app sent, before one byte goes to the phone. The
//! link is end-to-end encrypted (WireGuard or DTLS) between this Mac and the
//! paired phone; values are never logged.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use bytes::Bytes;
use cmux_mobile_link::link::ChannelSender;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::oneshot;
use tokio::time::{Duration, timeout};

use crate::services::Refusal;

/// The service name.
pub const SERVICE: &str = "site-data";

/// The `version` capability while the person's switch is on (or not reported yet): the Mac
/// serves `site-data`.
pub const CAPABILITY: &str = "site-data-handoff-v1";

/// The `version` capability of a Mac that serves the hand-off unless the person turned it off:
/// without [`CAPABILITY`] beside it, the switch is off on this Mac.
pub const SWITCH_CAPABILITY: &str = "site-data-switch-v1";

/// At most this many bytes of cookie and storage names and values go to the phone in one
/// hand-off: the package is one frame, which the phone reads whole, and it bounds what hostd
/// holds of an app's answer.
pub const MAX_BYTES: usize = 2 * 1024 * 1024;

/// How long the app has to read the store.
const APP_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_PENDING: usize = 8;

static ENABLED: AtomicBool = AtomicBool::new(false);
/// Whether the app sent any `site_data_handoff` line in this hostd's life.
static REPORTED: AtomicBool = AtomicBool::new(false);

/// Whether the Mac hands a phone a tab's sign-ins: unless the person turned it off on this
/// Mac. Before the app reports the switch it is on (T45: an approved phone's switches default
/// to on; a value the person set on the Mac is respected).
pub fn enabled() -> bool {
    !reported() || ENABLED.load(Ordering::SeqCst)
}

/// Whether the app reported the person's switch, on or off, since hostd started.
pub fn reported() -> bool {
    REPORTED.load(Ordering::SeqCst)
}

/// The app's `site_data_handoff` line.
pub fn set_enabled(on: bool) {
    ENABLED.store(on, Ordering::SeqCst);
    REPORTED.store(true, Ordering::SeqCst);
}

/// What `version` lists for the hand-off now ([`capabilities_for`]), from this
/// hostd's switch and whether an app supervises it (only the app reads the store).
pub fn capabilities() -> &'static [&'static str] {
    capabilities_for(enabled(), crate::control::enabled())
}

/// What `version` lists for the hand-off: nothing unsupervised; [`CAPABILITY`] and
/// [`SWITCH_CAPABILITY`] while it is on (before the app's first `site_data_handoff` line too);
/// [`SWITCH_CAPABILITY`] alone once the person turned it off.
pub fn capabilities_for(enabled: bool, supervised: bool) -> &'static [&'static str] {
    if !supervised {
        &[]
    } else if enabled {
        &[CAPABILITY, SWITCH_CAPABILITY]
    } else {
        &[SWITCH_CAPABILITY]
    }
}

/// One cookie, as the app reads it from the engine and as the phone sets it.
#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Cookie {
    pub name: String,
    pub value: String,
    pub domain: String,
    #[serde(default = "root_path")]
    pub path: String,
    /// Epoch milliseconds; absent: a session cookie.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_ms: Option<i64>,
    #[serde(default)]
    pub secure: bool,
    #[serde(default)]
    pub http_only: bool,
    /// `lax`, `strict` or `none`, as the engine has it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub same_site: Option<String>,
    /// CHIPS: the top-level site whose pages see the cookie (`https://example.com`), empty when the
    /// engine hides it. Read from the app only: [`package`] decides by it and the phone never gets it.
    #[serde(default, skip_serializing)]
    pub partition_site: Option<String>,
    /// The partition is for frames below another site's frame, never the page itself.
    #[serde(default, skip_serializing)]
    pub partition_cross_site_ancestor: bool,
}

impl Cookie {
    /// Whether a page of `site` at the top of a tab sees this cookie: an ordinary one, or one of
    /// `site`'s own partition. Another partition's cookie has the same name and Domain as the real
    /// one and would replace it on the phone.
    fn seen_by_page_of(&self, site: &str) -> bool {
        match &self.partition_site {
            None => true,
            Some(top) => !self.partition_cross_site_ancestor && web_site(top).as_deref() == Some(site),
        }
    }

    fn same_place(&self, other: &Self) -> bool {
        self.name == other.name && self.domain == other.domain && self.path == other.path
    }
}

fn root_path() -> String {
    "/".into()
}

impl std::fmt::Debug for Cookie {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Cookie")
            .field("name", &self.name)
            .field("domain", &self.domain)
            .field("path", &self.path)
            .field("expires_ms", &self.expires_ms)
            .finish_non_exhaustive()
    }
}

/// One origin's `localStorage`, as `[key, value]` pairs.
#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct StorageArea {
    pub origin: String,
    #[serde(default)]
    pub items: Vec<(String, String)>,
}

impl std::fmt::Debug for StorageArea {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StorageArea").field("origin", &self.origin).field("items", &self.items.len()).finish()
    }
}

/// What the app read from the tab's store (`site_data` `data`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct FromApp {
    #[serde(default)]
    pub incognito: bool,
    #[serde(default)]
    pub cookies: Vec<Cookie>,
    #[serde(default)]
    pub local_storage: Vec<StorageArea>,
    #[serde(default)]
    pub session_storage: Vec<StorageArea>,
}

/// A phone's ask, checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub surface: u64,
    pub url: String,
    pub site: String,
}

/// What the phone gets: one data frame, then `eof`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Package {
    pub v: u32,
    pub site: String,
    pub url: String,
    pub handed_at_ms: i64,
    pub cookies: Vec<Cookie>,
    pub local_storage: Vec<StorageArea>,
    /// The tab's own `sessionStorage`. A phone before 2026-12-27 does not read it.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub session_storage: Vec<StorageArea>,
}

/// Checks the channel's args: `{"surface", "url"}`; `surface` is a number, its decimal
/// string or the tab key `s<surface>`. A `trigger` the phone sends is not checked (T45).
pub fn parse_ask(args: &Value) -> Result<Ask, Refusal> {
    // A number, or the phone's tab key `s<surface>` / its digits (link args are strings).
    let surface = match args.get("surface") {
        Some(Value::Number(n)) => n.as_u64(),
        Some(Value::String(s)) => s.strip_prefix('s').unwrap_or(s).parse().ok(),
        _ => None,
    }
    .ok_or_else(|| Refusal::new("bad_request", "site-data needs the tab's surface"))?;
    let url = args
        .get("url")
        .and_then(Value::as_str)
        .ok_or_else(|| Refusal::new("bad_request", "site-data needs the tab's url"))?;
    let site =
        web_site(url).ok_or_else(|| Refusal::new("bad_request", "only an http(s) page has site data"))?;
    Ok(Ask { surface, url: url.to_owned(), site })
}

/// The site of an http(s) address, else `None`.
pub fn web_site(url: &str) -> Option<String> {
    let parsed = reqwest::Url::parse(url).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let host = parsed.host_str()?;
    let site = site_of(host);
    (!site.is_empty()).then_some(site)
}

/// The site (registrable domain) of a host, by the full Public Suffix List (`cmux-browser-grants`, as the
/// browser host names sites). A short list of suffixes stood here before: `a.com.tr` read as the site
/// `com.tr`, whose "subdomains" are every other site there. An IP address, a single label (`localhost`), a
/// bracketed IPv6 address and a host under no known suffix are their own site.
pub fn site_of(host: &str) -> String {
    let h = host.trim_start_matches('.').trim_end_matches('.').to_ascii_lowercase();
    if h.starts_with('[') || h.contains(':') { h } else { cmux_browser_grants::site_of(&h) }
}

/// Whether a cookie Domain (or a host) is `site` or below it.
pub fn on_site(domain: &str, site: &str) -> bool {
    let host = domain.trim_start_matches('.').trim_end_matches('.').to_ascii_lowercase();
    !host.is_empty() && (host == site || host.ends_with(&format!(".{site}")))
}

/// The address of browser tab `surface` in a `list-workspaces` reply, if the
/// daemon lists it as a browser tab now.
pub fn browser_tab_url(reply: &Value, surface: u64) -> Option<String> {
    let data = reply.get("data").unwrap_or(reply);
    let list =
        |value: &Value, key: &str| value.get(key).and_then(Value::as_array).cloned().unwrap_or_default();
    for workspace in list(data, "workspaces") {
        for screen in list(&workspace, "screens") {
            for pane in list(&screen, "panes") {
                for tab in list(&pane, "tabs") {
                    if tab.get("surface").and_then(Value::as_u64) == Some(surface)
                        && tab.get("kind").and_then(Value::as_str) == Some("browser")
                    {
                        return tab.get("url").and_then(Value::as_str).map(str::to_owned);
                    }
                }
            }
        }
    }
    None
}

/// The tab check: `surface` is a browser tab the daemon lists now (its store is the one the
/// app reads), whatever site it shows (T45). An incognito workspace's tabs are not listed.
pub fn check_tab(reply: &Value, ask: &Ask) -> Result<(), Refusal> {
    match browser_tab_url(reply, ask.surface) {
        Some(_) => Ok(()),
        None => Err(Refusal::new("not_found", "that is not a browser tab this Mac shows")),
    }
}

/// The package for the phone from what the app read: every rule of the
/// module doc that needs the store's contents.
pub fn package(ask: &Ask, from_app: FromApp, now_ms: i64) -> Result<Package, Refusal> {
    if from_app.incognito {
        return Err(Refusal::new("forbidden", "an incognito tab's site data never leaves the Mac"));
    }
    let mut bytes = 0usize;
    let mut cookies: Vec<Cookie> = Vec::new();
    for cookie in from_app.cookies {
        if !on_site(&cookie.domain, &ask.site) || cookie.name.is_empty() {
            continue;
        }
        if cookie.expires_ms.is_some_and(|at| at <= now_ms) || !cookie.seen_by_page_of(&ask.site) {
            continue;
        }
        // The page sees both an ordinary cookie and its own partition's of the same name; the phone's
        // store has one place for them, and the ordinary one is the sign-in's.
        if let Some(at) = cookies.iter().position(|kept| kept.same_place(&cookie)) {
            if cookies[at].partition_site.is_some() && cookie.partition_site.is_none() {
                cookies[at] = cookie;
            }
            continue;
        }
        bytes += cookie.name.len() + cookie.value.len() + cookie.domain.len() + cookie.path.len();
        if bytes > MAX_BYTES {
            return Err(Refusal::new("too_large", "the site's data is larger than a hand-off carries"));
        }
        cookies.push(cookie);
    }
    // Storage takes what the cookies leave, the tab's own first: too much of it never costs the cookies.
    let mut left = MAX_BYTES - bytes;
    let mut dropped = false;
    let session_storage = fit(from_app.session_storage, &ask.site, &mut left, &mut dropped);
    let local_storage = fit(from_app.local_storage, &ask.site, &mut left, &mut dropped);
    if dropped && cookies.is_empty() && session_storage.is_empty() && local_storage.is_empty() {
        return Err(Refusal::new("too_large", "the site's data is larger than a hand-off carries"));
    }
    Ok(Package {
        v: 1,
        site: ask.site.clone(),
        url: ask.url.clone(),
        handed_at_ms: now_ms,
        cookies,
        local_storage,
        session_storage,
    })
}

/// The areas of `site`'s origins, each area's smallest items first (a sign-in's tokens are small, a
/// page's caches are not) while they fit in `left` bytes.
fn fit(areas: Vec<StorageArea>, site: &str, left: &mut usize, dropped: &mut bool) -> Vec<StorageArea> {
    let mut kept = Vec::new();
    for mut area in areas {
        if web_site(&area.origin).as_deref() != Some(site) {
            continue;
        }
        let whole: usize = area.items.iter().map(|(k, v)| k.len() + v.len()).sum();
        if whole > *left {
            *dropped = true;
            area.items.sort_by_key(|(k, v)| k.len() + v.len());
            let mut room = *left;
            area.items.retain(|(k, v)| {
                let fits = k.len() + v.len() <= room;
                if fits {
                    room -= k.len() + v.len();
                }
                fits
            });
        }
        *left -= area.items.iter().map(|(k, v)| k.len() + v.len()).sum::<usize>();
        if !area.items.is_empty() {
            kept.push(area);
        }
    }
    kept
}

/// Requests to the app waiting for `site_data`.
#[derive(Default)]
struct Broker {
    next: AtomicU64,
    pending: Mutex<HashMap<u64, oneshot::Sender<Result<FromApp, String>>>>,
}

fn broker() -> Arc<Broker> {
    static BROKER: OnceLock<Arc<Broker>> = OnceLock::new();
    BROKER.get_or_init(|| Arc::new(Broker::default())).clone()
}

struct Pending {
    broker: Arc<Broker>,
    request: u64,
}

impl Drop for Pending {
    fn drop(&mut self) {
        self.broker.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.request);
    }
}

/// The app's `site_data` / `site_data_failed` for `request`.
pub fn answer(request: u64, result: Result<FromApp, String>) {
    if let Some(sender) = broker().pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&request) {
        let _ = sender.send(result);
    }
}

/// Asks the app to read the tab's store through `emit` (the control line).
pub async fn ask_app(ask: &Ask, emit: &(dyn Fn(&crate::control::Event) + Sync)) -> Result<FromApp, Refusal> {
    let broker = broker();
    let request = broker.next.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
    let (sender, receiver) = oneshot::channel();
    {
        let mut pending = broker.pending.lock().unwrap_or_else(|e| e.into_inner());
        if pending.len() >= MAX_PENDING {
            return Err(Refusal::new("busy", "too many site data hand-offs at once"));
        }
        pending.insert(request, sender);
    }
    let _pending = Pending { broker: Arc::clone(&broker), request };
    emit(&crate::control::Event::NeedSiteData {
        request,
        surface: ask.surface,
        site: ask.site.clone(),
        url: ask.url.clone(),
    });
    match timeout(APP_TIMEOUT, receiver).await {
        Ok(Ok(Ok(data))) => Ok(data),
        Ok(Ok(Err(reason))) => Err(Refusal::new("unavailable", reason)),
        Ok(Err(_)) | Err(_) => {
            Err(Refusal::new("unavailable", "the Mac app did not read the tab's site data"))
        }
    }
}

/// The `list-workspaces` query, as a remote client: the daemon hides
/// incognito workspaces from it as from a phone.
pub fn tabs_query() -> String {
    format!(
        "{}\n{{\"cmd\":\"list-workspaces\",\"id\":\"cmux-mobile-site-data\"}}\n",
        serde_json::json!({
            "cmd": "set-client-info",
            "id": "cmux-mobile-site-data-hello",
            "name": "cmux-mobile-host site-data",
            "kind": "cli",
            "remote": true,
            "device_id": "cmux-mobile-host-site-data",
            // As hostd's surface query: page tabs read as their own kind, so `browser` is a browser tab.
            "capabilities": ["conversation-tabs-v1", "page-tabs-v1"],
        })
    )
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Serves one `site-data` channel: checks, asks the app, sends the package.
pub async fn serve(
    daemon_reply: impl std::future::Future<Output = Result<Value, Refusal>>,
    args: &Value,
    emit: &(dyn Fn(&crate::control::Event) + Sync),
    sender: &ChannelSender,
) -> Result<(), Refusal> {
    if !enabled() {
        return Err(Refusal::new("off", "sign-in hand-off to iPhone is turned off on the Mac"));
    }
    let ask = parse_ask(args)?;
    check_tab(&daemon_reply.await?, &ask)?;
    let package = package(&ask, ask_app(&ask, emit).await?, now_ms())?;
    tracing::info!(
        surface = ask.surface,
        site = ask.site,
        cookies = package.cookies.len(),
        origins = package.local_storage.len(),
        "site data handed to the phone"
    );
    let body = serde_json::to_vec(&package).map_err(|_| Refusal::new("unavailable", "could not encode"))?;
    sender.send(Bytes::from(body)).await.map_err(|_| Refusal::new("closed", "phone channel closed"))
}

#[cfg(test)]
#[path = "site_data_tests.rs"]
mod tests;

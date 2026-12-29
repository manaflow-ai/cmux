//! One headless Chromium per (host, profile) as a [`TabSource`] (item 4b,
//! ff decisions D1-D3, 2026-10-06).
//!
//! Every headless session of a profile is a view of one browser: the session
//! engine ([`crate::provider_engine::ProviderEngine`]) keeps the ownership
//! rules (created tabs close at the session's end unless kept, leases), so a
//! tab a one-shot run kept is there for the next session. The browser lives
//! while a session is attached or a kept tab is open (D3); the host closes
//! it, with its kept tabs, when it exits. One cookie jar per (host, profile)
//! matches D12's per-workspace agent profile; isolation between sessions of
//! one profile needs a proxy context (`session.configure {proxy}`).

use crate::cdp::CdpDriver;
use crate::cdp::pipe::HeadlessChromium;
use crate::driver::{Driver, EventSink, Reply, RequestFilter, RequestInfo};
use crate::lease::{LeaseCaller, LeaseError, LeaseOp, LeaseTable};
use crate::protocol::{DriverError, DriverEvent};
use crate::provider::LeaseState;
use crate::tab_source::{PolicyLogSink, TabCall, TabRow, TabSource};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::Instant;

type Subscribers = Arc<Mutex<Vec<(u64, EventSink)>>>;

/// A session's request filter and the tabs it drives.
struct SessionFilter {
    filter: RequestFilter,
    tabs: HashSet<String>,
}

/// One running Chromium and the driver on it; a crashed one is replaced
/// (`crate::headless_relaunch`).
pub(crate) struct Live {
    pub(crate) driver: CdpDriver,
    // Last: the browser stops after the driver let go of it.
    chromium: HeadlessChromium,
}

impl std::ops::Deref for Live {
    type Target = CdpDriver;
    fn deref(&self) -> &CdpDriver {
        &self.driver
    }
}

impl Live {
    /// Launches Chromium (on the profile of the `dead` one, after a crash)
    /// and takes it over; its events go to the source `me` names.
    pub(crate) fn start(
        options: &crate::cdp::pipe::HeadlessOptions,
        agent_source: Arc<str>,
        me: &Arc<std::sync::OnceLock<Weak<HeadlessSource>>>,
        dead: Option<&Live>,
    ) -> Result<Live, DriverError> {
        let chromium = match dead {
            Some(dead) => dead.chromium.relaunch(options),
            None => HeadlessChromium::launch(options),
        }
        .map_err(|e| DriverError::closed(format!("engine_unavailable: headless: {e}")))?;
        let sink_me = me.clone();
        let driver = CdpDriver::attach_browser(
            chromium.connection().clone(),
            agent_source,
            Arc::new(move |event: DriverEvent| {
                if let Some(source) = sink_me.get().and_then(Weak::upgrade) {
                    source.publish(event);
                }
            }),
        )?;
        driver.save_downloads_in(chromium.downloads_dir())?;
        // Headless: no person can see an Open panel, every tab intercepts.
        driver.intercept_all_choosers(options.headless);
        // Chromium opens a start tab; it is no session's tab, so sessions
        // start with none (headless Chromium keeps running without tabs). A
        // headful browser keeps it: its window is the person's, and new tabs
        // need a window to open in ("Failed to open a new tab" without one).
        let start_tabs =
            if options.headless { driver.call("tabs.list", &json!({})).ok() } else { None };
        if let Some(Value::Array(tabs)) = start_tabs {
            for tab in tabs {
                if let Some(target) = tab.get("targetId").and_then(Value::as_str) {
                    let _ = driver.call("tabs.close", &json!({"targetId": target}));
                }
            }
        }
        Ok(Live { driver, chromium })
    }
}

pub struct HeadlessSource {
    /// The running browser (replaced after a crash).
    pub(crate) live: Mutex<Arc<Live>>,
    /// What a relaunch needs: the launch options and the page agent.
    pub(crate) options: crate::cdp::pipe::HeadlessOptions,
    pub(crate) agent_source: Arc<str>,
    /// This source, for the event sink and hooks of a relaunched browser.
    pub(crate) me: Arc<std::sync::OnceLock<Weak<HeadlessSource>>>,
    /// One relaunch at a time, and how the last one went.
    pub(crate) relaunches: Mutex<crate::headless_relaunch::Relaunches>,
    /// The browser a relaunch is reopening tabs in: its events are not the
    /// sessions' yet.
    pub(crate) reopening: Mutex<Option<Arc<Live>>>,
    /// Tab ids across relaunches (`crate::headless_relaunch`).
    pub(crate) ids: Mutex<crate::headless_relaunch::TabIds>,
    pub(crate) profile: String,
    subscribers: Subscribers,
    next_subscriber: AtomicU64,
    leases: Mutex<LeaseTable>,
    filters: Mutex<HashMap<u64, SessionFilter>>,
    /// Which session gets each event (item 4c).
    routes: Mutex<crate::headless_routes::Routes>,
    /// Each subscriber's policy log (D2 log).
    policy_logs: Mutex<HashMap<u64, PolicyLogSink>>,
    /// Tab -> the sessions that called it (bounded: per tab until
    /// `tab.closed`, per session until its end). When the last one leaves,
    /// the input it left pressed is released.
    driven: Mutex<HashMap<String, HashSet<u64>>>,
    /// Which tabs run at full rate (chief, 2026-10-06): those a session
    /// drove in the last 30 s.
    activity: Mutex<crate::headless_activity::Activity>,
    /// Each session's `session.configure` options (item 4d).
    pub(crate) configs: Mutex<crate::headless_configure::Configs>,
    /// When an unused browser closes (`crate::headless_linger`).
    linger: Mutex<crate::headless_linger::Linger>,
    linger_wake: Condvar,
    /// Each session's connection policy (crate::headless_policy).
    pub(crate) policies: Mutex<crate::headless_policy::Policies>,
    /// The isolated host's egress listener, for the policy listeners.
    pub(crate) egress: Option<std::net::SocketAddr>,
    /// The browser runs headless: nobody sees its tabs (a headful one is a
    /// Cloud user's window). Sessions learn it as the `headless` capability.
    headless: bool,
}

/// A fetch's id on the shared driver: the session's own id with the
/// session in front, so two sessions' fetches never meet.
fn fetch_id(session: u64, id: &str) -> String {
    format!("s{session}/{id}")
}

impl HeadlessSource {
    /// Launches the browser of `profile` and takes it over.
    pub fn launch(
        options: &crate::cdp::pipe::HeadlessOptions,
        agent_source: Arc<str>,
        profile: &str,
    ) -> Result<Arc<HeadlessSource>, DriverError> {
        let me: Arc<std::sync::OnceLock<Weak<HeadlessSource>>> = Arc::default();
        let live = Live::start(options, agent_source.clone(), &me, None)?;
        let source = Arc::new(HeadlessSource {
            live: Mutex::new(Arc::new(live)),
            options: options.clone(),
            agent_source,
            me: me.clone(),
            relaunches: Mutex::default(),
            reopening: Mutex::default(),
            ids: Mutex::default(),
            profile: profile.to_owned(),
            subscribers: Subscribers::default(),
            next_subscriber: AtomicU64::new(1),
            leases: Mutex::default(),
            filters: Mutex::default(),
            routes: Mutex::default(),
            policy_logs: Mutex::default(),
            driven: Mutex::default(),
            activity: Mutex::default(),
            configs: Mutex::default(),
            linger: Mutex::default(),
            linger_wake: Condvar::new(),
            policies: Mutex::default(),
            egress: options.egress_listener,
            headless: options.headless,
        });
        let _ = me.set(Arc::downgrade(&source));
        source.install_popup_hook(&source.driver());
        Ok(source)
    }

    /// The running browser's driver.
    pub(crate) fn driver(&self) -> Arc<Live> {
        self.live.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// A driver call under the sessions' tab ids (`crate::headless_relaunch`).
    pub(crate) fn call(&self, method: &str, params: &Value) -> Result<Value, DriverError> {
        let mut result =
            self.on_live(method, params, |driver, params| driver.call(method, params))?;
        self.ids().to_stable(&mut result);
        Ok(result)
    }

    /// Tells the source of each popup `driver` sees.
    pub(crate) fn install_popup_hook(self: &Arc<Self>, driver: &CdpDriver) {
        let weak = Arc::downgrade(self);
        driver.set_popup_hook(Some(Arc::new(move |popup: &str, opener: &str| {
            if let Some(source) = weak.upgrade() {
                let (popup, opener) = {
                    let ids = source.ids();
                    (ids.stable(popup).to_owned(), ids.stable(opener).to_owned())
                };
                source.adopt_popup(&popup, &opener);
            }
        })));
    }

    /// True while a session is attached or a tab (a kept one) is open: the
    /// browser must stay (D3).
    /// A crashed browser's tabs count: the next call reopens them.
    pub fn in_use(&self) -> bool {
        !self.subscribers.lock().unwrap_or_else(PoisonError::into_inner).is_empty()
            || matches!(self.driver().call("tabs.list", &json!({})), Ok(Value::Array(tabs)) if !tabs.is_empty())
    }

    pub fn is_open(&self) -> bool {
        self.driver().is_open()
    }

    /// The running Chromium's process id (tests stop it by its own pid).
    pub fn browser_pid(&self) -> Option<u32> {
        self.driver().chromium.pid()
    }

    /// Launches the browser again if it died, with its tabs; false when it
    /// cannot start.
    pub fn relaunch_if_closed(&self) -> bool {
        self.live_or_relaunch().is_ok()
    }

    /// Installs the combined filter: a request of a tab is refused when a
    /// session that drives the tab refuses it; a fetch shell's requests
    /// follow the session that fetches; a tab no session drives yet (a
    /// popup whose opener no session drives) follows every session's
    /// filter. A popup of a driven tab is its opener's sessions' from its
    /// first request (`adopt_popup`).
    fn sync_filter(self: &Arc<Self>) {
        self.sync_filter_on(&self.driver());
    }

    /// `sync_filter` on `driver` (a relaunched browser's, before it reopens
    /// the tabs).
    pub(crate) fn sync_filter_on(self: &Arc<Self>, driver: &CdpDriver) {
        let any = !self.filters.lock().unwrap_or_else(PoisonError::into_inner).is_empty();
        if !any {
            driver.set_request_filter(None);
            return;
        }
        let weak: Weak<HeadlessSource> = Arc::downgrade(self);
        driver.set_request_filter(Some(Arc::new(move |request: &RequestInfo<'_>| {
            let Some(source) = weak.upgrade() else {
                return Some(crate::headless_relaunch::CLOSED.to_owned());
            };
            let owner = source
                .driver()
                .shell_fetch_id(request.target)
                .and_then(|id| id.strip_prefix('s')?.split_once('/')?.0.parse::<u64>().ok());
            // The sessions name a reopened tab by the id they know.
            let target = source.ids().stable(request.target).to_owned();
            let request = &RequestInfo { target: &target, url: request.url, kind: request.kind };
            let filters: Vec<RequestFilter> = {
                let filters = source.filters.lock().unwrap_or_else(PoisonError::into_inner);
                let driving: Vec<RequestFilter> = filters
                    .iter()
                    .filter(|(session, s)| {
                        owner.map_or(s.tabs.contains(request.target), |owner| **session == owner)
                    })
                    .map(|(_, s)| s.filter.clone())
                    .collect();
                if driving.is_empty() && owner.is_none() {
                    filters.values().map(|s| s.filter.clone()).collect()
                } else {
                    driving
                }
            };
            filters.iter().find_map(|f| f(request))
        })));
    }

    /// A popup is driven by the sessions that drive its opener, from before
    /// its first request: their request filters and response checks apply
    /// to it, and no other session's (cx-m0do). Only the maps change: the
    /// popup is paused, so no CDP call here (the installed filter reads the
    /// session tabs per request).
    fn adopt_popup(&self, popup: &str, opener: &str) {
        let sessions: Vec<u64> = {
            let mut driven = self.driven.lock().unwrap_or_else(PoisonError::into_inner);
            let sessions: Vec<u64> =
                driven.get(opener).map(|s| s.iter().copied().collect()).unwrap_or_default();
            if !sessions.is_empty() {
                driven.entry(popup.to_owned()).or_default().extend(sessions.iter().copied());
            }
            sessions
        };
        let mut filters = self.filters.lock().unwrap_or_else(PoisonError::into_inner);
        for session in sessions {
            if let Some(filter) = filters.get_mut(&session) {
                filter.tabs.insert(popup.to_owned());
            }
        }
    }

    fn drive(self: &Arc<Self>, session: u64, target: &str) {
        self.driven
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(target.to_owned())
            .or_default()
            .insert(session);
        self.active(target);
        // Headful: a tab a session drives intercepts its file choosers. On
        // every call: the first (tabs.open) can come before the driver
        // knows the tab; the driver does nothing once it is on.
        self.driver().set_tab_choosers(&self.real_id(target), true);
        let changed = self
            .filters
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get_mut(&session)
            .is_some_and(|s| s.tabs.insert(target.to_owned()));
        if changed {
            self.sync_filter();
        }
    }
}

impl HeadlessSource {
    /// A tab's URL ("" when the tab is gone).
    fn tab_url(&self, target: &str) -> String {
        let Ok(Value::Array(tabs)) = self.driver().call("tabs.list", &json!({})) else {
            return String::new();
        };
        let target = self.real_id(target);
        tabs.iter()
            .find(|tab| tab["targetId"] == target.as_str())
            .and_then(|tab| tab["url"].as_str())
            .unwrap_or("")
            .to_owned()
    }

    /// The open tabs `session` created and did not keep.
    pub(crate) fn routes_tabs_of(&self, session: u64) -> Vec<String> {
        self.routes().tabs_of(session)
    }

    fn routes(&self) -> std::sync::MutexGuard<'_, crate::headless_routes::Routes> {
        self.routes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A session drove `target` now (or the tab just opened): it runs at full
    /// rate, and tabs quiet for 30 s are throttled (lazily, no timer).
    fn active(&self, target: &str) {
        let changes = self
            .activity
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            // The clock is injected at Activity's API (its tests pass times).
            .drove(target, Instant::now());
        for (tab, throttled) in changes {
            self.driver().set_tab_throttled(&self.real_id(&tab), throttled);
        }
    }

    /// Delivers a driver event (on the driver's event thread, which may call
    /// the driver): to one session, to every session, or, when no session
    /// takes a dialog or download, the host answers it and logs it (D2).
    pub(crate) fn publish(&self, mut event: DriverEvent) {
        use crate::headless_routes::{Route, unrouted_entry};
        if self.answer_while_reopening(&event) {
            return;
        }
        self.ids().to_stable(&mut event.payload);
        let sinks: Vec<(u64, EventSink)> =
            self.subscribers.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let attached = |session: u64| sinks.iter().any(|(s, _)| *s == session);
        if event.name == "tab.closed"
            && let Some(target) = event.payload.get("targetId").and_then(Value::as_str)
        {
            self.driven.lock().unwrap_or_else(PoisonError::into_inner).remove(target);
            self.ids().closed(target);
            self.activity.lock().unwrap_or_else(PoisonError::into_inner).closed(target);
            // A closed tab takes its automation lease with it (as the app's
            // tab.gone does): the table stays bounded.
            let gone = LeaseOp::TargetGone { target: target.to_owned() };
            let _ = self.leases.lock().unwrap_or_else(PoisonError::into_inner).apply(
                &gone,
                &LeaseCaller::default(),
                0,
            );
        }
        // A new tab (a popup too) starts at full rate and cools down.
        if event.name == "tab.created"
            && let Some(target) = event.payload.get("targetId").and_then(Value::as_str)
        {
            self.active(target);
        }
        let route = self.routes().route(&event, &attached);
        match route {
            Route::Everyone => sinks.iter().for_each(|(_, sink)| sink(event.clone())),
            Route::Session(session) => {
                sinks
                    .iter()
                    .filter(|(s, _)| *s == session)
                    .for_each(|(_, sink)| sink(event.clone()));
            }
            Route::Unrouted(kind) => {
                let target = event.payload.get("targetId").cloned().unwrap_or(Value::Null);
                let action = match kind {
                    // beforeunload too: the page stays.
                    "dialog" => {
                        let dialog = event.payload.get("dialogId").cloned().unwrap_or(Value::Null);
                        let real = self.real_id(target.as_str().unwrap_or(""));
                        let _ = self.driver().call(
                            "dialog.respond",
                            &json!({"targetId": real, "dialogId": dialog, "accept": false}),
                        );
                        "dismissed"
                    }
                    "download" if event.name == "download.started" => {
                        let id = event.payload.get("downloadId").cloned().unwrap_or(Value::Null);
                        let _ = self.driver().call("download.cancel", &json!({"downloadId": id}));
                        "cancelled"
                    }
                    "download" => "dropped",
                    // filechooser: the page sees the browser's cancel.
                    _ => {
                        let chooser =
                            event.payload.get("chooserId").cloned().unwrap_or(Value::Null);
                        let real = self.real_id(target.as_str().unwrap_or(""));
                        let _ = self.driver().call(
                            "filechooser.respond",
                            &json!({"targetId": real, "chooserId": chooser, "cancel": true}),
                        );
                        "cancelled"
                    }
                };
                let url = self.tab_url(target.as_str().unwrap_or(""));
                let entry = unrouted_entry(&event, action, &url);
                let log_session = {
                    let mut routes = self.routes();
                    routes.log_unrouted(entry.clone());
                    routes.log_session(target.as_str().unwrap_or(""))
                };
                // The tab's opener, while it is attached, sees it in its
                // own policy log.
                let sink = log_session.filter(|s| attached(*s)).and_then(|session| {
                    self.policy_logs
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .get(&session)
                        .cloned()
                });
                if let Some(sink) = sink {
                    sink(entry);
                }
            }
        }
    }
}

/// The source as the session engine sees it (an `Arc`, for the filter's
/// weak reference).
pub struct SharedHeadless(pub Arc<HeadlessSource>);

impl TabSource for SharedHeadless {
    /// A crashed browser is launched again with its tabs: closed only when
    /// it cannot start.
    fn closed_reason(&self) -> Option<String> {
        (!self.0.relaunch_if_closed()).then(|| crate::headless_relaunch::CLOSED.to_owned())
    }

    fn subscribe(&self, sink: EventSink) -> u64 {
        let id = self.0.next_subscriber.fetch_add(1, Ordering::Relaxed);
        self.0.subscribers.lock().unwrap_or_else(PoisonError::into_inner).push((id, sink));
        id
    }

    fn unsubscribe(&self, id: u64) {
        self.0.subscribers.lock().unwrap_or_else(PoisonError::into_inner).retain(|(s, _)| *s != id);
        self.0.policy_logs.lock().unwrap_or_else(PoisonError::into_inner).remove(&id);
    }

    fn policy_log(&self, id: u64, sink: PolicyLogSink) {
        self.0.policy_logs.lock().unwrap_or_else(PoisonError::into_inner).insert(id, sink);
    }

    /// The browser's tabs; every tab of the profile shares its data store.
    fn tab_rows(&self, _engine: &str) -> Vec<TabRow> {
        let Ok(Value::Array(tabs)) = self.0.call("tabs.list", &json!({})) else {
            return Vec::new();
        };
        tabs.iter()
            .filter_map(|tab| {
                Some(TabRow {
                    target_id: tab["targetId"].as_str()?.to_owned(),
                    title: tab["title"].as_str().unwrap_or("").to_owned(),
                    url: tab["url"].as_str().unwrap_or("").to_owned(),
                    active: tab["active"].as_bool().unwrap_or(false),
                    window_id: tab.get("windowId").cloned().unwrap_or(json!(1)),
                    state: "live".to_owned(),
                    data_store: tab["targetId"]
                        .as_str()
                        .and_then(|target| self.0.data_store_of(target))
                        .unwrap_or_else(|| self.0.profile.clone()),
                    opener: tab["openerTargetId"].as_str().map(str::to_owned),
                    incognito: tab["targetId"]
                        .as_str()
                        .is_some_and(|target| self.0.is_incognito(target)),
                })
            })
            .collect()
    }

    fn tab_engine(&self, target_id: &str) -> Option<String> {
        let Ok(Value::Array(tabs)) = self.0.call("tabs.list", &json!({})) else {
            return None;
        };
        tabs.iter().any(|tab| tab["targetId"] == target_id).then(|| "headless".to_owned())
    }

    /// The driver refuses browser pages itself.
    /// An incognito tab is never kept: its store closes with its session.
    fn refusal(&self, method: &str, target_id: &str) -> Option<DriverError> {
        (method == "tab.keep" && self.0.is_incognito(target_id)).then(|| {
            DriverError::new(
                crate::protocol::ErrorCode::Forbidden,
                "tab.keep: an incognito tab closes with its session; it cannot be kept",
            )
        })
    }

    fn lease(&self, op: &LeaseOp, caller: &LeaseCaller) -> Result<(), LeaseError> {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0);
        self.0
            .leases
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .apply(op, caller, now)
            .map(|_| ())
    }

    fn lease_state(&self, target_id: &str) -> Option<LeaseState> {
        self.0
            .leases
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(target_id)
            .map(|record| record.lease.state)
    }

    fn call(&self, method: &str, params: &Value) -> Result<Value, DriverError> {
        self.0.call(method, params)
    }

    fn opened(&self, session: u64, target_id: &str) {
        self.0.routes().created(session, target_id);
        self.0.drive(session, target_id);
    }

    fn driven_by_others(&self, session: u64, target_id: &str) -> bool {
        let driven = self.0.driven.lock().unwrap_or_else(PoisonError::into_inner);
        driven
            .get(target_id)
            .is_some_and(|sessions| !sessions.is_empty() && !sessions.contains(&session))
    }

    fn kept(&self, session: u64, target_id: &str) {
        let created = self.0.routes().is_creator(session, target_id);
        self.0.configure_kept(session, target_id, created);
        self.0.routes().kept(session, target_id);
    }

    fn open_tab(&self, session: u64, params: &Value) -> Result<Value, DriverError> {
        self.0.open_configured(session, params)
    }

    fn session_call(
        &self,
        session: u64,
        method: &str,
        params: &Value,
    ) -> Option<Result<Value, DriverError>> {
        // Tab-less calls reach the browser as they did with a browser per
        // session (fetch shells, the profile's cookies, downloads).
        let mut params = params.clone();
        if let Some(id) = params.get("fetchId").and_then(Value::as_str) {
            params.set("fetchId", json!(fetch_id(session, id)));
        }
        if method == "session.configure" {
            return Some(self.0.configure(session, &params));
        }
        // Only the host names a store: tab-less cookies.* use the
        // session's proxy store, else the profile's.
        if let Some(fields) = params.as_object_mut() {
            fields.remove("browserContextId");
        }
        if method.starts_with("cookies.") {
            match self.0.cookie_store_of(session) {
                Ok(Some(context)) => {
                    params.set("browserContextId", json!(context));
                }
                Ok(None) => {}
                Err(error) => return Some(Err(error)),
            }
        }
        // A tab-less fetch runs in a hidden shell of the profile's store,
        // which would send and keep the profile's cookies.
        if method == "net.fetch" && self.0.session_incognito(session) {
            return Some(Err(DriverError::new(
                crate::protocol::ErrorCode::Unsupported,
                "net.fetch: a fetch with no tab is not supported in an incognito session; pass the targetId of one of its tabs",
            )));
        }
        Some(self.0.call(method, &params))
    }

    fn tab_call(&self, call: &TabCall<'_>) -> Result<Reply, DriverError> {
        self.0.connection_policy_refusal(call.session, call.method, call.target_id)?;
        self.0.drive(call.session, call.target_id);
        match call.method {
            // The events this session has a handler for in the tab (routing).
            "tab.handleEvents" => {
                let events = call.params["events"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                self.0.routes().handle_events(call.session, call.target_id, events);
                return Ok(Reply::Value(Value::Null));
            }
            // Only the session a dialog went to answers it.
            "dialog.respond" => {
                let dialog = call.params["dialogId"].as_str().unwrap_or("");
                let owner = self.0.routes().dialog_owner(dialog);
                if owner.is_some_and(|owner| owner != call.session) {
                    return Err(DriverError::not_found(format!("No dialog {dialog}")));
                }
                self.0.routes().dialog_answered(dialog);
            }
            // Copy, Cut and Paste run only in tabs a session created
            // (driver-protocol.md), refused before a key reaches the page.
            "input.key"
                if crate::cdp::clipboard::shortcut(call.method, call.params).is_some()
                    && !self.0.routes().is_creator(call.session, call.target_id) =>
            {
                return Err(DriverError::new(
                    crate::protocol::ErrorCode::Unsupported,
                    "Copy, Cut and Paste run only in tabs a session created; refused in a user's tab",
                ));
            }
            // Only the session a file chooser went to answers it.
            "filechooser.respond" => {
                let chooser = call.params["chooserId"].as_str().unwrap_or("");
                let owner = self.0.routes().chooser_owner(chooser);
                if owner.is_some_and(|owner| owner != call.session) {
                    return Err(DriverError::not_found(format!("No file chooser {chooser}")));
                }
                self.0.routes().chooser_answered(chooser);
            }
            _ => {}
        }
        // A dialog or chooser the page opens during this call is the caller's.
        let reads = call.observe.is_some() || call.method == "tab.info";
        if !reads {
            self.0.routes().call_started(call.session, call.target_id);
        }
        let mut result = self.dispatch(call);
        if !reads {
            self.0.routes().call_ended(call.session, call.target_id);
        }
        // Host diagnostics for the person only: the events of this tab no
        // session took (the host's bounded log, D2).
        if call.method == "tab.info"
            && call.origin == "user"
            && let Ok(Reply::Value(Value::Object(info))) = &mut result
        {
            info.insert(
                "unroutedEvents".into(),
                Value::Array(self.0.routes().unrouted_for(call.target_id)),
            );
        }
        result
    }

    fn set_request_filter(
        &self,
        session: u64,
        _engine: &str,
        filter: Option<RequestFilter>,
    ) -> bool {
        {
            let mut filters = self.0.filters.lock().unwrap_or_else(PoisonError::into_inner);
            match filter {
                Some(filter) => {
                    let tabs = filters.remove(&session).map(|s| s.tabs).unwrap_or_default();
                    filters.insert(session, SessionFilter { filter, tabs });
                }
                None => {
                    filters.remove(&session);
                }
            }
        }
        self.0.sync_filter();
        true
    }

    fn set_connection_policy(
        &self,
        session: u64,
        _engine: &str,
        policy: Option<crate::policy_proxy::ConnectionPolicy>,
    ) -> Result<bool, DriverError> {
        self.0.set_connection_policy(session, policy)
    }

    fn outside_connection_policy(&self, session: u64, target_id: &str) -> bool {
        self.0.outside_connection_policy(session, target_id)
    }

    fn session_ended(&self, session: u64) {
        self.0.connection_policy_ended(session);
        self.0.configure_ended(session);
        // Its open dialogs are dismissed (beforeunload: the page stays) and
        // its file choosers cancelled (driver-protocol.md: when the session
        // leaves the tab).
        let left = self.0.routes().session_ended(session);
        for (target, dialog) in left.dialogs {
            let _ = self.0.call(
                "dialog.respond",
                &json!({"targetId": target, "dialogId": dialog, "accept": false}),
            );
        }
        for (target, chooser) in left.choosers {
            let _ = self.0.call(
                "filechooser.respond",
                &json!({"targetId": target, "chooserId": chooser, "cancel": true}),
            );
        }
        // The last session left these tabs: release what was left pressed.
        let left: Vec<String> = {
            let mut driven = self.0.driven.lock().unwrap_or_else(PoisonError::into_inner);
            let mut left = Vec::new();
            driven.retain(|target, sessions| {
                if sessions.remove(&session) && sessions.is_empty() {
                    left.push(target.clone());
                }
                !sessions.is_empty()
            });
            left
        };
        for target in left {
            let real = self.0.real_id(&target);
            let _ = self.0.driver().release_held_input(&real);
            // Headful: the person's Open panel again.
            self.0.driver().set_tab_choosers(&real, false);
        }
        let removed = self
            .0
            .filters
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&session)
            .is_some();
        if removed {
            self.0.sync_filter();
        }
    }

    fn capabilities(&self, _engine: &str) -> Vec<&'static str> {
        let mut capabilities = self.0.driver().capabilities();
        // Incognito tabs (private data P1, headless_configure.rs).
        capabilities.push("incognito");
        // Tabs nobody sees: the REPL's agent pointer skips the human path
        // there (js/runtime-core.js Session).
        if self.0.headless {
            capabilities.push("headless");
        }
        capabilities
    }
}

impl SharedHeadless {
    fn dispatch(&self, call: &TabCall<'_>) -> Result<Reply, DriverError> {
        let mut params = call.params.clone();
        // A tab call's store is its tab's; only the host names one.
        if let Some(fields) = params.as_object_mut() {
            fields.remove("browserContextId");
        }
        if let Some(id) = params.get("fetchId").and_then(Value::as_str) {
            params.set("fetchId", json!(fetch_id(call.session, id)));
        }
        if call.raw {
            // Script values keep the page's key order (a9 raw_value).
            return self.0.on_live(call.method, &params, |driver, params| {
                driver.call_reply_announced(call.method, params, &mut || {})
            });
        }
        self.0.call(call.method, &params).map(Reply::Value)
    }
}

/// The shared browsers of a host, by profile (D3: a browser stays while a
/// session is attached or a kept tab is open).
pub type HeadlessBrowsers = Arc<Mutex<HashMap<String, Arc<HeadlessSource>>>>;

/// The shared browser of `profile`, launched on first use.
pub fn browser_for(
    browsers: &HeadlessBrowsers,
    profile: &str,
    launch: impl FnOnce() -> Result<Arc<HeadlessSource>, DriverError>,
) -> Result<Arc<HeadlessSource>, DriverError> {
    let mut map = browsers.lock().unwrap_or_else(PoisonError::into_inner);
    // A crashed browser comes back with its tabs; a new one only when it
    // cannot start again.
    if let Some(source) = map.get(profile).filter(|source| source.relaunch_if_closed()) {
        return Ok(source.clone());
    }
    let source = launch()?;
    map.insert(profile.to_owned(), source.clone());
    Ok(source)
}

/// One headless session: the session engine over the shared browser. When
/// the session ends and the browser has no other session and no open tab,
/// the browser closes (D3) after `headless_linger::LINGER`, unless another
/// session took it meanwhile.
pub struct HeadlessSession {
    engine: Option<crate::provider_engine::ProviderEngine>,
    source: Arc<HeadlessSource>,
    browsers: Weak<Mutex<HashMap<String, Arc<HeadlessSource>>>>,
}

impl HeadlessSession {
    pub fn new(
        source: Arc<HeadlessSource>,
        browsers: &HeadlessBrowsers,
        agent_source: Arc<str>,
        events: EventSink,
        lease: LeaseCaller,
    ) -> Result<HeadlessSession, DriverError> {
        let engine = crate::provider_engine::ProviderEngine::with_source(
            Arc::new(SharedHeadless(source.clone())),
            "headless",
            agent_source,
            events,
            lease,
        )?;
        Ok(HeadlessSession { engine: Some(engine), source, browsers: Arc::downgrade(browsers) })
    }

    fn engine(&self) -> Result<&crate::provider_engine::ProviderEngine, DriverError> {
        self.engine.as_ref().ok_or_else(|| DriverError::closed("the session was closed"))
    }

    /// Drops the browser from the host when nothing uses it, after the
    /// linger time (the next one-shot call reuses it instead of launching
    /// Chromium again).
    fn release_if_idle(&self) {
        if self.browsers.upgrade().is_none() || self.source.in_use() {
            return;
        }
        let start = self
            .source
            .linger
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .idle(Instant::now(), crate::headless_linger::LINGER);
        if start {
            let browsers = self.browsers.clone();
            let source = Arc::downgrade(&self.source);
            let spawned = std::thread::Builder::new()
                .name("headless-linger".into())
                .spawn(move || release_after_linger(&browsers, &source));
            if spawned.is_err() {
                // No thread: close it now, as before the linger.
                release_now(&self.browsers, &self.source);
            }
        }
    }
}

/// The linger thread of one browser: waits for the deadline (moved later by
/// each session that ends meanwhile), then closes the browser if it is still
/// unused. The host keeps the browser in its map until then.
fn release_after_linger(
    browsers: &Weak<Mutex<HashMap<String, Arc<HeadlessSource>>>>,
    source: &Weak<HeadlessSource>,
) {
    use crate::headless_linger::Next;
    loop {
        let Some(src) = source.upgrade() else { return };
        let mut linger = src.linger.lock().unwrap_or_else(PoisonError::into_inner);
        match linger.wait(Instant::now()) {
            Next::Sleep(delay) => {
                // Bounded wait for the deadline, then ask again.
                drop(
                    src.linger_wake
                        .wait_timeout(linger, delay)
                        .unwrap_or_else(PoisonError::into_inner),
                );
            }
            Next::Release => {
                drop(linger);
                release_now(browsers, &src);
                return;
            }
            Next::Stop => return,
        }
    }
}

/// Removes `source` from the host's browsers if no session and no tab uses it.
fn release_now(
    browsers: &Weak<Mutex<HashMap<String, Arc<HeadlessSource>>>>,
    source: &Arc<HeadlessSource>,
) {
    let Some(browsers) = browsers.upgrade() else { return };
    let mut map = browsers.lock().unwrap_or_else(PoisonError::into_inner);
    if !source.in_use() {
        map.retain(|_, held| !Arc::ptr_eq(held, source));
    }
}

impl Driver for HeadlessSession {
    fn call(&self, method: &str, params: &Value) -> Result<Value, DriverError> {
        self.engine()?.call(method, params)
    }

    fn call_announced(
        &self,
        method: &str,
        params: &Value,
        announce: &mut dyn FnMut(),
    ) -> Result<Value, DriverError> {
        self.engine()?.call_announced(method, params, announce)
    }

    fn call_reply_announced(
        &self,
        method: &str,
        params: &Value,
        announce: &mut dyn FnMut(),
    ) -> Result<Reply, DriverError> {
        self.engine()?.call_reply_announced(method, params, announce)
    }

    fn capabilities(&self) -> Vec<&'static str> {
        self.engine.as_ref().map(|e| e.capabilities()).unwrap_or_default()
    }

    fn set_request_filter(&self, filter: Option<RequestFilter>) -> bool {
        self.engine.as_ref().is_some_and(|e| e.set_request_filter(filter))
    }

    fn set_connection_policy(
        &self,
        policy: Option<crate::policy_proxy::ConnectionPolicy>,
    ) -> Result<(), DriverError> {
        self.engine.as_ref().map_or(Ok(()), |e| e.set_connection_policy(policy))
    }

    fn send_session_event(&self, event: DriverEvent) -> bool {
        self.engine.as_ref().is_some_and(|e| e.send_session_event(event))
    }

    fn drives_tab(&self, target_id: &str) -> bool {
        self.engine.as_ref().is_none_or(|e| e.drives_tab(target_id))
    }

    fn end_session(&self) {
        if let Some(engine) = &self.engine {
            engine.end_session();
        }
    }
}

impl Drop for HeadlessSession {
    fn drop(&mut self) {
        // The engine unsubscribes when it drops; then the browser may go.
        drop(self.engine.take());
        self.release_if_idle();
    }
}

//! The engine of a session over a [`TabSource`]: today the app's provider
//! (`cef` or `webkit`, [`crate::provider_source`]).
//!
//! The source announces its tabs; a session lists them with `tabs.list` and
//! names one by `targetId` in every call. Tab lifecycle calls (`tabs.open`,
//! `tabs.close`, `tabs.activate`) go to the source, which owns tabs. Every
//! call that names a tab passes the source's refusal rules first (browser
//! pages). The ownership rules live here, once
//! for every source: created tabs close at the session's end unless kept,
//! automation leases, the session's request filter, its events.

use crate::driver::{Driver, EventSink, Reply};
use crate::lease::{LeaseCaller, LeaseError, LeaseOp};
use crate::protocol::{DriverError, DriverEvent};
use crate::provider_link::ProviderDriver;
use crate::tab_source::{TabCall, TabSource};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, PoisonError};

/// A session's view of the provider: `engine` is `cef` or `webkit`.
pub struct ProviderEngine {
    provider: Arc<dyn TabSource>,
    engine: String,
    agent_source: Arc<str>,
    subscription: u64,
    /// The session's own event sink (the one the provider subscription
    /// holds, tee'd to the app for automation.input).
    events: EventSink,
    /// The session's lease identity (stamped from its connection).
    lease: LeaseCaller,
    /// The caller's cmux workspace key (`CMUX_WORKSPACE_ID`), where the app
    /// opens the session's tabs (``placed_in``).
    workspace: Option<String>,
    /// Tabs the session created (`tabs.open` and their popups) and did not
    /// keep (`tab.keep`): they close when the session ends.
    created: Arc<Mutex<BTreeSet<String>>>,
    /// Tabs of the person the session drove (a claim, `tabs.use(id)`): its
    /// own besides the ones it created (`tabs.list` without `all`).
    driven: Mutex<BTreeSet<String>>,
    /// The session's current tab among those it created: its last
    /// foreground `tabs.open` or `tabs.activate` (`active` in `tabs.list`).
    current: Mutex<Option<String>>,
    /// Set once the session's end released its leases (close, or the
    /// backstop drop), so a late drop of a closed engine never clears the
    /// leases of a new session with the same name.
    ended: std::sync::atomic::AtomicBool,
    /// `session.configure {incognito: true}` on the app: every later tab
    /// opens in the session's own in-memory store (one way).
    incognito: std::sync::atomic::AtomicBool,
    /// The session asked the app for its own store: its end tells the app
    /// to close that store's workspace and drop it (`session.ended`).
    app_store: std::sync::atomic::AtomicBool,
}

/// Driver methods that only read a tab: they never take or block a lease
/// (automation lease contract, `observe`). Every other call on a tab is an
/// `act`.
const OBSERVE_METHODS: &[&str] = &[
    "frame.observe",
    "tab.info",
    "tab.screenshot",
    "frames.list",
    "frame.contentFrame",
    "frame.contentFrames",
    "frame.ownerBox",
    "frame.focused",
];

/// How long an act waits for the person to hand a tab back: the call's own
/// `timeoutMs`, else the protocol's default, at most [`MAX_HAND_BACK_WAIT`].
fn hand_back_wait(params: &Value) -> std::time::Duration {
    params
        .get("timeoutMs")
        .and_then(Value::as_u64)
        .map_or(crate::protocol::DEFAULT_TIMEOUT, std::time::Duration::from_millis)
        .min(MAX_HAND_BACK_WAIT)
}

/// The longest one call waits for a hand back; the agent calls again to
/// keep waiting (one call per wait, never a retry loop).
const MAX_HAND_BACK_WAIT: std::time::Duration = std::time::Duration::from_secs(600);

fn lease_refusal(method: &str, error: LeaseError) -> DriverError {
    let reason = match error {
        LeaseError::LeaseHeld => "another agent session holds this tab",
        LeaseError::PausedByUser | LeaseError::UserDriving => {
            "the person took over this tab and has not handed it back; the call waited \
             until its timeout. Call again to keep waiting; do not retry in a loop"
        }
        LeaseError::StaleAfterHandBack => {
            "the person handed the tab back; observe it again (snapshot or screenshot), \
             then repeat the call"
        }
        LeaseError::StoppedByUser => "the person stopped this agent",
        LeaseError::SessionRequired => "the person's tabs need a named session",
        _ => "the tab's automation lease refused the call",
    };
    let mut refusal =
        DriverError::new(crate::protocol::ErrorCode::Forbidden, format!("{method}: {reason}"));
    refusal.error_name = Some(error.code().to_owned());
    refusal
}

impl ProviderEngine {
    /// A session on the app's provider link.
    pub fn new(
        provider: Arc<ProviderDriver>,
        engine: &str,
        agent_source: Arc<str>,
        events: EventSink,
        lease: LeaseCaller,
    ) -> Result<ProviderEngine, DriverError> {
        let source: Arc<dyn TabSource> = Arc::new(crate::provider_source::ProviderSource(provider));
        ProviderEngine::with_source(source, engine, agent_source, events, lease)
    }

    /// A session on any tab source.
    pub fn with_source(
        provider: Arc<dyn TabSource>,
        engine: &str,
        agent_source: Arc<str>,
        events: EventSink,
        lease: LeaseCaller,
    ) -> Result<ProviderEngine, DriverError> {
        if let Some(reason) = provider.closed_reason() {
            return Err(DriverError::closed(reason));
        }
        // A popup of a tab the session created is the session's too.
        let created: Arc<Mutex<BTreeSet<String>>> = Arc::default();
        let popups = created.clone();
        let session_events = events.clone();
        let subscription = provider.subscribe(Arc::new(move |event: DriverEvent| {
            // Only the source's policy log hook writes the policy log.
            if event.name == crate::driver::POLICY_LOG_EVENT {
                return;
            }
            if event.name == "tab.created"
                && let (Some(target), Some(opener)) = (
                    event.payload.get("targetId").and_then(Value::as_str),
                    event.payload.get("openerTargetId").and_then(Value::as_str),
                )
            {
                let mut created = popups.lock().unwrap_or_else(PoisonError::into_inner);
                if created.contains(opener) {
                    created.insert(target.to_owned());
                }
            }
            session_events(event);
        }));
        let log_events = events.clone();
        provider.policy_log(
            subscription,
            Arc::new(move |entry: Value| {
                log_events(DriverEvent {
                    name: crate::driver::POLICY_LOG_EVENT.to_owned(),
                    payload: entry,
                });
            }),
        );
        Ok(ProviderEngine {
            created,
            current: Mutex::new(None),
            driven: Mutex::default(),
            provider,
            engine: engine.to_owned(),
            agent_source,
            subscription,
            events,
            lease,
            workspace: None,
            ended: std::sync::atomic::AtomicBool::new(false),
            incognito: std::sync::atomic::AtomicBool::new(false),
            app_store: std::sync::atomic::AtomicBool::new(false),
        })
    }

    /// The session runs in the caller's workspace `workspace` (its key): the
    /// app opens the session's tabs there, never in the focused one.
    #[must_use]
    pub fn placed_in(mut self, workspace: Option<String>) -> ProviderEngine {
        self.workspace = workspace;
        self
    }

    /// `tabs.list`: one shape for every source (driver-protocol.md).
    /// A tab the session created is `active` when it is the session's
    /// current tab; any other tab when the person sees it. Without `all`, a
    /// provider session lists its own tabs (created or driven), of either
    /// engine; `all` lists every tab the app announced (claims).
    fn tabs_list(&self, params: &Value) -> Value {
        let created = self.created_tabs().clone();
        let current = self.current.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let all = params.get("all").and_then(Value::as_bool) == Some(true);
        let provider_session = matches!(self.engine.as_str(), "cef" | "webkit");
        let rows = if provider_session {
            self.provider.all_tab_rows()
        } else {
            self.provider.tab_rows(&self.engine)
        };
        let mut driven = self.driven.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if provider_session {
            driven.extend(self.provider.kept_tabs());
        }
        Value::Array(
            rows.into_iter()
                .filter(|row| {
                    all || !provider_session
                        || created.contains(&row.target_id)
                        || driven.contains(&row.target_id)
                })
                .map(|mut row| {
                    if created.contains(&row.target_id) {
                        row.active = current.as_deref() == Some(row.target_id.as_str());
                    }
                    let agent = all && provider_session && self.provider.agent_tab(&row.target_id);
                    let mut json = row.to_json();
                    // A tab an agent already drove (any session): touching it leaves its page.
                    if agent {
                        json.set("agentDriven", Value::Bool(true));
                    }
                    json
                })
                .collect(),
        )
    }

    fn set_current(&self, target_id: &str) {
        *self.current.lock().unwrap_or_else(PoisonError::into_inner) = Some(target_id.to_owned());
    }
}

impl ProviderEngine {
    /// `Driver::call` with `announce` run after every check, right before
    /// the dispatch (never for a refused call).
    fn call_with(
        &self,
        method: &str,
        params: &Value,
        announce: &mut dyn FnMut(),
        raw: bool,
    ) -> Result<Reply, DriverError> {
        // A closed session's engine can outlive the close (a timed-out cell
        // still runs); it must not take a lease nobody will end.
        if self.ended.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(DriverError::closed("the session was closed"));
        }
        if let Some(reason) = self.provider.closed_reason() {
            return Err(DriverError::closed(reason));
        }
        match method {
            "tabs.list" => return Ok(Reply::Value(self.tabs_list(params))),
            // The app owns tabs: it opens them in the session's engine. Only
            // the URL and background pass; profile, workspace and focus are
            // never the agent's to pick (D12). The app places the tab beside
            // the session's caller (its workspace and terminal, stated when
            // the session opened), never in the focused workspace.
            "tabs.open" => {
                let mut open = serde_json::Map::new();
                for key in ["url", "background", "timeoutMs"] {
                    if let Some(value) = params.get(key) {
                        open.insert(key.into(), value.clone());
                    }
                }
                if let Some(workspace) = &self.workspace {
                    open.insert("callerWorkspace".into(), Value::String(workspace.clone()));
                }
                if let Some(terminal) = &self.lease.terminal {
                    open.insert("callerTerminal".into(), Value::String(terminal.clone()));
                }
                // An incognito tab needs a store that keeps nothing (private
                // data P1). A source with its own (headless) gets the flag
                // either way. The app (decision D1, issue 13742: the person's
                // login stays the agents' default) opens it in a store of
                // this session's own, named by `session`, and must say so.
                let asked = match params.get("incognito") {
                    None | Some(Value::Null) => None,
                    Some(Value::Bool(incognito)) => Some(*incognito),
                    Some(_) => {
                        return Err(DriverError::invalid("tabs.open: incognito must be a boolean"));
                    }
                };
                let session_incognito = self.incognito.load(std::sync::atomic::Ordering::SeqCst);
                if session_incognito && asked == Some(false) {
                    return Err(DriverError::new(
                        crate::protocol::ErrorCode::Forbidden,
                        "tabs.open: an incognito session opens only incognito tabs",
                    ));
                }
                let source_store = self.provider.capabilities(&self.engine).contains(&"incognito");
                let app_store = !source_store && asked.unwrap_or(session_incognito);
                if source_store {
                    if let Some(incognito) = asked {
                        open.insert("incognito".into(), Value::Bool(incognito));
                    }
                } else if app_store {
                    open.insert("incognito".into(), Value::Bool(true));
                    open.insert("session".into(), Value::String(self.subscription.to_string()));
                }
                // A Chromium tab opens blank; the session then navigates it
                // to the commit, so the reply means the document committed
                // and the navigation passes the same checks as any other.
                // The tab is the session's (`opened`) before its first
                // request: on a shared headless browser its own request
                // filter and response checks apply, not every session's.
                // An app incognito tab loads its page only once the app said
                // the tab is in the session's store.
                let navigate = if self.engine == "cef" || self.engine == "headless" || app_store {
                    open.remove("url").filter(|url| url.as_str().is_some_and(|url| !url.is_empty()))
                } else {
                    None
                };
                open.insert("engine".into(), Value::String(self.engine.clone()));
                // One deadline for the open and its navigation.
                let deadline = std::time::Instant::now() + crate::protocol::timeout_of(params);
                announce();
                if app_store {
                    // Set before the open: an open that failed half way may
                    // still have made the store, and the end must drop it.
                    self.app_store.store(true, std::sync::atomic::Ordering::SeqCst);
                }
                let opened = self.provider.open_tab(self.subscription, &Value::Object(open))?;
                if let Some(target) = opened.get("targetId").and_then(Value::as_str) {
                    if app_store && opened.get("incognito") != Some(&Value::Bool(true)) {
                        // An older app ignored the flag: its blank tab is in
                        // the person's profile. It closes now, before any page.
                        let _ = self.provider.call(
                            "tabs.close",
                            &json!({
                                "targetId": target,
                                "timeoutMs": SESSION_END_CLOSE_MS,
                                "reason": SESSION_END_REASON,
                            }),
                        );
                        return Err(DriverError::new(
                            crate::protocol::ErrorCode::Unsupported,
                            format!(
                                "tabs.open: this cmux app opens no incognito tab for agents on {}; nothing was loaded. Use `cmux browser repl --engine headless` for incognito tabs",
                                self.engine
                            ),
                        ));
                    }
                    self.created_tabs().insert(target.to_owned());
                    if params.get("background").and_then(Value::as_bool) != Some(true) {
                        self.set_current(target);
                    }
                    self.provider.opened(self.subscription, target);
                    if let Some(url) = navigate {
                        let left = deadline.saturating_duration_since(std::time::Instant::now());
                        let go = json!({
                            "targetId": target,
                            "url": url,
                            "waitUntil": "commit",
                            "timeoutMs": left.as_millis().max(1) as u64,
                        });
                        self.call_with("tab.navigate", &go, &mut || {}, false)?;
                    }
                }
                return Ok(Reply::Value(opened));
            }
            // On the app, `session.configure` takes `incognito` alone: the
            // session's later tabs open in its own store (one way). Every
            // other option stays unsupported there (below).
            "session.configure"
                if !self.provider.capabilities(&self.engine).contains(&"incognito")
                    && params.as_object().is_some_and(|fields| {
                        fields.contains_key("incognito")
                            && fields.keys().all(|key| key == "incognito")
                    }) =>
            {
                let on = match params.get("incognito") {
                    Some(Value::Bool(on)) => *on,
                    Some(Value::Null) => false,
                    _ => {
                        return Err(DriverError::invalid(
                            "session.configure: incognito: expected a boolean",
                        ));
                    }
                };
                if !on && self.incognito.load(std::sync::atomic::Ordering::SeqCst) {
                    return Err(DriverError::new(
                        crate::protocol::ErrorCode::Forbidden,
                        "session.configure: an incognito session stays incognito",
                    ));
                }
                announce();
                if on {
                    self.incognito.store(true, std::sync::atomic::Ordering::SeqCst);
                }
                return Ok(Reply::Value(json!({"proxy": false, "incognito": on})));
            }
            _ => {}
        }
        // Every other call names a tab: nothing tab-less (cookies of the
        // person's profile, for example) reaches the app.
        let target_id = match params.get("targetId") {
            Some(Value::String(id)) => id.as_str(),
            Some(_) => {
                return Err(DriverError::invalid(format!("{method}: targetId must be a string")));
            }
            None => {
                if let Some(result) = self.provider.session_call(self.subscription, method, params)
                {
                    announce();
                    return result.map(Reply::Value);
                }
                return Err(DriverError::new(
                    crate::protocol::ErrorCode::Unsupported,
                    format!("{method}: not available on the person's tabs without a targetId"),
                ));
            }
        };
        let Some(engine) = self.provider.tab_engine(target_id) else {
            return Err(DriverError::not_found(format!("{method}: no tab {target_id}")));
        };
        // A claimed tab of the other engine is driven on its own engine (the
        // source routes by the tab's engine); the session's engine only picks
        // the engine of the tabs it opens.
        if let Some(error) = self.provider.refusal(method, target_id) {
            return Err(error);
        }
        // Kept: the tab stays open when the session ends (the host owns the
        // session's tabs; the app has no part in it).
        if method == "tab.keep" {
            // An incognito tab's store ends with its session.
            if self
                .provider
                .all_tab_rows()
                .iter()
                .any(|row| row.target_id == target_id && row.incognito)
            {
                return Err(DriverError::new(
                    crate::protocol::ErrorCode::Forbidden,
                    "tab.keep: an incognito tab closes with its session; it cannot be kept",
                ));
            }
            self.created_tabs().remove(target_id);
            // Still the session's own tab to list and drive, and a deliverable
            // later agent sessions list (a one-shot eval ends its session).
            self.driven.lock().unwrap_or_else(PoisonError::into_inner).insert(target_id.to_owned());
            self.provider.remember_kept(target_id);
            self.provider.kept(self.subscription, target_id);
            return Ok(Reply::Value(Value::Null));
        }
        // A structured read: refused before the lease sees it unless it
        // calls an allowlisted page agent function.
        let observe = match method {
            "frame.observe" => Some(crate::observe::evaluate_params(params)?),
            _ => None,
        };
        // The automation lease: any call that is not a read acts (and takes
        // the lease when the tab has none) before it runs.
        let reads = OBSERVE_METHODS.contains(&method);
        // A handler registration, and the answer to a dialog or chooser the
        // source routed to this session, are neither inputs nor reads: they
        // never take, block or refresh a lease (the session that listens for
        // a tab's dialogs is often not the one that drives it; the source
        // refuses an answer from a session the event did not go to). Nor is a
        // host-world evaluate, the gate's own (it refuses one from a session):
        // a screenshot's secret mask and the checks before a key. As an act a
        // capture took a tab from the next agent (#39163 F1); as a read the
        // check before a key was the fresh read a hand back asks for, so the
        // key went through unobserved.
        let host_world = method == "frame.evaluate"
            && params.get("world").and_then(Value::as_str) == Some("host");
        let registration = host_world
            || matches!(method, "tab.handleEvents" | "dialog.respond" | "filechooser.respond");
        if !reads && !registration {
            let act = LeaseOp::Act { target: target_id.to_owned() };
            let mut leased = self.provider.lease(&act, &self.lease);
            // The person holds the tab (Take over): the call waits for their
            // Hand back, asleep (the lease shows the app that the agent
            // waits), within its own timeout. A hand back asks for a fresh
            // observe, so the woken call answers `stale_after_hand_back` and
            // never acts on what it saw before the person drove.
            let deadline = std::time::Instant::now() + hand_back_wait(params);
            while matches!(leased, Err(LeaseError::UserDriving | LeaseError::PausedByUser))
                && self.provider.wait_for_hand_back(target_id, &self.lease, deadline)
            {
                if self.ended.load(std::sync::atomic::Ordering::SeqCst) {
                    return Err(DriverError::closed("the session was closed"));
                }
                leased = self.provider.lease(&act, &self.lease);
            }
            leased.map_err(|error| lease_refusal(method, error))?;
            // A close that ran between the check at the top and this lease
            // call must not leave a lease that nothing ends.
            if self.ended.load(std::sync::atomic::Ordering::SeqCst) {
                let release = LeaseOp::Release { target: target_id.to_owned() };
                let _ = self.provider.lease(&release, &self.lease);
                return Err(DriverError::closed("the session was closed"));
            }
        }
        // Every check passed (an ended session was refused above, also after
        // the lease): the caller's announcement goes out, then the dispatch.
        if self.ended.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(DriverError::closed("the session was closed"));
        }
        announce();
        if method == "tabs.close" {
            // A tab the session opened is the session's, not the person's:
            // the agent's close closes it as the session's end would (a
            // store close kept out of Reopen Closed), on either engine.
            if self.created_tabs().remove(target_id) {
                let mut close = json!({"targetId": target_id, "reason": SESSION_END_REASON,
                    "timeoutMs": SESSION_END_CLOSE_MS});
                if let Some(timeout) = params.get("timeoutMs") {
                    close.set("timeoutMs", timeout.clone());
                }
                return self.provider.call("tabs.close", &close).map(Reply::Value);
            }
            // Any other tab is the person's layout: a Chromium session
            // closes nothing (the app's WebKit driver only lets the tab go).
            if engine == "cef" {
                return Ok(Reply::Value(Value::Null));
            }
        }
        // Only the session's end names a close reason (it keeps those tabs
        // out of Reopen Closed); the agent's own close never does.
        let mut params = std::borrow::Cow::Borrowed(params);
        if method == "tabs.close"
            && params.get("reason").is_some()
            && let Some(fields) = params.to_mut().as_object_mut()
        {
            fields.remove("reason");
        }
        self.driven.lock().unwrap_or_else(PoisonError::into_inner).insert(target_id.to_owned());
        if matches!(method, "tabs.activate" | "tab.bringToFront") {
            self.set_current(target_id);
        }
        let result = self.provider.tab_call(&TabCall {
            session: self.subscription,
            engine: &engine,
            method,
            target_id,
            params: &params,
            observe: observe.as_ref(),
            agent_source: &self.agent_source,
            raw,
            origin: &self.lease.origin,
        });
        // A read is never blocked; only a read that succeeded is the fresh
        // observe after a hand back.
        if reads && result.is_ok() {
            let observe = LeaseOp::Observe { target: target_id.to_owned() };
            let _ = self.provider.lease(&observe, &self.lease);
        }
        result
    }
}

impl Driver for ProviderEngine {
    fn call(&self, method: &str, params: &Value) -> Result<Value, DriverError> {
        self.call_with(method, params, &mut || {}, false).and_then(reply_value)
    }

    fn call_announced(
        &self,
        method: &str,
        params: &Value,
        announce: &mut dyn FnMut(),
    ) -> Result<Value, DriverError> {
        self.call_with(method, params, announce, false).and_then(reply_value)
    }

    /// A script's value as the engine sent it (the page's key order).
    fn call_reply_announced(
        &self,
        method: &str,
        params: &Value,
        announce: &mut dyn FnMut(),
    ) -> Result<Reply, DriverError> {
        self.call_with(method, params, announce, true)
    }

    fn end_session(&self) {
        self.release_session();
    }

    /// The gate's events for this session go through the session's sink
    /// only (never `publish`, which reaches every subscribed session).
    /// An ended session's events are dropped here (true: the gate must not
    /// deliver them elsewhere either).
    fn send_session_event(&self, event: DriverEvent) -> bool {
        if !self.ended.load(std::sync::atomic::Ordering::SeqCst) {
            (self.events)(event);
        }
        true
    }

    /// The session's own tabs (created, popups of them, driven), and a tab
    /// no other session drives; not a tab only other sessions drive (every
    /// session gets every tab's events).
    fn drives_tab(&self, target_id: &str) -> bool {
        // One lock at a time (the event thread calls this).
        let created = self.created_tabs().contains(target_id);
        let driven = self.driven.lock().unwrap_or_else(PoisonError::into_inner).contains(target_id);
        created || driven || !self.provider.driven_by_others(self.subscription, target_id)
    }

    /// The session's filter on the tabs it drives, where the source can
    /// filter (the gate fails closed where it cannot).
    fn set_request_filter(&self, filter: Option<crate::driver::RequestFilter>) -> bool {
        self.provider.set_request_filter(self.subscription, &self.engine, filter)
    }

    /// The session's connection policy; when its new tabs just moved to a
    /// checked store, each live tab it created before reopens there at the
    /// same URL (the old one closes), so no page of the session keeps a way
    /// out. One tab that cannot move (the person holds it) stops none of the
    /// others: it stays refused to the session (crate::headless_policy).
    fn set_connection_policy(
        &self,
        policy: Option<crate::policy_proxy::ConnectionPolicy>,
    ) -> Result<(), DriverError> {
        // A fetch that ends after the session must not make a new store.
        if self.ended.load(std::sync::atomic::Ordering::SeqCst) {
            return Ok(());
        }
        if !self.provider.set_connection_policy(self.subscription, &self.engine, policy)? {
            return Ok(());
        }
        let created: Vec<String> = self.created_tabs().iter().cloned().collect();
        let listed = self.call("tabs.list", &json!({}))?;
        for target in created {
            // A tab that is gone (closed by its page or the person) has
            // nothing to move.
            let Some(tab) = listed
                .as_array()
                .into_iter()
                .flatten()
                .find(|tab| tab["targetId"].as_str() == Some(target.as_str()))
            else {
                continue;
            };
            if !self.provider.outside_connection_policy(self.subscription, &target) {
                continue;
            }
            let url = tab["url"]
                .as_str()
                .filter(|url| !url.is_empty() && *url != "about:blank")
                .map(str::to_owned);
            // An incognito tab reopens incognito or not at all (a session
            // that is not incognito opens no incognito tab under a policy).
            let incognito = tab["incognito"].as_bool().unwrap_or(false);
            let opened =
                self.call("tabs.open", &json!({"background": true, "incognito": incognito}));
            // A URL the policy refuses stays blank: the old page goes anyway.
            if let (Some(url), Some(new)) =
                (url, opened.as_ref().ok().and_then(|tab| tab["targetId"].as_str()))
            {
                let _ = self.call(
                    "tab.navigate",
                    &json!({"targetId": new, "url": url, "waitUntil": "commit"}),
                );
            }
            let _ = self.call("tabs.close", &json!({"targetId": target}));
        }
        Ok(())
    }

    fn capabilities(&self) -> Vec<&'static str> {
        self.provider.capabilities(&self.engine)
    }
}

impl ProviderEngine {
    /// The session ends: its leases go (the app clears the badges). Runs
    /// once, from `end_session` (close) or, as a backstop, from drop.
    fn created_tabs(&self) -> std::sync::MutexGuard<'_, BTreeSet<String>> {
        self.created.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The session's end (close, reset, idle, the backstop drop), one path:
    /// the tabs it created and did not keep close (classic main), except a
    /// tab whose lease the person has taken (driving or paused), which stays
    /// as theirs; then every lease of the session is released.
    fn release_session(&self) {
        if !self.ended.swap(true, std::sync::atomic::Ordering::SeqCst) {
            let created = std::mem::take(&mut *self.created_tabs());
            for target in created {
                let users = matches!(
                    self.provider.lease_state(&target),
                    Some(
                        crate::provider::LeaseState::UserDriving
                            | crate::provider::LeaseState::Paused
                    )
                );
                if !users && self.provider.tab_engine(&target).is_some() {
                    let _ = self.provider.call(
                        "tabs.close",
                        &json!({
                            "targetId": target,
                            "timeoutMs": SESSION_END_CLOSE_MS,
                            "reason": SESSION_END_REASON,
                        }),
                    );
                }
            }
            // After its tabs closed: the app closes the session store's
            // workspace and drops the store (cookies, cache, storage).
            if self.app_store.load(std::sync::atomic::Ordering::SeqCst) {
                let _ = self.provider.call(
                    "session.ended",
                    &json!({
                        "session": self.subscription.to_string(),
                        "timeoutMs": SESSION_END_CLOSE_MS,
                    }),
                );
            }
            let _ = self.provider.lease(&LeaseOp::SessionEnd, &self.lease);
            self.provider.session_ended(self.subscription);
        }
    }
}

fn reply_value(reply: Reply) -> Result<Value, DriverError> {
    match reply {
        Reply::Value(value) => Ok(value),
        Reply::Json(raw) => {
            serde_json::from_str(raw.get()).map_err(|e| DriverError::invalid(e.to_string()))
        }
    }
}

/// How long the session's end waits for the app to close one tab.
const SESSION_END_CLOSE_MS: u64 = 5000;

/// The `tabs.close` reason of the session's end: the app closes the tab
/// through the store without a closed-history record (`close-reason-v1`).
const SESSION_END_REASON: &str = "session_end";

impl Drop for ProviderEngine {
    fn drop(&mut self) {
        self.provider.unsubscribe(self.subscription);
        self.release_session();
    }
}

#[cfg(test)]
#[path = "provider_engine_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "provider_engine_lease_tests.rs"]
mod lease_tests;

#[cfg(test)]
#[path = "provider_engine_takeover_tests.rs"]
mod takeover_tests;

#[cfg(test)]
#[path = "provider_engine_input_tests.rs"]
mod input_tests;

#[cfg(test)]
#[path = "provider_engine_reaper_tests.rs"]
mod reaper_tests;

#[cfg(test)]
#[path = "provider_engine_incognito_tests.rs"]
mod incognito_tests;

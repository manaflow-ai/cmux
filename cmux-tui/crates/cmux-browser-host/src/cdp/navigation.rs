//! Navigation, history, reload, tab info and viewport.

use super::driver::{INTERNAL_TIMEOUT, Inner};
use super::state::TabState;
use crate::protocol::{DriverError, WaitUntil, required_f64, required_str, timeout_of};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// Whether the tab's current document reached `wait_until`.
fn reached(tab: &TabState, wait_until: WaitUntil) -> bool {
    match wait_until {
        WaitUntil::Commit => true,
        WaitUntil::DomContentLoaded => {
            tab.lifecycle.contains("DOMContentLoaded") || tab.lifecycle.contains("load")
        }
        WaitUntil::Load => tab.lifecycle.contains("load"),
        WaitUntil::NetworkIdle => tab.lifecycle.contains("networkIdle"),
    }
}

impl Inner {
    /// A page that loaded before the driver attached (a relay to a popup or
    /// to a tab the person opened) sends no lifecycle events for that load:
    /// its state comes from `document.readyState`, once, when the tab has no
    /// lifecycle state yet. Later documents report their events as usual.
    /// Only for relays: a tab the driver created reports its own events, and
    /// a seeded blank start page would end a pending navigation's wait.
    pub(super) fn seed_load_state(&self, target_id: &str, session_id: &str) {
        if self.owns_browser {
            return;
        }
        let ready = self.conn.call(
            Some(session_id),
            "Runtime.evaluate",
            json!({"expression": "document.readyState", "returnByValue": true}),
            INTERNAL_TIMEOUT,
        );
        let value = ready.ok().and_then(|r| {
            r.get("result").and_then(|v| v.get("value")).and_then(Value::as_str).map(str::to_owned)
        });
        let reached: &[&str] = match value.as_deref() {
            Some("complete") => &["DOMContentLoaded", "load"],
            Some("interactive") => &["DOMContentLoaded"],
            _ => &[],
        };
        let mut state = self.lock();
        if let Some(tab) = state.tabs.get_mut(target_id)
            && tab.lifecycle.is_empty()
        {
            tab.lifecycle.extend(reached.iter().map(|name| (*name).to_owned()));
        }
        drop(state);
        self.changed.notify_all();
    }

    pub(super) fn navigate(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let url = required_str(params, "url")?;
        let wait_until = WaitUntil::parse(params.get("waitUntil").and_then(Value::as_str))?;
        let deadline = crate::protocol::deadline_after(timeout_of(params));
        let (_, downloads) = self.begin_navigation(&session.target_id);
        let before = self.lock().tabs.get(&session.target_id).map_or(0, |tab| tab.doc_seq);
        let result = self.send_until(&session, "Page.navigate", json!({"url": url}), deadline)?;
        if let Some(error) =
            result.get("errorText").and_then(Value::as_str).filter(|e| !e.is_empty())
        {
            // Its error page commits later, maybe during the next navigation.
            if let Some(loader) = result.get("loaderId").and_then(Value::as_str)
                && let Some(tab) = self.lock().tabs.get_mut(&session.target_id)
            {
                tab.navigation_failed(loader);
            }
            if error == "net::ERR_INVALID_AUTH_CREDENTIALS" {
                return Err(self.sign_in_error(&session.target_id, url, deadline));
            }
            return Err(DriverError::invalid(format!("{error} at {url}")));
        }
        if result.get("loaderId").and_then(Value::as_str).is_none() {
            // Same-document navigation: committed when Page.navigate returns.
            let url = self.lock().tabs.get(&session.target_id).map(|tab| tab.url.clone());
            return Ok(json!({"url": url.unwrap_or_else(|| url_string(params))}));
        }
        // Any document committed after this call counts, so a client redirect
        // continues the navigation instead of stranding the wait; the late
        // error page of an earlier failed navigation does not. A same-document
        // navigation after that commit (an app router moving to `#/`) keeps
        // the document, so the wait still ends at its load state.
        let what = format!("navigation to {url}");
        let landed = self.wait_for(&session.target_id, deadline, &what, |tab| {
            if tab.download_seq > downloads {
                return Some(Err(DriverError::invalid(format!("Download is starting: {url}"))));
            }
            tab.document_since(before, |tab| reached(tab, wait_until))
                .then(|| Ok(json!({"url": tab.url})))
        })?;
        if self.shows_browser_page(&session.target_id) {
            return Err(self.leave_browser_page(&session, deadline));
        }
        Ok(self.with_status(&session, landed))
    }

    /// Adds the main document's HTTP status (`status`, as Playwright's
    /// Response) when the document came from HTTP. Read from the
    /// document's navigation timing entry in the agent world, which agent
    /// code can change: the status is a report, not a guard.
    fn with_status(&self, session: &super::driver::Session, mut answer: Value) -> Value {
        let context = {
            let state = self.lock();
            state.tabs.get(&session.target_id).and_then(|tab| {
                // Only an HTTP document has a status (Chromium reports 200 for
                // data: URLs; Playwright answers no response there).
                let http = tab.committed_url.starts_with("http://")
                    || tab.committed_url.starts_with("https://");
                if !http {
                    return None;
                }
                let frame = tab.main_frame.clone()?;
                tab.contexts.get(&(frame, super::state::World::Agent)).cloned()
            })
        };
        let Some((context_session, context)) = context else {
            return answer;
        };
        let reply = self.conn.call(
            Some(&context_session),
            "Runtime.evaluate",
            json!({
                "expression": "(() => { const e = performance.getEntriesByType('navigation')[0]; return e && e.responseStatus ? e.responseStatus : 0; })()",
                "contextId": context,
                "returnByValue": true,
            }),
            Duration::from_secs(2),
        );
        if let Ok(reply) = reply
            && let Some(status) = reply
                .get("result")
                .and_then(|r| r.get("value"))
                .and_then(Value::as_u64)
                .filter(|s| *s > 0)
        {
            answer.set("status", json!(status));
        }
        answer
    }

    /// Clears a crash (navigation starts a new renderer) and returns the
    /// navigation and download counters to wait past.
    fn begin_navigation(&self, target_id: &str) -> (u64, u64) {
        let mut state = self.lock();
        match state.tabs.get_mut(target_id) {
            Some(tab) => {
                tab.crashed = false;
                (tab.nav_seq, tab.download_seq)
            }
            None => (0, 0),
        }
    }

    /// Waits for the main-frame navigation that follows `after_seq`, then its load state.
    fn wait_for_next_load(
        &self,
        target_id: &str,
        after_seq: u64,
        wait_until: WaitUntil,
        deadline: Instant,
    ) -> Result<Value, DriverError> {
        self.wait_for(target_id, deadline, "navigation", |tab| {
            (tab.nav_seq > after_seq
                && (tab.last_nav_same_document
                    || (!tab.shows_failed_navigation() && reached(tab, wait_until))))
            .then(|| Ok(json!({"url": tab.url})))
        })
    }

    pub(super) fn reload(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let wait_until = WaitUntil::parse(params.get("waitUntil").and_then(Value::as_str))?;
        let deadline = crate::protocol::deadline_after(timeout_of(params));
        let (before, _) = self.begin_navigation(&session.target_id);
        self.send_until(&session, "Page.reload", json!({}), deadline)?;
        self.wait_for_next_load(&session.target_id, before, wait_until, deadline)?;
        Ok(self.with_status(&session, json!({})))
    }

    pub(super) fn history(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let raw_delta = required_f64(params, "delta")?.trunc();
        let delta: i64 = if raw_delta == -1.0 {
            -1
        } else if raw_delta == 1.0 {
            1
        } else {
            return Err(DriverError::invalid("delta: expected -1 or 1"));
        };
        let wait_until = WaitUntil::parse(params.get("waitUntil").and_then(Value::as_str))?;
        let deadline = crate::protocol::deadline_after(timeout_of(params));
        let history = self.send(&session, "Page.getNavigationHistory", json!({}))?;
        let entries = history.get("entries").and_then(Value::as_array).cloned().unwrap_or_default();
        let current = history.get("currentIndex").and_then(Value::as_i64).unwrap_or(0);
        let index = current.saturating_add(delta);
        let Ok(idx) = usize::try_from(index) else {
            return Ok(Value::Null);
        };
        let Some(entry) = entries.get(idx) else {
            return Ok(Value::Null);
        };
        // The blank page a tab opened on is not an entry (driver-protocol.md).
        if index == 0
            && delta < 0
            && entry.get("url").and_then(Value::as_str) == Some("about:blank")
        {
            return Ok(Value::Null);
        }
        if let Some(url) = entry
            .get("url")
            .and_then(Value::as_str)
            .filter(|url| crate::policy::is_browser_page(url))
        {
            return Err(DriverError::new(
                crate::protocol::ErrorCode::Forbidden,
                format!("tab.history: {url} is a browser page, not available to agents"),
            ));
        }
        let entry_id = entry
            .get("id")
            .and_then(Value::as_i64)
            .ok_or_else(|| DriverError::invalid("history entry has no id"))?;
        let (before, _) = self.begin_navigation(&session.target_id);
        self.send_until(
            &session,
            "Page.navigateToHistoryEntry",
            json!({"entryId": entry_id}),
            deadline,
        )?;
        self.wait_for_next_load(&session.target_id, before, wait_until, deadline)
    }

    pub(super) fn info(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        let dialog_open =
            self.lock().tabs.get(&session.target_id).is_some_and(|tab| tab.open_dialogs > 0);
        if !dialog_open
            && let Ok(metrics) = self.conn.call(
                Some(&session.session_id),
                "Page.getLayoutMetrics",
                json!({}),
                Duration::from_secs(2).min(INTERNAL_TIMEOUT),
            )
        {
            let css = metrics.get("cssLayoutViewport").unwrap_or(&Value::Null);
            let device = metrics.get("layoutViewport").unwrap_or(&Value::Null);
            if let (Some(width), Some(height)) = (
                css.get("clientWidth").and_then(Value::as_f64),
                css.get("clientHeight").and_then(Value::as_f64),
            ) {
                let scale = device
                    .get("clientWidth")
                    .and_then(Value::as_f64)
                    .filter(|_| width > 0.0)
                    .map(|d| d / width);
                if let Some(tab) = self.lock().tabs.get_mut(&session.target_id) {
                    tab.viewport = (width, height);
                    if let Some(scale) = scale.filter(|s| s.is_finite() && *s > 0.0) {
                        tab.device_scale_factor = scale;
                    }
                }
            }
        }
        // The driver's own title read does not run in a browser page.
        if !dialog_open && !self.shows_browser_page(&session.target_id) {
            self.refresh_title(&session);
        }
        let state = self.lock();
        let tab = state
            .tabs
            .get(&session.target_id)
            .ok_or_else(|| DriverError::closed(format!("Tab {} closed", session.target_id)))?;
        Ok(json!({
            "url": tab.url,
            "title": tab.title,
            "loadState": tab.load_state(),
            "viewport": {"width": tab.viewport.0, "height": tab.viewport.1},
            "deviceScaleFactor": tab.device_scale_factor,
            "closedRoots": tab.closed_root_stats.to_json(),
        }))
    }

    pub(super) fn set_viewport(&self, params: &Value) -> Result<Value, DriverError> {
        let session = self.session(params)?;
        // The person's fit or device emulation owns this app tab's metrics (cx-mogig): a second
        // override would drop its scale while the driver still converts input by it.
        if self.input_scale() != 1.0 {
            return Err(DriverError::invalid(
                "tab.setViewport: the tab shows a fit or device emulation the person chose; end it in cmux first",
            ));
        }
        if params.get("reset").and_then(Value::as_bool) == Some(true) {
            // Back to the hidden-tab size on headless; an app tab's own size.
            match self.hidden_viewport_step() {
                Some((method, args)) => self.send(&session, method, args)?,
                None => self.send(&session, "Emulation.clearDeviceMetricsOverride", json!({}))?,
            };
            return Ok(Value::Null);
        }
        let width = required_f64(params, "width")?;
        let height = required_f64(params, "height")?;
        if width < 1.0 || height < 1.0 {
            return Err(DriverError::invalid("width and height must be at least 1"));
        }
        self.send(
            &session,
            "Emulation.setDeviceMetricsOverride",
            json!({
                "width": crate::protocol::f64_to_u64_trunc(width, i64::MAX as u64),
                "height": crate::protocol::f64_to_u64_trunc(height, i64::MAX as u64),
                "deviceScaleFactor": 0,
                "mobile": false,
            }),
        )?;
        Ok(Value::Null)
    }
}

impl Inner {
    /// The error of a navigation an HTTP sign-in stopped. Nobody answers the
    /// browser's sign-in prompt in a tab the agent drives, and cmux never
    /// types a password for an agent (browser-host.md section 4), so the
    /// message says so and names the realm (from the 401's
    /// `WWW-Authenticate`; its network event can arrive after `Page.navigate`
    /// answers, so it is waited for, up to 2 s: on a loaded runner it came
    /// later than the 500 ms this waited before, and the realm was dropped
    /// (runs 44974954089 and 45252519852). A present event ends the wait.
    fn sign_in_error(&self, target_id: &str, url: &str, deadline: Instant) -> DriverError {
        let base = url.split(['?', '#']).next().unwrap_or(url);
        let wait = crate::protocol::deadline_after(Duration::from_secs(2)).min(deadline);
        let realm = self
            .wait_for(target_id, wait, "the sign-in challenge", |tab| {
                tab.auth_challenges
                    .iter()
                    .rev()
                    .find(|(seen, _)| seen.split(['?', '#']).next() == Some(base))
                    .map(|(_, realm)| Ok(realm.clone()))
            })
            .unwrap_or_default();
        let realm = if realm.is_empty() { String::new() } else { format!(" (realm {realm:?})") };
        DriverError::new(
            crate::protocol::ErrorCode::Forbidden,
            format!(
                "page.goto: {url} asks for an HTTP sign-in{realm}. cmux never types a password for an agent: \
                 ask the person to sign in to this site in a cmux browser tab they can see, then continue \
                 (a headless tab has nobody to answer the sign-in)"
            ),
        )
    }

    /// Reads `document.title` in the main frame's agent world: the target's
    /// title from `Target.targetInfoChanged` can lag the document.
    fn refresh_title(&self, session: &super::driver::Session) {
        let context = {
            let state = self.lock();
            let Some(tab) = state.tabs.get(&session.target_id) else {
                return;
            };
            tab.main_frame.as_ref().and_then(|frame| {
                tab.contexts.get(&(frame.clone(), super::state::World::Agent)).cloned()
            })
        };
        let Some((context_session, context)) = context else {
            return;
        };
        let reply = self.conn.call(
            Some(&context_session),
            "Runtime.evaluate",
            json!({"expression": "document.title", "contextId": context, "returnByValue": true}),
            Duration::from_secs(2),
        );
        if let Ok(reply) = reply
            && let Some(title) =
                reply.get("result").and_then(|r| r.get("value")).and_then(Value::as_str)
            && let Some(tab) = self.lock().tabs.get_mut(&session.target_id)
        {
            tab.title = title.to_owned();
        }
    }
}

fn url_string(params: &Value) -> String {
    params.get("url").and_then(Value::as_str).unwrap_or("").to_owned()
}

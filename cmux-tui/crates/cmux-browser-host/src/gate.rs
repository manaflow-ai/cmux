//! The policy gate between a session's VM and its driver.
//!
//! Every `__cmuxNative.driverCall` lands here before any driver sees it:
//! navigation targets are checked against the domain policy, raw CDP needs
//! the session's grant, secret handles are resolved into values only for a
//! focused frame on the secret's domains, and every result that goes back
//! into the VM is masked, so agent code cannot read a user secret back from
//! the page either.

use crate::driver::{Driver, Reply};
use crate::policy::{Layer, Policy, Writer, parse_patterns};
use crate::protocol::{DriverError, ErrorCode};
use crate::secrets::{TabSecrets, Vault};
use crate::vm::VmHost;
use cmux_json::JsonSet as _;
use serde_json::value::RawValue;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

mod fetch;
mod guards;
#[cfg(unix)]
mod history;
mod lease_tiers;
mod press;
mod private_data;
mod proxy;
pub use proxy::{NameResolver, system_resolver};
mod redirects;

/// Per-session grants decided by the session's opener (user or mux).
#[derive(Debug, Clone, Default)]
pub struct Grants {
    /// `browser.cdp`: raw CDP on Chromium tabs.
    pub raw_cdp: bool,
    /// The session's origin is not the machine the browser runs on (a
    /// relay): loopback and private ranges are refused (FETCH-PRIVATE-RANGES).
    pub remote: bool,
    /// The session drives a profile other than the agent's (the person's
    /// signed-in one): a tab-less fetch is refused, since its shell tab
    /// would enter that profile's history (a9 shell-tab condition e, until
    /// cmux.18+ candidate 9).
    pub signed_in_profile: bool,
    /// The host runs on a Cloud machine (crate::egress_scope): every
    /// limited range is refused to this session, whatever its origin; the
    /// host's egress listener enforces it on every connection.
    pub isolated: Option<Arc<crate::egress_scope::IsolatedEgress>>,
}

impl Grants {
    /// Loopback and private ranges are refused to this session.
    pub fn refuses_private_ranges(&self) -> bool {
        self.remote || self.isolated.is_some()
    }
}

/// Entries the host keeps in its log of blocked requests.
const MAX_LOG: usize = 1000;
/// The most characters of a logged URL or reason (a page sets how long a
/// URL it makes is).
const MAX_LOG_TEXT: usize = 2048;

pub struct Gate {
    driver: Arc<dyn Driver>,
    policy: Arc<Mutex<Policy>>,
    vault: Mutex<Vault>,
    grants: Grants,
    /// Navigations the policy refused (`session.blockedNavigations()`).
    log: Arc<Mutex<Vec<Value>>>,
    /// `net.fetch` calls in flight (at most [`fetch::MAX_FETCHES`]; the
    /// request filter stays installed while any runs, so every redirect hop
    /// meets the range rule) and whether the session ended.
    fetches: Mutex<fetch::FetchSlots>,
    /// Signalled when a fetch slot frees or the session ends.
    fetch_slot_free: std::sync::Condvar,
    /// The host fetch log (policy op "corsLog"): HOST-FETCH-CORS
    /// relaxations and redirect hops whose address never arrived; kept apart
    /// from the blocked-request log the runtime shows as blockedNavigations().
    cors_log: Mutex<Vec<Value>>,
    /// The newest requests the filter refused (URL, reason), so a fetch
    /// that failed on a redirect hop can say which hop and why. Not the
    /// agent-visible log: main logs navigations and fetches, not
    /// subresources.
    filtered: Arc<Mutex<std::collections::VecDeque<(u64, String, String)>>>,
    /// False while a policy is active that the engine cannot enforce on the
    /// page's own requests (no request filter): every call fails closed.
    filter_enforced: std::sync::atomic::AtomicBool,
    /// Secrets typed into tabs by any session of the host.
    tab_secrets: Arc<TabSecrets>,
    /// `automation.input` events for this lease session, if published.
    inputs: Option<crate::automation_input::InputEmitter>,
    /// This machine's name resolver (the range rule for proxied sessions).
    resolver: NameResolver,
    /// The session's new tabs use a proxy (its last session.configure).
    proxied: std::sync::atomic::AtomicBool,
    /// The host's log of private-data operations (private_data.rs).
    private_data: Arc<crate::private_data_log::PrivateDataLog>,
    /// The daemon's history link (history.rs), when the host has one.
    #[cfg(unix)]
    history: Option<Arc<crate::history_link::HistoryLink>>,
}

/// Finds the URL of the frame that holds keyboard focus. Same-origin child
/// frames are followed; focus inside a cross-origin frame cannot be read
/// from here and reports `null`, which refuses secret typing.
const FOCUSED_FRAME_URL: &str = "() => { let doc = document; for (let i = 0; i < 16; i++) { \
    const el = doc.activeElement; if (!el || (el.tagName !== 'IFRAME' && el.tagName !== 'FRAME')) return doc.location.href; \
    let inner = null; try { inner = el.contentDocument; } catch (e) { inner = null; } if (!inner) return null; doc = inner; } return null; }";

/// Measures the focused element a type or key event goes to (host world):
/// its rect in the top document's viewport (same-origin frame offsets
/// added) and whether it hides what is typed (a password field, a
/// password or one-time-code autocomplete, `-webkit-text-security`);
/// `{unknown: true}` when focus is in a frame it cannot see into, null
/// when nothing is focused.
const FOCUSED_INPUT: &str = "/* cmux-focused-input */ () => { let doc = document, ox = 0, oy = 0; \
    for (let i = 0; i < 16; i++) { let el = doc.activeElement; \
    while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement; \
    if (!el || el === doc.body || el === doc.documentElement) return null; \
    if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') { let inner = null; try { inner = el.contentDocument; } catch (e) { inner = null; } \
    if (!inner) return { unknown: true }; const f = el.getBoundingClientRect(); ox += f.left + el.clientLeft; oy += f.top + el.clientTop; doc = inner; continue; } \
    const type = String(el.type || el.getAttribute('type') || '').toLowerCase(); \
    const auto = String(el.getAttribute('autocomplete') || '').toLowerCase(); \
    let css = 'none'; try { css = getComputedStyle(el).webkitTextSecurity || 'none'; } catch (e) { css = 'none'; } \
    const secret = (el.tagName === 'INPUT' && type === 'password') || /password|one-time-code|cc-number|cc-csc/.test(auto) || css !== 'none'; \
    const r = el.getBoundingClientRect(); return { secret, x: r.left + ox, y: r.top + oy, w: r.width, h: r.height }; } \
    return { unknown: true }; }";

/// What a measured field says about masking and where it is.
struct Measured {
    /// The field hides its text (a password field).
    secret: bool,
    /// The host could not see the field (a cross-origin frame, an error).
    unknown: bool,
    rect: Option<crate::automation_input::Rect>,
}

impl Gate {
    pub fn new(driver: Arc<dyn Driver>, grants: Grants) -> Gate {
        Gate {
            driver,
            policy: Arc::new(Mutex::new(Policy::default())),
            vault: Mutex::new(Vault::default()),
            grants,
            log: Arc::default(),
            fetches: Mutex::default(),
            fetch_slot_free: std::sync::Condvar::new(),
            cors_log: Mutex::new(Vec::new()),
            filtered: Arc::default(),
            filter_enforced: std::sync::atomic::AtomicBool::new(true),
            tab_secrets: Arc::default(),
            inputs: None,
            resolver: system_resolver(),
            proxied: std::sync::atomic::AtomicBool::new(false),
            private_data: Arc::default(),
            #[cfg(unix)]
            history: None,
        }
    }

    /// The name resolver the range rule uses for a proxied session's URLs
    /// (tests give their own).
    pub fn with_resolver(mut self, resolver: NameResolver) -> Gate {
        self.resolver = resolver;
        self
    }

    /// Publishes `automation.input` for the inputs this session dispatches,
    /// on the session's own event sink, as lease session `session`.
    pub fn with_input_events(mut self, session: &str, sink: crate::driver::EventSink) -> Gate {
        self.inputs = Some(crate::automation_input::InputEmitter::new(session, sink));
        self
    }

    /// Shares the host's record of secrets typed into tabs, so this session
    /// masks what any session typed (and records what it types itself).
    pub fn with_tab_secrets(mut self, tab_secrets: Arc<TabSecrets>) -> Gate {
        self.tab_secrets = tab_secrets;
        self
    }

    /// An entry the engine wrote for this session (an event of its tab that
    /// no session took, D2): kept in the policy log, masked like the tab's
    /// other values.
    pub fn log_policy(&self, entry: Value) {
        let target = entry.get("targetId").and_then(Value::as_str).map(str::to_owned);
        push_log(&self.log, self.mask_for_target(target.as_deref(), &entry));
    }

    /// The session ends: the driver releases its per-session state now.
    pub fn end_session(&self) {
        self.end_fetches();
        self.driver.end_session();
    }

    /// Masks a value from (or about) one tab: the session's own secrets and
    /// the secrets any session typed into that tab.
    pub fn mask_for_target(&self, target: Option<&str>, value: &Value) -> Value {
        let value = self.mask_value(value);
        match target.and_then(|target| self.tab_secrets.masker(target)) {
            Some(masker) => masker.mask_value(&value),
            None => value,
        }
    }

    fn mask_text_for_target(&self, target: Option<&str>, text: &str) -> String {
        let text = self.mask(text);
        match target.and_then(|target| self.tab_secrets.masker(target)) {
            Some(masker) => masker.mask(&text).into_owned(),
            None => text,
        }
    }

    /// Masks a driver event for this session; a closed tab's record ends.
    /// A response from a refused address stops the tab's load (DNS
    /// rebinding, after the fact).
    pub fn mask_event(&self, name: &str, payload: &Value) -> Value {
        if name == "response" {
            self.check_rebinding(payload);
        }
        let target = payload.get("targetId").and_then(Value::as_str);
        let masked = self.mask_for_target(target, payload);
        if matches!(name, "tab.gone" | "tab.closed")
            && let Some(target) = target
        {
            self.tab_secrets.forget(target);
        }
        masked
    }

    /// Owner-side policy change (`browser.policy.set`, user origin or the
    /// session's creator mux).
    pub fn set_owner_policy(&self, layer: Layer, lock: bool) -> Result<(), DriverError> {
        self.policy
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set(Writer::Owner, layer, lock)
            .map_err(|e| DriverError::new(ErrorCode::Forbidden, e.0))?;
        self.sync_request_filter()
    }

    /// Owner-side lease change (RFD 0125 D7.2): the live grants this
    /// session holds on the person's profile, from the daemon's
    /// `browser_grants` rows. `None` (no grant) leaves the domain policy
    /// alone. A session on the agent profile borrows no sign-in, so it
    /// takes none.
    pub fn set_leases(
        &self,
        leases: Option<cmux_browser_grants::Leases>,
    ) -> Result<(), DriverError> {
        if leases.is_some() && !self.grants.signed_in_profile {
            return Err(DriverError::invalid(
                "leases: this session runs in the agent profile, which lends no sign-in",
            ));
        }
        self.policy.lock().unwrap_or_else(PoisonError::into_inner).set_leases(leases);
        self.sync_request_filter()
    }

    /// A person's Stop (RFD 0125 D7.5): the session keeps no borrowed
    /// sign-in. A session that held leases now holds none, so it reaches no
    /// leased site; a session that never held any is left as it was.
    pub fn revoke_leases(&self) {
        let revoked = {
            let mut policy = self.policy.lock().unwrap_or_else(PoisonError::into_inner);
            policy.revoke_leases()
        };
        if revoked {
            let _ = self.sync_request_filter();
        }
    }

    /// Hands the engine a request filter while any policy layer is active,
    /// so requests the page makes itself (script navigation, links, popups,
    /// redirects, fetch) are decided before they are sent. The engine also
    /// gets the policy's host check for connections no request filter sees
    /// (WebSockets; crate::policy_proxy).
    fn sync_request_filter(&self) -> Result<(), DriverError> {
        let active = {
            let policy = self.policy.lock().unwrap_or_else(PoisonError::into_inner);
            policy.is_active()
        };
        let fetching = self.fetches.lock().unwrap_or_else(PoisonError::into_inner).running > 0;
        let filter: Option<crate::driver::RequestFilter> = (active || fetching).then(|| {
            let (policy, filtered, log, remote, isolated) = (
                self.policy.clone(),
                self.filtered.clone(),
                self.log.clone(),
                self.grants.remote,
                self.grants.isolated.clone(),
            );
            // The session's policy is the same for every tab it drives.
            let filter: crate::driver::RequestFilter = Arc::new(move |request| {
                let url = request.url;
                let parsed = url::Url::parse(url).ok()?;
                let reason = {
                    let policy = policy.lock().unwrap_or_else(PoisonError::into_inner);
                    let lease = || match request.kind {
                        // A passive asset (image, font, style, script,
                        // media) follows its page: its CDN is not a sign-in,
                        // and the page cannot read a cross-site answer.
                        // Every other request (fetch, XHR, a WebSocket, a
                        // beacon, a document, a kind the engine did not
                        // name) can carry a sign-in, so it needs a lease.
                        crate::driver::RequestKind::Asset => None,
                        _ => policy.lease_refusal(&parsed),
                    };
                    policy.subresource_refusal(&parsed).or_else(lease).or_else(|| match &isolated {
                        // The isolated rule, literal hosts only (the owner
                        // allow list applies; names go to the listener).
                        Some(isolated) => isolated.rule().literal_refusal(&parsed),
                        None => policy.egress_refusal(&parsed, remote),
                    })
                }?;
                let mut filtered = filtered.lock().unwrap_or_else(PoisonError::into_inner);
                if filtered.len() >= 64 {
                    filtered.pop_front();
                }
                let seq = filtered.back().map_or(1, |entry| entry.0 + 1);
                filtered.push_back((seq, url.to_owned(), reason.clone()));
                drop(filtered);
                // The kind changes only the log: main logs blocked
                // documents (navigations), never subresources.
                if request.kind == crate::driver::RequestKind::Document {
                    push_log(
                        &log,
                        json!({"url": url, "reason": reason, "at": now_ms(), "blocked": "before"}),
                    );
                }
                Some(reason)
            });
            filter
        });
        let installed = self.driver.set_request_filter(filter);
        let policy = self.policy.clone();
        let connections = self.driver.set_connection_policy(active.then(|| {
            Arc::new(move |host: &str, port: u16| {
                policy.lock().unwrap_or_else(PoisonError::into_inner).allows_connection(host, port)
            }) as crate::policy_proxy::ConnectionPolicy
        }));
        // A policy the engine could not apply fails closed: the session's
        // calls are refused until it is cleared (or a later sync applies it).
        self.filter_enforced.store(
            !active || (installed && connections.is_ok()),
            std::sync::atomic::Ordering::SeqCst,
        );
        connections
    }

    /// Owner-side secrets (`browser.secrets.load`): values never enter the VM.
    pub fn load_secret(
        &self,
        name: &str,
        value: &str,
        domains: &[String],
        totp: bool,
    ) -> Result<(), DriverError> {
        self.vault
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set(name, value, domains, totp, false)
            .map_err(|e| DriverError::invalid(e.0))
    }

    /// The current masker (for streamed print output).
    pub fn masker(&self) -> crate::secrets::Masker {
        self.vault.lock().unwrap_or_else(PoisonError::into_inner).masker()
    }

    /// Masks text that leaves the host (print output, errors, logs).
    pub fn mask(&self, text: &str) -> String {
        self.vault.lock().unwrap_or_else(PoisonError::into_inner).masker().mask(text).into_owned()
    }

    pub fn mask_value(&self, value: &Value) -> Value {
        self.vault.lock().unwrap_or_else(PoisonError::into_inner).masker().mask_value(value)
    }

    fn refuse(message: impl Into<String>) -> DriverError {
        DriverError::new(ErrorCode::Forbidden, message)
    }

    fn check(&self, method: &str, params: &Value) -> Result<(), DriverError> {
        let (title, url) = match method {
            "tab.navigate" => ("page.goto", params.get("url").and_then(Value::as_str)),
            "tabs.open" => (
                "tabs.open",
                params.get("url").and_then(Value::as_str).filter(|url| !url.is_empty()),
            ),
            "frame.evaluate" if params.get("world").and_then(Value::as_str) == Some("host") => {
                return Err(Self::refuse(
                    "frame.evaluate: the host world is not available to sessions",
                ));
            }
            "frame.focused" => {
                return Err(Self::refuse(
                    "frame.focused: the host's focus check is not available to sessions",
                ));
            }
            "cdp" if !self.grants.raw_cdp => {
                return Err(Self::refuse(
                    "cdp: raw CDP needs the browser.cdp grant for this session",
                ));
            }
            "session.configure" if params.get("contentRules").is_some() => {
                return Err(Self::refuse(
                    "session.configure: content rules come from the host's domain policy",
                ));
            }
            "session.configure" => {
                if let Some(reason) = self.proxy_refusal(params) {
                    return Err(proxy::refused(reason));
                }
                ("", None)
            }
            _ => ("", None),
        };
        if let Some(url) = url
            && let Some(reason) = self.url_refusal(url)
        {
            push_log(
                &self.log,
                json!({"url": url, "reason": reason, "at": now_ms(), "blocked": "before"}),
            );
            return Err(Self::refuse(format!("{title}: {url} is blocked: {reason}")));
        }
        Ok(())
    }

    /// The domain policy and the range rule for a URL the agent opens or
    /// fetches (navigations and fetch never disagree).
    fn url_refusal(&self, url: &str) -> Option<String> {
        let isolated = self.grants.isolated.as_ref();
        let refusal = {
            let policy = self.policy.lock().unwrap_or_else(PoisonError::into_inner);
            policy.navigation_refusal(url).or_else(|| {
                // On a Cloud machine the isolated rule replaces the range
                // rule (its owner allow list is the machine's, not a session's).
                isolated.is_none().then_some(())?;
                let parsed = url::Url::parse(url).ok()?;
                policy.egress_refusal(&parsed, self.grants.remote)
            })
        };
        // Resolved outside the policy lock (a lookup can take a while).
        refusal.or_else(|| match isolated {
            Some(isolated) => isolated.rule().url_refusal(&url::Url::parse(url).ok()?),
            None => self.proxied_name_refusal(url),
        })
    }

    /// Replaces a `{__secret: name}` handle in `params[field]` with its text.
    fn resolve_secret(&self, params: &mut Value, field: &str) -> Result<(), DriverError> {
        let Some(name) = params
            .get(field)
            .and_then(|v| v.get("__secret"))
            .and_then(Value::as_str)
            .map(str::to_owned)
        else {
            return Ok(());
        };
        if self.vault.lock().unwrap_or_else(PoisonError::into_inner).agent_known(&name)
            == Some(false)
        {
            // A user secret could be read back from the page by agent code;
            // it is typed only into a sealed, freshly reloaded tab
            // (browser-host.md decision 8), which is not built yet.
            return Err(Self::refuse(format!(
                "locator.type: secret {name:?} is typed only into a sealed tab, which this host cannot make yet"
            )));
        }
        if self.grants.raw_cdp {
            // Raw CDP can rewrite the agent world that reports focus.
            return Err(Self::refuse(format!(
                "locator.type: secret {name:?} cannot be typed in a session with raw CDP access"
            )));
        }
        let target = params.get("targetId").cloned().unwrap_or(Value::Null);
        let frame_url = self.driver.call(
            "frame.evaluate",
            &json!({"targetId": target, "world": "host", "source": FOCUSED_FRAME_URL, "args": []}),
        )?;
        // The probe cannot look into an out-of-process (cross-origin) frame;
        // the engine then names the focused frame itself.
        let frame_url = match frame_url {
            Value::String(url) => Some(url),
            _ => self
                .driver
                .call("frame.focused", &json!({"targetId": target}))
                .ok()
                .and_then(|focused| focused.get("url")?.as_str().map(str::to_owned)),
        };
        let Some(frame_url) = frame_url.as_deref() else {
            return Err(Self::refuse(format!(
                "secret {name:?}: the focused field is in a frame the host cannot verify"
            )));
        };
        let now =
            SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
        let (text, typed) = {
            let vault = self.vault.lock().unwrap_or_else(PoisonError::into_inner);
            let text =
                vault.text_for_frame(&name, frame_url, now).map_err(|e| Self::refuse(e.0))?;
            (text, vault.typed_value(&name).map(str::to_owned))
        };
        // Every session masks it in this tab from now on, not only this one.
        if let Some(target) = target.as_str() {
            if let Some(value) = typed {
                self.tab_secrets.record(target, &name, &value);
            } else if let Some(key) = self.vault().totp_key(&name) {
                self.tab_secrets.record_totp(target, &name, key);
            }
        }
        params[field] = Value::String(text);
        Ok(())
    }

    /// What a type or key input types, for its `automation.input` event
    /// (the app's keystroke overlay), read before a secret resolves so its
    /// value is never in it, and where the field is. Only for a session
    /// that publishes inputs; one read of the page per input.
    fn typing_details(
        &self,
        method: &str,
        params: &Value,
    ) -> Option<(crate::automation_input::Typing, Option<crate::automation_input::Rect>)> {
        use crate::automation_input::{Typing, is_agent_fill};
        self.inputs.as_ref()?;
        let target = params.get("targetId").and_then(Value::as_str)?;
        let fill = method == "frame.evaluate" && is_agent_fill(params);
        let raw = match method {
            "input.insertText" => params.get("text"),
            "input.key" if params.get("type").and_then(Value::as_str) != Some("up") => {
                params.get("text")
            }
            _ if fill => params["args"].get(2),
            _ => return None,
        };
        let key =
            (method == "input.key").then(|| params.get("key").and_then(Value::as_str)).flatten();
        let modifiers: Vec<String> = match method {
            "input.key" => params
                .get("modifiers")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect(),
            _ => Vec::new(),
        };
        // A `{__secret}` handle: its value is never read here.
        let secret = raw.is_some_and(Value::is_object);
        let text = raw.and_then(Value::as_str).filter(|t| !t.is_empty());
        let measured = if fill { self.measure_fill(params) } else { self.measure_focus(target) };
        let masked_text =
            text.is_some_and(|text| self.mask_text_for_target(Some(target), text) != text);
        // Only text is hidden: a key such as Enter in a password field is shown.
        let hides = measured.secret || measured.unknown || masked_text;
        let masked = secret || (text.is_some() && hides);
        let shown = if secret {
            Some("•".repeat(8))
        } else {
            text.map(|text| Typing::shown(text, masked))
        };
        // A masked key that types a character does not name it either.
        let key = key.filter(|key| !(masked && key.chars().count() == 1)).map(str::to_owned);
        Some((Typing { text: shown, key, modifiers, masked, replace: fill }, measured.rect))
    }

    /// The focused element of `target` (`FOCUSED_INPUT`).
    fn measure_focus(&self, target: &str) -> Measured {
        let unknown = Measured { secret: false, unknown: true, rect: None };
        let probe =
            json!({"targetId": target, "world": "host", "source": FOCUSED_INPUT, "args": []});
        match self.driver.call("frame.evaluate", &probe) {
            Ok(Value::Null) => Measured { secret: false, unknown: false, rect: None },
            Ok(found @ Value::Object(_)) if found.get("unknown").is_none() => Measured {
                secret: found.get("secret").and_then(Value::as_bool).unwrap_or(true),
                unknown: false,
                rect: rect_of(&found, "w", "h"),
            },
            _ => unknown,
        }
    }

    /// The element a page-agent `fill` writes to: its preview says whether
    /// it is a password field; its rect is in the top document's viewport
    /// only when it is in the top frame.
    fn measure_fill(&self, params: &Value) -> Measured {
        let handle = params["args"].get(1).cloned().unwrap_or(Value::Null);
        let read = |method: &str| {
            let mut call =
                json!({"targetId": params["targetId"], "method": method, "args": [handle]});
            if let Some(frame) = params.get("frameId").filter(|f| !f.is_null()) {
                call.set("frameId", frame.clone());
            }
            self.driver.call("frame.observe", &call)
        };
        let Ok(preview) = read("describe") else {
            return Measured { secret: false, unknown: true, rect: None };
        };
        // Playwright's node preview, `<input type="password" …>`.
        let preview = match preview {
            Value::String(text) => text,
            other => other.to_string(),
        }
        .to_lowercase();
        let secret = ["type=\"password\"", "-password\"", "one-time-code"]
            .iter()
            .any(|needle| preview.contains(needle));
        let top = params.get("frameId").is_none_or(Value::is_null);
        let rect =
            if top { read("rect").ok().and_then(|r| rect_of(&r, "width", "height")) } else { None };
        Measured { secret, unknown: false, rect }
    }

    /// Main's `input.insertText { secret: name }`: the same check and typing
    /// as a `{__secret}` handle in `text`; a secret with a text is invalid.
    fn secret_insert(params: &mut Value) -> Result<(), DriverError> {
        let Some(secret) = params.as_object_mut().and_then(|p| p.remove("secret")) else {
            return Ok(());
        };
        let Some(name) = secret.as_str() else {
            return Err(DriverError::invalid("input.insertText: secret must be a secret name"));
        };
        if params.get("text").is_some_and(|text| !text.is_null()) {
            return Err(DriverError::invalid(
                "input.insertText: give a secret or a text, not both",
            ));
        }
        params["text"] = json!({"__secret": name});
        Ok(())
    }
}

impl VmHost for Gate {
    fn driver_call(&self, method: &str, params: Value) -> Result<Value, DriverError> {
        self.driver_call_reply(method, params)?.into_value()
    }

    /// Every VM call: the gate's checks, the engine, then masking. A
    /// script's value stays JSON text and is masked as text (a9 raw_value).
    fn driver_call_reply(&self, method: &str, params: Value) -> Result<Reply, DriverError> {
        // Fetch cancels come from the VM's cell timeouts and the session's
        // end through the gate, never from agent code.
        if matches!(method, "net.fetch.cancel" | "net.fetch.done") {
            return Err(DriverError::unsupported_method(method));
        }
        if !self.filter_enforced.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(DriverError::new(
                ErrorCode::Forbidden,
                format!(
                    "{method}: this engine cannot apply the domain policy to requests the page makes itself; \
                     clear the policy or use engine \"headless\""
                ),
            ));
        }
        self.check(method, &params)?;
        self.check_cookies(method, &params)?;
        self.check_lease_tier(method, &params)?;
        let mut params = params;
        if method == "input.insertText" {
            Self::secret_insert(&mut params)?;
        }
        if method == "input.mouse" {
            self.check_press(&mut params)?;
        }
        let typing = self.typing_details(method, &params);
        if matches!(method, "input.insertText" | "input.key") {
            self.resolve_secret(&mut params, "text")?;
        }
        // The gate's checks passed; the driver runs `announce` once its own
        // checks (a provider session's lease) passed too, right before the
        // dispatch, so the app's agent cursor learns only of inputs that are
        // dispatched (a refused input emits nothing and takes no seq).
        let mut announce = || {
            if let Some(inputs) = &self.inputs
                && let Some(mut planned) = inputs.plan(method, &params)
            {
                if let Some((typing, rect)) = &typing {
                    planned.typing = Some(typing.clone());
                    planned.rect = *rect;
                }
                inputs.publish(planned, &|event| self.driver.send_session_event(event));
            }
        };
        let target = params.get("targetId").and_then(Value::as_str).map(str::to_owned);
        let target = target.as_deref();
        let result = match method {
            "tab.screenshot" | "tab.pdf" => self.capture(method, &params).map(Reply::Value),
            "net.fetch" => self.fetch(&params).map(Reply::Value),
            _ => self.driver.call_reply_announced(method, &params, &mut announce).map(|reply| {
                match reply {
                    Reply::Value(value) => Reply::Value(self.filter_cookies(method, value)),
                    json => json,
                }
            }),
        };
        if method == "session.configure"
            && let Ok(Reply::Value(answer)) = &result
        {
            self.note_configured(answer);
        }
        if let Ok(Reply::Value(answer)) = &result {
            self.note_private_data(method, &params, answer);
        }
        if method == "tabs.close"
            && result.is_ok()
            && let Some(target) = target
        {
            self.tab_secrets.forget(target);
        }
        match result {
            Ok(Reply::Value(value)) => Ok(Reply::Value(self.mask_for_target(target, &value))),
            Ok(Reply::Json(raw)) => {
                let mut masker = self.masker();
                if let Some(tab) = target.and_then(|target| self.tab_secrets.masker(target)) {
                    masker.merge(&tab);
                }
                RawValue::from_string(masker.mask_json_text(raw.get()))
                    .map(Reply::Json)
                    .map_err(|e| DriverError::invalid(format!("{method}: {e}")))
            }
            Err(mut error) => {
                error.message = self.mask_text_for_target(target, &error.message);
                error.error_name =
                    error.error_name.map(|name| self.mask_text_for_target(target, &name));
                error.data = error.data.map(|data| self.mask_for_target(target, &data));
                Err(error)
            }
        }
    }

    /// Main's native ABI (port plan D1): `secrets(op, args)` and
    /// `policy(op, args)`, reached as `native("secrets" | "policy",
    /// {op, args})`. Values never appear in an answer.
    fn cancel_fetches(&self, cell: u64) {
        self.cancel_cell_fetches(cell);
    }

    fn native(&self, name: &str, call: Value) -> Result<Value, String> {
        let op = call["op"].as_str().unwrap_or("");
        let args = &call["args"];
        match name {
            "secrets" => self.secrets_op(op, args),
            "policy" => self.policy_op(op, args),
            #[cfg(unix)]
            "history" => self.history_op(op, args),
            other => Err(format!("unknown host function {other}")),
        }
    }

    /// The session's secrets and every secret typed into any tab: a file
    /// belongs to no single tab.
    fn mask_bytes(&self, bytes: &[u8]) -> Vec<u8> {
        let mut masker = self.masker();
        masker.merge(&self.tab_secrets.all_masker());
        masker.mask_bytes(bytes)
    }
}

impl Gate {
    fn vault(&self) -> std::sync::MutexGuard<'_, Vault> {
        self.vault.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Agent code may not replace or delete a secret the user gave the host.
    fn refuse_user_secret(&self, title: &str, name: &str) -> Result<(), String> {
        if self.vault().agent_known(name) == Some(false) {
            return Err(format!("{title}: {name} is a user secret; agent code cannot change it"));
        }
        Ok(())
    }

    fn set_secret(
        &self,
        name: &str,
        value: &str,
        domains: &[String],
        totp: bool,
    ) -> Result<Value, String> {
        self.refuse_user_secret("secrets.set", name)?;
        self.vault().set(name, value, domains, totp, true).map_err(|e| e.0)?;
        Ok(described(name, domains, totp))
    }

    fn secrets_op(&self, op: &str, args: &Value) -> Result<Value, String> {
        let text = |key: &str| args[key].as_str().unwrap_or("").to_owned();
        match op {
            "set" => {
                let domains = strings(&args["domains"]);
                self.set_secret(&text("name"), &text("value"), &domains, args["totp"].as_bool().unwrap_or(false))
            }
            // {"<domain pattern>": {name: value | {value, totp}}}; a name with
            // the same value under several patterns gets all of them.
            "load" => {
                let Some(map) = args["object"].as_object() else {
                    return Err("secrets.load: expected { \"<domain pattern>\": { name: value } }".into());
                };
                let mut merged: Vec<(String, String, Vec<String>, bool)> = Vec::new();
                for (pattern, entries) in map {
                    let Some(entries) = entries.as_object() else {
                        return Err(format!("secrets.load: {pattern:?}: a secret needs domains; expected {{ \"<domain pattern>\": {{ name: value }} }}"));
                    };
                    for (name, v) in entries {
                        let value = v.get("value").and_then(Value::as_str).or(v.as_str()).unwrap_or("").to_owned();
                        let totp = v.get("totp").and_then(Value::as_bool).unwrap_or(false);
                        match merged.iter_mut().find(|m| &m.0 == name && m.1 == value) {
                            Some(m) => {
                                m.2.push(pattern.clone());
                                m.3 |= totp;
                            }
                            None => merged.push((name.clone(), value, vec![pattern.clone()], totp)),
                        }
                    }
                }
                let mut out = Vec::new();
                for (name, value, domains, totp) in merged {
                    out.push(self.set_secret(&name, &value, &domains, totp)?);
                }
                Ok(Value::Array(out))
            }
            "list" => Ok(Value::Array(
                self.vault()
                    .list()
                    .into_iter()
                    .map(|s| json!({"name": s.name, "domains": s.domains, "totp": s.totp, "agentKnown": s.agent_known}))
                    .collect(),
            )),
            "has" => Ok(json!(self.vault().agent_known(&text("name")).is_some())),
            "delete" => {
                let name = text("name");
                self.refuse_user_secret("secrets.delete", &name)?;
                Ok(json!(self.vault().delete(&name)))
            }
            "clear" => {
                let mut vault = self.vault();
                let agent: Vec<String> = vault.list().into_iter().filter(|s| s.agent_known).map(|s| s.name).collect();
                for name in agent {
                    vault.delete(&name);
                }
                Ok(Value::Null)
            }
            other => Err(format!("secrets: unknown operation {other:?}")),
        }
    }

    fn policy_op(&self, op: &str, args: &Value) -> Result<Value, String> {
        match op {
            "get" => Ok(effective(&self.policy.lock().unwrap_or_else(PoisonError::into_inner))),
            "check" => {
                let url = args["url"].as_str().unwrap_or("");
                let policy = self.policy.lock().unwrap_or_else(PoisonError::into_inner);
                Ok(policy.navigation_refusal(url).map_or(Value::Null, Value::String))
            }
            "site" => Ok(json!(crate::policy::site_of(args["host"].as_str().unwrap_or("")))),
            // The host's own log of blocked navigations (cmux-next: the host
            // blocks before the request, so the runtime does not see these).
            "corsLog" => Ok(Value::Array(
                self.cors_log.lock().unwrap_or_else(PoisonError::into_inner).clone(),
            )),
            "log" => {
                Ok(Value::Array(self.log.lock().unwrap_or_else(PoisonError::into_inner).clone()))
            }
            // Agent code may only narrow: the host intersects with the user's
            // layer and refuses changes after a lock.
            "set" => {
                let title = args["title"].as_str().unwrap_or("session.policy");
                let mut policy = self.policy.lock().unwrap_or_else(PoisonError::into_inner);
                let mut layer = policy.agent().clone();
                let parse = |v: &Value| {
                    parse_patterns(&strings(v)).map_err(|e| format!("{title}: {}", e.0))
                };
                match args.get("allowed") {
                    Some(Value::Null) => layer.allowed = None,
                    Some(list) => {
                        let parsed = parse(list)?;
                        layer.allowed = (!parsed.is_empty()).then_some(parsed);
                    }
                    None => {}
                }
                if let Some(list) = args.get("prohibited") {
                    layer.prohibited = parse(list)?;
                }
                if let Some(block) = args.get("blockIPs").and_then(Value::as_bool) {
                    layer.block_ips = block;
                }
                let lock = args["lock"].as_bool().unwrap_or(false);
                policy.set(Writer::Agent, layer, lock).map_err(|e| format!("{title}: {}", e.0))?;
                let answer = effective(&policy);
                drop(policy);
                self.sync_request_filter().map_err(|e| format!("{title}: {}", e.message))?;
                Ok(answer)
            }
            other => Err(format!("policy: unknown operation {other:?}")),
        }
    }
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// `entry`'s URL, reason and CORS `what` cut at MAX_LOG_TEXT characters.
fn clip_log_text(entry: &mut Value) {
    for key in ["url", "reason", "what"] {
        if let Some(text) = entry.get(key).and_then(Value::as_str) {
            let length = text.chars().count();
            if length > MAX_LOG_TEXT {
                let cut: String = text.chars().take(MAX_LOG_TEXT).collect();
                entry[key] = json!(format!("{cut}… ({length} characters)"));
            }
        }
    }
}

/// Appends to the host's CORS log, keeping the newest MAX_LOG entries.
fn push_cors_log(log: &Mutex<Vec<Value>>, mut entry: Value) {
    clip_log_text(&mut entry);
    let mut log = log.lock().unwrap_or_else(PoisonError::into_inner);
    if log.len() >= MAX_LOG {
        log.remove(0);
    }
    log.push(entry);
}

/// Appends to the session's policy log (blocked requests and private-data
/// entries), keeping the newest MAX_LOG: a page can block without end.
/// URLs and reasons are cut at MAX_LOG_TEXT characters; a block that
/// repeats the newest one (same URL, reason, kind and tab) adds to its
/// `count` and `lastAt`; once older entries are dropped the log starts with
/// `{blocked: "dropped", count}`.
fn push_log(log: &Mutex<Vec<Value>>, mut entry: Value) {
    clip_log_text(&mut entry);
    let mut log = log.lock().unwrap_or_else(PoisonError::into_inner);
    let same = |last: &Value| {
        entry.get("blocked").is_some()
            && ["url", "reason", "blocked", "targetId"]
                .iter()
                .all(|key| last.get(key) == entry.get(key))
    };
    if let Some(last) = log.last_mut()
        && last.get("blocked").and_then(Value::as_str) != Some("dropped")
        && same(last)
    {
        let count = last.get("count").and_then(Value::as_u64).unwrap_or(1) + 1;
        last["count"] = json!(count);
        last["lastAt"] = entry.get("at").cloned().unwrap_or(Value::Null);
        return;
    }
    log.push(entry);
    let dropped_row = log.first().and_then(|first| first.get("blocked")).and_then(Value::as_str)
        == Some("dropped");
    if log.len() > MAX_LOG + usize::from(dropped_row) {
        if dropped_row {
            log.remove(1);
            if let Some(first) = log.first_mut() {
                let count = first.get("count").and_then(Value::as_u64).unwrap_or(0) + 1;
                first.set("count", json!(count));
            }
        } else {
            log.remove(0);
            log.insert(
                0,
                json!({
                    "blocked": "dropped",
                    "count": 1,
                    "url": "",
                    "reason": format!("older entries past the newest {MAX_LOG} were dropped"),
                }),
            );
        }
    }
}

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

/// `{name, domains, totp}`, main's described secret.
fn described(name: &str, domains: &[String], totp: bool) -> Value {
    json!({"name": name, "domains": domains, "totp": totp})
}

/// The effective policy as the runtime shows it: the narrower allow list,
/// the union of prohibited domains, IP blocking from either layer.
fn effective(policy: &Policy) -> Value {
    let raw = |list: &[crate::policy::DomainPattern]| {
        list.iter().map(|p| p.raw.clone()).collect::<Vec<_>>()
    };
    let (base, agent) = (policy.base(), policy.agent());
    let allowed = agent.allowed.as_deref().or(base.allowed.as_deref()).map(raw);
    let mut prohibited = raw(&base.prohibited);
    for p in raw(&agent.prohibited) {
        if !prohibited.contains(&p) {
            prohibited.push(p);
        }
    }
    let mut effective = json!({
        "allowed": allowed,
        "prohibited": prohibited,
        "blockIPs": base.block_ips || agent.block_ips,
        "locked": policy.locked(),
    });
    // The sites lent to the session now (RFD 0125 D7.2), only when it
    // holds a grant.
    if let Some(leases) = policy.leases() {
        effective.set("leasedSites", json!(leases.live_sites(now_ms())));
    }
    effective
}

#[cfg(test)]
#[path = "gate_tests.rs"]
mod tests;

/// A rect from a page answer `{x, y, <w>, <h>}` with finite numbers and a
/// size that is not negative.
fn rect_of(value: &Value, w: &str, h: &str) -> Option<crate::automation_input::Rect> {
    let number = |name: &str| value.get(name).and_then(Value::as_f64).filter(|n| n.is_finite());
    let rect = crate::automation_input::Rect {
        x: number("x")?,
        y: number("y")?,
        w: number(w)?,
        h: number(h)?,
    };
    (rect.w >= 0.0 && rect.h >= 0.0).then_some(rect)
}

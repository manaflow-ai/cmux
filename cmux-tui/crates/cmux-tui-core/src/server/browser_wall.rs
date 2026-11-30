//! The ask at the wall (RFD 0125 D7.3), on the daemon: the app's chat and
//! pane draw the chip; the daemon decides when one shows and what one click
//! lends (`cmux-browser-grants::wall`).
//!
//! - `ask-browser-wall`: the agent's tab met a page. Returns the chip to
//!   draw when the page is a sign-in wall this session was not asked about
//!   yet (once per site per session), else `{chip: null}`; `{chip: null,
//!   off: true}` while `browser.agents.wallChip` is off (its default, the UI
//!   hold). The page is a
//!   `url` (with `password_field` when it shows one), or a browser host
//!   `refusal` error as the agent's tool got it (a lease refusal is a wall).
//! - `answer-browser-wall`: the person clicked Read or Read and act, maybe
//!   with "Remember for this workspace". Writes the `browser_grants` row
//!   (`granted_via: chip`) and returns the session's live `leases` in the
//!   browser host's `browser.repl.leases` form. Only the person answers:
//!   the verified app.
//! - `end-browser-wall-session`: the session ended; its walls ask again.

use std::sync::{Mutex, OnceLock, PoisonError};

use cmux_browser_grants::{
    CHIP_CHOICES, Tier, WallAsks, WallChip, WallSignal, lease_refused_url, sign_in_wall,
};
use serde::Deserialize;
use serde_json::{Value, json};

use super::Mux;
use crate::workspace_registry::{BrowserGrantHolder, BrowserGrantInput};

/// Which walls each session was asked about. Daemon-wide: a session's
/// asks end with it (`end-browser-wall-session`) or the daemon.
fn asks() -> &'static Mutex<WallAsks> {
    static ASKS: OnceLock<Mutex<WallAsks>> = OnceLock::new();
    ASKS.get_or_init(Mutex::default)
}

/// Who met the wall.
#[derive(Deserialize)]
pub(super) struct Asker {
    /// The agent session id.
    session: String,
    /// The agent's name as its chat shows it.
    agent: String,
    #[serde(default)]
    workspace: Option<String>,
    /// The browser profile whose sign-in would be lent.
    #[serde(default = "default_profile")]
    profile: String,
    /// The agent's browser host session (its `browser.repl.open` name), if
    /// it has one: an answer hands that session its leases.
    #[serde(default)]
    browser_session: Option<String>,
}

fn default_profile() -> String {
    "default".into()
}

impl Asker {
    fn chip(&self, site: String) -> WallChip {
        WallChip {
            site,
            agent: self.agent.clone(),
            session: self.session.clone(),
            workspace: self.workspace.clone().filter(|w| !w.trim().is_empty()),
            profile: self.profile.clone(),
        }
    }
}

/// `ask-browser-wall`.
#[derive(Deserialize)]
pub(super) struct AskParams {
    #[serde(flatten)]
    asker: Asker,
    #[serde(default)]
    url: String,
    /// A browser host refusal, as the agent's tool got it.
    #[serde(default)]
    refusal: Option<String>,
    /// The browser host refused the page for want of a lease.
    #[serde(default)]
    lease_refused: bool,
    /// The page shows a visible password input.
    #[serde(default)]
    password_field: bool,
}

/// `answer-browser-wall`.
#[derive(Deserialize)]
pub(super) struct AnswerParams {
    #[serde(flatten)]
    asker: Asker,
    site: String,
    tier: String,
    #[serde(default)]
    remember: bool,
}

/// `end-browser-wall-session`.
#[derive(Deserialize)]
pub(super) struct EndParams {
    session: String,
}

/// The chip as the app draws it.
pub(super) fn chip_json(chip: &WallChip) -> Value {
    let choices: Vec<Value> = CHIP_CHOICES
        .iter()
        .map(|choice| json!({"tier": choice.tier.as_str(), "label": choice.label}))
        .collect();
    json!({
        "site": chip.site,
        "agent": chip.agent,
        "session": chip.session,
        "workspace": chip.workspace,
        "profile": chip.profile,
        "title": chip.title(),
        "text": chip.text(),
        "choices": choices,
        "offers_remember": chip.offers_remember(),
        "remember_label": WallChip::REMEMBER_LABEL,
    })
}

/// The setting that turns the chip on (schemas/settings/source/browser.json).
pub(super) const WALL_CHIP_SETTING: &str = "browser.agents.wallChip";

fn chip_on(mux: &std::sync::Arc<Mux>) -> bool {
    let target = cmux_config::Target::Key(WALL_CHIP_SETTING.to_string());
    mux.with_settings(|state| {
        let view = state.get(&target);
        view.row.and_then(|row| row.value).or(view.value)
    }) == Some(serde_json::Value::Bool(true))
}

pub(super) fn ask(mux: &std::sync::Arc<Mux>, params: AskParams) -> anyhow::Result<Value> {
    if !chip_on(mux) {
        return Ok(json!({"chip": null, "off": true}));
    }
    let refused = params.refusal.as_deref().and_then(lease_refused_url);
    let url = refused.unwrap_or(params.url.as_str());
    let signal = if params.lease_refused || refused.is_some() {
        WallSignal::LeaseRefused { url }
    } else {
        WallSignal::Page { url, password_field: params.password_field }
    };
    let Some(site) = sign_in_wall(signal) else {
        return Ok(json!({"chip": null}));
    };
    let first =
        asks().lock().unwrap_or_else(PoisonError::into_inner).ask(&params.asker.session, &site);
    if !first {
        return Ok(json!({"chip": null, "asked": site}));
    }
    Ok(json!({"chip": chip_json(&params.asker.chip(site))}))
}

/// An `answer-browser-wall` from a connection that is not the verified
/// cmux app: only the person lends a sign-in.
#[derive(Debug)]
pub(super) struct AnswerNeedsPerson;

impl std::fmt::Display for AnswerNeedsPerson {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "only a person lends a sign-in, from the chip in the cmux app: {}",
            crate::request_origin::NEEDS_VERIFIED_APP
        )
    }
}

impl std::error::Error for AnswerNeedsPerson {}

/// The wire code of an [`AnswerNeedsPerson`] refusal (`origin.forbidden`).
pub(super) fn error_code(error: &anyhow::Error) -> Option<String> {
    error
        .downcast_ref::<AnswerNeedsPerson>()
        .map(|_| crate::request_origin::ORIGIN_FORBIDDEN.to_string())
}

pub(super) fn answer(mux: &Mux, client: u64, params: AnswerParams) -> anyhow::Result<Value> {
    if !super::origin_gate::is_user(mux, client) {
        return Err(AnswerNeedsPerson.into());
    }
    answer_as_person(mux, params, now_ms())
}

pub(super) fn answer_as_person(
    mux: &Mux,
    params: AnswerParams,
    now_ms: u64,
) -> anyhow::Result<Value> {
    let tier = Tier::parse(&params.tier).map_err(anyhow::Error::msg)?;
    let chip = params.asker.chip(params.site);
    let grant = chip.answer(tier, params.remember, now_ms).map_err(anyhow::Error::msg)?;
    let input = BrowserGrantInput {
        profile: grant.profile,
        scope: Some(grant.scope),
        holder: grant.holder,
        site: grant.site,
        tier: Some(grant.tier),
        expires_at: Some(grant.expires_at_ms),
        granted_via: grant.granted_via.into(),
    };
    let asker = &params.asker;
    let holder = BrowserGrantHolder {
        session: &asker.session,
        agent: Some(&asker.agent),
        workspace: asker.workspace.as_deref().filter(|w| !w.trim().is_empty()),
    };
    let ((grant, leases), changed) = mux.personal_mutation(|registry| {
        let grant = registry.grant_browser_site(input, now_ms)?;
        let leases = registry.live_browser_leases(&asker.profile, &holder, now_ms)?;
        Ok(((grant, leases), true))
    })?;
    // What the browser host takes (`browser.repl.leases`, host/leases.rs).
    let leases: Vec<Value> = leases
        .0
        .iter()
        .map(|lease| {
            json!({"site": lease.site, "tier": lease.tier.as_str(), "expiresAt": lease.expires_at_ms})
        })
        .collect();
    let handed = asker
        .browser_session
        .as_deref()
        .filter(|name| !name.trim().is_empty())
        .map(|name| hand_leases(mux, name, &leases));
    Ok(json!({"browser_grant": grant, "changed": changed, "leases": leases, "handed": handed}))
}

/// Hands the browser host session `name` its live leases, as the person's
/// side: the daemon proves it with the launch's provider secret
/// (`browser.repl.leases`, cmux-browser-host host/leases.rs). `{ok: true}`
/// or why not; no host running is `{ok: false, reason: "no browser host"}`.
fn hand_leases(mux: &Mux, name: &str, leases: &[Value]) -> Value {
    let Some(credentials) = mux.browser_host.running_credentials() else {
        return json!({"ok": false, "reason": "no browser host"});
    };
    let socket = crate::browser_host::agent_socket_beside(&credentials.socket);
    let request = json!({
        "id": 1,
        "method": "browser.repl.leases",
        "params": {"session": name, "leases": leases},
        "proof": credentials.secret,
    });
    match host_call(&socket, &request) {
        Ok(reply) if reply.get("error").is_none() => json!({"ok": true}),
        Ok(reply) => json!({"ok": false, "reason": reply["error"]["message"]}),
        Err(error) => json!({"ok": false, "reason": error.to_string()}),
    }
}

/// One line to the host's agent socket and its one-line reply, bounded.
#[cfg(unix)]
fn host_call(socket: &std::path::Path, request: &Value) -> std::io::Result<Value> {
    use std::io::{BufRead, Read, Write};
    let stream = std::os::unix::net::UnixStream::connect(socket)?;
    let bound = Some(std::time::Duration::from_secs(5));
    stream.set_read_timeout(bound)?;
    stream.set_write_timeout(bound)?;
    let mut writer = stream.try_clone()?;
    writeln!(writer, "{request}")?;
    writer.flush()?;
    let mut line = String::new();
    std::io::BufReader::new(stream.take(1 << 20)).read_line(&mut line)?;
    serde_json::from_str(&line).map_err(std::io::Error::other)
}

#[cfg(not(unix))]
fn host_call(_: &std::path::Path, _: &Value) -> std::io::Result<Value> {
    Err(std::io::Error::other("no browser host on this platform"))
}

pub(super) fn end_session(params: EndParams) -> anyhow::Result<Value> {
    asks().lock().unwrap_or_else(PoisonError::into_inner).end_session(&params.session);
    Ok(json!({"session": params.session}))
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
}

#[cfg(test)]
#[path = "browser_wall_tests.rs"]
mod tests;

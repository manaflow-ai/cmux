//! The ask at the wall (RFD 0125 D7.3), on the daemon: the app's chat and
//! pane draw the chip; the daemon decides when one shows and what one click
//! lends (`cmux-browser-grants::wall`).
//!
//! - `ask-browser-wall`: the agent's tab met a page. Returns the chip to
//!   draw when the page is a sign-in wall this session was not asked about
//!   yet (once per site per session), else `{chip: null}`.
//! - `answer-browser-wall`: the person clicked Read or Read and act, maybe
//!   with "Remember for this workspace". Writes the `browser_grants` row
//!   (`granted_via: chip`). Only the person answers: the verified app.
//! - `end-browser-wall-session`: the session ended; its walls ask again.

use std::sync::{Mutex, OnceLock, PoisonError};

use cmux_browser_grants::{CHIP_CHOICES, Tier, WallAsks, WallChip, WallSignal, sign_in_wall};
use serde::Deserialize;
use serde_json::{Value, json};

use super::Mux;
use crate::workspace_registry::BrowserGrantInput;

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
    url: String,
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
    })
}

pub(super) fn ask(params: AskParams) -> anyhow::Result<Value> {
    let url = params.url.as_str();
    let signal = if params.lease_refused {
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
    let (grant, changed) = mux.personal_mutation(|registry| {
        registry.grant_browser_site(input, now_ms).map(|grant| (grant, true))
    })?;
    Ok(json!({"browser_grant": grant, "changed": changed}))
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

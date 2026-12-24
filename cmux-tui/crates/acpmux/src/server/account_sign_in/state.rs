//! `_acpmux/accounts/state` and `_acpmux/accounts/models`: one read for every surface that lets a
//! person sign in, out or switch (the composer's account menu, the new tab page, Settings), so
//! none stitches `_acpmux/accounts`, `readiness`, `agent_login/status` and the model catalog
//! together on its own (Leo, 2026-12-10: "people being able to sing in and out of whatever
//! respetive accounts on the new tab page/wherever the composer may be and not just the
//! settings. we can potentially reuse code paths or jstu do better ones.").
//!
//! - `accounts/state {families?, sessionId?}` -> `{revision, providers: [{family, installed, ways,
//!   accounts: [Account]}], chat?}`. An Account is a row of `_acpmux/accounts` (GitHub's too),
//!   or the one login of Antigravity or OpenCode (`id` its family, `kind` `own`), or an add whose
//!   sign-in runs (not listed until it signed in), each with its lifecycle `state`
//!   (`account_lifecycle.rs`: `signedOut | signingIn | signedIn | expired | error | switching`),
//!   the running sign-in's card (`signIn`) and the last failure (`problem`). `families`: the
//!   providers asked for, in [`super::READINESS_FAMILIES`]' order, then any other family an account
//!   serves (API-key routes: OpenRouter, Grok, Kimi, Copilot). `sessionId`: also the chat's
//!   `{sessionId, harness, family, account, model, authState}`, `account` the route it is bound to
//!   else its family's own login.
//! - `accounts/models {account, refresh?}` -> `{account, family, source, harnesses: [entry of
//!   `_acpmux/models`]}`: the models the family's harnesses offer, and for a Codex or Claude
//!   account with a home of its own (not the CLI's own login) the CLI's own list read with that
//!   home (`Hub::probe_account_models`, kept [`MODELS_KEPT`]): each model it does not list is
//!   marked `unavailable` for that account, so a second account on another plan shows its own.
//!   `source` is `account` when that list answered, else `harness`.
//!
//! The sign-in, sign-out and switch methods record each transition and send it as
//! `_acpmux/accounts_changed {revision, account, family, state, event}` to the local
//! connections that list `accounts-events-v1`; a surface reads `accounts/state` again on it.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{
    Agent, READINESS_FAMILIES, accounts, cli, field, flag, github_rows, own_sign_in, ways,
};
use crate::account_lifecycle::{self as life, Event, Registry, State};
use crate::hub::Hub;
use crate::rpc::RpcError;

/// How long an account's own model list is kept before `accounts/models` reads it again.
pub const MODELS_KEPT: Duration = Duration::from_secs(10 * 60);

/// Records `event` for `account` and sends the change; a transition the table refuses is
/// returned (nothing recorded, nothing sent). The file watch then reads the accounts again
/// (`watch.rs`): an account this change added has files to follow.
pub fn record(
    hub: &Hub,
    account: &str,
    family: &str,
    event: Event,
    files: bool,
) -> Result<life::Change, life::Refused> {
    let change = record_only(hub, account, family, event, files)?;
    super::watch::wake();
    Ok(change)
}

fn record_only(
    hub: &Hub,
    account: &str,
    family: &str,
    event: Event,
    files: bool,
) -> Result<life::Change, life::Refused> {
    let change = Registry::global().record(account, family, event, files, life::now_ms())?;
    hub.send_accounts_note(&change);
    Ok(change)
}

/// [`note`] from the file watch itself: it read the accounts already, so it is not woken again.
pub(super) fn note_quiet(hub: &Hub, account: &str, family: &str, event: Event, files: bool) {
    let name = event.as_str();
    if let Err(r) = record_only(hub, account, family, event, files) {
        tracing::debug!(
            account,
            family,
            event = name,
            reason = r.reason,
            "account lifecycle: not recorded"
        );
    }
}

/// [`record`] where a refusal only goes to the log: the action already happened.
pub fn note(hub: &Hub, account: &str, family: &str, event: Event, files: bool) {
    let name = event.as_str();
    if let Err(r) = record(hub, account, family, event, files) {
        tracing::debug!(
            account,
            family,
            event = name,
            reason = r.reason,
            "account lifecycle: not recorded"
        );
    }
}

/// The account's kind on the wire.
pub fn kind(row: &Value) -> &'static str {
    if field(row, "family") == Some("github") {
        "github"
    } else if flag(row, "key") || row.get("kind").and_then(Value::as_str).is_some() {
        "key"
    } else if flag(row, "builtin") {
        "login"
    } else {
        "subscription"
    }
}

/// One account row as `accounts/state` answers it: the row's own fields, its `kind`, and the
/// lifecycle `state` (with `signIn` and `problem` when there are). `credential_ms`: when its
/// credential file changed last, if known.
pub fn account_view(
    row: &Value,
    mark: Option<&life::Mark>,
    now_ms: u64,
    credential_ms: Option<u64>,
) -> Value {
    let files = flag(row, "signedIn");
    let view = life::effective(files, mark, now_ms, credential_ms);
    let mut out = serde_json::Map::new();
    for key in ["id", "family", "name", "email", "plan", "home"] {
        if let Some(v) = row.get(key).filter(|v| !v.is_null()) {
            out.insert(key.to_owned(), v.clone());
        }
    }
    out.insert(
        "kind".into(),
        json!(row.get("accountKind").and_then(Value::as_str).unwrap_or_else(|| kind(row))),
    );
    out.insert("signedIn".into(), json!(files));
    out.insert("default".into(), json!(flag(row, "default")));
    out.insert("enabled".into(), json!(row.get("enabled").and_then(Value::as_bool) != Some(false)));
    out.insert("builtin".into(), json!(flag(row, "builtin")));
    out.insert("state".into(), json!(view.state));
    if let Some(s) = view.sign_in {
        out.insert("signIn".into(), json!(s));
    }
    if let Some(p) = view.problem {
        out.insert("problem".into(), json!(p));
    }
    Value::Object(out)
}

/// The providers `accounts/state` answers for: the asked `families` (all of
/// [`READINESS_FAMILIES`] when none), in that order, then every other family a row serves.
pub fn families(params: &Value, rows: &[Value]) -> Vec<String> {
    let asked: Option<Vec<&str>> = params
        .get("families")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect());
    let wants = |f: &str| asked.as_ref().is_none_or(|a| a.contains(&f));
    let mut out: Vec<String> =
        READINESS_FAMILIES.iter().map(|(f, _)| (*f).to_owned()).filter(|f| wants(f)).collect();
    for row in rows {
        if let Some(f) = field(row, "family")
            && wants(f)
            && !out.iter().any(|o| o == f)
        {
            out.push(f.to_owned());
        }
    }
    out
}

/// One provider: its accounts as [`account_view`]s, then the adds whose sign-in runs (marks of
/// its family no row names).
pub fn provider(
    family: &str,
    installed: Option<bool>,
    rows: &[Value],
    marks: &HashMap<String, life::Mark>,
    now_ms: u64,
    credential_ms: &dyn Fn(&Value) -> Option<u64>,
) -> Value {
    let mut accounts: Vec<Value> = rows
        .iter()
        .filter(|r| field(r, "family") == Some(family))
        .map(|r| {
            let id = field(r, "id").unwrap_or_default();
            let mark = marks.get(id);
            let cred = mark.filter(|m| m.state == State::Expired).and_then(|_| credential_ms(r));
            account_view(r, mark, now_ms, cred)
        })
        .collect();
    let mut adding: Vec<(&String, &life::Mark)> = marks
        .iter()
        .filter(|(id, m)| {
            m.family == family
                && m.state == State::SigningIn
                && !rows.iter().any(|r| field(r, "id") == Some(id.as_str()))
        })
        .collect();
    adding.sort_by(|a, b| a.0.cmp(b.0));
    for (id, mark) in adding {
        let row = json!({"id": id, "family": family, "name": id, "signedIn": false, "accountKind": "subscription"});
        let view = account_view(&row, Some(mark), now_ms, None);
        if view.get("state").and_then(Value::as_str) == Some("signingIn") {
            accounts.push(view);
        }
    }
    json!({"family": family, "installed": installed, "ways": ways(family), "accounts": accounts})
}

/// The id of `family`'s own login (an account with no route): Codex's built-in route, Claude's
/// and Antigravity's listed logins, else the family (a one-login agent).
pub fn own_login_id(family: &str) -> String {
    match family {
        "codex" => crate::routes::CODEX_LOGIN_ROUTE_ID.to_owned(),
        "claude" => life::CLAUDE_LOGIN_ID.to_owned(),
        "antigravity" => life::ANTIGRAVITY_LOGIN_ID.to_owned(),
        other => other.to_owned(),
    }
}

/// The display name of a one-login agent's row.
fn own_name(agent: Agent) -> &'static str {
    match agent {
        Agent::OpenCode => "OpenCode",
        _ => agent.name(),
    }
}

pub(super) async fn state(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let revision = Registry::global().revision();
    let (listed, github) = tokio::join!(accounts(hub), github_rows(hub));
    let mut rows = listed?;
    rows.extend(github);
    let wanted = families(params, &rows);
    let mut installed: HashMap<String, Option<bool>> = HashMap::new();
    let mut stores: HashMap<String, PathBuf> = HashMap::new();
    for (family, agent) in READINESS_FAMILIES {
        if !wanted.iter().any(|w| w == family) {
            continue;
        }
        let found = cli(hub, agent).await.ok();
        installed.insert(family.to_owned(), Some(found.is_some()));
        if let Some(cli) = &found {
            stores.insert(family.to_owned(), cli.store(agent));
            if agent == Agent::OpenCode
                || (agent == Agent::Antigravity
                    && !rows.iter().any(|row| field(row, "family") == Some(family)))
            {
                rows.push(json!({
                    "id": own_login_id(family), "family": family, "name": own_name(agent),
                    "signedIn": own_sign_in(hub, cli, agent), "default": true,
                    "builtin": true, "accountKind": "own",
                }));
            }
        }
    }
    let marks = Registry::global().marks();
    let now = life::now_ms();
    let credential_ms = |row: &Value| {
        let store = field(row, "home")
            .map(PathBuf::from)
            .or_else(|| field(row, "family").and_then(|f| stores.get(f).cloned()))?;
        life::credential_ms(&store)
    };
    let providers: Vec<Value> = wanted
        .iter()
        .map(|f| {
            provider(f, installed.get(f).copied().flatten(), &rows, &marks, now, &credential_ms)
        })
        .collect();
    let mut reply = json!({"revision": revision, "providers": providers});
    if let Some(key) = params.get("sessionId").and_then(Value::as_str).filter(|k| !k.is_empty()) {
        let chat = chat(hub, key).await?;
        if let Some(fields) = reply.as_object_mut() {
            fields.insert("chat".into(), chat);
        }
    }
    Ok(reply)
}

/// The chat's harness, family, account and model, for `accounts/state {sessionId}`.
async fn chat(hub: &Arc<Hub>, key: &str) -> Result<Value, RpcError> {
    let session = hub.resolve(key)?;
    let (harness, models, requested) =
        session.read_meta(|m| (m.harness.clone(), m.models.clone(), m.model_request.clone()));
    let family = hub.config.read().await.family(&harness);
    let auth = hub.session_auth(Some(&session), None, false).await.ok();
    let route = auth.as_ref().and_then(|a| a.route_id.clone());
    let account = route.or_else(|| family.as_deref().map(own_login_id));
    let model = models
        .as_ref()
        .and_then(|m| m.get("currentModelId"))
        .and_then(Value::as_str)
        .map(str::to_owned)
        .or(requested);
    let auth_state = auth.as_ref().map(|a| serde_json::to_value(a.state).unwrap_or(Value::Null));
    Ok(json!({
        "sessionId": key, "harness": harness, "family": family,
        "account": account, "model": model, "authState": auth_state,
    }))
}

/// Cap on cached per-account model lists kept in memory.
const MAX_KEPT_ACCOUNTS: usize = 128;

/// An account's own model list, by account id: when read and the ids it listed.
fn kept() -> &'static Mutex<HashMap<String, (Instant, Vec<String>)>> {
    static KEPT: OnceLock<Mutex<HashMap<String, (Instant, Vec<String>)>>> = OnceLock::new();
    KEPT.get_or_init(Default::default)
}

fn record_kept_models(
    map: &mut HashMap<String, (Instant, Vec<String>)>,
    id: String,
    now: Instant,
    ids: Vec<String>,
) {
    map.retain(|_, (at, _)| now.saturating_duration_since(*at) < MODELS_KEPT);
    if !map.contains_key(&id)
        && map.len() >= MAX_KEPT_ACCOUNTS
        && let Some(oldest) = map.iter().min_by_key(|(_, (at, _))| *at).map(|(k, _)| k.clone())
    {
        map.remove(&oldest);
    }
    map.insert(id, (now, ids));
}

/// `entry`'s models marked for an account whose own list is `listed`: a model it does not list
/// (by id or alias) is `unavailable` for it; `default` always stays.
pub fn mark_for_account(entry: &mut Value, listed: &[String]) {
    let Some(models) = entry.get_mut("models").and_then(Value::as_array_mut) else { return };
    for m in models {
        let id = m.get("id").and_then(Value::as_str).unwrap_or_default();
        let aliases: Vec<&str> = m
            .get("aliases")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default();
        let has =
            id == "default" || listed.iter().any(|l| l == id || aliases.contains(&l.as_str()));
        if !has && m.get("unavailable").is_none() {
            m["unavailable"] = json!("This account's plan does not list this model.");
        }
    }
}

pub(super) async fn models(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let id = params
        .get("account")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| RpcError::invalid_params("account is required"))?;
    let refresh = params.get("refresh").and_then(Value::as_bool).unwrap_or(false);
    let listed = accounts(hub).await?;
    let row = listed.iter().find(|r| field(r, "id") == Some(id));
    let family = match row {
        Some(r) => field(r, "family").unwrap_or_default().to_owned(),
        // A one-login agent's row is its family.
        None if READINESS_FAMILIES.iter().any(|(f, _)| *f == id) => id.to_owned(),
        None => {
            return Err(RpcError::invalid_params(format!("no account {id:?} here"))
                .with_data(json!({"reason": crate::agent_login::reason::UNKNOWN_ACCOUNT})));
        }
    };
    hub.wait_model_caches().await;
    let catalog = hub.models_catalog().await;
    let harness_names: Vec<String> = {
        let cfg = hub.config.read().await;
        cfg.harnesses
            .keys()
            .filter(|name| cfg.family(name).as_deref() == Some(family.as_str()))
            .cloned()
            .collect()
    };
    let mut harnesses: Vec<Value> = catalog
        .get("harnesses")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|e| {
            e.get("harness")
                .and_then(Value::as_str)
                .is_some_and(|h| harness_names.iter().any(|n| n == h))
        })
        .cloned()
        .collect();
    // A Codex or Claude account with a home of its own: its CLI's own list, read with that home.
    let own_home = row
        .filter(|r| !flag(r, "builtin") && !flag(r, "key"))
        .and_then(|r| field(r, "home"))
        .map(PathBuf::from);
    let mut source = "harness";
    if let (Some(home), Some(var)) = (own_home, crate::route_account::home_var(&family)) {
        let cached = {
            let kept = kept().lock().unwrap_or_else(|e| e.into_inner());
            kept.get(id)
                .filter(|(at, _)| !refresh && at.elapsed() < MODELS_KEPT)
                .map(|(_, l)| l.clone())
        };
        let ids = match cached {
            Some(ids) => Some(ids),
            None => {
                let mut read = None;
                for name in &harness_names {
                    match hub.probe_account_models(name, var, &home).await {
                        Ok(Some(list)) => {
                            read = Some(list);
                            break;
                        }
                        Ok(None) => continue,
                        Err(e) => {
                            tracing::warn!(account = id, harness = %name, error = %format!("{e:#}"), "account model list failed");
                        }
                    }
                }
                if let Some(ids) = &read {
                    let mut map = kept().lock().unwrap_or_else(|e| e.into_inner());
                    record_kept_models(&mut map, id.to_owned(), Instant::now(), ids.clone());
                }
                read
            }
        };
        if let Some(ids) = ids {
            source = "account";
            for entry in &mut harnesses {
                mark_for_account(entry, &ids);
            }
        }
    }
    Ok(json!({"account": id, "family": family, "source": source, "harnesses": harnesses}))
}

/// The route `account` binds a chat to: none for its family's own login (the chat goes back to
/// its default), else the account's own id (a route).
pub fn route_of_account(account: &str) -> Option<String> {
    let own =
        [crate::routes::CODEX_LOGIN_ROUTE_ID, life::CLAUDE_LOGIN_ID, life::ANTIGRAVITY_LOGIN_ID];
    (!own.contains(&account) && !READINESS_FAMILIES.iter().any(|(f, _)| *f == account))
        .then(|| account.to_owned())
}

/// What `chat/select` asks: `account` (`Some(None)`: back to the default), `model`, `effort`.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Select {
    pub session: String,
    pub account: Option<Option<String>>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub now: bool,
}

/// Reads `chat/select`'s params; at least one of `account`, `model`, `effort`.
pub fn select_params(params: &Value) -> Result<Select, RpcError> {
    let text = |key: &str| params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    let session = text("sessionId")
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?
        .to_owned();
    let account = match params.get("account") {
        None => None,
        Some(Value::Null) => Some(None),
        Some(Value::String(id)) if !id.is_empty() => Some(route_of_account(id)),
        Some(_) => return Err(RpcError::invalid_params("account is an account id or null")),
    };
    let now = match text("when") {
        None | Some("after-turn") => false,
        Some("now") => true,
        Some(other) => {
            return Err(RpcError::invalid_params(format!(
                "when is after-turn or now, not {other:?}"
            )));
        }
    };
    let select = Select {
        session,
        account,
        model: text("model").map(str::to_owned),
        effort: text("effort").map(str::to_owned),
        now,
    };
    if select.account.is_none() && select.model.is_none() && select.effort.is_none() {
        return Err(RpcError::invalid_params("name an account, a model or an effort"));
    }
    Ok(select)
}

/// `_acpmux/chat/select {sessionId, account?, model?, effort?, when?}`: a chat's account, model
/// and reasoning level in one call, in that order (the account restarts the harness on its
/// route, `Hub::set_chat_route`; the model and level then go to the harness it runs on, as
/// `session/set_model` and `session/set_config_option` from the app pane do). A step that fails
/// stops the rest; the reply says what was applied.
pub(super) async fn select(hub: &Arc<Hub>, pick: bool, params: &Value) -> Result<Value, RpcError> {
    let select = select_params(params)?;
    let session = hub.resolve(&select.session)?;
    let mut applied = serde_json::Map::new();
    if let Some(route) = &select.account {
        let routed = hub.set_chat_route(&session, route.clone(), select.now).await?;
        applied.insert("account".into(), routed);
    }
    if let Some(model) = &select.model {
        let set = hub.client_set_model(&session, model, pick).await?;
        applied.insert("model".into(), set);
    }
    if let Some(effort) = &select.effort {
        let meta = session.meta();
        let options = meta.config_options.as_deref().and_then(Value::as_array);
        let id = crate::model_catalog::effort_option_id(options.map_or(&[][..], |a| a))
            .ok_or_else(|| {
                RpcError::invalid_params("this chat's harness takes no reasoning level")
            })?;
        let set = hub.client_set_config(&session, &id, json!(effort), pick).await?;
        applied.insert("effort".into(), set);
    }
    let chat = chat(hub, &select.session).await?;
    Ok(json!({"applied": applied, "chat": chat}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "state_tests.rs"]
mod tests;

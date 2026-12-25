//! `_acpmux/connections` and its changes (cmux-tui/docs/model-connections.md): the person's
//! ordered ways to pay for a model, which Settings > Models shows and the inference gateway
//! serves Cloud threads from.
//!
//! A connection is a route (`crate::routes`) or a CLI login: the Codex CLI's login
//! (`codex-login`), the Claude Code login (`claude-login`), an added subscription account
//! (a direct-subscription route with its own account home), a Sign in with ChatGPT account
//! (`chatgpt-plan`, `crate::chatgpt`) or a provider API key (a direct-api-key route whose secret
//! is a reference). Its `id` is the route id, `enabled` the route's routing switch.
//!
//! Order: the person's (`connection_order` in `<acpmux home>/routes/bindings.json`) first, then
//! the default order: the picker's default account of each family, then the other signed-in
//! accounts, then keys, then the rest. `spread` (default off; the person turns it on) lets the gateway move a thread to
//! the next connection that serves its model when one is out.
//!
//! Who may call: the list, also the local app; every change, every ChatGPT call and every
//! one-click Claude token call (`claude_token.*`, `crate::claude_token`), only the
//! unix socket (the app's host calls them from a person's action; the gateway asks for tokens).
//! Never Web or a peer. The list exposes only public metadata and whether sign-in is available.

use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde::Serialize;
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::Origin;
use super::accounts::{self, ANTIGRAVITY_LOGIN_ID, CLAUDE_LOGIN_ID};
use crate::agent_credentials::AgentCredential;
use crate::agent_login::{Agent, Cli};
use crate::byo_endpoint::{self, Kind};
use crate::chatgpt;
use crate::claude_token::store;
use crate::config::{self, HarnessProfile, ProfileSources};
use crate::hub::Hub;
use crate::key_check;
use crate::routes::{self, Auth, Bindings, Route, RouteFile, RouteKind};
use crate::rpc::{RpcError, method};

pub(super) const METHODS: &[&str] = &[
    method::MUX_CONNECTIONS,
    method::MUX_CONNECTIONS_ORDER_SET,
    method::MUX_CONNECTIONS_SPREAD_SET,
    method::MUX_CONNECTIONS_REMOVE,
    method::MUX_CONNECTIONS_KEY_ADD,
    method::MUX_CONNECTIONS_KEY_CHECK,
    method::MUX_CONNECTIONS_SECRET_STORE,
    method::MUX_CONNECTIONS_SECRET_DELETE,
    method::MUX_CONNECTIONS_CHATGPT_BEGIN,
    method::MUX_CONNECTIONS_CHATGPT_WAIT,
    method::MUX_CONNECTIONS_CHATGPT_CANCEL,
    method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN,
    method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT,
    method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL,
    method::MUX_CONNECTIONS_SUBSCRIPTION_BEGIN,
    method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT,
    method::MUX_CONNECTIONS_SUBSCRIPTION_CANCEL,
    method::MUX_CONNECTIONS_CHATGPT_TOKEN,
    method::MUX_CONNECTIONS_CHATGPT_IMPORT,
    method::MUX_CONNECTIONS_CLAUDE_TOKEN_ADD,
    method::MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN,
    method::MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT,
    method::MUX_CONNECTIONS_CLAUDE_TOKEN_CODE,
    method::MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL,
    method::MUX_CONNECTIONS_CREDENTIAL,
];

/// The key a watch note carries a `ConnectionsState` under (`harness_admin::watch_note`).
pub(super) const CONNECTIONS_NOTE: &str = "_acpmux_connections";

/// The longest `chatgpt.wait` holds a request.
const WAIT_LIMIT: Duration = Duration::from_secs(25);

#[cfg(all(test, acpmux_tests_server))]
pub(super) use gate::blocks_agent;
pub(super) use gate::check_access;
pub(super) use gate::reads_token;

/// Route writes that change the connection list (announced after they succeed).
pub(super) fn changes_connections(m: &str) -> bool {
    matches!(
        m,
        method::MUX_ROUTE_ADD
            | method::MUX_ROUTE_EDIT
            | method::MUX_ROUTE_REMOVE
            | method::MUX_ROUTE_RESTORE
            | method::MUX_ROUTE_DEFAULT_SET
            | method::MUX_ACCOUNT_SET
    )
}

/// One connection, as the contract's `Connection`.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub(super) struct Connection {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub credential_instance: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_revision: Option<String>,
    pub kind: &'static str,
    pub provider: String,
    pub families: Vec<String>,
    pub label: String,
    pub email: Option<String>,
    pub plan: Option<String>,
    pub signed_in: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sign_in_reason: Option<&'static str>,
    pub enabled: bool,
    pub default_for: Vec<String>,
    pub serves_cloud: bool,
    pub can_serve_cloud: bool,
    pub can_check_access: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub can_replace_key: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<EndpointFields>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint_credentials: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cloud_families: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub launch_harness: Option<&'static str>,
    /// An endpoint that runs Particle's inference (`byo_endpoint::is_particle`): the app lists it
    /// only while Particle's release gate is open.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub particle: bool,
}

/// An API-key provider: its label, the families it serves and its base URLs.
struct Provider {
    id: &'static str,
    label: &'static str,
    families: &'static [&'static str],
    anthropic: Option<&'static str>,
    openai: Option<&'static str>,
    /// OpenRouter's Anthropic endpoint takes the key as a bearer token.
    bearer: bool,
}

const PROVIDERS: &[Provider] = &[
    Provider {
        id: "anthropic",
        label: "Anthropic API key",
        families: &["claude"],
        anthropic: Some("https://api.anthropic.com"),
        openai: None,
        bearer: false,
    },
    Provider {
        id: "openai",
        label: "OpenAI API key",
        families: &["codex"],
        anthropic: None,
        openai: Some("https://api.openai.com/v1"),
        bearer: false,
    },
    Provider {
        id: "openrouter",
        label: "OpenRouter API key",
        families: &["claude", "codex"],
        anthropic: Some("https://openrouter.ai/api"),
        openai: Some("https://openrouter.ai/api/v1"),
        bearer: true,
    },
    Provider {
        id: "google",
        label: "Google AI API key",
        families: &["gemini", "antigravity"],
        anthropic: None,
        openai: Some("https://generativelanguage.googleapis.com/v1beta/openai"),
        bearer: false,
    },
    Provider {
        id: "vertex-express",
        label: "Vertex AI Express key",
        families: &["gemini"],
        anthropic: None,
        openai: Some("https://aiplatform.googleapis.com"),
        bearer: false,
    },
    Provider {
        id: "xai",
        label: "xAI API key",
        families: &["grok"],
        anthropic: None,
        openai: Some("https://api.x.ai/v1"),
        bearer: false,
    },
];

fn provider(id: &str) -> Option<&'static Provider> {
    PROVIDERS.iter().find(|p| p.id == id)
}

fn model_endpoint(provider: &Provider) -> Option<(&str, crate::byo_endpoint::Kind)> {
    use crate::byo_endpoint::Kind;
    provider
        .openai
        .map(|url| (url, Kind::OpenAi))
        .or_else(|| provider.anthropic.map(|url| (url, Kind::Anthropic)))
}

pub(crate) fn standard_key_endpoint(
    file: &RouteFile,
) -> Option<(&'static str, crate::byo_endpoint::Kind)> {
    let provider = provider(file.provider())?;
    let legacy_direct = matches!(provider.id, "anthropic" | "openai");
    let matches = |configured: Option<&str>, official: Option<&str>| match configured {
        Some(url) => Some(url.trim_end_matches('/')) == official,
        None => official.is_none() || legacy_direct,
    };
    if file.kind != RouteKind::DirectApiKey
        || file.secret.is_none()
        || !file.headers.is_empty()
        || !matches(file.anthropic_base_url.as_deref(), provider.anthropic)
        || !matches(file.openai_base_url.as_deref(), provider.openai)
    {
        return None;
    }
    model_endpoint(provider)
}
mod native;
mod rows;
pub(super) use native::*;
pub(super) use rows::*;


mod announce;
mod cli_identity;
mod gate;
use announce::announce_if_changed_later;
pub(crate) use announce::announce_later;
#[cfg(test)]
pub(super) use announce::announce_scope;
pub(super) use cli_identity::muse_cli;

/// `_acpmux/connections/chatgpt.import`: refused on any connection but the local socket (the
/// remote relay and the web listener never reach a login file here) and unless the daemon's
/// environment turned it on (`enabled`, [`chatgpt::CI_IMPORT_ENV`]); the connection's id.
fn import_chatgpt(
    origin: Origin,
    enabled: bool,
    dir: Option<PathBuf>,
    home: PathBuf,
    secret_file: &str,
) -> Result<String, RpcError> {
    if origin != Origin::Local {
        return Err(RpcError::invalid_params(
            "chatgpt.import is read from the local unix socket only, never a remote",
        )
        .with_data(json!({"reason": "chatgpt.import_local_only"})));
    }
    if !enabled {
        return Err(RpcError::invalid_params(format!(
            "chatgpt.import is a CI-only method: set {} in the daemon's environment",
            chatgpt::CI_IMPORT_ENV
        ))
        .with_data(json!({"reason": "chatgpt.import_disabled"})));
    }
    chatgpt::import_codex_auth(
        &chatgpt::Places { routes: dir, home },
        std::path::Path::new(secret_file),
    )
    .map_err(failure)
}

/// The listed connection `id`, as `chatgpt.wait` answers a finished sign-in.
fn connection_state(dir: Option<&Path>, home: &Path, id: &str, sources: &ProfileSources) -> Value {
    let b = routes::bindings(home);
    let found = list(dir, home, &b, sources).into_iter().find(|c| c.id == id);
    json!({"connection": found})
}

async fn places(hub: &Hub) -> (Option<PathBuf>, PathBuf, ProfileSources) {
    let config = hub.config.read().await;
    let (dir, home) = routes::places(&config);
    (dir, home, config.profile_sources.clone())
}

pub(crate) async fn handle(
    hub: &Arc<Hub>,
    origin: Origin,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if origin.web_class() {
        return Err(RpcError::invalid_params(
            "connections are read and changed only from the local app or the unix socket",
        ));
    }
    if m != method::MUX_CONNECTIONS && origin != Origin::Local {
        return Err(RpcError::invalid_params(
            "changing a connection or reading its token: only the unix socket may ask",
        ));
    }
    let (dir, home, sources) = places(hub).await;
    let text = |key: &str| params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
    let need = |key: &str| {
        text(key)
            .map(str::to_owned)
            .ok_or_else(|| RpcError::invalid_params(format!("{key} is required")))
    };
    match m {
        method::MUX_CONNECTIONS => {
            let state = blocking(move || state(dir.as_deref(), &home, &sources)).await?;
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_ORDER_SET => {
            let ids = params
                .get("ids")
                .and_then(Value::as_array)
                .ok_or_else(|| RpcError::invalid_params("ids is required"))?
                .iter()
                .map(|v| {
                    v.as_str()
                        .map(str::to_owned)
                        .ok_or_else(|| RpcError::invalid_params("ids are strings"))
                })
                .collect::<Result<Vec<_>, _>>()?;
            let state =
                blocking(move || set_order(dir.as_deref(), &home, &ids, &sources)).await??;
            announce_later(hub);
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_SPREAD_SET => {
            let on = params
                .get("on")
                .and_then(Value::as_bool)
                .ok_or_else(|| RpcError::invalid_params("on is required (true or false)"))?;
            let state = blocking(move || set_spread(dir.as_deref(), &home, on, &sources)).await??;
            announce_later(hub);
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_KEY_ADD => {
            let provider = need("provider")?;
            let secret = need("secret")?;
            let label = text("label").map(str::to_owned);
            let replace = text("replace")
                .map(|id| need("replaceInstance").map(|instance| (id.to_owned(), instance)))
                .transpose()?;
            let cloud_enabled = params
                .get("servesCloud")
                .map(|value| {
                    value
                        .as_bool()
                        .ok_or_else(|| RpcError::invalid_params("servesCloud must be a boolean"))
                })
                .transpose()?;
            let state = blocking(move || {
                if let Some((id, instance)) = replace {
                    replace_key(dir.as_deref(), &home, &id, &provider, &secret, &instance, &sources)
                } else {
                    add_key(
                        dir.as_deref(),
                        &home,
                        &provider,
                        &secret,
                        label.as_deref(),
                        &sources,
                        cloud_enabled,
                    )
                    .map(|(_, state)| state)
                }
            })
            .await??;
            announce_later(hub);
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_KEY_CHECK => {
            let provider = need("provider")?;
            let secret = need("secret")?;
            // The keychain may ask: off the runtime's threads. The key stays in this arm.
            let key = Zeroizing::new(blocking(move || resolve("the key", &secret)).await??);
            let verdict = key_check::check(&provider, &key, None, key_check::CHECK_TIMEOUT).await;
            let (status, detail) = match &verdict {
                key_check::Verdict::BadKey(code) => (Some(*code), None),
                key_check::Verdict::Unreachable(why) => (None, Some(why.clone())),
                _ => (None, None),
            };
            Ok(json!({
                "provider": provider,
                "result": verdict.as_str(),
                "save": !verdict.rejects(),
                "http_status": status,
                "detail": detail,
                "message": verdict.sentence(&provider),
            }))
        }
        method::MUX_CONNECTIONS_SECRET_STORE => {
            let account = model_key_account(need("account")?)?;
            let label =
                text("label").unwrap_or("cmux model key").chars().take(128).collect::<String>();
            let secret = Zeroizing::new(need("secret")?);
            // The keychain may ask: off the runtime's threads. The value stays in this arm.
            let reference = blocking(move || {
                store::keychain_store(&account, &label, &secret)
                    .map(|()| format!("keychain:{}/{account}", store::SERVICE))
                    .map_err(RpcError::invalid_params)
            })
            .await??;
            Ok(json!({ "secret": reference }))
        }
        method::MUX_CONNECTIONS_SECRET_DELETE => {
            let account = model_key_account(need("account")?)?;
            // Only an item no connection uses: a rollback or a replaced key, never a live one.
            let reference = format!("keychain:{}/{account}", store::SERVICE);
            blocking(move || {
                if routes::load(dir.as_deref())
                    .0
                    .iter()
                    .any(|route| route.file.secret.as_deref() == Some(reference.as_str()))
                {
                    return Err(RpcError::invalid_params("a connection still uses that key"));
                }
                store::keychain_delete(&account).map_err(RpcError::internal)
            })
            .await??;
            Ok(json!({}))
        }
        method::MUX_CONNECTIONS_REMOVE => {
            let id = need("id")?;
            let instance = text("instance").map(str::to_owned);
            if crate::route_account::is_builtin_login_route_id(&id) {
                return Err(RpcError::invalid_params(format!(
                    "{id} is the CLI's own login: sign out in the CLI, or turn it off"
                )));
            }
            let (d, h, i) = (dir.clone(), home.clone(), id.clone());
            // Read-only lookup: never call `list()` here, which mutates route files by
            // minting a fresh `credential_instance` UUID before removal checks it.
            let (found, was_default_families) = blocking(move || {
                let route = routes::find(d.as_deref(), &i).map_err(|e| match e {
                    routes::RouteError::NotFound(_) => {
                        RpcError::not_found(format!("no connection {i:?}"))
                    }
                    other => route_error(&other),
                })?;
                let defaults = accounts::default_families_for(d.as_deref(), &h, &i);
                Ok::<_, RpcError>((route, defaults))
            })
            .await??;
            if let Some(provider) = crate::subscriptions::Provider::for_kind(found.file.kind) {
                let instance =
                    instance.ok_or_else(|| RpcError::invalid_params("instance is required"))?;
                hub.subscriptions
                    .remove(
                        provider,
                        chatgpt::Places { routes: dir.clone(), home: home.clone() },
                        id.clone(),
                        instance,
                    )
                    .await
                    .map_err(subscription_failure)?;
                for family in was_default_families {
                    super::account_sign_in::fallback_default_after_disable_or_remove(
                        hub, &family, &id,
                    )
                    .await;
                }
                let state = blocking(move || state(dir.as_deref(), &home, &sources)).await?;
                announce_later(hub);
                return Ok(include_native_sign_ins(hub, state).await);
            }
            if found.file.kind == RouteKind::ChatgptPlan {
                let instance =
                    instance.ok_or_else(|| RpcError::invalid_params("instance is required"))?;
                hub.chatgpt
                    .remove(
                        &chatgpt::Places { routes: dir.clone(), home: home.clone() },
                        &id,
                        &instance,
                    )
                    .await
                    .map_err(failure)?;
                for family in was_default_families {
                    super::account_sign_in::fallback_default_after_disable_or_remove(
                        hub, &family, &id,
                    )
                    .await;
                }
                let state = blocking(move || state(dir.as_deref(), &home, &sources)).await?;
                announce_later(hub);
                return Ok(include_native_sign_ins(hub, state).await);
            }
            let expected_instance = if found.file.kind == RouteKind::DirectSubscription {
                instance
            } else {
                Some(instance.ok_or_else(|| RpcError::invalid_params("instance is required"))?)
            };
            let (d, h, i) = (dir.clone(), home.clone(), id.clone());
            let removed_secret = blocking(move || {
                let (_, removed_secret) = routes::remove_with(
                    d.as_deref(),
                    &h,
                    &i,
                    expected_instance.as_deref(),
                    |route| {
                        let prefix = match route.file.kind {
                            RouteKind::ClaudeToken => {
                                Some(format!("keychain:{}/claude-token-", store::SERVICE))
                            }
                            RouteKind::DirectApiKey => Some(format!(
                                "keychain:{}/{}-",
                                store::SERVICE,
                                route.file.provider()
                            )),
                            _ => None,
                        };
                        Ok(prefix.and_then(|prefix| {
                            route
                                .file
                                .secret
                                .clone()
                                .filter(|reference| reference.starts_with(&prefix))
                        }))
                    },
                    |e| route_error(&e),
                )?;
                Ok::<_, RpcError>(removed_secret)
            })
            .await??;
            for family in was_default_families {
                super::account_sign_in::fallback_default_after_disable_or_remove(hub, &family, &id)
                    .await;
            }
            let state = blocking(move || {
                let mut result = state(dir.as_deref(), &home, &sources);
                if let Some(reference) = removed_secret.filter(|reference| {
                    !routes::load(dir.as_deref())
                        .0
                        .iter()
                        .any(|route| route.file.secret.as_ref() == Some(reference))
                }) {
                    result["replaced_secret"] = json!(reference);
                }
                result
            })
            .await?;
            announce_later(hub);
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_SUBSCRIPTION_BEGIN => {
            let name = need("provider")?;
            let owner = Arc::downgrade(hub);
            let on_finish = move || {
                if let Some(hub) = owner.upgrade() {
                    announce_later(&hub);
                }
            };
            // Grok Build signs in with its own CLI login; a Copilot plan has no launch path
            // yet (`agent/command.rs` refuses its token). The refusal carries a reason so
            // Settings says so instead of "Couldn't reach ...".
            if matches!(name.as_str(), "grok" | "copilot") {
                return Err(unsupported_subscription("This subscription cannot be connected here"));
            }
            let provider = crate::subscriptions::Provider::parse(&name)
                .ok_or_else(|| unsupported_subscription("invalid subscription provider"))?;
            let region = text("region")
                .map(|value| {
                    crate::subscriptions::KimiRegion::parse(value)
                        .ok_or_else(|| RpcError::invalid_params("invalid Kimi Code region"))
                })
                .transpose()?;
            let challenge = hub
                .subscriptions
                .begin(
                    provider,
                    chatgpt::Places { routes: dir, home },
                    text("id").map(str::to_owned),
                    region,
                    on_finish,
                )
                .await
                .map_err(subscription_failure)?;
            Ok(json!({"attempt": challenge.attempt, "verification_url": challenge.url,
            "user_code": challenge.user_code, "expires_at": challenge.expires_at, "interval": challenge.interval}))
        }
        method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT | method::MUX_CONNECTIONS_SUBSCRIPTION_CANCEL => {
            use crate::subscriptions::Status;
            let attempt = need("attempt")?;
            let status = if m == method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT {
                hub.subscriptions.wait(&attempt, WAIT_LIMIT).await
            } else {
                hub.subscriptions.cancel(&attempt).await
            }
            .map_err(subscription_failure)?;
            Ok(match status {
                Status::Pending => json!({"status": "pending"}),
                Status::Done(id) => json!({"status": "done", "connection_id": id}),
                Status::Cancelled => json!({"status": "cancelled"}),
                Status::Failed(code) => json!({"status": "failed", "error": code}),
            })
        }
        method::MUX_CONNECTIONS_CHATGPT_BEGIN | method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN => {
            let reauth = text("id").map(str::to_owned);
            if let Some(id) = reauth.clone() {
                let lookup_dir = dir.clone();
                blocking(move || {
                    let route =
                        routes::find(lookup_dir.as_deref(), &id).map_err(|e| route_error(&e))?;
                    if route.file.kind != RouteKind::ChatgptPlan {
                        return Err(RpcError::invalid_params("id is not a ChatGPT sign-in"));
                    }
                    Ok(())
                })
                .await??;
            }
            let places = chatgpt::Places { routes: dir, home };
            let announcer = hub.clone();
            let finished = move |status: &chatgpt::Status| {
                if matches!(status, chatgpt::Status::Done(_)) {
                    announce_later(&announcer);
                }
            };
            if m == method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN {
                let begun =
                    hub.chatgpt.begin_device(places, reauth, finished).await.map_err(failure)?;
                Ok(json!({
                    "attempt": begun.attempt, "user_code": begun.user_code,
                    "verification_url": begun.verification_url,
                    "expires_at": begun.expires_at, "interval": begun.interval,
                }))
            } else {
                let begun = hub.chatgpt.begin(places, reauth, finished).await.map_err(failure)?;
                Ok(json!({"attempt": begun.attempt, "url": begun.url}))
            }
        }
        method::MUX_CONNECTIONS_CHATGPT_WAIT | method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT => {
            let attempt = need("attempt")?;
            let status = if m == method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT {
                hub.chatgpt.wait_device(&attempt, WAIT_LIMIT).await
            } else {
                hub.chatgpt.wait(&attempt, WAIT_LIMIT).await
            }
            .map_err(failure)?;
            let connection = match &status {
                chatgpt::Status::Done(id) => {
                    let id = id.clone();
                    blocking(move || {
                        let b = routes::bindings(&home);
                        list(dir.as_deref(), &home, &b, &ProfileSources::none())
                            .into_iter()
                            .find(|c| c.id == id)
                    })
                    .await?
                }
                _ => None,
            };
            let error = match &status {
                chatgpt::Status::Failed(code) => Some(code.clone()),
                _ => None,
            };
            if let chatgpt::Status::WrongAccount { actual, expected } = &status {
                return Ok(json!({"status": "failed", "error": "different_account",
                    "actual": actual, "expected": expected}));
            }
            Ok(json!({"status": status.as_str(), "connection": connection, "error": error}))
        }
        method::MUX_CONNECTIONS_CHATGPT_CANCEL | method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL => {
            let attempt = need("attempt")?;
            if m == method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL {
                let status = hub.chatgpt.cancel_device(&attempt).await.map_err(failure)?;
                let id = match &status {
                    chatgpt::Status::Done(id) => Some(id),
                    _ => None,
                };
                return Ok(
                    json!({"attempt": attempt, "status": status.as_str(), "connection_id": id}),
                );
            }
            let status = hub.chatgpt.cancel(&attempt).await.map_err(failure)?;
            Ok(json!({"attempt": attempt, "status": status.as_str()}))
        }
        method::MUX_CONNECTIONS_CLAUDE_TOKEN_ADD => {
            let secret = need("secret")?;
            let label = text("label").map(str::to_owned);
            // The token itself is refused as `add` refuses it (route.secret_inline), before it is
            // read: since cmux#57418 the read below came first and said secret_unresolved.
            routes::reference_check(&secret).map_err(|e| route_error(&e))?;
            // Asked of Anthropic before it is saved, so Settings never says Connected for Cloud on a
            // token every Cloud chat then fails on (cmux#57418). Anthropic not answering saves anyway.
            let reference = secret.clone();
            let token = Zeroizing::new(delivered(
                "claude-token",
                blocking(move || resolve("the token", &reference)).await??,
            ));
            claude_token_refusal(
                &key_check::check(
                    "anthropic",
                    &token,
                    key_check::ci_anthropic_check_base().as_deref(),
                    key_check::CHECK_TIMEOUT,
                )
                .await,
            )?;
            let state = blocking(move || {
                let added = routes::add_claude_token(dir.as_deref(), &secret, label.as_deref())
                    .map_err(|e| route_error(&e))?;
                let mut reply = state(dir.as_deref(), &home, &sources);
                reply["added_connection"] =
                    json!({"id": added.id, "credential_instance": added.file.credential_instance});
                Ok::<_, RpcError>(reply)
            })
            .await??;
            announce_later(hub);
            Ok(include_native_sign_ins(hub, state).await)
        }
        method::MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN => {
            let label = text("label").map(str::to_owned);
            let announcer = hub.clone();
            let begun = hub
                .claude_token
                .begin(
                    move |reference| {
                        add_token_reference(dir.as_deref(), reference, label.as_deref())
                    },
                    move |status| {
                        if matches!(status, chatgpt::Status::Done(_)) {
                            announce_later(&announcer);
                        }
                    },
                )
                .await
                .map_err(token_failure)?;
            Ok(json!({"attempt": begun.attempt, "url": begun.url}))
        }
        method::MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT => {
            let attempt = need("attempt")?;
            let status =
                hub.claude_token.wait(&attempt, WAIT_LIMIT).await.map_err(token_failure)?;
            blocking(move || token_wait_reply(dir.as_deref(), &home, &status, &sources)).await
        }
        method::MUX_CONNECTIONS_CLAUDE_TOKEN_CODE => {
            let attempt = need("attempt")?;
            let code = params.get("code").and_then(Value::as_str).unwrap_or_default();
            hub.claude_token.code(&attempt, code).await.map_err(token_failure)?;
            Ok(json!({"attempt": attempt, "status": "pending"}))
        }
        method::MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL => {
            let attempt = need("attempt")?;
            let status = hub.claude_token.cancel(&attempt).await.map_err(token_failure)?;
            Ok(json!({"attempt": attempt, "status": status.as_str()}))
        }
        method::MUX_CONNECTIONS_CREDENTIAL => {
            let id = need("id")?;
            let requested_model = text("model").map(str::to_owned);
            let endpoint_sources = sources.clone();
            let endpoint_id = id.clone();
            let endpoint_check =
                blocking(move || endpoint_profile_credential(&endpoint_id, &endpoint_sources))
                    .await?;
            if let Some((kind, reference, launch, instance)) = endpoint_check {
                let id_for_key = id.clone();
                let value = blocking(move || resolve(&id_for_key, &reference)).await??;
                let model = requested_model
                    .filter(|m| launch.models.iter().any(|allowed| allowed == m))
                    .or_else(|| launch.models.first().cloned())
                    .ok_or_else(|| not_cloud(&id))?;
                let var = kind.secret_key();
                let env = json!({var: value});
                let endpoint = json!(launch);
                AgentCredential::parse(&json!({"env": env, "endpoint": endpoint}))?;
                return Ok(json!({
                    "family": id,
                    "kind": "endpoint",
                    "env": env,
                    "harness": launch.harness(),
                    "model": model,
                    "endpoint": endpoint,
                    "expires_at": null,
                    "credential_instance": instance,
                }));
            }
            let (d, h, i) = (dir.clone(), home.clone(), id.clone());
            let (family, kind, var, reference, instance) =
                blocking(move || credential_plan(d.as_deref(), &h, &i, &sources)).await??;
            let (value, expires_at, endpoint_meta) = match (kind, reference) {
                ("chatgpt-plan", None) => {
                    let (token, expires_at) = hub
                        .chatgpt
                        .token_lasting(&home, &id, chatgpt::CREDENTIAL_MARGIN_SECS)
                        .await
                        .map_err(|error| {
                            if matches!(error.code.as_str(), "reauth_required" | "signed_out") {
                                announce_if_changed_later(hub);
                            }
                            failure(error)
                        })?;
                    let current_id = id.clone();
                    let current = blocking(move || routes::find(dir.as_deref(), &current_id))
                        .await?
                        .map_err(|e| route_error(&e))?;
                    if current.file.credential_instance != instance {
                        return Err(RpcError::invalid_params(
                            "the connection changed during credential delivery",
                        ));
                    }
                    (token, Some(expires_at), None)
                }
                ("grok-plan", None) => {
                    let (token, expires_at) = hub
                        .subscriptions
                        .token(
                            crate::subscriptions::Provider::Grok,
                            &home,
                            &id,
                            chatgpt::CREDENTIAL_MARGIN_SECS,
                        )
                        .await
                        .map_err(subscription_failure)?;
                    (token, Some(expires_at), None)
                }
                ("copilot-plan", None) => {
                    let (token, expires_at) = hub
                        .subscriptions
                        .token(
                            crate::subscriptions::Provider::Copilot,
                            &home,
                            &id,
                            chatgpt::CREDENTIAL_MARGIN_SECS,
                        )
                        .await
                        .map_err(subscription_failure)?;
                    (token, Some(expires_at), None)
                }
                ("kimi-plan", None) => {
                    let (token, expires_at, region) = hub
                        .subscriptions
                        .grant(
                            crate::subscriptions::Provider::Kimi,
                            &home,
                            &id,
                            chatgpt::CREDENTIAL_MARGIN_SECS,
                        )
                        .await
                        .map_err(subscription_failure)?;
                    let base_url =
                        region.unwrap_or(crate::subscriptions::KimiRegion::Global).base_url();
                    let launch = crate::agent_credentials::LaunchEndpoint::checked(
                        Kind::OpenAi,
                        base_url,
                        &[crate::subscriptions::KIMI_MODEL.to_owned()],
                    )
                    .ok_or_else(|| not_cloud(&id))?;
                    (token, Some(expires_at), Some(launch))
                }
                // The keychain may ask: off the runtime's threads.
                (_, Some(reference)) => {
                    (blocking(move || resolve_delivered(kind, &id, &reference)).await??, None, None)
                }
                _ => return Err(not_cloud(&id)),
            };
            let mut wire = json!({"env": {var: value}});
            if let Some(ref launch) = endpoint_meta {
                wire["endpoint"] = json!(launch);
            }
            AgentCredential::parse(&wire)?;
            let mut reply = json!({
                "family": family,
                "kind": if endpoint_meta.is_some() { "endpoint" } else { kind },
                "env": wire["env"],
                "expires_at": expires_at,
                "credential_instance": instance,
            });
            if let Some(launch) = endpoint_meta {
                reply["harness"] = json!(launch.harness());
                reply["model"] = json!(crate::subscriptions::KIMI_MODEL);
                reply["endpoint"] = wire["endpoint"].clone();
            }
            Ok(reply)
        }
        method::MUX_CONNECTIONS_CHATGPT_IMPORT => {
            let secret_file = need("secret_file")?;
            let enabled = chatgpt::ci_import_enabled();
            let (d, h) = (dir.clone(), home.clone());
            let id =
                blocking(move || import_chatgpt(origin, enabled, d, h, &secret_file)).await??;
            announce_later(hub);
            blocking(move || connection_state(dir.as_deref(), &home, &id, &sources)).await
        }
        method::MUX_CONNECTIONS_CHATGPT_TOKEN => {
            let id = need("id")?;
            let (access_token, expires_at) =
                hub.chatgpt.token(&home, &id).await.map_err(failure)?;
            Ok(json!({"access_token": access_token, "expires_at": expires_at}))
        }
        _ => Err(RpcError::method_not_found(m)),
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "connections_tests.rs"]
mod tests;

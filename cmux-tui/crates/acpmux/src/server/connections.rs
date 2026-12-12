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
use super::accounts::{self, CLAUDE_LOGIN_ID};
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

/// Whether this method reads a token or runs the credential capture flow.
/// These require a connection that proved the person
/// (`hub/person.rs`), the Mac app's person line. An agent runs as the user and reaches the same
/// socket, with a proven caller session, a wrong token, or nothing at all, so anything short of
/// the person proof is refused (`requests.rs`).
pub(super) fn reads_token(m: &str) -> bool {
    matches!(
        m,
        method::MUX_CONNECTIONS_CREDENTIAL
            | method::MUX_CONNECTIONS_SUBSCRIPTION_BEGIN
            | method::MUX_CONNECTIONS_SUBSCRIPTION_WAIT
            | method::MUX_CONNECTIONS_SUBSCRIPTION_CANCEL
            | method::MUX_CONNECTIONS_CHATGPT_TOKEN
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT
            | method::MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL
    )
}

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

/// The revision of the saved reference used by the Cloud consent action.
pub(super) fn key_revision(file: &RouteFile) -> Option<String> {
    let provider = file.provider();
    if !serves_cloud("api-key", provider) || standard_key_endpoint(file).is_none() {
        return None;
    }
    let reference = file.secret.as_deref()?;
    Some(config::profiles::content_revision(&format!("{provider}:{reference}")))
}

/// List models for a draft or a saved API-key route. A saved credential uses only its
/// configured provider's standard endpoint. The call never changes a profile or a key.
pub(super) async fn check_models(dir: Option<PathBuf>, params: &Value) -> Result<Value, RpcError> {
    use crate::byo_endpoint::{self, Kind};
    use zeroize::Zeroizing;

    let (base, kind, key) = if let Some(id) = params["id"].as_str() {
        let id = id.to_owned();
        blocking(move || {
            let route = routes::find(dir.as_deref(), &id).map_err(|e| route_error(&e))?;
            let Some(((url, kind), reference)) =
                standard_key_endpoint(&route.file).zip(route.file.secret.as_deref())
            else {
                return Err(RpcError::invalid_params(
                    "only standard API-key connections can list models",
                ));
            };
            Ok((url.to_owned(), kind, Some(Zeroizing::new(resolve(&id, reference)?))))
        })
        .await??
    } else {
        let key = params["apiKey"].as_str().filter(|key| !key.is_empty());
        if key.is_some_and(|key| {
            key.len() > 16_384 || !key.bytes().all(|b| (0x21..=0x7e).contains(&b))
        }) {
            return Err(RpcError::invalid_params("invalid API key format"));
        }
        let (url, kind) = if let Some(id) = params["provider"].as_str() {
            if key.is_none() {
                return Err(RpcError::invalid_params("an API key is required"));
            }
            provider(id)
                .and_then(model_endpoint)
                .ok_or_else(|| RpcError::invalid_params("unknown API-key provider"))?
        } else {
            (
                params["baseUrl"]
                    .as_str()
                    .ok_or_else(|| RpcError::invalid_params("a base URL is required"))?,
                Kind::OpenAi,
            )
        };
        (url.to_owned(), kind, key.map(|key| Zeroizing::new(key.to_owned())))
    };
    let key = key.as_ref().map(|key| key.as_str());
    let answer = if base == "https://openrouter.ai/api/v1" && key.is_some() {
        // The public catalog can answer without authentication. This one requires a valid key.
        byo_endpoint::fetch_model_list(
            kind,
            "https://openrouter.ai/api/v1/models/user",
            key,
            byo_endpoint::FETCH_TIMEOUT,
        )
        .await
    } else {
        byo_endpoint::fetch_models(kind, &base, key, byo_endpoint::FETCH_TIMEOUT).await
    };
    match answer {
        Ok(mut models) => {
            // A model list is untrusted provider data. Never echo a key back to the page.
            models.retain(|id| {
                id != "*"
                    && !key.is_some_and(|key| id.contains(key))
                    && !byo_endpoint::looks_like_secret(id)
            });
            Ok(json!({"models": models}))
        }
        Err(message) => Ok(json!({"failure": message})),
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct EndpointFields {
    kind: &'static str,
    base_url: String,
    models: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    preset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    revision: Option<String>,
}

struct Facts {
    kind: &'static str,
    provider: String,
    families: Vec<String>,
    signed_in: bool,
    email: Option<String>,
    plan: Option<String>,
    builtin: bool,
}

/// Whether a connection can serve a Cloud chat (Revision 2: its credential goes to the
/// machine's agent). CLI logins and added local accounts serve local chats only.
pub(super) fn serves_cloud(kind: &str, provider: &str) -> bool {
    match kind {
        "chatgpt-plan" | "claude-token" | "grok-plan" | "copilot-plan" | "kimi-plan" => true,
        "api-key" => matches!(
            provider,
            "anthropic" | "openai" | "openrouter" | "google" | "vertex-express" | "xai"
        ),
        _ => false,
    }
}

fn token_expired(expires_at: Option<u64>) -> bool {
    expires_at.is_some_and(|expiry| {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .is_ok_and(|time| time.as_secs() >= expiry)
    })
}

fn connection(route: &Route, facts: Facts, b: &Bindings) -> Connection {
    // A connection turned off is nobody's default (account/set clears its bindings; a CLI login
    // is the default by having none).
    let default_for = if route.file.disabled {
        Vec::new()
    } else {
        facts
            .families
            .iter()
            .filter(|f| accounts::is_default(b, f, &route.id, facts.builtin))
            .cloned()
            .collect()
    };
    let openrouter = facts.kind == "api-key" && facts.provider == "openrouter";
    let native = route.native_key_provider();
    let standard_endpoint = standard_key_endpoint(&route.file).is_some();
    let can_check_access = standard_endpoint && facts.provider != "vertex-express";
    let mut families = facts.families;
    if openrouter && can_check_access && !families.iter().any(|family| family == "openrouter") {
        families.push("openrouter".into());
    }
    let can_serve_cloud =
        serves_cloud(facts.kind, &facts.provider) && (facts.kind != "api-key" || standard_endpoint);
    // Only these API keys served Cloud before per-key consent was added.
    let legacy_cloud_default =
        facts.kind != "api-key" || matches!(facts.provider.as_str(), "anthropic" | "openai");
    let is_google = facts.provider == "google";
    Connection {
        id: route.id.clone(),
        credential_instance: route.file.credential_instance.clone(),
        key_revision: key_revision(&route.file),
        kind: facts.kind,
        provider: facts.provider,
        families,
        label: route.name(),
        email: facts.email,
        plan: facts.plan,
        signed_in: facts.signed_in && !token_expired(route.file.claude_token_expires_at),
        sign_in_reason: None,
        enabled: !route.file.disabled,
        default_for,
        serves_cloud: can_serve_cloud && route.file.cloud_enabled.unwrap_or(legacy_cloud_default),
        can_serve_cloud,
        can_check_access,
        can_replace_key: (standard_endpoint && route.file.credential_instance.is_some())
            .then_some(true),
        endpoint: None,
        expires_at: route.file.claude_token_expires_at,
        endpoint_credentials: native.is_some().then_some(true),
        cloud_families: native.map(|provider| {
            if is_google {
                vec!["gemini".into(), "antigravity".into()]
            } else {
                vec![provider.name().into()]
            }
        }),
        launch_harness: native.map(|provider| provider.name()).or_else(|| {
            crate::subscriptions::Provider::for_kind(route.file.kind).map(|provider| {
                if provider.family() == "github-copilot" { "opencode" } else { provider.family() }
            })
        }),
    }
}

/// Read the endpoint fields without resolving its Keychain reference.
fn endpoint_fields(profile: &HarnessProfile) -> Option<EndpointFields> {
    let kind = Kind::of_env(&profile.env)?;
    let models = profile
        .models
        .iter()
        .map(|model| {
            let id = model.id();
            match kind {
                Kind::OpenAi => id.strip_prefix("byo/").unwrap_or(id),
                Kind::Anthropic => id,
            }
            .to_owned()
        })
        .collect::<Vec<_>>();
    let config;
    let base_url = match kind {
        Kind::Anthropic => profile.env.get("ANTHROPIC_BASE_URL")?,
        Kind::OpenAi => {
            config =
                serde_json::from_str::<Value>(profile.env.get("OPENCODE_CONFIG_CONTENT")?).ok()?;
            config["provider"][byo_endpoint::OPENCODE_PROVIDER]["options"]["baseURL"].as_str()?
        }
    };
    let base_url = byo_endpoint::check_base_url(base_url).ok()?;
    Some(EndpointFields {
        kind: match kind {
            Kind::Anthropic => "anthropic-endpoint",
            Kind::OpenAi => "openai-endpoint",
        },
        base_url,
        models,
        preset: None,
        revision: None,
    })
}

fn endpoint_connection(
    id: &str,
    profile: &HarnessProfile,
    display_name: Option<&str>,
    revision: Option<String>,
    credential_instance: Option<String>,
    preset: Option<String>,
) -> Option<Connection> {
    let kind = Kind::of_env(&profile.env)?;
    let has_key = profile
        .env
        .get(kind.secret_key())
        .is_some_and(|value| value.starts_with("${keychain:") && value.ends_with('}'));
    let fields = endpoint_fields(profile);
    let can_serve_cloud = has_key
        && fields.as_ref().is_some_and(|f| byo_endpoint::check_cloud_base_url(&f.base_url).is_ok());
    Some(Connection {
        id: id.to_owned(),
        credential_instance,
        key_revision: None,
        kind: "endpoint",
        provider: id.to_owned(),
        families: vec![id.to_owned()],
        label: display_name.unwrap_or(id).to_owned(),
        email: None,
        plan: None,
        signed_in: has_key,
        sign_in_reason: None,
        enabled: true,
        default_for: vec![],
        serves_cloud: can_serve_cloud,
        can_serve_cloud,
        can_check_access: false,
        can_replace_key: None,
        endpoint: revision.and_then(|revision| {
            let mut fields = fields?;
            if !byo_endpoint::check_models(&fields.models)
                .is_ok_and(|models| models == fields.models)
            {
                return None;
            }
            fields.revision = Some(revision);
            fields.preset = preset;
            Some(fields)
        }),
        expires_at: None,
        endpoint_credentials: can_serve_cloud.then_some(true),
        cloud_families: None,
        launch_harness: can_serve_cloud.then(|| kind.harness()),
    })
}

/// Every connection, in the listing order the default order sorts (stably): the Codex CLI's
/// login, the routes by id, the Claude Code login.
fn list(
    dir: Option<&Path>,
    home: &Path,
    b: &Bindings,
    sources: &ProfileSources,
) -> Vec<Connection> {
    let mut out = Vec::new();
    if let Ok(codex) = routes::find(dir, routes::CODEX_LOGIN_ROUTE_ID) {
        let folder = codex
            .file
            .account_home
            .clone()
            .map(PathBuf::from)
            .or_else(crate::route_shadow::codex_base);
        let login = folder.as_deref().map(accounts::codex_login).unwrap_or_default();
        let facts = Facts {
            kind: "codex-login",
            provider: "openai".into(),
            families: vec!["codex".into()],
            signed_in: login.signed_in,
            email: login.email,
            plan: login.plan,
            builtin: true,
        };
        out.push(connection(&codex, facts, b));
    }
    let records: HashMap<String, chatgpt::store::Metadata> =
        chatgpt::store::all(home).into_iter().collect();
    let saved_routes = routes::load(dir).0;
    let saved_ids: BTreeSet<_> = saved_routes.iter().map(|route| route.id.clone()).collect();
    for mut route in saved_routes {
        if route.id == routes::CODEX_LOGIN_ROUTE_ID {
            continue;
        }
        let _ = routes::ensure_credential_instance(dir, &mut route);
        let file = &route.file;
        let facts = match file.kind {
            RouteKind::DirectSubscription => {
                let (Some(folder), [family]) = (&file.account_home, file.families.as_slice())
                else {
                    continue;
                };
                let folder = Path::new(folder);
                let login = match family.as_str() {
                    "codex" => accounts::codex_login(folder),
                    "claude" => accounts::claude_login(Some(folder)),
                    _ => continue,
                };
                Facts {
                    kind: "subscription",
                    provider: file.provider().to_owned(),
                    families: file.families.clone(),
                    signed_in: login.signed_in,
                    email: login.email,
                    plan: login.plan,
                    builtin: false,
                }
            }
            RouteKind::ChatgptPlan => {
                let record = records.get(&route.id);
                Facts {
                    kind: "chatgpt-plan",
                    provider: "openai".into(),
                    families: vec!["codex".into()],
                    signed_in: record.is_some_and(chatgpt::store::Metadata::signed_in),
                    email: record.and_then(|r| r.email.clone()),
                    plan: record.and_then(|r| r.plan.clone()),
                    builtin: false,
                }
            }
            RouteKind::GrokPlan | RouteKind::CopilotPlan | RouteKind::KimiPlan => {
                let Some(provider) = crate::subscriptions::Provider::for_kind(file.kind) else {
                    continue;
                };
                Facts {
                    kind: file.kind.as_str(),
                    provider: if provider == crate::subscriptions::Provider::Kimi {
                        "kimi-code"
                    } else {
                        provider.name()
                    }
                    .into(),
                    families: file.families.clone(),
                    signed_in: provider.signed_in(home, &route.id),
                    email: provider.login(home, &route.id),
                    plan: None,
                    builtin: false,
                }
            }
            RouteKind::DirectApiKey => {
                let provider_id = file.provider().to_owned();
                let families = if file.families.is_empty() {
                    provider(&provider_id)
                        .map(|p| p.families.iter().map(|f| (*f).to_owned()).collect())
                        .unwrap_or_default()
                } else {
                    file.families.clone()
                };
                Facts {
                    kind: "api-key",
                    provider: provider_id,
                    families,
                    signed_in: file.secret.is_some(),
                    email: None,
                    plan: None,
                    builtin: false,
                }
            }
            RouteKind::ClaudeToken => Facts {
                kind: "claude-token",
                provider: "anthropic".into(),
                families: vec!["claude".into()],
                signed_in: file.secret.is_some(),
                email: None,
                plan: None,
                builtin: false,
            },
            _ => continue,
        };
        out.push(connection(&route, facts, b));
    }
    let claude = accounts::claude_login(None);
    let route = Route {
        id: CLAUDE_LOGIN_ID.into(),
        file: RouteFile {
            credential_instance: None,
            name: Some("Claude Code login".into()),
            kind: RouteKind::DirectSubscription,
            families: vec!["claude".into()],
            anthropic_base_url: None,
            openai_base_url: None,
            auth: None,
            secret: None,
            claude_token_expires_at: None,
            cloud_enabled: None,
            headers: Default::default(),
            health_url: None,
            fallback: vec![],
            auto_fallback: false,
            notes: None,
            account_home: None,
            shadow_of: None,
            disabled: !accounts::claude_login_enabled(b),
            provider: None,
        },
        path: PathBuf::new(),
    };
    let facts = Facts {
        kind: "claude-login",
        provider: "anthropic".into(),
        families: vec!["claude".into()],
        signed_in: claude.signed_in,
        email: claude.email,
        plan: claude.plan,
        builtin: true,
    };
    out.push(connection(&route, facts, b));
    for (id, (profile, meta)) in config::profiles::load(sources).profiles {
        let editable = meta.source == config::profiles::ProfileSource::UserFile
            && sources.user_dir.as_ref().is_some_and(|dir| {
                Path::new(&meta.source_path) == dir.join(format!("{id}.toml")).as_path()
            });
        if let Some(mut endpoint) = endpoint_connection(
            &id,
            &profile,
            meta.display_name.as_deref(),
            if editable { meta.content_revision } else { None },
            meta.credential_instance,
            meta.endpoint_preset,
        ) {
            if id == CLAUDE_LOGIN_ID || saved_ids.contains(&id) || routes::find(None, &id).is_ok() {
                // Route and profile IDs have separate owners. Keep the endpoint editable
                // while a legacy collision makes its launch ID ambiguous.
                endpoint.id = format!("endpoint:{id}");
            }
            out.push(endpoint);
        }
    }
    out
}

/// `list` in the person's order: the ids of `explicit` that still exist, then the rest in the
/// default order (the picker's defaults, signed-in accounts, keys, the rest; stable).
pub(super) fn ordered(mut list: Vec<Connection>, explicit: &[String]) -> Vec<Connection> {
    let group = |c: &Connection| {
        if !c.enabled {
            4
        } else if !c.default_for.is_empty() {
            0
        } else if c.kind != "api-key" && c.signed_in {
            1
        } else if c.kind == "api-key" && c.signed_in {
            2
        } else {
            3
        }
    };
    list.sort_by_key(group);
    let mut out = Vec::with_capacity(list.len());
    for id in explicit {
        if let Some(at) = list.iter().position(|c| &c.id == id) {
            out.push(list.remove(at));
        }
    }
    out.extend(list);
    out
}

/// The `ConnectionsState`.
fn state(dir: Option<&Path>, home: &Path, sources: &ProfileSources) -> Value {
    let mut b = routes::bindings_with_disconnects(home);
    let mut connections = list(dir, home, &b, sources);
    // A removal records its marker first. A route that is still present can be retried.
    for connection in &mut connections {
        if let Some(instance) = &connection.credential_instance
            && let Some(instances) = b.disconnected_credentials.get_mut(&connection.id)
        {
            instances.remove(instance);
        }
        if !connection.signed_in {
            continue;
        }
        let available = if connection.kind == "chatgpt-plan" {
            chatgpt::store::available(home, &connection.id)
        } else if let Some(provider) =
            RouteKind::parse(connection.kind).and_then(crate::subscriptions::Provider::for_kind)
        {
            provider.available(home, &connection.id)
        } else {
            continue;
        };
        match available {
            Err(
                error @ (crate::subscription_store::Error::KeychainOtherBuild
                | crate::subscription_store::Error::ReauthRequired),
            ) => {
                connection.signed_in = false;
                connection.sign_in_reason = Some(error.code());
            }
            Ok(false) => connection.signed_in = false,
            _ => {}
        }
    }
    b.disconnected_credentials.retain(|_, instances| !instances.is_empty());
    let mut state = json!({
        "connections": ordered(connections, &b.connection_order),
        "spread": b.spread.unwrap_or(false),
        "order_explicit": !b.connection_order.is_empty(),
    });
    if !b.disconnected_credentials.is_empty() {
        state["disconnected_credentials"] = json!(b.disconnected_credentials);
    }
    state
}

fn route_error(e: &routes::RouteError) -> RpcError {
    crate::hub::route_error(e)
}

/// Stores the person's order of managed connections, ignoring detected sign-ins.
pub(super) fn set_order(
    dir: Option<&Path>,
    home: &Path,
    ids: &[String],
    sources: &ProfileSources,
) -> Result<Value, RpcError> {
    let known: BTreeSet<String> =
        list(dir, home, &routes::bindings(home), sources).into_iter().map(|c| c.id).collect();
    let mut seen = BTreeSet::new();
    let mut order = Vec::new();
    for id in ids {
        if !known.contains(id) {
            if NATIVE_SIGN_INS.iter().any(|(_, native_id, _)| id.as_str() == *native_id) {
                continue;
            }
            return Err(RpcError::invalid_params(format!("no connection {id:?}"))
                .with_data(json!({"reason": "connections.unknown_id", "id": id})));
        }
        if !seen.insert(id) {
            return Err(RpcError::invalid_params(format!("{id:?} is listed twice"))
                .with_data(json!({"reason": "connections.duplicate_id", "id": id})));
        }
        order.push(id.clone());
    }
    routes::update_bindings(home, |b| b.connection_order = order).map_err(|e| route_error(&e))?;
    Ok(state(dir, home, sources))
}

fn set_spread(
    dir: Option<&Path>,
    home: &Path,
    on: bool,
    sources: &ProfileSources,
) -> Result<Value, RpcError> {
    routes::update_bindings(home, |b| b.spread = Some(on)).map_err(|e| route_error(&e))?;
    Ok(state(dir, home, sources))
}

/// Adds a provider API key whose secret is a reference (`keychain:ITEM`); never the key.
pub(super) fn add_key(
    dir: Option<&Path>,
    home: &Path,
    provider_id: &str,
    secret: &str,
    label: Option<&str>,
    sources: &ProfileSources,
    cloud_enabled: Option<bool>,
) -> Result<(String, Value), RpcError> {
    let p = provider(provider_id).ok_or_else(|| {
        RpcError::invalid_params(format!(
            "unknown provider {provider_id:?}: one of {}",
            routes::PROVIDERS.join(", ")
        ))
    })?;
    let profiles = config::profiles::load(sources);
    let id = std::iter::once(format!("{}-key", p.id))
        .chain((2..1000).map(|n| format!("{}-key-{n}", p.id)))
        .find(|id| routes::find(dir, id).is_err() && !profiles.profiles.contains_key(id))
        .ok_or_else(|| RpcError::invalid_params("too many keys for this provider"))?;
    let file = RouteFile {
        credential_instance: None,
        name: Some(label.map(str::trim).filter(|l| !l.is_empty()).unwrap_or(p.label).to_owned()),
        kind: RouteKind::DirectApiKey,
        families: p.families.iter().map(|f| (*f).to_owned()).collect(),
        anthropic_base_url: p.anthropic.map(str::to_owned),
        openai_base_url: p.openai.map(str::to_owned),
        auth: p.bearer.then_some(Auth::Bearer),
        secret: Some(secret.to_owned()),
        claude_token_expires_at: None,
        cloud_enabled: Some(cloud_enabled.unwrap_or(false)),
        headers: Default::default(),
        health_url: None,
        fallback: vec![],
        auto_fallback: false,
        notes: None,
        account_home: None,
        shadow_of: None,
        disabled: false,
        provider: Some(p.id.to_owned()),
    };
    // `add` validates: an inline key is refused (route.secret_inline).
    routes::add(dir, &id, &file, false).map_err(|e| route_error(&e))?;
    Ok((id, state(dir, home, sources)))
}

/// Keep the route's local settings while retiring the old Cloud credential.
fn replace_key(
    dir: Option<&Path>,
    home: &Path,
    id: &str,
    provider: &str,
    secret: &str,
    expected_instance: &str,
    sources: &ProfileSources,
) -> Result<Value, RpcError> {
    let (_, previous) = routes::edit(dir, id, |file| {
        if file.provider() != provider
            || standard_key_endpoint(file).is_none()
            || file.credential_instance.as_deref() != Some(expected_instance)
        {
            return Err(routes::RouteError::BadParams(
                "replacement needs a matching API-key connection".into(),
            ));
        }
        if file.secret.as_deref() == Some(secret) {
            return Ok(None);
        }
        let previous = file.secret.replace(secret.to_owned());
        routes::validate(file)?;
        // Publish before changing the route. The connection list hides this marker while
        // the old identity is still present, including when writing the replacement fails.
        routes::record_disconnect(home, id, expected_instance)?;
        routes::pin_replaced_key_bindings(home, id, expected_instance)?;
        Ok(previous)
    })
    .map_err(|e| route_error(&e))?;
    let mut result = state(dir, home, sources);
    if let Some(reference) = previous.filter(|reference| {
        reference.starts_with(&format!("keychain:cmux-model-key/{provider}-"))
            && !routes::load(dir)
                .0
                .iter()
                .any(|route| route.file.secret.as_ref() == Some(reference))
    }) {
        result["replaced_secret"] = json!(reference);
    }
    Ok(result)
}

/// `claude_token.add`'s refusal of a token Anthropic refused or that is no setup token
/// (reason `claude_token.rejected`); none when it saves (accepted, or Anthropic not reached).
fn claude_token_refusal(verdict: &key_check::Verdict) -> Result<(), RpcError> {
    let message = match verdict {
        key_check::Verdict::BadKey(_) => {
            "Anthropic refused this Claude token: run claude setup-token again and paste the new one"
        }
        key_check::Verdict::BadShape => "That is not a Claude token: it starts with sk-ant-oat",
        _ => return Ok(()),
    };
    Err(RpcError::invalid_params(message).with_data(json!({
        "reason": "claude_token.rejected",
        "result": verdict.as_str(),
    })))
}

fn endpoint_profile_credential(
    id: &str,
    sources: &ProfileSources,
) -> Option<(Kind, String, crate::agent_credentials::LaunchEndpoint, Option<String>)> {
    let loaded = config::profiles::load(sources);
    let key = id.strip_prefix("endpoint:").unwrap_or(id);
    let (profile, meta) = loaded.profiles.get(key)?;
    if meta.cloud_enabled == Some(false) {
        return None;
    }
    let kind = Kind::of_env(&profile.env)?;
    let raw_secret = profile.env.get(kind.secret_key())?;
    let reference = raw_secret.strip_prefix("${")?.strip_suffix('}')?.to_owned();
    let fields = endpoint_fields(profile)?;
    let launch =
        crate::agent_credentials::LaunchEndpoint::checked(kind, &fields.base_url, &fields.models)?;
    Some((kind, reference, launch, meta.credential_instance.clone()))
}

/// What a Cloud machine's agent needs from a secret-reference connection: its family, kind,
/// the variable it is delivered in and the reference. A ChatGPT plan is not one (its token is
/// the daemon's own, `chatgpt::Service::token_lasting`).
fn credential_plan(
    dir: Option<&Path>,
    home: &Path,
    id: &str,
    sources: &ProfileSources,
) -> Result<(String, &'static str, &'static str, Option<String>, Option<String>), RpcError> {
    let route = match routes::for_credential(dir, id) {
        Ok(route) => Some(route),
        Err(routes::RouteError::NotFound(_)) => None,
        Err(error) => return Err(route_error(&error)),
    };
    let found = list(dir, home, &routes::bindings(home), sources)
        .into_iter()
        .find(|c| c.id == id)
        .ok_or_else(|| RpcError::not_found(format!("no connection {id:?}")))?;
    if !found.serves_cloud {
        return Err(not_cloud(id));
    }
    if found.kind == "endpoint" {
        if !found.enabled {
            return Err(RpcError::invalid_params(format!("{id} is turned off"))
                .with_data(json!({"reason": "connections.disabled", "id": id})));
        }
        let Some((kind, reference, launch, instance)) = endpoint_profile_credential(id, sources)
        else {
            return Err(not_cloud(id));
        };
        return Ok((
            launch.harness().to_owned(),
            "endpoint",
            kind.secret_key(),
            Some(reference),
            instance,
        ));
    }
    let route = route.ok_or_else(|| RpcError::not_found(format!("no connection {id:?}")))?;
    if found.credential_instance != route.file.credential_instance {
        return Err(RpcError::invalid_params("the connection changed during credential delivery"));
    }
    if !found.enabled {
        return Err(RpcError::invalid_params(format!("{id} is turned off"))
            .with_data(json!({"reason": "connections.disabled", "id": id})));
    }
    if token_expired(found.expires_at) {
        return Err(RpcError::invalid_params("Claude Cloud access has expired")
            .with_data(json!({"reason": "connections.expired", "id": id})));
    }
    let family = found
        .cloud_families
        .as_ref()
        .unwrap_or(&found.families)
        .first()
        .cloned()
        .unwrap_or_default();
    let var = match (found.kind, found.provider.as_str()) {
        ("claude-token", _) => byo_endpoint::ANTHROPIC_KEY_ENV,
        ("api-key", "google") => "GEMINI_API_KEY",
        ("api-key", "vertex-express") => "GOOGLE_API_KEY",
        ("api-key", "xai") => "XAI_API_KEY",
        ("chatgpt-plan", _) => {
            return Ok((
                family,
                "chatgpt-plan",
                "CMUX_CHATGPT_ACCESS_TOKEN",
                None,
                route.file.credential_instance,
            ));
        }
        ("api-key", "anthropic") => "ANTHROPIC_API_KEY",
        ("api-key", "openai") => "OPENAI_API_KEY",
        ("api-key", "openrouter") => "OPENROUTER_API_KEY",
        ("grok-plan", _) => {
            return Ok((
                family,
                "grok-plan",
                "CMUX_GROK_PLAN_ACCESS_TOKEN",
                None,
                route.file.credential_instance,
            ));
        }
        ("copilot-plan", _) => {
            return Ok((
                family,
                "copilot-plan",
                "CMUX_COPILOT_GITHUB_TOKEN",
                None,
                route.file.credential_instance,
            ));
        }
        ("kimi-plan", _) => {
            return Ok((
                family,
                "kimi-plan",
                byo_endpoint::OPENAI_KEY_ENV,
                None,
                route.file.credential_instance,
            ));
        }
        _ => return Err(not_cloud(id)),
    };
    let secret = route.file.secret.ok_or_else(|| {
        RpcError::invalid_params(format!("{id} has no secret"))
            .with_data(json!({"reason": "connections.no_secret", "id": id}))
    })?;
    Ok((family, found.kind, var, Some(secret), route.file.credential_instance))
}

/// A `cmux-model-key` account as `new_account` makes it (`<store>-<8 hex>`), or the refusal.
fn model_key_account(account: String) -> Result<String, RpcError> {
    if store::is_account(&account) {
        Ok(account)
    } else {
        Err(RpcError::invalid_params("account must be <store>-<8 hex>"))
    }
}

fn not_cloud(id: &str) -> RpcError {
    RpcError::invalid_params(format!("{id} does not serve Cloud chats"))
        .with_data(json!({"reason": "connections.not_cloud", "id": id}))
}

/// The value a connection of KIND sends: a Claude setup token with every whitespace character
/// taken out, inner ones too (a terminal wraps `claude setup-token`'s long line and pads it, and a
/// copy kept before the app stripped pastes still has it; a token has no whitespace of its own),
/// so the launch's token check (`agent_credentials::token_shaped`) takes it. Others as stored.
fn delivered(kind: &str, value: String) -> String {
    if kind == "claude-token" && value.chars().any(paste_noise) {
        value.chars().filter(|c| !paste_noise(*c)).collect()
    } else {
        value
    }
}

/// Whitespace, and the invisible spaces a copy adds that Unicode does not call whitespace
/// (zero-width space, non-joiner, joiner, word joiner, BOM; cmux#57418).
pub(crate) fn paste_noise(c: char) -> bool {
    c.is_whitespace() || matches!(c, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{2060}' | '\u{FEFF}')
}

/// The secret a reference names; the error says why it did not resolve, never a value.
fn resolve(id: &str, reference: &str) -> Result<String, RpcError> {
    routes::resolve_reference(reference).map_err(|why| unresolved(id, &why))
}

/// The value a connection of KIND sends for `reference` ([`delivered`]). A Claude token kept in a
/// `file:` is read with its line breaks too: the plain file read refuses a wrapped token as no
/// single-line secret before [`delivered`] could take them out.
fn resolve_delivered(kind: &str, id: &str, reference: &str) -> Result<String, RpcError> {
    if let (true, Some(path)) = (kind == "claude-token", reference.strip_prefix("file:")) {
        return crate::config::profiles::file_secret_unwrapped(path)
            .map_err(|why| unresolved(id, &why));
    }
    resolve(id, reference).map(|value| delivered(kind, value))
}

fn unresolved(id: &str, why: &str) -> RpcError {
    RpcError::invalid_params(format!("{id}'s secret did not resolve: {why}"))
        .with_data(json!({"reason": "connections.secret_unresolved", "id": id}))
}

fn failure(f: chatgpt::Failure) -> RpcError {
    failure_in("chatgpt", f)
}

/// A `claude_token` failure: reason `claude_token.CODE`.
fn token_failure(f: chatgpt::Failure) -> RpcError {
    failure_in("claude_token", f)
}

fn failure_in(scope: &str, f: chatgpt::Failure) -> RpcError {
    let error = if f.code == "not_found" || f.code == "unknown_attempt" {
        RpcError::not_found(f.message)
    } else {
        RpcError::new(-32000, f.message)
    };
    error.with_data(json!({"reason": format!("{scope}.{}", f.code), "code": f.code}))
}

/// `claude_token.wait`'s answer for `status`: the connection once done (as listed), the code once
/// failed. Never the token: the attempt holds only the connection's id.
fn token_wait_reply(
    dir: Option<&Path>,
    home: &Path,
    status: &chatgpt::Status,
    sources: &ProfileSources,
) -> Value {
    let connection = match status {
        chatgpt::Status::Done(id) => {
            list(dir, home, &routes::bindings(home), sources).into_iter().find(|c| &c.id == id)
        }
        _ => None,
    };
    let error = match status {
        chatgpt::Status::Failed(code) => Some(code.clone()),
        _ => None,
    };
    json!({"status": status.as_str(), "connection": connection, "error": error})
}

/// What `claude_token.begin` adds the stored token as: a `claude-token` connection with
/// `reference` (`keychain:cmux-model-key/claude-token-…`) and `label`; its id.
fn add_token_reference(
    dir: Option<&Path>,
    reference: &str,
    label: Option<&str>,
) -> Result<String, chatgpt::Failure> {
    routes::add_claude_token(dir, reference, label)
        .map(|route| route.id)
        .map_err(|e| chatgpt::Failure::new("add", route_error(&e).message))
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, RpcError> {
    tokio::task::spawn_blocking(work).await.map_err(|e| RpcError::internal(e.to_string()))
}

/// Antigravity before Gemini CLI: both keep their Google sign-in under `~/.gemini`, and Antigravity
/// replaced Gemini CLI (Leo, 2026-11-30), so a Mac signed in to Antigravity lists Antigravity only
/// ([`include_native_sign_ins`] drops the Gemini CLI row then).
const NATIVE_SIGN_INS: [(Agent, &str, &str); 4] = [
    (Agent::Antigravity, "antigravity-login", "Antigravity"),
    (Agent::Gemini, "gemini-login", "Gemini CLI"),
    (Agent::Grok, "grok-native-login", "Grok Build"),
    (Agent::Cursor, "cursor-native-login", "Cursor"),
];

/// The CLI owns these credentials. They appear in Models without a route or a Cloud credential.
fn native_sign_in(agent: Agent, id: &str, label: &str, cli: &Cli) -> Option<Connection> {
    cli.has_stored_sign_in(agent).then(|| Connection {
        id: id.into(),
        credential_instance: None,
        key_revision: None,
        kind: "native-login",
        provider: agent.name().into(),
        families: vec![agent.name().into()],
        label: label.into(),
        email: cli.stored_sign_in_email(agent),
        plan: None,
        signed_in: true,
        sign_in_reason: None,
        enabled: true,
        default_for: vec![],
        serves_cloud: false,
        can_serve_cloud: false,
        can_check_access: false,
        can_replace_key: None,
        endpoint: None,
        expires_at: None,
        endpoint_credentials: None,
        cloud_families: None,
        launch_harness: None,
    })
}

/// The native rows without Gemini CLI's when Antigravity's is there: one Google sign-in, named
/// for the CLI that runs it now.
fn superseded_gemini(mut rows: Vec<Connection>) -> Vec<Connection> {
    if rows.iter().any(|row| row.id == "antigravity-login") {
        rows.retain(|row| row.id != "gemini-login");
    }
    rows
}

/// The CLIs' own sign-ins Models lists (Antigravity, Gemini CLI, Grok Build, Cursor), for the route
/// list's `builtins`, so the model picker names each as Settings does: its family, then its email.
pub(super) fn native_builtins(config: &config::Config) -> Vec<(String, Option<String>)> {
    superseded_gemini(
        NATIVE_SIGN_INS
            .into_iter()
            .filter_map(|(agent, id, label)| {
                let cli = super::agent_login::cli_for(config, agent, None)?;
                native_sign_in(agent, id, label, &cli)
            })
            .collect(),
    )
    .into_iter()
    .filter_map(|row| Some((row.families.into_iter().next()?, row.email)))
    .collect()
}

async fn include_native_sign_ins(hub: &Hub, mut state: Value) -> Value {
    let Some(connections) = state.get_mut("connections").and_then(Value::as_array_mut) else {
        return state;
    };
    let config = hub.config.read().await.clone();
    if let Ok((rows, claude_available)) = blocking(move || {
        let claude_available = cfg!(target_os = "macos") && installed_claude_cli(&config).is_some();
        let rows = superseded_gemini(
            NATIVE_SIGN_INS
                .into_iter()
                .filter_map(|(agent, id, label)| {
                    let cli = super::agent_login::cli_for(&config, agent, None)?;
                    native_sign_in(agent, id, label, &cli)
                })
                .collect::<Vec<_>>(),
        );
        (rows, claude_available)
    })
    .await
    {
        for row in rows {
            if !connections
                .iter()
                .any(|connection| connection["id"].as_str() == Some(row.id.as_str()))
            {
                connections.push(json!(row));
            }
        }
        state["claude_code_available"] = json!(claude_available);
    }
    state
}

fn installed_claude_cli(config: &config::Config) -> Option<Cli> {
    let mut cli = super::agent_login::cli_for(config, Agent::Claude, None)?;
    let program = Path::new(&cli.program);
    if program.is_absolute() {
        return crate::harness_install::is_executable(program).then_some(cli);
    }
    cli.program = config::which(&cli.program)?;
    Some(cli)
}

mod announce;
use announce::announce_if_changed_later;
pub(crate) use announce::announce_later;
#[cfg(test)]
pub(super) use announce::announce_scope;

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
            if id == routes::CODEX_LOGIN_ROUTE_ID || id == CLAUDE_LOGIN_ID {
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
            if matches!(name.as_str(), "grok" | "copilot") {
                return Err(RpcError::invalid_params("This subscription cannot be connected here"));
            }
            let provider = crate::subscriptions::Provider::parse(&name)
                .ok_or_else(|| RpcError::invalid_params("invalid subscription provider"))?;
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
                Some(reference) => {
                    (blocking(move || resolve_delivered(kind, &id, &reference)).await??, None)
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

#[cfg(test)]
mod tests {
    use super::*;

    fn conn(id: &str, kind: &'static str, signed_in: bool, default_for: &[&str]) -> Connection {
        Connection {
            id: id.into(),
            kind,
            provider: "openai".into(),
            families: vec!["codex".into()],
            label: id.into(),
            email: None,
            plan: None,
            signed_in,
            enabled: true,
            default_for: default_for.iter().map(|f| (*f).to_owned()).collect(),
            serves_cloud: true,
        }
    }

    fn ids(list: &[Connection]) -> Vec<&str> {
        list.iter().map(|c| c.id.as_str()).collect()
    }

    #[test]
    fn the_default_order_is_picker_defaults_then_signed_in_accounts_then_keys() {
        let listed = vec![
            conn("codex-login", "codex-login", true, &[]),
            conn("openai-key", "api-key", true, &[]),
            conn("chatgpt", "chatgpt-plan", true, &[]),
            conn("work", "subscription", false, &[]),
            conn("codex-2", "subscription", true, &["codex"]),
            conn("claude-login", "claude-login", true, &["claude"]),
        ];
        assert_eq!(
            ids(&ordered(listed.clone(), &[])),
            ["codex-2", "claude-login", "codex-login", "chatgpt", "openai-key", "work"]
        );
        // The person's order first; ids that are gone are skipped; the rest keep the default.
        let explicit = vec!["openai-key".to_owned(), "gone".to_owned(), "work".to_owned()];
        assert_eq!(
            ids(&ordered(listed, &explicit)),
            ["openai-key", "work", "codex-2", "claude-login", "codex-login", "chatgpt"]
        );
    }

    struct Dirs {
        _root: tempfile::TempDir,
        routes: PathBuf,
        home: PathBuf,
    }

    fn dirs() -> Dirs {
        let root = tempfile::tempdir().unwrap();
        let (routes, home) = (root.path().join("routes"), root.path().join("home"));
        std::fs::create_dir_all(&routes).unwrap();
        Dirs { _root: root, routes, home }
    }

    fn state_ids(state: &Value) -> Vec<String> {
        state["connections"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["id"].as_str().unwrap().to_owned())
            .collect()
    }

    #[test]
    fn order_set_refuses_an_unknown_id_and_stores_a_known_order() {
        let d = dirs();
        let (_, _) =
            add_key(Some(&d.routes), &d.home, "anthropic", "keychain:cmux-test-key", None).unwrap();
        let error = set_order(Some(&d.routes), &d.home, &["nope".to_owned()]).unwrap_err();
        assert_eq!(error.data.as_ref().unwrap()["reason"], "connections.unknown_id");
        assert!(routes::bindings(&d.home).connection_order.is_empty(), "nothing stored");
        let twice = vec!["anthropic-key".to_owned(), "anthropic-key".to_owned()];
        assert!(set_order(Some(&d.routes), &d.home, &twice).is_err());

        let state = set_order(Some(&d.routes), &d.home, &["anthropic-key".to_owned()]).unwrap();
        assert_eq!(state["order_explicit"], true);
        assert_eq!(state_ids(&state)[0], "anthropic-key");
        let text = std::fs::read_to_string(d.home.join("routes/bindings.json")).unwrap();
        assert!(text.contains("\"connection_order\""), "{text}");
        // Removing the route drops it from the order.
        routes::remove(Some(&d.routes), &d.home, "anthropic-key").unwrap();
        assert!(routes::bindings(&d.home).connection_order.is_empty());
    }

    #[test]
    fn spread_defaults_on_and_is_stored() {
        let d = dirs();
        assert_eq!(state(Some(&d.routes), &d.home)["spread"], true);
        assert_eq!(set_spread(Some(&d.routes), &d.home, false).unwrap()["spread"], false);
        assert_eq!(routes::bindings(&d.home).spread, Some(false));
    }

    #[test]
    fn a_key_is_added_as_a_reference_and_listed_with_its_provider() {
        let d = dirs();
        let inline = add_key(Some(&d.routes), &d.home, "openrouter", "sk-or-v1-abc", None);
        assert_eq!(inline.unwrap_err().data.unwrap()["reason"], "route.secret_inline");
        assert!(add_key(Some(&d.routes), &d.home, "mistral", "keychain:x", None).is_err());
        let (id, state) =
            add_key(Some(&d.routes), &d.home, "openrouter", "keychain:cmux-or", Some("Mine"))
                .unwrap();
        assert_eq!(id, "openrouter-key");
        let key = state["connections"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["id"] == "openrouter-key")
            .cloned()
            .unwrap();
        assert_eq!(key["kind"], "api-key");
        assert_eq!(key["provider"], "openrouter");
        assert_eq!(key["families"], json!(["claude", "codex"]));
        assert_eq!(key["label"], "Mine");
        assert_eq!(key["signed_in"], true);
        assert_eq!(key["serves_cloud"], false, "Revision 2: only Anthropic and OpenAI keys");
        let (second, _) =
            add_key(Some(&d.routes), &d.home, "openrouter", "keychain:cmux-or-2", None).unwrap();
        assert_eq!(second, "openrouter-key-2");
        let route = routes::find(Some(&d.routes), "openrouter-key").unwrap();
        assert_eq!(route.file.secret.as_deref(), Some("keychain:cmux-or"));
        assert_eq!(route.file.provider.as_deref(), Some("openrouter"));
    }

    fn secret_file(d: &Dirs, name: &str, value: &str) -> String {
        let path = d._root.path().join(name);
        std::fs::write(&path, format!("{value}\n")).unwrap();
        crate::router_socket::owner_only(&path);
        format!("file:{}", path.display())
    }

    fn find<'a>(state: &'a Value, id: &str) -> &'a Value {
        state["connections"].as_array().unwrap().iter().find(|c| c["id"] == id).unwrap()
    }

    #[test]
    fn every_connection_kind_turns_off_and_a_disabled_one_gets_no_credential() {
        let d = dirs();
        let token = secret_file(&d, "t", "sk-ant-oat01-x");
        add_claude_token(Some(&d.routes), &d.home, &token, None).unwrap();
        let plan = RouteFile {
            name: Some("ChatGPT plan".into()),
            kind: RouteKind::ChatgptPlan,
            families: vec!["codex".into()],
            anthropic_base_url: None,
            openai_base_url: Some(chatgpt::CODEX_BACKEND.into()),
            auth: None,
            secret: None,
            headers: Default::default(),
            health_url: None,
            fallback: vec![],
            auto_fallback: false,
            notes: None,
            account_home: None,
            shadow_of: None,
            disabled: false,
            provider: Some("openai".into()),
        };
        routes::add(Some(&d.routes), "chatgpt", &plan, false).unwrap();
        for id in ["claude-token", "chatgpt", "claude-login"] {
            let answer = accounts::set_for_test(Some(&d.routes), &d.home, id, Some(false));
            assert_eq!(answer.unwrap()["enabled"], false, "{id}");
            let s = state(Some(&d.routes), &d.home);
            let c = find(&s, id);
            assert_eq!(c["enabled"], false, "{id}");
            assert_eq!(c["default_for"], json!([]), "{id} is nobody's default when off");
            assert_eq!(
                state_ids(&s).last().map(String::as_str),
                Some(id),
                "{id}: a turned-off connection sorts last"
            );
            if id != "claude-login" {
                let e = credential_plan(Some(&d.routes), &d.home, id).unwrap_err();
                assert_eq!(e.data.unwrap()["reason"], "connections.disabled", "{id}");
            }
            accounts::set_for_test(Some(&d.routes), &d.home, id, Some(true)).unwrap();
            assert_eq!(find(&state(Some(&d.routes), &d.home), id)["enabled"], true, "{id}");
        }
        assert!(routes::bindings(&d.home).disabled_connections.is_empty());
        // The switch of claude-login lives in the bindings, not a route file.
        assert!(routes::find(Some(&d.routes), "claude-login").is_err());
    }

    #[test]
    fn which_connections_serve_cloud() {
        for (kind, provider, cloud) in [
            ("chatgpt-plan", "openai", true),
            ("claude-token", "anthropic", true),
            ("api-key", "anthropic", true),
            ("api-key", "openai", true),
            ("api-key", "openrouter", false),
            ("api-key", "google", false),
            ("api-key", "xai", false),
            ("codex-login", "openai", false),
            ("claude-login", "anthropic", false),
            ("subscription", "openai", false),
        ] {
            assert_eq!(serves_cloud(kind, provider), cloud, "{kind} {provider}");
        }
        let d = dirs();
        let s = state(Some(&d.routes), &d.home);
        assert_eq!(find(&s, "codex-login")["serves_cloud"], false);
        assert_eq!(find(&s, "claude-login")["serves_cloud"], false);
    }

    #[test]
    fn a_claude_token_is_added_as_a_reference_and_delivered_as_the_oauth_token() {
        let d = dirs();
        let inline = add_claude_token(Some(&d.routes), &d.home, "sk-ant-oat01-abc", None);
        assert_eq!(inline.unwrap_err().data.unwrap()["reason"], "route.secret_inline");
        let reference = secret_file(&d, "claude-token", "sk-ant-oat01-secret");
        let (id, state) = add_claude_token(Some(&d.routes), &d.home, &reference, None).unwrap();
        assert_eq!(id, "claude-token");
        let c = find(&state, "claude-token");
        assert_eq!(c["kind"], "claude-token");
        assert_eq!(c["provider"], "anthropic");
        assert_eq!(c["families"], json!(["claude"]));
        assert_eq!(c["label"], "Claude Code token");
        assert_eq!(c["signed_in"], true);
        assert_eq!(c["serves_cloud"], true);
        let route = routes::find(Some(&d.routes), "claude-token").unwrap();
        assert_eq!(route.file.secret.as_deref(), Some(reference.as_str()), "only the reference");
        assert!(matches!(
            routes::env_for(&route, "claude", &d.home),
            Err(routes::RouteError::Unavailable(_))
        ));
        let (family, kind, var, secret) =
            credential_plan(Some(&d.routes), &d.home, "claude-token").unwrap();
        assert_eq!(
            (family.as_str(), kind, var),
            ("claude", "claude-token", "CLAUDE_CODE_OAUTH_TOKEN")
        );
        assert_eq!(resolve("claude-token", &secret.unwrap()).unwrap(), "sk-ant-oat01-secret");
    }

    #[test]
    fn a_claude_token_with_whitespace_inside_is_delivered_without_it() {
        let d = dirs();
        let reference = secret_file(&d, "claude-token", " sk-ant-oat01-ab\n  cd\t\u{a0}ef \r");
        add_claude_token(Some(&d.routes), &d.home, &reference, None).unwrap();
        let (_, kind, _, secret) =
            credential_plan(Some(&d.routes), &d.home, "claude-token").unwrap();
        let value = resolve_delivered(kind, "claude-token", &secret.unwrap()).unwrap();
        assert_eq!(value, "sk-ant-oat01-abcdef");
        let env = json!({"env": {"CLAUDE_CODE_OAUTH_TOKEN": value}});
        assert!(crate::agent_credentials::AgentCredential::parse(&env).is_ok());
        assert_eq!(delivered("api-key", "a b".into()), "a b", "only a Claude token is reshaped");
    }

    #[test]
    fn keys_are_delivered_in_their_providers_variable_and_logins_not_at_all() {
        let d = dirs();
        let anthropic = secret_file(&d, "a", "sk-ant-api-1");
        let openai = secret_file(&d, "o", "sk-proj-1");
        add_key(Some(&d.routes), &d.home, "anthropic", &anthropic, None).unwrap();
        add_key(Some(&d.routes), &d.home, "openai", &openai, None).unwrap();
        add_key(Some(&d.routes), &d.home, "openrouter", "keychain:cmux-or", None).unwrap();
        let (family, kind, var, _) =
            credential_plan(Some(&d.routes), &d.home, "anthropic-key").unwrap();
        assert_eq!((family.as_str(), kind, var), ("claude", "api-key", "ANTHROPIC_API_KEY"));
        let (family, _, var, secret) =
            credential_plan(Some(&d.routes), &d.home, "openai-key").unwrap();
        assert_eq!((family.as_str(), var), ("codex", "OPENAI_API_KEY"));
        assert_eq!(resolve("openai-key", &secret.unwrap()).unwrap(), "sk-proj-1");
        for id in ["openrouter-key", "codex-login", "claude-login"] {
            let e = credential_plan(Some(&d.routes), &d.home, id).unwrap_err();
            assert_eq!(e.data.unwrap()["reason"], "connections.not_cloud", "{id}");
        }
        let e = credential_plan(Some(&d.routes), &d.home, "nope").unwrap_err();
        assert_eq!(e.code, RpcError::not_found("").code);
    }

    #[test]
    fn a_chatgpt_plan_route_is_listed_from_its_record() {
        let d = dirs();
        let record = chatgpt::store::Record {
            client_id: chatgpt::CODEX_CLIENT_ID.into(),
            sub: "user-1".into(),
            email: Some("alex@example.com".into()),
            plan: Some("plus".into()),
            refresh_token: "r".into(),
            ..Default::default()
        };
        chatgpt::store::write(&d.home, "chatgpt", &record).unwrap();
        let file = RouteFile {
            name: Some("ChatGPT plan".into()),
            kind: RouteKind::ChatgptPlan,
            families: vec!["codex".into()],
            anthropic_base_url: None,
            openai_base_url: Some(chatgpt::CODEX_BACKEND.into()),
            auth: None,
            secret: None,
            headers: Default::default(),
            health_url: None,
            fallback: vec![],
            auto_fallback: false,
            notes: None,
            account_home: None,
            shadow_of: None,
            disabled: false,
            provider: Some("openai".into()),
        };
        routes::add(Some(&d.routes), "chatgpt", &file, false).unwrap();
        let list = list(Some(&d.routes), &d.home, &routes::bindings(&d.home));
        let plan = list.iter().find(|c| c.id == "chatgpt").unwrap();
        assert_eq!(plan.kind, "chatgpt-plan");
        assert!(plan.signed_in);
        assert_eq!(plan.email.as_deref(), Some("alex@example.com"));
        assert_eq!(plan.plan.as_deref(), Some("plus"));
        assert!(plan.serves_cloud);
        let (family, kind, var, secret) =
            credential_plan(Some(&d.routes), &d.home, "chatgpt").unwrap();
        assert_eq!(
            (family.as_str(), kind, var),
            ("codex", "chatgpt-plan", "CMUX_CHATGPT_ACCESS_TOKEN")
        );
        assert!(secret.is_none(), "the daemon's own token, not a reference");
        // A sign-in from the retired token-sharing client (`oaiapp_...`) reads signed out: its
        // token is refused by OpenAI, so the person signs in again (cmux#45774).
        let old = chatgpt::store::Record { client_id: "oaiapp_x".into(), ..record.clone() };
        chatgpt::store::write(&d.home, "chatgpt", &old).unwrap();
        let list = super::list(Some(&d.routes), &d.home, &routes::bindings(&d.home));
        assert!(!list.iter().find(|c| c.id == "chatgpt").unwrap().signed_in);
        // A local chat never spawns on it.
        let route = routes::find(Some(&d.routes), "chatgpt").unwrap();
        assert!(matches!(
            routes::env_for(&route, "codex", &d.home),
            Err(routes::RouteError::Unavailable(_))
        ));
    }

    fn auth_file(d: &Dirs, text: &str) -> PathBuf {
        std::fs::create_dir_all(&d.home).unwrap();
        let path = d.home.join("auth.json");
        std::fs::write(&path, text).unwrap();
        path
    }

    fn import(d: &Dirs, origin: Origin, enabled: bool, text: &str) -> Result<String, RpcError> {
        let path = auth_file(d, text);
        import_chatgpt(
            origin,
            enabled,
            Some(d.routes.clone()),
            d.home.clone(),
            path.to_str().unwrap(),
        )
    }

    fn codex_auth(refresh: Option<&str>) -> String {
        chatgpt::import_test_auth(chatgpt::CODEX_CLIENT_ID, refresh, true)
    }

    fn reason(e: &RpcError) -> String {
        e.data.as_ref().and_then(|d| d["reason"].as_str()).unwrap_or_default().to_owned()
    }

    #[test]
    fn chatgpt_import_is_refused_unless_the_switch_is_set() {
        let d = dirs();
        let error = import(&d, Origin::Local, false, &codex_auth(Some("rt"))).unwrap_err();
        assert_eq!(reason(&error), "chatgpt.import_disabled");
        assert!(chatgpt::store::all(&d.home).is_empty(), "nothing stored");
        assert!(routes::find(Some(&d.routes), "chatgpt").is_err(), "no route written");
    }

    #[test]
    fn chatgpt_import_is_refused_off_the_local_socket_even_with_the_switch() {
        let d = dirs();
        for origin in [Origin::Web, Origin::Peer, Origin::LocalApp] {
            let error = import(&d, origin, true, &codex_auth(Some("rt"))).unwrap_err();
            assert_eq!(reason(&error), "chatgpt.import_local_only", "{origin:?}");
        }
        assert!(chatgpt::store::all(&d.home).is_empty(), "nothing stored");
    }

    #[test]
    fn chatgpt_import_refuses_another_client_and_a_missing_refresh_token() {
        let d = dirs();
        let other = chatgpt::import_test_auth("app_someone_else", Some("rt"), true);
        let error = import(&d, Origin::Local, true, &other).unwrap_err();
        assert_eq!(reason(&error), "chatgpt.wrong_client");
        let error = import(&d, Origin::Local, true, &codex_auth(None)).unwrap_err();
        assert_eq!(reason(&error), "chatgpt.no_refresh_token");
        let no_account = chatgpt::import_test_auth(chatgpt::CODEX_CLIENT_ID, Some("rt"), false);
        let error = import(&d, Origin::Local, true, &no_account).unwrap_err();
        assert_eq!(reason(&error), "chatgpt.no_chatgpt_account");
        let error = import(&d, Origin::Local, true, "not json").unwrap_err();
        assert_eq!(reason(&error), "chatgpt.import_invalid");
        assert!(chatgpt::store::all(&d.home).is_empty(), "nothing stored");
    }

    #[test]
    fn an_imported_codex_login_lists_as_a_cloud_serving_chatgpt_plan() {
        let d = dirs();
        let id = import(&d, Origin::Local, true, &codex_auth(Some("rt-1"))).unwrap();
        assert_eq!(id, "chatgpt");
        let record = chatgpt::store::read(&d.home, &id).unwrap().unwrap();
        assert!(record.signed_in());
        assert_eq!(record.client_id, chatgpt::CODEX_CLIENT_ID);
        assert_eq!(record.refresh_token, "rt-1");
        assert_eq!(record.sub, "user-1");
        assert_eq!(record.plan.as_deref(), Some("plus"));
        let route = routes::find(Some(&d.routes), &id).unwrap();
        assert_eq!(route.file.kind, RouteKind::ChatgptPlan);
        assert_eq!(route.file.families, vec!["codex".to_owned()]);
        let list = list(Some(&d.routes), &d.home, &routes::bindings(&d.home));
        let plan = list.iter().find(|c| c.id == "chatgpt").unwrap();
        assert_eq!(plan.kind, "chatgpt-plan");
        assert!(plan.serves_cloud && plan.signed_in);
        assert_eq!(plan.email.as_deref(), Some("ci@example.com"));
        // Importing the same account again replaces its record: no second connection.
        let again = import(&d, Origin::Local, true, &codex_auth(Some("rt-2"))).unwrap();
        assert_eq!(again, "chatgpt");
        assert_eq!(
            chatgpt::store::read(&d.home, "chatgpt").unwrap().unwrap().refresh_token,
            "rt-2"
        );
    }

    /// One-click Claude token end to end at the service: the fake `claude setup-token` prints a
    /// link and a token; the connection holds the stored item's reference, and neither `begin`'s
    /// nor `wait`'s answer nor the route file carries the token.
    #[tokio::test(flavor = "multi_thread")]
    #[cfg(unix)]
    async fn claude_token_begin_and_wait_add_a_connection_by_reference_only() {
        use crate::claude_token::{self, store};
        const TOKEN: &str = "sk-ant-oat01-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-AbCdEfGhIjKlMnOp";
        let d = dirs();
        let fake = d._root.path().join("claude");
        std::fs::write(
            &fake,
            format!(
                "#!/bin/sh\nprintf 'https://claude.ai/oauth/authorize?abc\\n'\nsleep 0.2\nprintf '{TOKEN}\\n'\nsleep 30\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .unwrap();
        let secrets = d._root.path().join("secrets");
        std::fs::create_dir_all(&secrets).unwrap();
        let svc = Arc::new(claude_token::Service::new(
            Arc::new(store::Files(secrets.clone())),
            Some(fake),
            Duration::from_secs(10),
        ));
        let (routes_dir, home) = (d.routes.clone(), d.home.clone());
        let begun = svc
            .begin(
                move |reference| {
                    add_token_reference(Some(&routes_dir), &home, reference, Some("Work Claude"))
                },
                |_| {},
            )
            .await
            .unwrap();
        assert_eq!(begun.url.as_deref(), Some("https://claude.ai/oauth/authorize?abc"));
        let status = svc.wait(&begun.attempt, Duration::from_secs(10)).await.unwrap();
        assert_eq!(status, chatgpt::Status::Done("claude-token".into()));
        let reply = token_wait_reply(Some(&d.routes), &d.home, &status);
        assert_eq!(reply["status"], "done");
        assert_eq!(reply["connection"]["kind"], "claude-token");
        assert_eq!(reply["connection"]["label"], "Work Claude");
        let route = routes::find(Some(&d.routes), "claude-token").unwrap();
        let secret = route.file.secret.unwrap();
        assert!(secret.starts_with(&format!("file:{}", secrets.display())), "{secret}");
        assert_eq!(routes::resolve_reference(&secret).unwrap(), TOKEN);
        let route_text = std::fs::read_to_string(
            std::fs::read_dir(&d.routes)
                .unwrap()
                .map(|e| e.unwrap().path())
                .find(|p| p.to_string_lossy().contains("claude-token"))
                .unwrap(),
        )
        .unwrap_or_default();
        for text in [reply.to_string(), format!("{begun:?}"), route_text] {
            assert!(!text.contains(TOKEN), "{text}");
        }
        let failed = token_wait_reply(None, &d.home, &chatgpt::Status::Failed("no_url".into()));
        assert_eq!(failed, json!({"status": "failed", "connection": null, "error": "no_url"}));
    }
}

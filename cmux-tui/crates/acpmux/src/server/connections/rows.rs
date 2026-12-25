//! Connection listing, API-key operations, and native sign-in rows.

use super::*;


/// The revision of the saved reference used by the Cloud consent action.
pub(crate) fn key_revision(file: &RouteFile) -> Option<String> {
    let provider = file.provider();
    if !serves_cloud("api-key", provider) || standard_key_endpoint(file).is_none() {
        return None;
    }
    let reference = file.secret.as_deref()?;
    Some(config::profiles::content_revision(&format!("{provider}:{reference}")))
}

/// List models for a draft or a saved API-key route. A saved credential uses only its
/// configured provider's standard endpoint. The call never changes a profile or a key.
pub(crate) async fn check_models(dir: Option<PathBuf>, params: &Value) -> Result<Value, RpcError> {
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
pub(crate) struct EndpointFields {
    pub(super) kind: &'static str,
    pub(super) base_url: String,
    pub(super) models: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) preset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) revision: Option<String>,
}

pub(crate) struct Facts {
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
pub(crate) fn serves_cloud(kind: &str, provider: &str) -> bool {
    match kind {
        "chatgpt-plan" | "claude-token" | "grok-plan" | "copilot-plan" | "kimi-plan" => true,
        "api-key" => matches!(
            provider,
            "anthropic" | "openai" | "openrouter" | "google" | "vertex-express" | "xai"
        ),
        _ => false,
    }
}

pub(crate) fn token_expired(expires_at: Option<u64>) -> bool {
    expires_at.is_some_and(|expiry| {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .is_ok_and(|time| time.as_secs() >= expiry)
    })
}

pub(crate) fn connection(route: &Route, facts: Facts, b: &Bindings) -> Connection {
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
        particle: false,
    }
}

/// Read the endpoint fields without resolving its Keychain reference.
pub(crate) fn endpoint_fields(profile: &HarnessProfile) -> Option<EndpointFields> {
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

pub(crate) fn endpoint_connection(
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
        particle: byo_endpoint::is_particle(id, profile),
    })
}

/// Every connection, in the listing order the default order sorts (stably): the Codex CLI's
/// login, the routes by id, the Claude Code login.
pub(crate) fn list(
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
                    "antigravity" => accounts::antigravity_login(Some(folder)),
                    _ => continue,
                };
                Facts {
                    kind: "subscription",
                    provider: if family == "antigravity" {
                        family.clone()
                    } else {
                        file.provider().to_owned()
                    },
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
pub(crate) fn ordered(mut list: Vec<Connection>, explicit: &[String]) -> Vec<Connection> {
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
pub(crate) fn state(dir: Option<&Path>, home: &Path, sources: &ProfileSources) -> Value {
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

pub(crate) fn route_error(e: &routes::RouteError) -> RpcError {
    crate::hub::route_error(e)
}

/// Stores the person's order of managed connections, ignoring detected sign-ins.
pub(crate) fn set_order(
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
            if id == MUSE_SIGN_IN_ID
                || NATIVE_SIGN_INS.iter().any(|(_, native_id, _)| id.as_str() == *native_id)
            {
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

pub(crate) fn set_spread(
    dir: Option<&Path>,
    home: &Path,
    on: bool,
    sources: &ProfileSources,
) -> Result<Value, RpcError> {
    routes::update_bindings(home, |b| b.spread = Some(on)).map_err(|e| route_error(&e))?;
    Ok(state(dir, home, sources))
}

/// Adds a provider API key whose secret is a reference (`keychain:ITEM`); never the key.
pub(crate) fn add_key(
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
pub(crate) fn replace_key(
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
pub(crate) fn claude_token_refusal(verdict: &key_check::Verdict) -> Result<(), RpcError> {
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

pub(crate) fn endpoint_profile_credential(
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
pub(crate) fn credential_plan(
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
pub(crate) fn model_key_account(account: String) -> Result<String, RpcError> {
    if store::is_account(&account) {
        Ok(account)
    } else {
        Err(RpcError::invalid_params("account must be <store>-<8 hex>"))
    }
}

pub(crate) fn not_cloud(id: &str) -> RpcError {
    RpcError::invalid_params(format!("{id} does not serve Cloud chats"))
        .with_data(json!({"reason": "connections.not_cloud", "id": id}))
}

/// The value a connection of KIND sends: a Claude setup token with every whitespace character
/// taken out, inner ones too (a terminal wraps `claude setup-token`'s long line and pads it, and a
/// copy kept before the app stripped pastes still has it; a token has no whitespace of its own),
/// so the launch's token check (`agent_credentials::token_shaped`) takes it. Others as stored.
pub(crate) fn delivered(kind: &str, value: String) -> String {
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
pub(crate) fn resolve(id: &str, reference: &str) -> Result<String, RpcError> {
    routes::resolve_reference(reference).map_err(|why| unresolved(id, &why))
}

/// The value a connection of KIND sends for `reference` ([`delivered`]). A Claude token kept in a
/// `file:` is read with its line breaks too: the plain file read refuses a wrapped token as no
/// single-line secret before [`delivered`] could take them out.
pub(crate) fn resolve_delivered(kind: &str, id: &str, reference: &str) -> Result<String, RpcError> {
    if let (true, Some(path)) = (kind == "claude-token", reference.strip_prefix("file:")) {
        return crate::config::profiles::file_secret_unwrapped(path)
            .map_err(|why| unresolved(id, &why));
    }
    resolve(id, reference).map(|value| delivered(kind, value))
}

pub(crate) fn unresolved(id: &str, why: &str) -> RpcError {
    RpcError::invalid_params(format!("{id}'s secret did not resolve: {why}"))
        .with_data(json!({"reason": "connections.secret_unresolved", "id": id}))
}

pub(crate) fn subscription_failure(code: crate::subscriptions::Failure) -> RpcError {
    let message = if code == "keychain_other_build" {
        crate::subscription_store::Error::KeychainOtherBuild.message()
    } else {
        "Subscription sign-in is unavailable"
    };
    RpcError::new(-32000, message)
        .with_data(json!({"reason": format!("subscription.{code}"), "code": code}))
}

/// A subscription this daemon does not start: invalid params, reason `subscription.unsupported`.
pub(crate) fn unsupported_subscription(message: &str) -> RpcError {
    RpcError::invalid_params(message)
        .with_data(json!({"reason": "subscription.unsupported", "code": "unsupported"}))
}

pub(crate) fn failure(f: chatgpt::Failure) -> RpcError {
    failure_in("chatgpt", f)
}

/// A `claude_token` failure: reason `claude_token.CODE`.
pub(crate) fn token_failure(f: chatgpt::Failure) -> RpcError {
    failure_in("claude_token", f)
}

pub(crate) fn failure_in(scope: &str, f: chatgpt::Failure) -> RpcError {
    let error = if f.code == "not_found" || f.code == "unknown_attempt" {
        RpcError::not_found(f.message)
    } else {
        RpcError::new(-32000, f.message)
    };
    error.with_data(json!({"reason": format!("{scope}.{}", f.code), "code": f.code}))
}

/// `claude_token.wait`'s answer for `status`: the connection once done (as listed), the code once
/// failed. Never the token: the attempt holds only the connection's id.
pub(crate) fn token_wait_reply(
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
pub(crate) fn add_token_reference(
    dir: Option<&Path>,
    reference: &str,
    label: Option<&str>,
) -> Result<String, chatgpt::Failure> {
    routes::add_claude_token(dir, reference, label)
        .map(|route| route.id)
        .map_err(|e| chatgpt::Failure::new("add", route_error(&e).message))
}

pub(crate) async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, RpcError> {
    tokio::task::spawn_blocking(work).await.map_err(|e| RpcError::internal(e.to_string()))
}

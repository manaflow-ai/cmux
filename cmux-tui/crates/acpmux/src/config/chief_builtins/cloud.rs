//! The account and build space of the app that owns a local Chief.

use cmux_build_space::BuildSpace;
use std::path::{Path, PathBuf};

pub(crate) const LAUNCHER_KEYS: &[&str] = &[
    cmux_build_space::ENV,
    cmux_build_space::MOBILE_ENV,
    // The CLI's direct Cloud and VM routes predate the v2 bridge.
    // A socket pin alone cannot override those environment credentials.
    "CMUX_CLOUD_ACCESS_TOKEN",
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    "CMUX_VM_API_KEY",
    "CMUX_VM_CONFIG",
    "CMUX_VM_DEFAULT_CONFIG",
    "CMUX_VM_BASE_URL",
    "CMUX_VM_TEAM_ID",
    "CMUX_PLATFORM_ORIGIN",
    "CMUX_CLOUD_API_URL",
    "CMUX_CLOUD_TEAM",
    "CMUX_PLATFORM_URL",
    "CMUX_SOCKET_PASSWORD",
    "CMUX_AUTH_CREDENTIALS_FILE",
    "CMUX_MACHINE_PROVIDER_TOKEN",
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    "CMUX_MACHINE_CREDENTIAL",
    "CMUX_CLOUD_V2_TEAM",
    "CMUX_CLOUD_V2_URL",
    "CMUX_CLOUD_V2_TOKEN",
    "CMUX_CLOUD_V2_TOKEN_SEED",
    "CMUX_CLOUD_V2_TOKEN_COMMAND",
    "CMUX_CLOUD_V2_CREDENTIALS_COMMAND",
];

/// A Chief app control link and the home that publishes it. The owner
/// socket can be the private link of a secondary Chief under this root.
#[derive(PartialEq, Eq)]
pub struct App {
    pub control: PathBuf,
    home: PathBuf,
}

impl App {
    pub fn from_env(get: impl Fn(&str) -> Option<String>) -> Option<Self> {
        get("CMUX_CHIEF_OWNER_SOCKET").filter(|v| !v.trim().is_empty())?;
        let home = PathBuf::from(get("CMUX_CHIEF_HOME")?);
        let control = PathBuf::from(get("CMUX_SOCKET_PATH")?);
        // A standalone Chief may pin a direct control socket. Its
        // token has the same issuer and space requirements as an app
        // link. Never fall back to a gateway's ambient Cloud route.
        (home.is_absolute() && control.is_absolute()).then_some(Self { home, control })
    }

    /// A headless Chief box has just the owner's daemon. The
    /// stand-in control path keeps the CLI from finding another app.
    /// Only this exact route may use machine-bound hosted tools.
    pub fn machine_only(&self, get: impl Fn(&str) -> Option<String>) -> bool {
        let Some(owner) = get("CMUX_CHIEF_OWNER_SOCKET") else {
            return false;
        };
        let absent = self.control.parent().and_then(Path::parent).is_some_and(|home| {
            let in_home = home == self.home
                || (home.file_name().is_some() && home.parent() == Some(&self.home.join("c")));
            in_home && self.control == home.join("optchat/no-app.sock")
        });
        // The VM's diagnostics relay can answer system.identify but
        // cannot mint app tokens. It is explicitly bound by the host.
        let relay = get("CMUX_CHIEF_APP_SOCKET").is_some_and(|p| Path::new(&p) == self.control);
        (absent || relay)
            && Path::new(&owner).is_absolute()
            && ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET", "CMUX_APP_DAEMON_SOCKET"]
                .iter()
                .all(|key| get(key).as_ref() == Some(&owner))
    }

    pub fn space(&self) -> Result<Option<BuildSpace>, String> {
        recorded_space(&self.home)
    }

    /// Local workspace tools remain available without a readable
    /// record. Cloud rejects this marker instead of using production.
    pub(crate) fn child_space(&self) -> Option<String> {
        match self.space() {
            Ok(space) => space.map(|s| s.as_str().to_owned()),
            Err(error) => {
                tracing::warn!(%error, "Chief Cloud scope is unavailable");
                Some("unavailable".into())
            }
        }
    }
}

/// Match the CLI's legacy Nightly account rule. Tagged builds have a
/// dotted bundle or build key, with an optional account suffix. Explicit
/// or isolated homes need an owner record, even an empty one.
fn shared_account(home: &Path, user: &Path) -> bool {
    home.parent() == Some(cmux_agent_pane_policy::build_identity::chief_homes_root(user).as_path())
        && home
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|name| name != "isolated" && !name.contains('.'))
}

/// The Swift owner writes this atomically when it starts. A missing
/// record is compatible only with older untagged homes.
pub(super) fn recorded_space(home: &Path) -> Result<Option<BuildSpace>, String> {
    use std::io::{ErrorKind, Read};
    let record = home.join("tui/build-space");
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = match opts.open(&record) {
        Ok(file) => file,
        Err(e)
            if e.kind() == ErrorKind::NotFound
                && dirs::home_dir().is_some_and(|user| shared_account(home, &user)) =>
        {
            return Ok(None);
        }
        Err(e) => return Err(format!("could not read the Chief owner's build space: {e}")),
    };
    if !file.metadata().is_ok_and(|m| m.is_file() && m.len() <= 68) {
        return Err("invalid Chief build space record".into());
    }
    let mut value = String::new();
    file.take(69)
        .read_to_string(&mut value)
        .map_err(|e| format!("reading the Chief owner's build space: {e}"))?;
    if value.is_empty() {
        return Ok(None);
    }
    BuildSpace::parse(&value).map(Some).ok_or_else(|| "invalid Chief build space".into())
}

/// Only the bridge shipped beside this daemon receives an account
/// command. Reconstruct it after the app route replaces launcher env.
#[cfg(unix)]
pub(crate) async fn prepare_bridge(
    env: &mut std::collections::BTreeMap<String, String>,
    bundled: bool,
) -> Result<(), String> {
    // A configured bridge has its own credentials. A CLI-only Chief
    // has no app account record and must never have to mint one.
    if !bundled {
        return Ok(());
    }
    let (cli, app, origin) =
        owner_issuer(env).await.map_err(|why| format!("Cloud bridge: {why}"))?;
    env.insert("CMUX_CLOUD_V2_URL".into(), format!("{origin}/v1/cloud/v2"));
    let argv = serde_json::json!([
        cli,
        "--app-socket",
        app.control,
        "--json",
        "auth",
        "token",
        format!("--expect-api-origin={origin}")
    ]);
    env.insert("CMUX_CLOUD_V2_TOKEN_COMMAND".into(), argv.to_string());
    Ok(())
}

/// Cloud and built-in cmux models both have to bind their refresh
/// commands to the same account backend that supplied the endpoint.
#[cfg(unix)]
async fn owner_issuer(
    env: &std::collections::BTreeMap<String, String>,
) -> Result<(String, App, String), String> {
    let get = |k: &str| env.get(k).cloned();
    let app = App::from_env(get).ok_or("no app link for the Chief app route")?;
    if env.get(cmux_build_space::ENV).map(String::as_str)
        != app.space()?.as_ref().map(BuildSpace::as_str)
    {
        return Err("the Chief owner's build space changed during launch".into());
    }
    let cli = get("CMUX_BIN")
        .filter(|s| !s.is_empty())
        .ok_or("no bundled cmux CLI for the Chief app route")?;
    // The bridge fixes its destination at startup. If the socket is
    // absent, never let a later successful mint go to its local default.
    let mut command = tokio::process::Command::new(&cli);
    command.arg("--app-socket").arg(&app.control);
    for &key in LAUNCHER_KEYS {
        command.env_remove(key);
    }
    command.envs(env.iter().filter(|(k, _)| super::ROUTE_KEYS.contains(&k.as_str())));
    let origin = crate::hosted_mcp::run_mint(command, bridge_issuer)
        .await
        .map_err(|why| format!("Chief app route could not verify the owner's API: {why}"))?;
    Ok((cli, app, origin))
}

/// The preset supplies tools and a system prompt. The sandbox can
/// also merge fields into Claude's inline settings. Preserve those
/// fields and replace only the original built-in account helper.
#[cfg(unix)]
fn model_settings(
    argv: &[String],
    profile: &[String],
) -> Result<(usize, &'static str, serde_json::Value), String> {
    let problem = "Chief cmux model arguments changed";
    let [exe, flag, original] = profile else {
        return Err(problem.into());
    };
    if flag != "--settings" || argv.first() != Some(exe) {
        return Err(problem.into());
    }
    let expected: serde_json::Value = serde_json::from_str(original).map_err(|_| problem)?;
    let mut found = None;
    for (i, word) in argv.iter().enumerate().skip(1).take_while(|(_, s)| *s != "--") {
        let (index, prefix, raw) = if word == "--settings" {
            (i + 1, "", argv.get(i + 1).ok_or(problem)?.as_str())
        } else if let Some(raw) = word.strip_prefix("--settings=") {
            (i, "--settings=", raw)
        } else {
            continue;
        };
        let value: serde_json::Value = serde_json::from_str(raw).map_err(|_| problem)?;
        if found.is_some()
            || !expected.get("apiKeyHelper").is_some_and(serde_json::Value::is_string)
            || value.get("apiKeyHelper") != expected.get("apiKeyHelper")
        {
            return Err(problem.into());
        }
        found = Some((index, prefix, value));
    }
    found.ok_or_else(|| problem.into())
}

/// Settings stores the same cmux endpoint under a user-chosen id and
/// suppresses discovery. Match the generated issuer, never an arbitrary
/// adapter or a different endpoint that happens to be called cmux.
#[cfg(unix)]
pub(crate) fn account_model(profile: &crate::config::HarnessProfile) -> bool {
    use crate::byo_endpoint as byo;
    profile.kind == crate::config::HarnessKind::ClaudeStdio
        && profile.env.contains_key(byo::CMUX_HELPER_TTL_ENV)
        && profile.env.contains_key(byo::OWN_ENDPOINT_KEY)
        && profile.env.get("ANTHROPIC_BASE_URL").is_some_and(|base| byo::is_cmux_models_url(base))
        && model_settings(&profile.argv, &profile.argv).is_ok_and(|(_, _, settings)| {
            settings.get("apiKeyHelper").and_then(serde_json::Value::as_str).is_some_and(|cmd| {
                let cmd = cmd.strip_suffix(" --inference").unwrap_or(cmd);
                cmd.starts_with('\'') && cmd.ends_with("' auth token")
            })
        })
}

/// Internal marker for a validated app credential helper, set by the Chief
/// owner binding or the local inference route. Never sent to the child.
pub(crate) const OWNER_MODEL: &str = "ACPMUX_CHIEF_OWNER_MODEL";

fn competing_credential(key: &str) -> bool {
    matches!(key, crate::routes::NAME_KEY | "ANTHROPIC_API_KEY")
        || crate::claude_cloud_auth::TEAM_CLEARS.contains(&key)
}

/// Chat secrets are applied after the profile. Neither the router nor
/// its credentials may change between validation and exec.
pub(crate) fn reserved_model_key(key: &str) -> bool {
    key == "ANTHROPIC_BASE_URL" || competing_credential(key)
}

/// A provider's explicit key, headers or sign-in must never be
/// forwarded after rebinding a model to the owner's router.
#[cfg(unix)]
pub(crate) fn check_model_route(
    env: &std::collections::BTreeMap<String, String>,
) -> Result<(), String> {
    if env.iter().any(|(key, value)| !value.is_empty() && competing_credential(key)) {
        return Err("Chief cmux models cannot combine the app login with an explicit credential route. Remove the route or choose its provider.".into());
    }
    Ok(())
}

/// Both Settings and discovery capture a platform and helper before
/// the parent app is known. Replace both using the pinned app.
#[cfg(unix)]
pub(crate) async fn prepare_models(
    launch: &mut crate::config::HarnessProfile,
    profile: &crate::config::HarnessProfile,
) -> Result<(), String> {
    use crate::run_elsewhere::shell_quote;
    use cmux_cloud_client::backend::Backend;
    let (index, prefix, settings) = model_settings(&launch.argv, &profile.argv)?;
    let (cli, app, origin) = owner_issuer(&launch.env).await?;
    let backend =
        Backend::of_owner_api(&origin).ok_or("no known cmux model backend for the owning app")?;
    let base = crate::byo_endpoint::cmux_models_base(backend.platform());
    let socket = app.control.to_str().ok_or("invalid Chief control path")?;
    let helper = format!(
        "{} --app-socket {} auth token --expect-api-origin={}",
        shell_quote(&cli),
        shell_quote(socket),
        shell_quote(&origin)
    );
    // Match Claude's team settings isolation while retaining the
    // app's credential helper. Project settings can contain an env
    // overlay as well as tool and sandbox restrictions.
    let mut settings = crate::claude_cloud_auth::team_settings_map(
        settings.as_object(),
        &[("ANTHROPIC_BASE_URL".into(), base.clone()), ("ANTHROPIC_API_KEY".into(), String::new())],
        "",
    );
    settings.insert("apiKeyHelper".into(), helper.into());
    let settings = serde_json::Value::Object(settings);
    *launch.argv.get_mut(index).ok_or("missing cmux model settings")? =
        format!("{prefix}{settings}");
    let exclude = launch
        .env
        .get(crate::agent_env::EXCLUDE_MARKER)
        .map(|s| crate::agent_env::patterns(s))
        .unwrap_or_default();
    if crate::agent_env::excluded("ANTHROPIC_BASE_URL", &exclude) {
        return Err("Chief cmux models require ANTHROPIC_BASE_URL".into());
    }
    launch.env.insert("ANTHROPIC_BASE_URL".into(), base);
    Ok(())
}

/// The same bare HTTPS or local HTTP origin required by cloudOf in
/// cloud-ts/apps/cmux-bridge/src/config.ts. Never log the answer.
#[cfg(unix)]
fn bridge_issuer(answer: &[u8]) -> Result<String, String> {
    #[derive(serde::Deserialize)]
    struct Mint<'a> {
        access_token: &'a str,
        api_origin: &'a str,
    }
    let invalid = "no valid API origin in the owner's answer";
    let minted: Mint<'_> = serde_json::from_slice(answer).map_err(|_| invalid)?;
    let url = reqwest::Url::parse(minted.api_origin).map_err(|_| invalid)?;
    let origin = url.origin().ascii_serialization();
    if minted.access_token.trim().is_empty()
        || origin != minted.api_origin.trim_end_matches('/')
        || (url.scheme() != "https"
            && crate::hosted_mcp::loopback_origin(minted.api_origin).is_err())
    {
        return Err(invalid.to_string());
    }
    Ok(origin)
}

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_chief_route_distinguishes_legacy_accounts_from_tagged_owners() {
    let user = Path::new("/Users/april");
    let base = cmux_agent_pane_policy::build_identity::chief_homes_root(user);
    assert!(shared_account(&base.join("default"), user));
    assert!(shared_account(&base.join("other-account"), user));
    assert!(!shared_account(&base.join("com.cmuxterm.app.debug.build"), user));
    assert!(!shared_account(&base.join("com.cmuxterm.app.debug.build.person"), user));
    assert!(!shared_account(&base.join("isolated/desk"), user));
    assert!(!shared_account(Path::new("/elsewhere/default"), user));
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[test]
fn a_chief_route_accepts_only_a_bare_bridge_issuer_with_a_token() {
    let origin = |url: &str| {
        bridge_issuer(
            serde_json::json!({"api_origin":url,"access_token":"fixture-secret"})
                .to_string()
                .as_bytes(),
        )
    };
    assert_eq!(origin("https://owner.invalid/").as_deref(), Ok("https://owner.invalid"));
    assert_eq!(origin("http://127.0.0.1:5050").as_deref(), Ok("http://127.0.0.1:5050"));
    for value in [
        "",
        "file:///tmp/secret",
        "https://user@owner.invalid",
        "https://owner.invalid/other",
        "https://owner.invalid?x=1",
        "http://other.invalid",
    ] {
        assert!(!origin(value).unwrap_err().contains("fixture-secret"));
    }
    assert!(bridge_issuer(br#"{"api_origin":"https://owner.invalid"}"#).is_err());
}

/// The CLI can also be run by a shell. Partial route removal can
/// redirect it to the default app. Honor exclusions by refusing to
/// launch when a required pin would not reach the child.
#[cfg(unix)]
pub(crate) fn check_exclusions(
    env: &std::collections::BTreeMap<String, String>,
    bundled: bool,
) -> Result<(), String> {
    let exclude = env
        .get(crate::agent_env::EXCLUDE_MARKER)
        .map(|s| crate::agent_env::patterns(s))
        .unwrap_or_default();
    for &key in super::ROUTE_KEYS.iter().chain(LAUNCHER_KEYS).chain(["PATH"].iter()) {
        let required = key == "PATH"
            || env.get(key).is_some_and(|value| !value.is_empty())
            || (bundled && matches!(key, "CMUX_CLOUD_V2_TOKEN_COMMAND" | "CMUX_CLOUD_V2_URL"));
        if required && crate::agent_env::excluded(key, &exclude) {
            return Err(format!("Chief requires {key}, which agents.envExclude excludes"));
        }
    }
    Ok(())
}

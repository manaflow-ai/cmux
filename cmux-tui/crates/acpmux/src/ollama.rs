//! The built-in `ollama` harness: OpenCode on the models Ollama serves.
//!
//! Ollama serves models and is no coding agent itself, so the harness runs the person's OpenCode
//! (`opencode acp`), as OpenRouter's does, through this binary's `ollama-agent`: it asks the Ollama
//! server what it can run now, gives OpenCode exactly those models (`OPENCODE_CONFIG_CONTENT`) and
//! becomes that OpenCode process. Nothing is written to the person's OpenCode or Ollama config.
//!
//! Every way Ollama signs in works (docs.ollama.com/api/authentication, checked on 0.40.26):
//! - none: a model pulled to this machine needs no account;
//! - `ollama signin` ([`LOGIN`]): the local server then runs ollama.com's cloud models too, under
//!   their `:cloud` names. `POST /api/me` says whether it is signed in;
//! - `OLLAMA_API_KEY`: OpenCode's own `ollama-cloud` provider calls ollama.com with it, with no
//!   Ollama on this machine.
//!
//! A chat and [`LOGIN`] start an Ollama that is not running; a background model probe
//! ([`PROBE_ENV`]) and a sign-in check never do.

use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use crate::harness_health::Auth;

/// The harness's profile name and family.
pub const PROFILE: &str = "ollama";
/// The command that signs in: it starts Ollama when needed (`ollama signin` alone fails with no
/// server), then runs Ollama's own `ollama signin`.
pub const LOGIN: &str = "cmux acp ollama-agent login";
/// Set on a background model probe: Ollama is asked, never started.
pub(crate) const PROBE_ENV: &str = "CMUX_OLLAMA_PROBE";

const CLOUD: &str = "https://ollama.com";
const DEFAULT_PORT: u16 = 11434;
/// The Mac app's own CLI, for an install that never linked `ollama` on PATH.
const APP_CLI: &str = "/Applications/Ollama.app/Contents/Resources/ollama";
/// The context a server started here gets: Ollama's floor for coding agents
/// (docs.ollama.com/context-length). `OLLAMA_CONTEXT_LENGTH` wins.
#[cfg(unix)]
const CONTEXT_LENGTH: &str = "64000";
/// The most one model answer may hold.
const MAX_OUTPUT: u64 = 32_000;

// timeout: one read of the person's own Ollama server; past it the server counts as not answering.
const SERVER_TIMEOUT: Duration = Duration::from_secs(4);
// timeout: ollama.com's public model list; past it the chat starts on the models already known.
const CLOUD_TIMEOUT: Duration = Duration::from_secs(6);
// timeout: `ollama list` opens the Mac app and returns once its server answers.
const APP_START_TIMEOUT: Duration = Duration::from_secs(20);
// timeout: a server started here answers in about a second; past this its start failed.
#[cfg(unix)]
const SERVE_TIMEOUT: Duration = Duration::from_secs(20);
/// The pause between two looks at a server that is starting: Ollama announces no readiness.
#[cfg(unix)]
const SERVE_RETRY: Duration = Duration::from_millis(200);

/// The `ollama` program here, on PATH or inside the Mac app.
pub(crate) fn program() -> Option<PathBuf> {
    crate::config::which("ollama")
        .map(PathBuf::from)
        .or_else(|| Some(PathBuf::from(APP_CLI)).filter(|path| path.is_file()))
}

/// Whether this machine has a way to Ollama's models: its program, a server the person named, or
/// an ollama.com key.
pub(crate) fn available() -> bool {
    let env = crate::login_env::effective_for(Some(PROFILE), &BTreeMap::new());
    value(&env, "OLLAMA_API_KEY").is_some()
        || value(&env, "OLLAMA_HOST").is_some()
        || program().is_some()
}

fn value<'a>(env: &'a BTreeMap<String, String>, key: &str) -> Option<&'a str> {
    env.get(key).map(|v| v.trim()).filter(|v| !v.is_empty())
}

/// The server's origin from `OLLAMA_HOST`, read as Ollama reads it (`envconfig.Host`): a host, a
/// `host:port` or a URL. An every-interface bind address is reached on loopback.
pub(crate) fn server_base(host: Option<&str>) -> String {
    let default = || format!("http://127.0.0.1:{DEFAULT_PORT}");
    let raw = host.unwrap_or_default().trim().trim_end_matches('/');
    if raw.is_empty() {
        return default();
    }
    let (scheme, rest) = match raw.split_once("://") {
        Some((scheme, rest)) => (Some(scheme), rest),
        None => (None, raw),
    };
    let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
    let authority = match authority.parse::<std::net::Ipv6Addr>() {
        Ok(ip) => format!("[{ip}]"),
        Err(_) if authority.starts_with(':') => format!("127.0.0.1{authority}"),
        Err(_) => authority.to_owned(),
    };
    let has_port = authority.rsplit(']').next().is_some_and(|tail| tail.contains(':'));
    let port =
        if scheme.is_none() && !has_port { format!(":{DEFAULT_PORT}") } else { String::new() };
    let scheme = scheme.unwrap_or("http");
    let Ok(mut url) = reqwest::Url::parse(&format!("{scheme}://{authority}{port}/{path}")) else {
        return default();
    };
    if matches!(url.host_str(), Some("0.0.0.0" | "[::]"))
        && url.set_host(Some("127.0.0.1")).is_err()
    {
        return default();
    }
    url.as_str().trim_end_matches('/').to_owned()
}

fn is_loopback(base: &str) -> bool {
    reqwest::Url::parse(base).ok().is_some_and(|url| match url.host_str() {
        Some("localhost") => true,
        Some(host) => host
            .trim_matches(['[', ']'])
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback()),
        None => false,
    })
}

/// A model a coding agent can run: it chats and calls tools.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Model {
    pub name: String,
    pub context: Option<u64>,
    pub reasoning: bool,
    pub vision: bool,
    /// Runs on ollama.com, so it needs the server signed in.
    pub cloud: bool,
}

/// The models of an `/api/tags` answer that a coding agent can run. A server too old to name
/// capabilities keeps every model.
pub(crate) fn usable_models(tags: &Value) -> Vec<Model> {
    let models =
        tags.get("models").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    models
        .iter()
        .filter_map(|model| {
            let name = model.get("name").and_then(Value::as_str).filter(|n| !n.is_empty())?;
            let capabilities = model.get("capabilities").and_then(Value::as_array);
            let can = |what: &str| {
                capabilities.is_some_and(|all| all.iter().any(|c| c.as_str() == Some(what)))
            };
            if capabilities.is_some() && !(can("completion") && can("tools")) {
                return None;
            }
            Some(Model {
                name: name.to_owned(),
                context: model.pointer("/details/context_length").and_then(Value::as_u64),
                reasoning: can("thinking"),
                vision: can("vision"),
                cloud: model
                    .get("remote_host")
                    .and_then(Value::as_str)
                    .is_some_and(|host| !host.is_empty()),
            })
        })
        .collect()
}

/// The name the local server runs ollama.com's `name` under: `glm-5.4` is `glm-5.4:cloud`,
/// `gpt-oss:20b` is `gpt-oss:20b-cloud`.
pub(crate) fn cloud_name(name: &str) -> String {
    if name.contains(':') { format!("{name}-cloud") } else { format!("{name}:cloud") }
}

/// What Ollama offers here now.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Survey {
    pub base: String,
    /// The server answered.
    pub running: bool,
    /// Whether it is signed in to ollama.com; `None` when it did not say.
    pub signed_in: Option<bool>,
    pub models: Vec<Model>,
    /// `OLLAMA_API_KEY` is set.
    pub key: bool,
}

impl Survey {
    fn ready(&self) -> bool {
        self.key || !self.models.is_empty()
    }

    /// Why no chat can start, with what fixes it.
    fn refusal(&self) -> String {
        if self.running {
            format!(
                "Ollama has no model that can use tools. Run `{LOGIN}` to use its cloud models, or \
                 pull one with `ollama pull`."
            )
        } else {
            format!("No Ollama answers at {}.", self.base)
        }
    }
}

fn client(timeout: Duration, loopback: bool) -> Result<reqwest::Client> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let mut client = crate::happy_dial::http_client()
        .timeout(timeout)
        .connect_timeout(timeout)
        .redirect(reqwest::redirect::Policy::none());
    if loopback {
        // A proxy in the person's environment never carries a request to this machine.
        client = client.no_proxy();
    }
    Ok(client.build()?)
}

async fn json_of(response: reqwest::Result<reqwest::Response>) -> Option<Value> {
    response.ok()?.error_for_status().ok()?.json().await.ok()
}

async fn running(base: &str) -> bool {
    let Ok(client) = client(SERVER_TIMEOUT, is_loopback(base)) else { return false };
    json_of(client.get(format!("{base}/api/version")).send().await).await.is_some()
}

/// Asks the server at `OLLAMA_HOST` for its models and its sign-in, and with `cloud`, a signed-in
/// one's cloud models from ollama.com's public list (no account data is sent).
async fn survey(env: &BTreeMap<String, String>, cloud: bool) -> Survey {
    let host = value(env, "OLLAMA_HOST");
    let base = server_base(host);
    if host.is_some() {
        // The person named this server: the egress gate lets it through.
        cmux_egress::allow_named(&base);
    }
    let mut survey =
        Survey { key: value(env, "OLLAMA_API_KEY").is_some(), base, ..Survey::default() };
    let Ok(server) = client(SERVER_TIMEOUT, is_loopback(&survey.base)) else { return survey };
    let (tags, me) = tokio::join!(
        async { json_of(server.get(format!("{}/api/tags", survey.base)).send().await).await },
        async {
            let answer = server.post(format!("{}/api/me", survey.base)).send().await.ok()?;
            match answer.status().as_u16() {
                200 => Some(true),
                401 => Some(false),
                _ => None,
            }
        },
    );
    let Some(tags) = tags else { return survey };
    survey.running = true;
    survey.signed_in = me;
    survey.models = usable_models(&tags);
    if me == Some(false) {
        survey.models.retain(|model| !model.cloud);
    }
    if cloud && me == Some(true) {
        let list = match client(CLOUD_TIMEOUT, false) {
            Ok(client) => json_of(client.get(format!("{CLOUD}/api/tags")).send().await).await,
            Err(_) => None,
        };
        for mut model in list.as_ref().map(usable_models).unwrap_or_default() {
            model.name = cloud_name(&model.name);
            model.cloud = true;
            if !survey.models.iter().any(|known| known.name == model.name) {
                survey.models.push(model);
            }
        }
    }
    survey
}

/// `existing` (the config OpenCode would get otherwise, which carries the chat's approval rules)
/// with Ollama as the only provider: its local server's models, and OpenCode's built-in
/// `ollama-cloud`, which works only with a key.
pub(crate) fn opencode_config(existing: Option<&str>, survey: &Survey) -> Option<String> {
    let models: serde_json::Map<String, Value> = survey
        .models
        .iter()
        .map(|model| {
            let mut entry = json!({
                "name": model.name,
                "tool_call": true,
                "reasoning": model.reasoning,
                "attachment": model.vision,
                "modalities": {
                    "input": if model.vision { vec!["text", "image"] } else { vec!["text"] },
                    "output": ["text"],
                },
            });
            if let (Some(context), Some(fields)) = (model.context, entry.as_object_mut()) {
                fields.insert(
                    "limit".into(),
                    json!({"context": context, "output": (context / 4).min(MAX_OUTPUT)}),
                );
            }
            (model.name.clone(), entry)
        })
        .collect();
    let mut entries = vec![("enabled_providers", json!([PROFILE, "ollama-cloud"]).to_string())];
    if !models.is_empty() {
        let provider = json!({PROFILE: {
            "npm": "@ai-sdk/openai-compatible",
            "name": "Ollama",
            "options": {"baseURL": format!("{}/v1", survey.base)},
            "models": models,
        }});
        entries.push(("provider", provider.to_string()));
    }
    if let Some(first) = survey.models.first() {
        entries.push(("model", json!(format!("{PROFILE}/{}", first.name)).to_string()));
    }
    // OpenCode reads JSONC here, so a config with comments is the person's working one.
    let existing = match existing {
        Some(text) => Some(cmux_config::jsonc::strip(text).ok()?),
        None => None,
    };
    crate::opencode_ask::with_entries(existing.as_deref(), &entries)
}

/// Whether a server started here gets `key`. It outlives the chat that started it and serves every
/// other one, so it gets only what Ollama reads: its settings, the network's and the GPU's. Never
/// the rest of the chat's environment, which carries that chat's secrets and the marks its host
/// ends processes by. Nor the ollama.com key: the server signs in with its own.
#[cfg(unix)]
fn server_gets(key: &str) -> bool {
    const NAMES: [&str; 18] = [
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "PATH",
        "LANG",
        "TZ",
        "TMPDIR",
        "LD_LIBRARY_PATH",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "GPU_DEVICE_ORDINAL",
        // `systemd-run --user` finds the person's service manager by these.
        "XDG_RUNTIME_DIR",
        "DBUS_SESSION_BUS_ADDRESS",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
    ];
    const PREFIXES: [&str; 8] =
        ["OLLAMA_", "LC_", "CUDA_", "NVIDIA_", "HIP_", "HSA_", "ROCR_", "GGML_"];
    key != "OLLAMA_API_KEY"
        && (NAMES.iter().any(|name| {
            key == *name || (name.ends_with("_PROXY") && key.eq_ignore_ascii_case(name))
        }) || PREFIXES.iter().any(|prefix| key.starts_with(prefix)))
}

/// Starts `program serve` as no chat's process, as the Mac app is none's: its parent exits at
/// once, so ending the chat that started it, or that chat's host, never ends the server another
/// chat uses. On Linux it also leaves the chat's scope, whose memory limit a model would hit.
/// Returns its process id.
#[cfg(unix)]
fn serve_detached(program: &Path) -> Result<u32> {
    const SCRIPT: &str = r#""$0" serve >/dev/null 2>&1 & echo $!"#;
    #[cfg(target_os = "linux")]
    let runner = crate::session_scope::scope_runner()
        .filter(|runner| crate::session_scope::can_make_scope(runner));
    #[cfg(not(target_os = "linux"))]
    let runner: Option<PathBuf> = None;
    let mut serve = match runner {
        Some(runner) => {
            let mut scope = cmux_process::Command::new(runner);
            scope.args(["--user", "--scope", "--quiet", "--collect", "--description=Ollama", "--"]);
            scope.arg("/bin/sh");
            scope
        }
        None => cmux_process::Command::new("/bin/sh"),
    };
    serve.args(["-c", SCRIPT]).arg(program).new_session().env_clear();
    if let Some(home) = dirs::home_dir() {
        serve.current_dir(home);
    }
    let chats_tmp = std::env::var_os(crate::agent::session_tmp::SESSION_TMPDIR_ENV);
    for (key, value) in std::env::vars_os() {
        // The chat's temporary folder goes with the chat.
        if server_gets(&key.to_string_lossy()) && chats_tmp.as_ref() != Some(&value) {
            serve.env(key, value);
        }
    }
    if std::env::var_os("OLLAMA_CONTEXT_LENGTH").is_none() {
        serve.env("OLLAMA_CONTEXT_LENGTH", CONTEXT_LENGTH);
    }
    let out = serve.output().map_err(|e| anyhow!("Ollama did not start: {e}"))?;
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse()
        .map_err(|_| anyhow!("Ollama did not start: `ollama serve` could not be run"))
}

/// Starts the Ollama of this machine and waits until it answers: the Mac app when `program` is its
/// CLI (`ollama list` opens it), else `ollama serve`, which outlives this process as the app does.
async fn start(program: &Path, base: &str) -> Result<()> {
    let mut list = tokio::process::Command::new(program);
    list.arg("list").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    list.kill_on_drop(true);
    let _ = tokio::time::timeout(APP_START_TIMEOUT, list.status()).await;
    if running(base).await {
        return Ok(());
    }
    // Elsewhere Ollama is only the app its CLI opens.
    #[cfg(not(unix))]
    bail!("Ollama did not start at {base}: open the Ollama app");
    #[cfg(unix)]
    {
        let server = serve_detached(program)?;
        let deadline = tokio::time::Instant::now() + SERVE_TIMEOUT;
        while tokio::time::Instant::now() < deadline {
            if running(base).await {
                return Ok(());
            }
            if !cmux_process::pid::alive(server) {
                bail!("Ollama did not start: `ollama serve` ended");
            }
            tokio::time::sleep(SERVE_RETRY).await;
        }
        bail!("Ollama did not answer at {base} after it was started")
    }
}

/// Becomes `command`, which keeps this process's id and pipes.
fn become_program(mut command: std::process::Command) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt as _;
        let error = command.exec();
        Err(anyhow!("{} did not start: {error}", command.get_program().to_string_lossy()))
    }
    #[cfg(not(unix))]
    {
        let status = command.status()?;
        if !status.success() {
            bail!("{} ended ({status})", command.get_program().to_string_lossy());
        }
        Ok(())
    }
}

/// `acpmux ollama-agent -- opencode acp`: the harness itself.
pub(crate) async fn run(opencode: &[String]) -> Result<()> {
    let Some((agent, args)) = opencode.split_first() else {
        bail!("name the OpenCode command to run: `ollama-agent -- opencode acp`");
    };
    let env: BTreeMap<String, String> = std::env::vars().collect();
    let probe = env.contains_key(PROBE_ENV);
    let mut found = survey(&env, true).await;
    if !probe && !found.running && !found.key && is_loopback(&found.base) {
        let program = program().ok_or_else(|| anyhow!("Ollama is not installed"))?;
        start(&program, &found.base).await?;
        found = survey(&env, true).await;
    }
    // A probe reports an empty list, which the hub words (`no_provider_refusal`).
    if !probe && !found.ready() {
        bail!(found.refusal());
    }
    let key = crate::opencode_ask::CONFIG_ENV;
    let existing = env.get(key).map(String::as_str);
    let config =
        opencode_config(existing, &found).ok_or_else(|| anyhow!("{key} is not a JSON object"))?;
    let mut command = std::process::Command::new(agent);
    command.args(args).env(key, config).env_remove(PROBE_ENV);
    become_program(command)
}

/// `acpmux ollama-agent login` ([`LOGIN`]).
pub(crate) async fn login() -> Result<()> {
    let env: BTreeMap<String, String> = std::env::vars().collect();
    let program = program().ok_or_else(|| {
        anyhow!("Ollama is not installed: get it from https://ollama.com/download")
    })?;
    let base = server_base(value(&env, "OLLAMA_HOST"));
    if !survey(&env, false).await.running {
        if !is_loopback(&base) {
            bail!("no Ollama answers at {base} (OLLAMA_HOST)");
        }
        println!("Starting Ollama...");
        start(&program, &base).await?;
    }
    println!("Signing in adds Ollama's cloud models. Models you pulled work without an account.");
    let mut command = std::process::Command::new(program);
    command.arg("signin");
    become_program(command)
}

/// The harness check's sign-in, from what the server says in `env`. Asked on its own thread and
/// runtime: the check is a blocking call, and some callers are inside one.
pub(crate) fn auth(env: &BTreeMap<String, String>) -> Option<(Auth, Option<String>)> {
    let ask = || {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().ok()?;
        Some(runtime.block_on(survey(env, false)))
    };
    let found = std::thread::scope(|scope| scope.spawn(ask).join().ok().flatten())?;
    Some(auth_of(&found))
}

/// A model that runs here needs no account, so only a running Ollama with nothing to run is signed
/// out. One that runs local models with no account reads unknown: it is ready to use, and Settings
/// still offers its sign-in, which adds the cloud models. So does one that is not running: signed
/// out refuses Send, and the chat it would refuse is what starts Ollama.
pub(crate) fn auth_of(found: &Survey) -> (Auth, Option<String>) {
    if found.signed_in == Some(true) {
        (Auth::SignedIn, Some("Ollama is signed in to ollama.com".into()))
    } else if found.key {
        (Auth::SignedIn, Some("OLLAMA_API_KEY is set".into()))
    } else if !found.running {
        (Auth::Unknown, Some("Ollama is not running; a chat starts it".into()))
    } else if !found.models.is_empty() {
        (Auth::Unknown, Some("Ollama runs its models here with no account".into()))
    } else {
        (Auth::SignedOut, Some(found.refusal()))
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "ollama_tests.rs"]
mod tests;

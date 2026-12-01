//! The Codex home machine: one of a person's Cloud machines holds their Codex sign-in, and their
//! other Cloud machines ask it for a short-lived access token when no Mac is online to carry one.
//!
//! Leo, 2026-12-01: "as for codecs, can we just do that broker thing?" and, of the sign-in itself,
//! "how do we avoid needing to log in every time in a non-sus way?" A person signs Codex in once,
//! with the device code on one Cloud machine (`codex_device_sign_in.rs`). That machine is their
//! home machine. A second machine of theirs with nothing carried and no sign-in of its own asks
//! the home machine instead of showing a second device step, and starts its Codex on the answer
//! exactly as it starts on the token a Mac carries (`agent_credentials.rs` `CHATGPT_TOKEN`).
//!
//! - **Only the unmodified `codex` talks to the provider.** This daemon never calls a token
//!   endpoint. When the home machine's access token is close to its expiry ([`HOME_MARGIN_SECS`])
//!   the daemon starts that machine's own `codex app-server` and asks it `account/read`; Codex
//!   renews its own sign-in as it does for any start and writes its own `auth.json`
//!   ([`refresh_with_cli`]). The daemon then reads the access token from that file
//!   ([`read_access`]) and nothing else of it.
//! - **The refresh token never leaves the home machine.** An answer carries the access token,
//!   its expiry and the account it names ([`answer`]); the file's other values are not parsed
//!   into anything, and no token is logged, put in an error or shown by `Debug`.
//! - **Same person only.** A request is answered only for a machine this machine's own read of
//!   the hub's book lists as one of this person's ([`run_from`]), over the machine-call circuit
//!   whose handshake proved the asking machine's key (`machine_call_service.rs`). A team-mate's
//!   machine, or one lent from another team, is in no such row and is refused. A team machine
//!   (every member is the same Unix user there) is never a home machine and never asks.
//! - **Never a hang.** The asking machine waits [`ASK_WAIT`] in all, for every candidate at once;
//!   past it, or on any refusal, the start names its own device step as before. A home that just
//!   failed to answer is not asked again for [`RETRY_AFTER`].
//! - **Expiry.** Codex reads its token once per process. A start whose held token has less than
//!   [`ASK_MARGIN_SECS`] left asks for the next one first, and a turn that finds a live agent
//!   on such a token restarts it on the next one before the turn runs (`hub/codex_home.rs`; the
//!   conversation resumes, as after a Mac's refresh). The person does nothing.
//!
//! The setting [`SETTING`] (`schemas/settings/source/codex-home-machine.json`): empty is
//! automatic (the machine that holds the sign-in answers), a machine's name moves it there
//! (only that machine answers, and only it is asked), `off` turns it off on the machine it is
//! set on. Each machine reads its own settings file. Nothing here serves Gemini or Claude.

use std::path::Path;
use std::sync::Mutex as StdMutex;
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

use crate::agent_credentials::{AgentCredential, CHATGPT_TOKEN};
use crate::agent_login::{Agent, Cli, Machine};
use crate::hub::Hub;
use crate::rpc::RpcError;

/// The machine-call method the home machine answers (`machine_call_service.rs`).
pub const METHOD: &str = "codex_home_token";
/// The setting that moves the home machine or turns it off (module docs).
pub const SETTING: &str = "agents.codexHomeMachine";

/// A home machine hands out a token with at least this left, renewing first when it has less.
pub const HOME_MARGIN_SECS: i64 = 10 * 60;
/// An asking machine asks again once its held token has less than this left: under the ten
/// minutes at which a Mac sends its own refresh, so a connected Mac's token is the one used.
pub const ASK_MARGIN_SECS: i64 = 5 * 60;
/// The longest a start waits for the home machine, every candidate asked at once.
// timeout: one round trip on a kept carrier circuit; past it the start names its own device step.
pub const ASK_WAIT: Duration = Duration::from_secs(4);
/// After no home machine answered, how long before the next ask: a start right after does not
/// wait [`ASK_WAIT`] again.
pub const RETRY_AFTER: Duration = Duration::from_secs(10);
/// The longest the home machine's own `codex` gets to renew its sign-in.
// timeout: codex's own start and one call of its own to its sign-in provider.
const REFRESH_WAIT: Duration = Duration::from_secs(20);
/// After the home machine's `codex` failed to renew, how long before it is run again.
const REFRESH_RETRY_AFTER: Duration = Duration::from_secs(60);

/// `data.code` of each refusal.
pub mod reason {
    /// The setting is `off` on the machine that refused.
    pub const OFF: &str = "codex_home.off";
    /// The setting names another machine as the home machine.
    pub const NOT_HOME: &str = "codex_home.not_home";
    /// The asking machine is not one of this person's own.
    pub const NOT_SAME_PERSON: &str = "codex_home.not_same_person";
    /// A team machine: it holds no person's sign-in.
    pub const SHARED: &str = "codex_home.shared_machine";
    /// Codex has no ChatGPT sign-in on this machine.
    pub const NOT_SIGNED_IN: &str = "codex_home.not_signed_in";
    /// The machine's own `codex` could not renew its sign-in.
    pub const REFRESH_FAILED: &str = "codex_home.refresh_failed";
    /// No machine to ask, or none answered in time.
    pub const UNREACHABLE: &str = "codex_home.unreachable";
}

fn refused(code: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"code": code}))
}

/// What [`SETTING`] says on this machine.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum Choice {
    /// Whichever of the person's Cloud machines holds the sign-in.
    #[default]
    Auto,
    /// No token is asked for or handed out here.
    Off,
    /// Only the machine of this name.
    Named(String),
}

impl Choice {
    /// The setting's value: empty or missing is automatic, `off` is off, anything else a name.
    pub fn parse(value: Option<&Value>) -> Self {
        let text = value.and_then(Value::as_str).map(str::trim).unwrap_or_default();
        match text.to_ascii_lowercase().as_str() {
            "" | "auto" | "automatic" => Self::Auto,
            "off" | "none" | "false" => Self::Off,
            _ => Self::Named(text.to_owned()),
        }
    }

    /// Whether the machine the book (or this machine) calls `host` may be the home machine.
    pub fn allows(&self, host: &str) -> bool {
        match self {
            Self::Auto => true,
            Self::Off => false,
            Self::Named(name) => same_host(name, host),
        }
    }
}

/// Two machine names as one: case and a trailing domain apart.
fn same_host(a: &str, b: &str) -> bool {
    let short = |name: &str| name.split('.').next().unwrap_or(name).to_ascii_lowercase();
    !a.is_empty() && (a.eq_ignore_ascii_case(b) || short(a) == short(b))
}

/// [`SETTING`] from this machine's settings file; an unreadable file is automatic.
fn read_choice() -> Choice {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => {
            Choice::parse(crate::user_settings::value(&doc, SETTING).as_ref())
        }
        crate::user_settings::Settings::Missing | crate::user_settings::Settings::Unreadable(_) => {
            Choice::Auto
        }
    }
}

/// A short-lived access token a home machine issued. Its value is in no `Debug` output.
#[derive(Clone, PartialEq, Eq)]
pub struct Issued {
    pub access_token: String,
    /// Unix seconds when it expires (the token's own `exp`).
    pub expires_at: i64,
    /// The ChatGPT account it names.
    pub account: String,
}

impl std::fmt::Debug for Issued {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Issued").field("expires_at", &self.expires_at).finish_non_exhaustive()
    }
}

impl Issued {
    /// The token with what it says of itself, or None when it names no expiry or no account.
    pub fn of(access_token: &str) -> Option<Self> {
        let access_token = access_token.trim();
        Some(Self {
            expires_at: crate::agent_credentials::chatgpt_token_expiry(access_token)?,
            account: crate::agent_credentials::token_account(access_token)?,
            access_token: access_token.to_owned(),
        })
    }

    /// Seconds of life left at `now` (unix seconds); negative once expired.
    pub fn left(&self, now: i64) -> i64 {
        self.expires_at - now
    }

    /// The launch credential a start runs on: the shape a Mac's carried token has.
    pub fn credential(&self) -> Option<AgentCredential> {
        AgentCredential::parse(&json!({"env": {CHATGPT_TOKEN: self.access_token}})).ok()
    }
}

pub fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Seconds left on a held launch credential that is a ChatGPT access token; None for any other.
pub fn held_left(credential: &AgentCredential, now: i64) -> Option<i64> {
    let token = credential.chatgpt_token()?;
    Some(crate::agent_credentials::chatgpt_token_expiry(token).unwrap_or(0) - now)
}

/// The answer a home machine sends: the access token, its expiry and its account. Nothing else
/// of the sign-in has a field here.
pub fn answer(issued: &Issued) -> Value {
    json!({
        "accessToken": issued.access_token,
        "expiresAt": issued.expires_at,
        "account": issued.account,
    })
}

/// A home machine's answer, checked against the token itself; None when it is not one a start
/// can run on (unreadable, expired, or naming no account).
pub fn parse_answer(value: &Value, now: i64) -> Option<Issued> {
    let issued = Issued::of(value.get("accessToken")?.as_str()?)?;
    (issued.left(now) > 0).then_some(issued)
}

/// The access token of Codex's own sign-in file at `path`: only `tokens.access_token` is parsed
/// out, and the bytes read are cleared. None when the file is missing, is a key-only sign-in, or
/// its token names no expiry or account.
pub fn read_access(path: &Path) -> Option<Issued> {
    #[derive(serde::Deserialize)]
    struct Tokens {
        access_token: Option<String>,
    }
    #[derive(serde::Deserialize)]
    struct AuthFile {
        tokens: Option<Tokens>,
    }
    let mut bytes = std::fs::read(path).ok()?;
    let parsed = serde_json::from_slice::<AuthFile>(&bytes).ok();
    bytes.fill(0);
    Issued::of(&parsed?.tokens?.access_token?)
}

/// Have this machine's own `codex` look at its sign-in: `codex app-server`, then `account/read`.
/// Codex renews a sign-in that is close to its expiry on its own; `forced` asks it to renew now
/// (`refreshToken: true`). It writes its own `auth.json`. Ok once it answered.
pub async fn refresh_with_cli(cli: &Cli, forced: bool, wait: Duration) -> Result<(), String> {
    let mut cmd = tokio::process::Command::new(&cli.program);
    cmd.args(&cli.globals)
        .arg("app-server")
        .envs(&cli.env)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let mut child = cmd.spawn().map_err(|e| format!("codex did not start: {e}"))?;
    let mut stdin = child.stdin.take().ok_or("codex has no stdin")?;
    let stdout = child.stdout.take().ok_or("codex has no stdout")?;
    let lines = [
        json!({"id": 0, "method": "initialize", "params": {"clientInfo": {
            "name": "acpmux", "title": "acpmux", "version": env!("CARGO_PKG_VERSION")}}}),
        json!({"method": "initialized"}),
        json!({"id": 1, "method": "account/read", "params": {"refreshToken": forced}}),
    ];
    let answered = tokio::time::timeout(wait, async {
        for line in lines {
            stdin.write_all(format!("{line}\n").as_bytes()).await.map_err(|e| e.to_string())?;
        }
        stdin.flush().await.map_err(|e| e.to_string())?;
        let mut reader = tokio::io::BufReader::new(stdout).lines();
        while let Some(line) = reader.next_line().await.map_err(|e| e.to_string())? {
            let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
            if message.get("id").and_then(Value::as_i64) == Some(1) {
                // Either answer means Codex looked at its sign-in; what it renewed is in its file.
                return Ok(());
            }
        }
        Err("codex ended before it answered".to_owned())
    })
    .await
    .unwrap_or_else(|_| Err("codex did not answer in time".to_owned()));
    drop(stdin);
    let _ = child.start_kill();
    // timeout: a killed child is reaped at once; the bound only keeps a stuck reap from holding the ask.
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    answered
}

/// How an asking machine reaches a home machine. The daemon's is the machine-call circuit
/// ([`CarrierLink`]); tests join two hubs in one process.
#[async_trait::async_trait]
pub trait Link: Send + Sync + 'static {
    /// One [`METHOD`] request to the machine whose hub `daemonId` is `key`.
    async fn ask(&self, hub: &Hub, key: &str, wait: Duration) -> Result<Value, RpcError>;
}

/// The hub carrier's machine-call circuit to the home machine.
pub struct CarrierLink;

#[async_trait::async_trait]
impl Link for CarrierLink {
    async fn ask(&self, hub: &Hub, key: &str, wait: Duration) -> Result<Value, RpcError> {
        crate::machine_call_service::request(hub, key, METHOD, json!({}), wait).await
    }
}

/// A hub's home-machine state: nothing of it is saved, and it holds no token.
#[derive(Default)]
pub struct State {
    /// One renewal at a time on a home machine, and when the last one failed.
    renewing: tokio::sync::Mutex<Option<Instant>>,
    /// When no home machine last answered this machine's ask.
    unanswered: StdMutex<Option<Instant>>,
    /// When each session last took a token: the restart that follows asks for no second one.
    taken: StdMutex<std::collections::HashMap<String, Instant>>,
    /// Tests: the setting, Codex's CLI, and the way to the other hub.
    choice: StdMutex<Option<Choice>>,
    cli: StdMutex<Option<Cli>>,
    link: StdMutex<Option<std::sync::Arc<dyn Link>>>,
}

impl State {
    pub fn choice(&self) -> Choice {
        self.choice.lock().unwrap_or_else(|e| e.into_inner()).clone().unwrap_or_else(read_choice)
    }

    /// Replace what the settings file says (tests, two hubs in one process).
    pub fn set_choice(&self, choice: Choice) {
        *self.choice.lock().unwrap_or_else(|e| e.into_inner()) = Some(choice);
    }

    /// Replace the machine's Codex CLI (tests: a stand-in for the unmodified `codex`).
    pub fn set_cli(&self, cli: Cli) {
        *self.cli.lock().unwrap_or_else(|e| e.into_inner()) = Some(cli);
    }

    /// Replace the way to the home machine (tests).
    pub fn set_link(&self, link: std::sync::Arc<dyn Link>) {
        *self.link.lock().unwrap_or_else(|e| e.into_inner()) = Some(link);
        *self.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    fn link(&self) -> std::sync::Arc<dyn Link> {
        let set = self.link.lock().unwrap_or_else(|e| e.into_inner()).clone();
        set.unwrap_or_else(|| std::sync::Arc::new(CarrierLink))
    }

    /// Session `id` just took a token: its next start within [`RETRY_AFTER`] asks for no other.
    pub(crate) fn took(&self, id: &str) {
        let mut taken = self.taken.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        taken.retain(|_, at| now.duration_since(*at) < RETRY_AFTER);
        taken.insert(id.to_owned(), now);
    }

    /// Whether session `id` took its token within [`RETRY_AFTER`].
    pub(crate) fn just_taken(&self, id: &str) -> bool {
        let taken = self.taken.lock().unwrap_or_else(|e| e.into_inner());
        taken.get(id).is_some_and(|at| at.elapsed() < RETRY_AFTER)
    }

    /// This machine's current Codex access token, renewed by its own `codex` first when it has
    /// under [`HOME_MARGIN_SECS`] left. One renewal at a time; a renewal that failed is not run
    /// again for [`REFRESH_RETRY_AFTER`], and a token that is still good is handed out meanwhile.
    pub async fn issue(&self, cli: &Cli, store: &Path) -> Result<Issued, RpcError> {
        let file = store.join("auth.json");
        let signed_out = || {
            refused(
                reason::NOT_SIGNED_IN,
                "Codex has no ChatGPT sign-in on that machine: sign Codex in there once",
            )
        };
        let mut failed = self.renewing.lock().await;
        let mut issued = read_access(&file).ok_or_else(signed_out)?;
        if issued.left(now_secs()) >= HOME_MARGIN_SECS {
            return Ok(issued);
        }
        let waiting = (*failed).is_some_and(|at| at.elapsed() < REFRESH_RETRY_AFTER);
        if !waiting {
            let before = issued.clone();
            for forced in [false, true] {
                if let Err(error) = refresh_with_cli(cli, forced, REFRESH_WAIT).await {
                    tracing::warn!(%error, forced, code = "codex_home.cli_refresh", "codex home: this machine's codex did not answer its account read");
                }
                issued = read_access(&file).ok_or_else(signed_out)?;
                // Codex renewed (whatever life the new token has), or the token is good again:
                // done. Only a token Codex left as it was is asked for again, once, by name.
                if issued != before || issued.left(now_secs()) >= HOME_MARGIN_SECS {
                    break;
                }
            }
            *failed = (issued == before).then(Instant::now);
        }
        if issued.left(now_secs()) <= 0 {
            return Err(refused(
                reason::REFRESH_FAILED,
                "that machine's Codex could not renew its sign-in: open Codex there once",
            ));
        }
        Ok(issued)
    }
}

/// The machine's own Codex CLI and where it keeps its sign-in.
async fn machine_cli(hub: &Hub) -> Option<Cli> {
    if let Some(cli) = hub.codex_home.cli.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return Some(cli);
    }
    let cfg = hub.config.read().await;
    crate::server::codex_cli(&cfg)
}

fn machine(hub: &Hub) -> Machine {
    Machine { root: hub.vm_marker_root(), home: dirs::home_dir().unwrap_or_default() }
}

/// Whether this machine may answer [`METHOD`] at all: what lets a machine-call circuit open
/// without the control grant (`machine_call_service.rs`). Each request is still judged
/// ([`run_from`]).
pub async fn serves(hub: &Hub) -> bool {
    !cfg!(target_os = "macos") && hub.codex_home.choice() != Choice::Off && !machine(hub).shared()
}

/// Answer [`METHOD`] for the machine whose hub `daemonId` is `from`, the key its circuit's
/// handshake proved (never anything the request says): this machine's Codex access token, when
/// the asker is one of this person's own machines and this machine is their home machine.
pub async fn run_from(hub: &Hub, from: &str) -> Result<Value, RpcError> {
    let same_person = || {
        refused(
            reason::NOT_SAME_PERSON,
            "a home machine shares its Codex sign-in only with its own person's machines",
        )
    };
    if from.is_empty() {
        return Err(same_person());
    }
    let asker = hub.mesh_book_machine_fresh(from).await.ok_or_else(same_person)?;
    // A Mac keeps its sign-in for its own carry (`agent_credentials.rs`); it is no home machine.
    if cfg!(target_os = "macos") {
        return Err(refused(
            reason::NOT_HOME,
            "a Mac carries its own sign-in; it is no home machine",
        ));
    }
    if machine(hub).shared() {
        return Err(refused(
            reason::SHARED,
            "a team machine holds no person's Codex sign-in to share",
        ));
    }
    match hub.codex_home.choice() {
        Choice::Off => {
            return Err(refused(reason::OFF, format!("{SETTING} is off on that machine")));
        }
        Choice::Named(name) if !same_host(&name, &crate::hand::pair::hostname()) => {
            return Err(refused(
                reason::NOT_HOME,
                format!("{SETTING} names {name} as the home machine, not that machine"),
            ));
        }
        Choice::Named(_) | Choice::Auto => {}
    }
    let cli = machine_cli(hub)
        .await
        .ok_or_else(|| refused(reason::NOT_SIGNED_IN, "Codex is not installed on that machine"))?;
    let store = cli.store(Agent::Codex);
    let issued = hub.codex_home.issue(&cli, &store).await.inspect_err(|e| {
        tracing::info!(%asker, error = %e.message, code = "codex_home.refused", "codex home: no token for this person's other machine");
    })?;
    tracing::info!(%asker, expires_at = issued.expires_at, code = "codex_home.issued", "codex home: a short-lived access token went to this person's other machine");
    Ok(answer(&issued))
}

impl Hub {
    /// One short-lived Codex access token from this person's home machine: every candidate the
    /// book lists (the one the setting names, when it names one) is asked at once, the first
    /// good answer wins, and the whole ask ends within [`ASK_WAIT`]. Err is the reason code.
    pub(crate) async fn codex_home_token(&self) -> Result<Issued, &'static str> {
        let state = &self.codex_home;
        let choice = state.choice();
        if choice == Choice::Off {
            return Err(reason::OFF);
        }
        if machine(self).shared() {
            return Err(reason::SHARED);
        }
        let recently =
            |at: &Option<Instant>| at.is_some_and(|at: Instant| at.elapsed() < RETRY_AFTER);
        if recently(&state.unanswered.lock().unwrap_or_else(|e| e.into_inner())) {
            return Err(reason::UNREACHABLE);
        }
        let mut machines = self.mesh_book_machines();
        machines.retain(|(_, host)| choice.allows(host));
        let link = state.link();
        let now = now_secs();
        let asks = machines.iter().map(|(key, host)| {
            let link = link.clone();
            Box::pin(async move {
                let answered = link.ask(self, key, ASK_WAIT).await.map_err(|e| {
                    let code = e.data.as_ref().and_then(|d| d.get("code")).and_then(Value::as_str);
                    tracing::debug!(%host, code = code.unwrap_or("none"), "codex home: this machine gave no token");
                })?;
                parse_answer(&answered, now).ok_or(())
            })
        });
        let asks: Vec<_> = asks.collect();
        let won = if asks.is_empty() {
            None
        } else {
            tokio::time::timeout(ASK_WAIT, futures::future::select_ok(asks))
                .await
                .ok()
                .and_then(Result::ok)
                .map(|(issued, _)| issued)
        };
        match won {
            Some(issued) => Ok(issued),
            None => {
                *state.unanswered.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
                Err(reason::UNREACHABLE)
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "codex_home_tests.rs"]
mod tests;

//! `_acpmux/account/sign_in|sign_in.finish|sign_in.cancel|switch|remove|sign_out|readiness`: one
//! provider-neutral
//! sign-in for every account a person has here (Leo, 2026-11-22: "we likewise want gh auth or
//! device stuff to be much more convienient ui/ux wise. it's similar to the chatgpt device with
//! the code login thing. we want that for anywhere and everywhere we have codex stuff, and
//! extremely convieniently tightly integrated claude stuff ... this is simply logins, done
//! righr.").
//!
//! - `sign_in {account}` signs a listed account (`_acpmux/accounts`) in, in its own home;
//!   `sign_in {family, name?}` adds another one of `codex`, `claude` or `github`;
//!   `sign_in {family: "antigravity"}` runs Antigravity's own Google sign-in (`agy acp --login`,
//!   its one login, no account home: the page shows a code the person pastes into
//!   `sign_in.finish`). OpenCode signs in with a key only (`_acpmux/agent_login/api_key`), so a
//!   start for it is `unsupported`. A Codex or
//!   Claude add takes the id, name and home the Mac's Settings picks
//!   (`SettingsHarnesses+Accounts.swift` `newAccount`: `<family>-<n>`, `ChatGPT <n>` /
//!   `Claude <n>`, `~/.cmux/accounts/<id>`, a shadow home for Codex) and lists its route only
//!   once the sign-in succeeded: a cancelled, failed or expired add lists nothing and removes
//!   only the home it made. GitHub runs gh's own device flow (`agent_login::github`).
//!   The start answers `pageHosts` too: the hosts its page is still the sign-in's own on
//!   (`agent_login::parse::page_hosts`). The app that opened the page in a tab closes that tab
//!   when the sign-in is cancelled, finishes or expires, only while it shows one of them.
//!   `flow: "browser"` with Codex runs `codex login` (Sign in with ChatGPT: its localhost
//!   listener and PKCE) and answers `autoUrl` + `callbackPort` with no `userCode`; without it
//!   Codex takes its device code.
//! - `sign_in.finish {loginId, code?}` waits for it (Claude takes the pasted code);
//!   `sign_in.cancel {loginId}` stops it.
//! - `switch {account}`: Codex and Claude make it their family's default (a built-in login:
//!   no binding); GitHub runs `gh auth switch`. `remove {account}`: Codex and Claude do what
//!   `_acpmux/route/remove` does (built-ins refused); GitHub runs `gh auth logout`.
//! - `sign_out {account}`: the CLI's own logout in the account's home (`codex logout`,
//!   `claude auth logout`, as the Mac's Settings `accountSignOut`; built-in logins too), and
//!   the row stays, signed out; GitHub runs `gh auth logout` (as `remove`).
//! - `readiness {families?}`: `{providers: [{family, state, ways, account?, label?}]}`, for
//!   onboarding: `github`, `codex`, `claude` in that order (the first-run Agents step), or the
//!   `families` asked for, in [`READINESS_FAMILIES`]' order, which adds `antigravity` and
//!   `opencode` (Meet Chief's harness step); an unknown name is skipped. `state` is `notInstalled` (its CLI is not found, the check `sign_in` refuses
//!   with), `signInRequired`, or `ready`: for Codex, Claude and GitHub a signed-in, enabled
//!   account (`account` is the default one's id, else the first's, and `label` its email or
//!   login); for Antigravity and OpenCode, which keep one login and list no accounts, their own
//!   store as `agent_login` reads it (Antigravity's Google token or a Gemini key; OpenCode's
//!   `auth.json`), with no `account` or `label`. A store that cannot be read counts as not signed
//!   in. `ways`: how the family signs in, best first ([`SIGN_IN_WAYS`]).
//!
//! Who may ask: exactly who may run an agent's sign-in here (`agent_login::allowed`, one rule for
//! both): this machine's unix socket and its app, and the owner's own peer daemon (the person's
//! Mac, forwarding its card for a Cloud or remote machine's chat: `vm_boundary::owner`), so a
//! Cloud or remote machine signs GitHub, Codex or Claude in there with the same device card
//! (Leo, 2026-11-22: "if we host the browser and the app at the same time and the cloud
//! product... theres no reason for us not only to be able to have s*** side by side opened where
//! it's convienient"). Never a Web client, a paired device, a teammate on a team machine, or a
//! peer forwarding for one of them (`REMOTE_REFUSED`); a team machine itself refuses every own
//! sign-in (`shared_machine`, `Machine::refuse_shared`). A request that names a chat
//! (`sessionId`) was forwarded to the chat's machine before it got here; one whose chat is not
//! here is refused (`unknown_session`), never run on this machine in its place. The caller names
//! an account or a family only:
//! every program, path and variable comes from this daemon. Nothing here logs, traces or
//! answers a code beyond `userCode` in the start reply, or any token.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex as StdMutex, OnceLock};

use serde_json::{Value, json};

use super::agent_login::{REMOTE_REFUSED, cli_for, error, machine};
use super::{Conn, ConnAuth, Origin};
use crate::agent_login::{self as login, Agent, Cli, LoginError, github, reason};
use crate::hub::Hub;
use crate::routes::{self, RouteFile};
use crate::rpc::{RpcError, method};

#[cfg(all(test, acpmux_tests_server))]
mod tests;

/// `_acpmux/accounts/state` and `_acpmux/accounts/models`, and the lifecycle record every
/// method here writes (`account_lifecycle.rs`).
pub(super) mod state;

/// Sign-ins and sign-outs made outside cmux, pushed as account changes.
pub(super) mod watch;

use crate::account_lifecycle::{Event as LifeEvent, SignIn as LifeSignIn};

/// The methods `handle` answers.
pub(super) const METHODS: &[&str] = &[
    method::MUX_ACCOUNT_SIGN_IN,
    method::MUX_ACCOUNT_SIGN_IN_FINISH,
    method::MUX_ACCOUNT_SIGN_IN_CANCEL,
    method::MUX_ACCOUNT_SWITCH,
    method::MUX_ACCOUNT_REMOVE,
    method::MUX_ACCOUNT_SIGN_OUT,
    method::MUX_ACCOUNT_READINESS,
    method::MUX_ACCOUNTS_STATE,
    method::MUX_ACCOUNTS_MODELS,
    method::MUX_CHAT_SELECT,
];

/// The families `readiness` can answer for, in its order, and their CLIs. With no `families`
/// asked for it answers the first [`DEFAULT_READINESS`].
pub const READINESS_FAMILIES: [(&str, Agent); 5] = [
    ("github", Agent::Github),
    ("codex", Agent::Codex),
    ("claude", Agent::Claude),
    ("antigravity", Agent::Antigravity),
    ("opencode", Agent::OpenCode),
];

/// How many of [`READINESS_FAMILIES`] a `readiness` with no `families` answers (the first-run
/// Agents step's three).
pub const DEFAULT_READINESS: usize = 3;

/// The families a `readiness` with `params` answers, in [`READINESS_FAMILIES`]' order.
pub fn readiness_families(params: &Value) -> Vec<(&'static str, Agent)> {
    match params.get("families").and_then(Value::as_array) {
        None => READINESS_FAMILIES[..DEFAULT_READINESS].to_vec(),
        Some(asked) => READINESS_FAMILIES
            .into_iter()
            .filter(|(f, _)| asked.iter().any(|a| a.as_str() == Some(*f)))
            .collect(),
    }
}

/// How each `readiness` family signs in, best first: `browser` (its own page), `device` (a code
/// typed on the provider's page), `token` (Claude's `claude setup-token`), `key` (an API key).
/// Codex's browser sign-in comes first: an organization often turns its device codes off.
pub const SIGN_IN_WAYS: [(&str, &[&str]); 5] = [
    ("github", &["device"]),
    ("codex", &["browser", "device", "key"]),
    ("claude", &["browser", "token", "key"]),
    ("antigravity", &["browser", "key"]),
    ("opencode", &["key"]),
];

/// `family`'s sign-in ways ([`SIGN_IN_WAYS`]); none for a family it does not name.
pub fn ways(family: &str) -> &'static [&'static str] {
    SIGN_IN_WAYS.iter().find(|(f, _)| *f == family).map_or(&[], |(_, w)| w)
}

/// The id prefix of a GitHub account row (`github:<login>`).
pub const GITHUB_PREFIX: &str = "github:";
/// The longest typed name kept (the Mac's picker keeps as many).
pub const NAME_MAX: usize = 128;

/// Whether a connection of `origin` that presented `auth` may ask (module docs): the agent
/// sign-in's own owner rule, not a second policy.
pub fn allowed(origin: Origin, auth: ConnAuth, params: &Value) -> bool {
    super::agent_login::allowed(origin, auth, params)
}

fn refused() -> RpcError {
    RpcError::new(
        -32000,
        "accounts sign in only from this machine, its cmux app, or its owner's own machine",
    )
    .with_data(json!({"reason": REMOTE_REFUSED}))
}

fn unknown(id: &str) -> LoginError {
    LoginError::new(reason::UNKNOWN_ACCOUNT, format!("no account {id:?} here"))
}

/// What a `sign_in`, `switch` or `remove` names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    /// A Codex or Claude account the accounts list has. `home`: its own folder (none for the
    /// CLI's own login, which signs in where the CLI keeps it); `builtin`: that own login.
    Listed { id: String, family: String, home: Option<PathBuf>, builtin: bool },
    /// A GitHub account of gh's (`github:<login>`).
    Github { login: String },
}

/// The account `id` names among `accounts` (the `_acpmux/accounts` rows): a GitHub id by its
/// shape, any other only when listed as a login (an API-key route is no sign-in).
pub fn resolve(id: &str, accounts: &[Value]) -> Result<Target, LoginError> {
    if let Some(login) = id.strip_prefix(GITHUB_PREFIX) {
        if !github::login_shaped(login) {
            return Err(unknown(id));
        }
        return Ok(Target::Github { login: login.to_owned() });
    }
    let row = accounts.iter().find(|a| field(a, "id") == Some(id)).ok_or_else(|| unknown(id))?;
    let family = field(row, "family").unwrap_or_default();
    if !matches!(family, "codex" | "claude") {
        return Err(unknown(id));
    }
    if flag(row, "key") {
        return Err(LoginError::new(
            reason::UNSUPPORTED,
            format!("{id} is an API key, not a sign-in: edit its key instead"),
        ));
    }
    Ok(Target::Listed {
        id: id.to_owned(),
        family: family.to_owned(),
        home: field(row, "home").map(PathBuf::from),
        builtin: flag(row, "builtin"),
    })
}

/// The id and name a new account of `family` gets, as the Mac's picker picks them
/// (`newAccount`): the first `n` from max(2, that family's count + 1) whose id `<family>-<n>`
/// and name `<Base> <n>` are both free, also skipping an id `taken` says is in use (an add in
/// progress, or a folder `~/.cmux/accounts/<id>` already there). A typed name, trimmed, is kept
/// to its first [`NAME_MAX`] characters.
pub fn new_account(
    family: &str,
    accounts: &[Value],
    typed: Option<&str>,
    taken: impl Fn(&str) -> bool,
) -> (String, String) {
    let ids: std::collections::HashSet<&str> =
        accounts.iter().filter_map(|a| field(a, "id")).collect();
    let names: std::collections::HashSet<&str> =
        accounts.iter().filter_map(|a| field(a, "name")).collect();
    let base = match family {
        "codex" => "ChatGPT",
        "claude" => "Claude",
        other => other,
    };
    let mut n = accounts
        .iter()
        .filter(|a| field(a, "family") == Some(family))
        .count()
        .saturating_add(1)
        .max(2);
    loop {
        let id = format!("{family}-{n}");
        let name = format!("{base} {n}");
        if !ids.contains(id.as_str()) && !names.contains(name.as_str()) && !taken(&id) {
            let typed = typed.map(str::trim).filter(|t| !t.is_empty());
            let name = typed.map(|t| t.chars().take(NAME_MAX).collect()).unwrap_or(name);
            return (id, name);
        }
        n = n.saturating_add(1);
    }
}

/// The folder a new account's login lives in: `<home>/.cmux/accounts/<id>`.
pub fn account_home(user_home: &Path, id: &str) -> PathBuf {
    user_home.join(".cmux/accounts").join(id)
}

/// The route a new Codex or Claude account writes once signed in (the Mac's `route/add` params).
pub fn add_file(family: &str, name: &str, home: &Path) -> Result<RouteFile, RpcError> {
    let mut params = json!({
        "name": name,
        "kind": "direct-subscription",
        "families": [family],
        "accountHome": home.display().to_string(),
    });
    if family == "codex"
        && let Some(obj) = params.as_object_mut()
    {
        obj.insert("shadow".into(), json!(true));
    }
    routes::file_from_json(&params).map_err(|e| crate::hub::route_error(&e))
}

/// A new account's home made ready for its sign-in: whether this made the folder (only then is
/// it removed again, [`drop_home`]).
pub fn make_home(file: &RouteFile) -> Result<bool, RpcError> {
    let made = file.account_home.as_deref().is_some_and(|h| !Path::new(h).exists());
    crate::route_account::prepare(file).map_err(|e| crate::hub::route_error(&e))?;
    Ok(made)
}

/// Removes a home an add made, unless a sign-in landed in it after all. Links in it (a Codex
/// shadow's) are removed, never what they point at.
pub fn drop_home(agent: Agent, home: &Path, made: bool) {
    if !made || login::signed_in_at(agent, home) {
        return;
    }
    if let Err(e) = crate::home_fs::remove_dir_all(home)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        tracing::warn!(home = %home.display(), error = %e, "account sign-in: remove the home it made");
    }
}

/// A new Codex or Claude account that is listed only once signed in.
#[derive(Debug, Clone)]
pub struct Add {
    pub id: String,
    pub file: RouteFile,
    pub home: PathBuf,
    /// This add made `home`.
    pub made: bool,
}

/// A sign-in this family started.
struct Pending {
    agent: Agent,
    /// The listed account (none: a GitHub add, whose login gh learns at the approve).
    account: Option<String>,
    /// A route-backed account's id (`login_changed`'s route).
    route: Option<String>,
    add: Option<Add>,
    /// A finish is waiting on it: a cancel only stops the CLI, and that finish cleans up.
    busy: bool,
}

fn pending() -> &'static StdMutex<HashMap<String, Pending>> {
    static PENDING: OnceLock<StdMutex<HashMap<String, Pending>>> = OnceLock::new();
    PENDING.get_or_init(Default::default)
}

fn lock_pending() -> std::sync::MutexGuard<'static, HashMap<String, Pending>> {
    pending().lock().unwrap_or_else(|e| e.into_inner())
}

/// Whether an add in progress holds `id`.
fn adding(id: &str) -> bool {
    lock_pending().values().any(|p| p.add.as_ref().is_some_and(|a| a.id == id))
}

/// Ends an add that will not be listed: its home goes if it made it.
fn abandon(p: Pending) {
    if let Some(add) = p.add {
        drop_home(p.agent, &add.home, add.made);
    }
}

fn text<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str).filter(|v| !v.is_empty())
}

fn need<'a>(params: &'a Value, key: &str) -> Result<&'a str, RpcError> {
    text(params, key).ok_or_else(|| RpcError::invalid_params(format!("{key} is required")))
}

/// The accounts list (`_acpmux/accounts` without GitHub's rows).
async fn accounts(hub: &Hub) -> Result<Vec<Value>, RpcError> {
    let (dir, state) = routes::places(&*hub.config.read().await);
    tokio::task::spawn_blocking(move || {
        super::accounts::list(dir.as_deref(), &state, &routes::bindings(&state))
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))
}

/// How this daemon runs `agent`'s CLI (`server/agent_login.rs` `cli_for`, no chat).
async fn cli(hub: &Hub, agent: Agent) -> Result<Cli, RpcError> {
    let cfg = hub.config.read().await;
    cli_for(&cfg, agent, None).ok_or_else(|| {
        error(match agent {
            Agent::Github => LoginError::new(
                reason::NOT_INSTALLED,
                "gh (GitHub CLI) is not installed on this machine",
            ),
            _ => LoginError::new(
                reason::CLI_MISSING,
                format!("{} is not installed on this machine", agent.name()),
            ),
        })
    })
}

fn agent_of(family: &str) -> Option<Agent> {
    match family {
        "codex" => Some(Agent::Codex),
        "claude" => Some(Agent::Claude),
        "github" => Some(Agent::Github),
        "antigravity" => Some(Agent::Antigravity),
        "opencode" => Some(Agent::OpenCode),
        _ => None,
    }
}

/// An agent that keeps one login of its own and lists no accounts: a sign-in names its family
/// and adds no account home (GitHub's add names its login only at finish).
fn one_login(agent: Agent) -> bool {
    matches!(agent, Agent::Github | Agent::Antigravity | Agent::OpenCode)
}

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if !allowed(conn.origin, conn.auth, params) {
        return Err(refused());
    }
    // A named chat this daemon does not have (module docs); a cancel stops a sign-in by its id.
    if m != method::MUX_ACCOUNT_SIGN_IN_CANCEL
        && let Some(key) = text(params, "sessionId")
        && hub.resolve(key).is_err()
    {
        return Err(error(LoginError::new(
            reason::UNKNOWN_SESSION,
            format!("no chat {key:?} here: open the chat again"),
        )));
    }
    match m {
        method::MUX_ACCOUNT_SIGN_IN => sign_in(hub, params).await,
        method::MUX_ACCOUNT_SIGN_IN_FINISH => finish(hub, params).await,
        method::MUX_ACCOUNT_SIGN_IN_CANCEL => {
            let id = need(params, "loginId")?;
            let cancelled = cancel(id);
            end_life(hub, id).await;
            Ok(json!({"cancelled": cancelled}))
        }
        method::MUX_ACCOUNT_SWITCH => switch(hub, need(params, "account")?).await,
        method::MUX_ACCOUNT_REMOVE => remove(hub, need(params, "account")?).await,
        method::MUX_ACCOUNT_SIGN_OUT => sign_out(hub, need(params, "account")?).await,
        method::MUX_ACCOUNT_READINESS => readiness(hub, params).await,
        method::MUX_ACCOUNTS_STATE => state::state(hub, params).await,
        method::MUX_ACCOUNTS_MODELS => state::models(hub, params).await,
        method::MUX_CHAT_SELECT => {
            state::select(hub, conn.origin == super::Origin::LocalApp, params).await
        }
        other => Err(RpcError::method_not_found(other)),
    }
}

async fn sign_in(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let (agent, account, route, home, add) = match (text(params, "account"), text(params, "family"))
    {
        (Some(_), Some(_)) => {
            return Err(RpcError::invalid_params("name an account or a family, not both"));
        }
        (None, None) => return Err(RpcError::invalid_params("account or family is required")),
        (Some(id), None) => {
            if text(params, "name").is_some() {
                return Err(RpcError::invalid_params("name is for adding an account (family)"));
            }
            let listed = accounts(hub).await?;
            match resolve(id, &listed).map_err(error)? {
                Target::Github { login } => {
                    (Agent::Github, Some(format!("{GITHUB_PREFIX}{login}")), None, None, None)
                }
                Target::Listed { id, family, home, builtin } => {
                    let agent = agent_of(&family).ok_or_else(|| error(unknown(&id)))?;
                    let route = (!builtin).then(|| id.clone());
                    (agent, Some(id), route, home, None)
                }
            }
        }
        (None, Some(family)) => {
            let agent = agent_of(family).ok_or_else(|| {
                error(LoginError::new(
                    reason::UNSUPPORTED_AGENT,
                    format!(
                        "family must be \"codex\", \"claude\", \"github\" or \"antigravity\", not {family:?}"
                    ),
                ))
            })?;
            // A key-only agent (OpenCode) has no sign-in page: say so before looking for its CLI.
            if !agent.signs_in_by_link() {
                return Err(error(LoginError::new(
                    reason::UNSUPPORTED,
                    format!(
                        "{} signs in with an API key: send it to _acpmux/agent_login/api_key",
                        agent.name()
                    ),
                )));
            }
            if one_login(agent) {
                (agent, None, None, None, None)
            } else {
                let listed = accounts(hub).await?;
                let user_home = dirs::home_dir()
                    .ok_or_else(|| RpcError::internal("no home folder for a new account"))?;
                let (id, name) = new_account(family, &listed, text(params, "name"), |id| {
                    adding(id) || account_home(&user_home, id).exists()
                });
                let home = account_home(&user_home, &id);
                let file = add_file(family, &name, &home)?;
                let made = {
                    let file = file.clone();
                    tokio::task::spawn_blocking(move || make_home(&file))
                        .await
                        .map_err(|e| RpcError::internal(e.to_string()))??
                };
                let add = Add { id: id.clone(), file, home: home.clone(), made };
                (agent, Some(id.clone()), Some(id), Some(home), Some(add))
            }
        }
    };
    // The lifecycle's name of this sign-in's account: a listed or added account's id, else the
    // family (a one-login agent, a GitHub add).
    let life_id = account.clone().unwrap_or_else(|| agent.name().to_owned());
    let life_family = agent.name().to_owned();
    let life_files = match &add {
        Some(_) => false,
        None => accounts(hub).await.map(|rows| files_signed_in(&rows, &life_id)).unwrap_or(false),
    };
    let failed = |e: &RpcError| LifeEvent::SignInFailed {
        reason: e
            .data
            .as_ref()
            .and_then(|d| d.get("reason"))
            .and_then(Value::as_str)
            .unwrap_or("failed")
            .to_owned(),
        message: e.message.clone(),
    };
    let cli = match cli(hub, agent).await {
        Ok(cli) => cli,
        Err(e) => {
            if let Some(add) = &add {
                drop_home(agent, &add.home, add.made);
            }
            state::note(hub, &life_id, &life_family, failed(&e), life_files);
            return Err(e);
        }
    };
    // `flow: "browser"`: Codex's own Sign in with ChatGPT (`agent_login::Flow::Browser`).
    let flow = match text(params, "flow") {
        Some("browser") => login::Flow::Browser,
        _ => login::Flow::Default,
    };
    let started =
        match login::start_in_flow(&machine(hub), &cli, agent, home.as_deref(), None, flow).await {
            Ok(s) => s,
            Err(e) => {
                if let Some(add) = &add {
                    drop_home(agent, &add.home, add.made);
                }
                let e = error(e);
                state::note(hub, &life_id, &life_family, failed(&e), life_files);
                return Err(e);
            }
        };
    state::note(
        hub,
        &life_id,
        &life_family,
        LifeEvent::SignInStarted(LifeSignIn {
            login_id: started.login_id.clone(),
            url: started.url.clone(),
            user_code: started.user_code.clone(),
            auto_url: started.auto_url.clone(),
            needs_code: started.needs_code,
            expires_at_ms: started.expires_at_ms,
        }),
        life_files,
    );
    let added = add.is_some();
    let login_id = started.login_id.clone();
    lock_pending().insert(
        login_id.clone(),
        Pending { agent, account: account.clone(), route, add, busy: false },
    );
    // An add nobody finished or cancelled: its home goes with the sign-in's expiry.
    let expiry_hub = hub.clone();
    let _expiry = hub.scope.spawn_until_cancelled("account-sign-in-expiry", async move {
        tokio::time::sleep(login::EXPIRY.saturating_add(std::time::Duration::from_secs(5))).await;
        let stale = {
            let mut table = lock_pending();
            match table.get(&login_id) {
                Some(p) if !p.busy && !login::running(&login_id) => table.remove(&login_id),
                _ => None,
            }
        };
        if let Some(p) = stale {
            abandon(p);
            // Nobody finished it: the account shows what its files say again.
            end_life(&expiry_hub, &login_id).await;
        }
    });
    // A GitHub add has no login until gh names it at finish: until then its account is the
    // family (`github`), and finish answers the `github:<login>` it signed in.
    let shown = account.clone().unwrap_or_else(|| agent.name().to_owned());
    // The hosts the app may still close this sign-in's own tab on once it ended.
    let page_hosts = login::parse::page_hosts(agent, &started.url);
    let mut reply = json!({
        "account": shown,
        "loginId": started.login_id,
        "url": started.url,
        "pageHosts": page_hosts,
        "needsCode": started.needs_code,
        "expiresAtMs": started.expires_at_ms,
        "added": added,
    });
    if let Some(obj) = reply.as_object_mut() {
        if let Some(code) = started.user_code {
            obj.insert("userCode".into(), json!(code));
        }
        if let (Some(url), Some(port)) = (started.auto_url, started.callback_port) {
            obj.insert("autoUrl".into(), json!(url));
            obj.insert("callbackPort".into(), json!(port));
        }
        if started.opens_itself {
            obj.insert("opensItself".into(), json!(true));
        }
    }
    Ok(reply)
}

/// Records that sign-in `login_id` ended with nobody finishing it (cancelled or expired), on the
/// account the lifecycle has it for.
async fn end_life(hub: &Hub, login_id: &str) {
    let registry = crate::account_lifecycle::Registry::global();
    if let Some((account, family)) = registry.account_of_login(login_id) {
        let files =
            accounts(hub).await.map(|rows| files_signed_in(&rows, &account)).unwrap_or(false);
        state::note(hub, &account, &family, LifeEvent::SignInEnded, files);
    }
}

/// Stops sign-in `login_id` and drops what its add made. Whether one was running.
pub fn cancel(login_id: &str) -> bool {
    let taken = {
        let mut table = lock_pending();
        match table.get(login_id) {
            // A finish waits on it: stopping the CLI ends that finish, which cleans up.
            Some(p) if p.busy => None,
            Some(_) => table.remove(login_id),
            None => None,
        }
    };
    let stopped = login::cancel(login_id);
    let had = taken.is_some();
    if let Some(p) = taken {
        abandon(p);
    }
    had || stopped
}

async fn finish(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let login_id = need(params, "loginId")?.to_owned();
    {
        let mut table = lock_pending();
        let Some(p) = table.get_mut(&login_id) else {
            return Err(error(LoginError::new(
                reason::UNKNOWN_LOGIN,
                "no account sign-in with that id is running here: start again",
            )));
        };
        if p.busy {
            return Err(error(LoginError::new(reason::BUSY, "this sign-in is already finishing")));
        }
        p.busy = true;
    }
    let code = params.get("code").and_then(Value::as_str);
    let done = login::finish(&login_id, code, None).await;
    // A finish refused before it waited (no code for Claude): the sign-in still runs.
    if done.is_err() && login::running(&login_id) {
        if let Some(p) = lock_pending().get_mut(&login_id) {
            p.busy = false;
        }
        return Err(error(done.err().unwrap_or_else(|| unknown(&login_id))));
    }
    let Some(p) = lock_pending().remove(&login_id) else {
        return Err(error(LoginError::new(reason::UNKNOWN_LOGIN, "the sign-in ended")));
    };
    let life_id = p.account.clone().unwrap_or_else(|| p.agent.name().to_owned());
    let life_family = p.agent.name();
    let done = match done {
        Ok(done) if done.signed_in => done,
        Ok(_) => {
            let account = p.add.is_none().then(|| p.account.clone()).flatten();
            abandon(p);
            let failed = LifeEvent::SignInFailed {
                reason: "notSignedIn".into(),
                message: "the sign-in ended without signing in".into(),
            };
            state::note(hub, &life_id, life_family, failed, false);
            return Ok(json!({"signedIn": false, "account": account}));
        }
        Err(e) => {
            abandon(p);
            let failed =
                LifeEvent::SignInFailed { reason: e.reason.to_owned(), message: e.message.clone() };
            state::note(hub, &life_id, life_family, failed, false);
            return Err(error(e));
        }
    };
    // Whether git on this machine now uses the GitHub sign-in (GitHub only).
    let mut git = None;
    let account = match (&p.add, p.agent) {
        (Some(add), _) => {
            let (dir, _) = routes::places(&*hub.config.read().await);
            let (id, file) = (add.id.clone(), add.file.clone());
            let written =
                tokio::task::spawn_blocking(move || routes::add(dir.as_deref(), &id, &file, false))
                    .await
                    .map_err(|e| RpcError::internal(e.to_string()));
            match written {
                Ok(Ok(_)) => {
                    super::connections::announce_later(hub);
                    Some(add.id.clone())
                }
                Ok(Err(e)) => {
                    // The sign-in is in the home: keep it, and say why it is not listed.
                    let e = crate::hub::route_error(&e);
                    let failed = LifeEvent::SignInFailed {
                        reason: "routeError".into(),
                        message: e.message.clone(),
                    };
                    state::note(hub, &life_id, life_family, failed, false);
                    return Err(e);
                }
                Err(e) => return Err(e),
            }
        }
        (None, Agent::Github) => match cli(hub, Agent::Github).await {
            Ok(cli) => {
                // git on this machine signs in through gh too, so clone and push work (a
                // Cloud machine's "Sign in with GitHub"); a failure keeps the gh sign-in.
                git = Some(match github::setup_git(&cli).await {
                    Ok(()) => true,
                    Err(e) => {
                        tracing::warn!(error = %e.message, "account sign-in: gh auth setup-git");
                        false
                    }
                });
                github::accounts(&cli)
                    .await
                    .into_iter()
                    .find(|a| a.active)
                    .map(|a| format!("{GITHUB_PREFIX}{}", a.login))
                    .or(p.account.clone())
            }
            Err(_) => p.account.clone(),
        },
        (None, _) => p.account.clone(),
    };
    if p.agent != Agent::Github {
        let m = machine(hub);
        if done.store == m.home.join(p.agent.home_dir_name())
            && let Err(e) = m.choose_own(p.agent)
        {
            tracing::warn!(agent = p.agent.name(), error = %e, "account sign-in: record the own sign-in choice");
        }
        if let Err(e) = hub.login_changed(p.agent.name(), &done.store, p.route.as_deref()).await {
            tracing::warn!(agent = p.agent.name(), error = %e.message, "account sign-in: mark chats");
        }
    }
    state::note(hub, &life_id, life_family, LifeEvent::SignInSucceeded, true);
    let mut reply = json!({"signedIn": true, "account": account});
    if let (Some(git), Some(obj)) = (git, reply.as_object_mut()) {
        obj.insert("git".to_owned(), Value::Bool(git));
    }
    Ok(reply)
}

async fn switch(hub: &Arc<Hub>, id: &str) -> Result<Value, RpcError> {
    let listed = accounts(hub).await?;
    let mut rows = listed.clone();
    if id.starts_with(GITHUB_PREFIX) {
        rows.extend(github_rows(hub).await);
    }
    let files = files_signed_in(&rows, id);
    let family = rows
        .iter()
        .find(|r| field(r, "id") == Some(id))
        .and_then(|r| field(r, "family"))
        .unwrap_or(if id.starts_with(GITHUB_PREFIX) { "github" } else { "codex" })
        .to_owned();
    if let Err(r) = state::record(hub, id, &family, LifeEvent::SwitchStarted, files) {
        return Err(RpcError::new(-32000, r.message).with_data(json!({"reason": r.reason})));
    }
    let done = switch_now(hub, id, listed).await;
    match &done {
        Ok(_) => state::note(hub, id, &family, LifeEvent::Switched, files),
        Err(e) => {
            let failed = LifeEvent::SwitchFailed {
                reason: e
                    .data
                    .as_ref()
                    .and_then(|d| d.get("reason"))
                    .and_then(Value::as_str)
                    .unwrap_or("failed")
                    .to_owned(),
                message: e.message.clone(),
            };
            state::note(hub, id, &family, failed, files);
        }
    }
    done
}

/// `switch`'s work, once the lifecycle has it `switching`.
async fn switch_now(hub: &Arc<Hub>, id: &str, listed: Vec<Value>) -> Result<Value, RpcError> {
    let (family, bound) = match resolve(id, &listed) {
        Ok(Target::Github { login }) => {
            github::switch(&cli(hub, Agent::Github).await?, &login).await.map_err(error)?;
            return Ok(json!({"account": id, "default": true}));
        }
        Ok(Target::Listed { family, builtin, .. }) => {
            let row = listed.iter().find(|a| field(a, "id") == Some(id));
            if row.is_some_and(|r| r.get("enabled").and_then(Value::as_bool) == Some(false)) {
                return Err(RpcError::invalid_params(format!(
                    "{id} is turned off: turn it on before making it a default"
                )));
            }
            (family, (!builtin).then_some(id))
        }
        Err(e) => {
            let (dir, _) = routes::places(&*hub.config.read().await);
            if e.reason != reason::UNKNOWN_ACCOUNT
                || !crate::chatgpt::is_chatgpt_route(dir.as_deref(), id)
            {
                return Err(error(e));
            }
            // Models owns the ChatGPT login. Switching only selects its route.
            ("codex".into(), Some(id))
        }
    };
    let scope = format!("family:{family}");
    routes::set_default_binding(&*hub.config.read().await, &scope, bound)
        .map_err(|e| crate::hub::route_error(&e))?;
    super::connections::announce_later(hub);
    Ok(json!({"account": id, "default": true}))
}

async fn remove(hub: &Arc<Hub>, id: &str) -> Result<Value, RpcError> {
    let listed = accounts(hub).await?;
    match resolve(id, &listed).map_err(error)? {
        Target::Github { login } => {
            github::logout(&cli(hub, Agent::Github).await?, &login).await.map_err(error)?;
            Ok(json!({"account": id, "removed": true}))
        }
        Target::Listed { builtin: true, id, .. } => Err(RpcError::invalid_params(format!(
            "{id} is the CLI's own login: sign it out in the CLI instead"
        ))
        .with_data(json!({"reason": reason::UNSUPPORTED}))),
        Target::Listed { id, .. } => {
            let (dir, state) = routes::places(&*hub.config.read().await);
            let backup = routes::remove(dir.as_deref(), &state, &id)
                .map_err(|e| crate::hub::route_error(&e))?;
            super::connections::announce_later(hub);
            Ok(json!({"account": id, "removed": true, "backup": backup}))
        }
    }
}

async fn sign_out(hub: &Arc<Hub>, id: &str) -> Result<Value, RpcError> {
    // A sign-in of this account that still runs ends first: signing out is the newer wish.
    let registry = crate::account_lifecycle::Registry::global();
    if let Some(running) = registry.mark(id).and_then(|m| m.sign_in).map(|s| s.login_id) {
        cancel(&running);
        end_life(hub, &running).await;
    }
    let family = if id.starts_with(GITHUB_PREFIX) {
        "github".to_owned()
    } else {
        accounts(hub)
            .await
            .ok()
            .and_then(|rows| {
                rows.iter()
                    .find(|r| field(r, "id") == Some(id))
                    .and_then(|r| field(r, "family"))
                    .map(str::to_owned)
            })
            .unwrap_or_default()
    };
    let done = sign_out_now(hub, id).await;
    match &done {
        Ok(_) => state::note(hub, id, &family, LifeEvent::SignedOut, false),
        Err(e) => {
            let failed = LifeEvent::SignOutFailed {
                reason: e
                    .data
                    .as_ref()
                    .and_then(|d| d.get("reason"))
                    .and_then(Value::as_str)
                    .unwrap_or("failed")
                    .to_owned(),
                message: e.message.clone(),
            };
            state::note(hub, id, &family, failed, true);
        }
    }
    done
}

/// `sign_out`'s work.
async fn sign_out_now(hub: &Arc<Hub>, id: &str) -> Result<Value, RpcError> {
    let listed = accounts(hub).await?;
    match resolve(id, &listed).map_err(error)? {
        Target::Github { login } => {
            github::logout(&cli(hub, Agent::Github).await?, &login).await.map_err(error)?;
        }
        Target::Listed { id, family, home, .. } => {
            let agent = agent_of(&family).ok_or_else(|| error(unknown(&id)))?;
            let cli = cli(hub, agent).await?;
            login::sign_out_in(&cli, agent, home.as_deref()).await.map_err(error)?;
            let store = home.unwrap_or_else(|| cli.store(agent));
            let route = listed
                .iter()
                .any(|a| field(a, "id") == Some(id.as_str()) && !flag(a, "builtin"))
                .then_some(id.as_str());
            if let Err(e) = hub.login_changed(agent.name(), &store, route).await {
                tracing::warn!(agent = agent.name(), error = %e.message, "account sign-out: mark chats");
            }
            super::connections::announce_later(hub);
        }
    }
    Ok(json!({"account": id, "signedIn": false}))
}

/// GitHub's rows of `_acpmux/accounts`: gh's github.com accounts, read in at most
/// `github::ACCOUNTS_WAIT`; no gh, no rows.
pub(super) async fn github_rows(hub: &Hub) -> Vec<Value> {
    let cli = {
        let cfg = hub.config.read().await;
        cli_for(&cfg, Agent::Github, None)
    };
    match cli {
        Some(cli) => rows(&github::accounts(&cli).await),
        None => Vec::new(),
    }
}

/// The accounts rows of gh's accounts.
pub fn rows(accounts: &[github::GhAccount]) -> Vec<Value> {
    accounts
        .iter()
        .map(|a| {
            json!({
                "id": format!("{GITHUB_PREFIX}{}", a.login),
                "family": "github",
                "name": a.login,
                "signedIn": a.signed_in,
                "default": a.active,
                "builtin": false,
            })
        })
        .collect()
}

/// Whether the files of account `id` among `rows` say it is signed in.
fn files_signed_in(rows: &[Value], id: &str) -> bool {
    rows.iter().any(|r| field(r, "id") == Some(id) && flag(r, "signedIn"))
}

/// A row's string field.
fn field<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key).and_then(Value::as_str)
}

/// A row's flag: true only when it is `true`.
fn flag(row: &Value, key: &str) -> bool {
    row.get(key).and_then(Value::as_bool) == Some(true)
}

/// `readiness`: each family's [`provider`] answer, from the accounts rows (GitHub's too) and
/// whether its CLI is found the way [`cli`] finds it for a sign-in.
async fn readiness(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let (listed, github) = tokio::join!(accounts(hub), github_rows(hub));
    let mut rows = listed?;
    rows.extend(github);
    let families = readiness_families(params);
    let mut providers = Vec::with_capacity(families.len());
    for (family, agent) in families {
        let found = cli(hub, agent).await.ok();
        let own = match (&found, agent) {
            (Some(cli), Agent::Antigravity | Agent::OpenCode) => Some(own_sign_in(hub, cli, agent)),
            _ => None,
        };
        providers.push(provider(family, found.is_some(), own, &rows));
    }
    Ok(json!({ "providers": providers }))
}

/// Whether a one-login agent's own store holds its sign-in, read as `agent_login` reads it
/// (`_acpmux/agent_login/status`, `agent_login::signed_in_at`), never the values. A refusal or a
/// store that cannot be read is not signed in.
fn own_sign_in(hub: &Hub, cli: &Cli, agent: Agent) -> bool {
    match agent {
        Agent::Antigravity => {
            login::google_oauth_status(&machine(hub), cli, agent).is_ok_and(|s| {
                s.get("signedIn").and_then(Value::as_bool) == Some(true)
                    || s.get("apiKey").and_then(Value::as_bool) == Some(true)
            })
        }
        _ => login::signed_in_at(agent, &cli.store(agent)),
    }
}

/// One family's readiness: `notInstalled`, `signInRequired`, or `ready` with the default
/// signed-in account (else the first signed-in one) as `account` and its email or login as
/// `label`. A turned-off account does not count. `own`: a one-login agent's store verdict
/// ([`own_sign_in`]), which decides it in place of the rows. Each answer names its `ways`.
pub fn provider(family: &str, installed: bool, own: Option<bool>, rows: &[Value]) -> Value {
    let ways = ways(family);
    if !installed {
        return json!({"family": family, "state": "notInstalled", "ways": ways});
    }
    if let Some(signed_in) = own {
        let state = if signed_in { "ready" } else { "signInRequired" };
        return json!({"family": family, "state": state, "ways": ways});
    }
    let signed: Vec<&Value> = rows
        .iter()
        .filter(|a| field(a, "family") == Some(family) && flag(a, "signedIn"))
        .filter(|a| a.get("enabled").and_then(Value::as_bool) != Some(false))
        .collect();
    let Some(pick) = signed.iter().find(|a| flag(a, "default")).or_else(|| signed.first()) else {
        return json!({"family": family, "state": "signInRequired", "ways": ways});
    };
    let mut out = serde_json::Map::new();
    out.insert("family".to_owned(), json!(family));
    out.insert("state".to_owned(), json!("ready"));
    out.insert("ways".to_owned(), json!(ways));
    if let Some(id) = field(pick, "id") {
        out.insert("account".to_owned(), json!(id));
    }
    let label = field(pick, "email")
        .filter(|l| !l.is_empty())
        .or_else(|| field(pick, "name").filter(|l| !l.is_empty()));
    if let Some(label) = label {
        out.insert("label".to_owned(), json!(label));
    }
    Value::Object(out)
}

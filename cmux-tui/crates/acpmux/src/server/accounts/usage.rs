//! `_acpmux/account/usage {id}`: an account's plan usage limits at rest, the 5-hour and weekly
//! windows Settings > Agents > Harnesses shows under each account (Leo, 2026-11-05: "i meant can
//! you do all of htem", the accounts list's "show 5-hour and weekly usage per account at rest").
//! A chat gets them from Codex's `account/rateLimits/updated` during a turn; here one short-lived
//! `codex app-server` in the account's `CODEX_HOME` answers `account/rateLimits/read`, mapped as
//! the chat's (`codex_app_server::read_usage_limits`), and is stopped.
//!
//! Only on a caller's ask (Settings asks when its page refreshes), never on a timer of its own.
//! It never asks the login keychain (cx-hh0vu): a login Codex may keep there, a model provider
//! without the OpenAI sign-in, a signed-out login and agent launches turned off answer `skipped`
//! and start nothing; Codex runs with `cli_auth_credentials_store="file"`. A Claude login reads
//! Anthropic's usage with its own `.credentials.json`, or with the Keychain item's text the signed
//! app passes (`claudeCredentials`); acpmux itself never asks the Keychain, and no credential is
//! returned or kept. Antigravity's login asks `agy` (`antigravity_usage.rs`).
//!
//! Each answer is kept, in memory and on disk (`account-usage.json`, usage numbers and plan only),
//! so a page that opens shows the last numbers at once (`keptOnly`), and a read that fails answers
//! them marked `stale` instead of nothing.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::hub::Hub;
use crate::routes::{self, RouteKind};
use crate::rpc::{RpcError, method};
use crate::server::{Conn, Origin};

#[path = "antigravity_usage.rs"]
mod antigravity_usage;
#[path = "claude_usage.rs"]
pub(crate) mod claude_usage;

/// Start to answer: the app-server starts in about a second and asks ChatGPT once.
// timeout: a Codex app-server that never answers fails this usage read, not the page.
const READ_TIMEOUT: Duration = Duration::from_secs(15);
/// A read this recent answers again: a page refresh after each gesture starts no new Codex.
const FRESH: Duration = Duration::from_secs(60);
/// Cap on in-memory usage answers kept per login folder (`LAST`) and persisted account (`KEPT`).
const MAX_CACHED_ACCOUNTS: usize = 128;
/// At most this many Codex app-server processes read at once, however many accounts or callers ask.
static CODEX_READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(3);
/// At most this many Antigravity `agy usage --json` processes read at once (mostly network-bound,
/// separate from Codex so multi-account Antigravity reads finish in one parallel wave).
static AGY_READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(6);
/// The last answer per login folder: when it was read (for [`FRESH`]), when in unix ms (the
/// answer's `updatedAt`), and the `usageLimits`.
static LAST: LazyLock<Mutex<HashMap<PathBuf, Read>>> = LazyLock::new(Default::default);
/// The last in-memory answer by account id (including fresh empty replies), so `keptOnly` can
/// report `fresh: true` without repeating Keychain/live reads.
static LAST_BY_ID: LazyLock<Mutex<HashMap<String, Read>>> = LazyLock::new(Default::default);
/// Per-key singleflight table so overlapping callers for the same account (Settings, model picker,
/// rapid refreshes) share one subprocess/network read instead of spawning duplicates.
type InFlightResult = Result<Read, String>;
type InFlightRx = tokio::sync::watch::Receiver<Option<InFlightResult>>;
static IN_FLIGHT: LazyLock<Mutex<HashMap<PathBuf, InFlightRx>>> = LazyLock::new(Default::default);

#[derive(Clone)]
struct Read {
    at: Instant,
    at_ms: i64,
    limits: Value,
}

/// Removes `key` from [`IN_FLIGHT`] even if the leader task is cancelled or panics.
struct InFlightGuard {
    key: PathBuf,
}

impl Drop for InFlightGuard {
    fn drop(&mut self) {
        if let Ok(mut map) = IN_FLIGHT.lock() {
            map.remove(&self.key);
        }
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

/// Each account's last answer by its id, kept in `account-usage.json` in acpmux's home, so a page
/// that opens shows the numbers it showed last time at once (`keptOnly`) while the real read runs.
/// Usage numbers and reset times only: never a credential.
static KEPT: tokio::sync::Mutex<Option<serde_json::Map<String, Value>>> =
    tokio::sync::Mutex::const_new(None);

fn kept_path() -> PathBuf {
    crate::config::home().join("account-usage.json")
}

/// The kept answers, read from disk the first time.
async fn kept_answers() -> tokio::sync::MutexGuard<'static, Option<serde_json::Map<String, Value>>>
{
    let mut kept = KEPT.lock().await;
    if kept.is_none() {
        let read =
            tokio::task::spawn_blocking(|| std::fs::read(kept_path()).ok()).await.ok().flatten();
        let map = read
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default();
        *kept = Some(map);
    }
    kept
}

/// Keeps `id`'s newest answer for the next `keptOnly` ask, on disk too.
fn record_kept(map: &mut serde_json::Map<String, Value>, id: String, entry: Value) {
    if !map.contains_key(&id) && map.len() >= MAX_CACHED_ACCOUNTS {
        let oldest = map
            .iter()
            .min_by_key(|(_, v)| v.get("updatedAt").and_then(Value::as_i64).unwrap_or(i64::MIN))
            .map(|(k, _)| k.clone());
        if let Some(oldest) = oldest {
            map.remove(&oldest);
        }
    }
    map.insert(id, entry);
}

fn record_last<K: Eq + std::hash::Hash + Clone>(
    map: &mut HashMap<K, Read>,
    key: K,
    read: Read,
    now: Instant,
) {
    if !map.contains_key(&key) && map.len() >= MAX_CACHED_ACCOUNTS {
        map.retain(|_, r| now.saturating_duration_since(r.at) < FRESH);
        if map.len() >= MAX_CACHED_ACCOUNTS
            && let Some(oldest) = map.iter().min_by_key(|(_, r)| r.at).map(|(k, _)| k.clone())
        {
            map.remove(&oldest);
        }
    }
    map.insert(key, read);
}

async fn keep(id: &str, limits: &Value, at_ms: i64) {
    let mut kept = kept_answers().await;
    let map = kept.get_or_insert_with(Default::default);
    record_kept(map, id.to_owned(), json!({"usageLimits": limits, "updatedAt": at_ms}));
    if let Ok(bytes) = serde_json::to_vec(&Value::Object(map.clone())) {
        crate::config::write_atomic_later(&kept_path(), bytes);
    }
}

/// Whether a persisted `updatedAt` unix-ms timestamp is still within [`FRESH`] at `now`.
/// Guards against small forward clock skew (up to 5 s) while rejecting far-future timestamps.
fn is_fresh_ms(updated_at_ms: i64, now: i64) -> bool {
    updated_at_ms > 0
        && updated_at_ms <= now.saturating_add(5_000)
        && now.saturating_sub(updated_at_ms) < FRESH.as_millis() as i64
}

/// `id`'s last kept answer, of any age, with no read: null `usageLimits` when none was kept.
/// Sets `fresh: true` when a non-null reading is still younger than [`FRESH`], so Settings can
/// skip spawning keychain/live reads on warm opens.
async fn kept_only(id: &str) -> Value {
    if let Some(read) = LAST_BY_ID.lock().ok().and_then(|map| map.get(id).cloned())
        && read.at.elapsed() < FRESH
    {
        return json!({
            "id": id,
            "usageLimits": read.limits,
            "updatedAt": read.at_ms,
            "kept": true,
            "fresh": true,
            "stale": false,
        });
    }
    let kept = kept_answers().await;
    let answer = kept.as_ref().and_then(|map| map.get(id));
    let limits = answer.and_then(|a| a.get("usageLimits")).cloned().unwrap_or(Value::Null);
    let updated_at = answer.and_then(|a| a.get("updatedAt")).cloned().unwrap_or(Value::Null);
    let fresh =
        !limits.is_null() && updated_at.as_i64().is_some_and(|at_ms| is_fresh_ms(at_ms, now_ms()));
    json!({
        "id": id,
        "usageLimits": limits,
        "updatedAt": updated_at,
        "kept": true,
        "fresh": fresh,
    })
}

/// Returns `id`'s persisted reading if it is non-null and younger than [`FRESH`], warming [`LAST`]
/// on cold daemon starts so a fresh disk snapshot avoids spawning a CLI or HTTP read.
async fn kept_fresh(id: &str, key: &Path) -> Option<Read> {
    let (limits, at_ms) = {
        let kept = kept_answers().await;
        let answer = kept.as_ref()?.get(id)?;
        let limits = answer.get("usageLimits").filter(|v| !v.is_null())?.clone();
        let at_ms = answer.get("updatedAt").and_then(Value::as_i64)?;
        (limits, at_ms)
    };
    let now_epoch = now_ms();
    if !is_fresh_ms(at_ms, now_epoch) {
        return None;
    }
    let age = Duration::from_millis(now_epoch.saturating_sub(at_ms).max(0) as u64);
    let now = Instant::now();
    let at = now.checked_sub(age).unwrap_or(now);
    let read = Read { at, at_ms, limits };
    if let Ok(mut map) = LAST.lock() {
        record_last(&mut map, key.to_path_buf(), read.clone(), now);
    }
    Some(read)
}

/// The last answer for `key`, of any age.
fn last(key: &Path) -> Option<Read> {
    LAST.lock().ok().and_then(|last| last.get(key).cloned())
}

enum InFlightClaim {
    Cached(Read),
    Leader(tokio::sync::watch::Sender<Option<InFlightResult>>, InFlightGuard),
    Follower(InFlightRx),
}

/// Atomically claims leadership, attaches to an active leader, or returns a fresh cached entry
/// published between the caller's initial cache check and acquiring [`IN_FLIGHT`].
fn claim_in_flight(key: &Path) -> InFlightClaim {
    let mut map = IN_FLIGHT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rx) = map.get(key).cloned() {
        return InFlightClaim::Follower(rx);
    }
    if let Some(kept) = last(key).filter(|kept| kept.at.elapsed() < FRESH) {
        return InFlightClaim::Cached(kept);
    }
    let (tx, rx) = tokio::sync::watch::channel(None);
    map.insert(key.to_path_buf(), rx);
    InFlightClaim::Leader(tx, InFlightGuard { key: key.to_path_buf() })
}

async fn no_fallback() -> Option<Value> {
    None
}

async fn stale_or_error<Fb, FbFut>(
    id: &str,
    key: &Path,
    error: String,
    fallback: Fb,
) -> Result<Value, RpcError>
where
    Fb: FnOnce() -> FbFut,
    FbFut: std::future::Future<Output = Option<Value>>,
{
    if let Some(kept) = last(key) {
        return Ok(json!({"id": id, "usageLimits": kept.limits,
            "updatedAt": kept.at_ms, "error": error, "stale": true}));
    }
    let mut kept = kept_only(id).await;
    if kept.get("usageLimits").is_some_and(|limits| !limits.is_null())
        && let Some(fields) = kept.as_object_mut()
    {
        fields.insert("error".into(), json!(error));
        fields.insert("stale".into(), json!(true));
        fields.insert("fresh".into(), json!(false));
        return Ok(kept);
    }
    match fallback().await {
        Some(fallback) => Ok(json!({"id": id, "usageLimits": fallback,
            "error": error, "stale": true})),
        None => Err(RpcError::internal(error)),
    }
}

/// Reads `key`'s usage with `read` unless an answer younger than [`FRESH`] is kept (in memory or
/// persisted on disk). Concurrent callers for the same `key` coalesce onto one in-flight read
/// (singleflight). A read that fails keeps the last answer: the reply names its `error`, marks it
/// `stale` and keeps its `updatedAt`; with no answer kept, `fallback` is computed lazily for the
/// `usageLimits`, and with no fallback the read's error is the reply's.
async fn cached<F, Fb, FbFut>(
    id: &str,
    key: PathBuf,
    read: F,
    fallback: Fb,
) -> Result<Value, RpcError>
where
    F: std::future::Future<Output = Result<Value, String>>,
    Fb: FnOnce() -> FbFut,
    FbFut: std::future::Future<Output = Option<Value>>,
{
    if let Some(kept) = last(&key).filter(|kept| kept.at.elapsed() < FRESH) {
        return Ok(json!({"id": id, "usageLimits": kept.limits, "updatedAt": kept.at_ms}));
    }
    if let Some(kept) = kept_fresh(id, &key).await {
        return Ok(json!({"id": id, "usageLimits": kept.limits, "updatedAt": kept.at_ms}));
    }
    // Singleflight: atomically claim leadership, attach to an existing in-flight read, or observe
    // a fresh entry recorded while we awaited `kept_fresh`, without holding any mutex across `.await`.
    let (tx, guard) = loop {
        match claim_in_flight(&key) {
            InFlightClaim::Cached(kept) => {
                if let Ok(mut by_id) = LAST_BY_ID.lock() {
                    record_last(&mut by_id, id.to_owned(), kept.clone(), Instant::now());
                }
                return Ok(json!({"id": id, "usageLimits": kept.limits, "updatedAt": kept.at_ms}));
            }
            InFlightClaim::Leader(tx, guard) => break (tx, guard),
            InFlightClaim::Follower(mut rx) => {
                let outcome = loop {
                    if let Some(res) = rx.borrow().clone() {
                        break Some(res);
                    }
                    if rx.changed().await.is_err() {
                        break None;
                    }
                };
                if let Some(outcome) = outcome {
                    return match outcome {
                        Ok(read) => {
                            if let Ok(mut by_id) = LAST_BY_ID.lock() {
                                record_last(
                                    &mut by_id,
                                    id.to_owned(),
                                    read.clone(),
                                    Instant::now(),
                                );
                            }
                            if !read.limits.is_null() {
                                keep(id, &read.limits, read.at_ms).await;
                            }
                            Ok(
                                json!({"id": id, "usageLimits": read.limits, "updatedAt": read.at_ms}),
                            )
                        }
                        Err(error) => stale_or_error(id, &key, error, fallback).await,
                    };
                }
                // Leader dropped before publishing: re-check cache, then retry claiming leadership.
                if let Some(kept) = last(&key).filter(|kept| kept.at.elapsed() < FRESH) {
                    return Ok(
                        json!({"id": id, "usageLimits": kept.limits, "updatedAt": kept.at_ms}),
                    );
                }
            }
        }
    };

    match read.await {
        Ok(limits) => {
            let at_ms = now_ms();
            let now = Instant::now();
            let entry = Read { at: now, at_ms, limits: limits.clone() };
            if let Ok(mut last) = LAST.lock() {
                record_last(&mut last, key.clone(), entry.clone(), now);
            }
            if let Ok(mut by_id) = LAST_BY_ID.lock() {
                record_last(&mut by_id, id.to_owned(), entry.clone(), now);
            }
            let _ = tx.send(Some(Ok(entry)));
            // Release the IN_FLIGHT slot only after LAST/LAST_BY_ID hold the fresh entry so no
            // concurrent caller can miss both IN_FLIGHT and LAST.
            drop(guard);
            if !limits.is_null() {
                keep(id, &limits, at_ms).await;
            }
            Ok(json!({"id": id, "usageLimits": limits, "updatedAt": at_ms}))
        }
        // A read that fails (an idle Claude login's expired token, a Codex that did not answer)
        // answers the newest numbers it has: this run's, else the ones kept on disk, else what the
        // chats saved, each marked stale with its time.
        Err(error) => {
            let _ = tx.send(Some(Err(error.clone())));
            drop(guard);
            stale_or_error(id, &key, error, fallback).await
        }
    }
}

/// What to do for one account: read the login in `home`, or answer why not.
#[derive(Debug, PartialEq)]
enum Target {
    Read(PathBuf),
    /// A Claude login: in this folder, or the CLI's own (None).
    Claude(Option<PathBuf>),
    /// Antigravity's login (default or per-account home): agy answers for it (`antigravity_usage.rs`).
    Antigravity(Option<PathBuf>),
    Skip(&'static str),
}

pub(super) async fn handle(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if params.get("peer").is_some() {
        return super::peer::forward(hub, conn, method::MUX_ACCOUNT_USAGE, params, true).await;
    }
    if conn.origin == Origin::Web {
        return Err(super::peer::origin_refused());
    }
    if conn.origin == Origin::Peer {
        if !super::peer::peer_allowed(conn, params) {
            return Err(super::peer::origin_refused());
        }
        if params.get("claudeCredentials").is_some() {
            return Err(super::peer::credentials_refused());
        }
    }
    let id = params
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("id is required"))?
        .to_owned();
    // The numbers shown last time, at once and with no read: the page asks this first, then reads.
    if params.get("keptOnly").and_then(Value::as_bool) == Some(true) {
        return Ok(kept_only(&id).await);
    }
    let (dir, configured) = {
        let config = hub.config.read().await;
        let home = dirs::home_dir().unwrap_or_default();
        (routes::places(&config).0, codex_path(&config, &home))
    };
    let lookup = id.clone();
    let target = tokio::task::spawn_blocking(move || target(dir.as_deref(), &lookup))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
    let home = match target {
        Target::Skip(why) => return Ok(json!({"id": id, "usageLimits": null, "skipped": why})),
        Target::Claude(home) => return claude(hub, id, home, params).await,
        Target::Antigravity(home) => return antigravity(hub, id, home).await,
        Target::Read(home) => home,
    };
    let read = async { read(configured, &home).await.map_err(|e| e.message) };
    cached(&id, home.clone(), read, no_fallback).await
}

/// A Claude login's usage: Anthropic's own read with the login's credentials
/// (`claude_usage.rs`): its `.credentials.json`, else the Keychain item's text the signed app
/// passed (`claudeCredentials`). With neither, or when the read fails and none was kept, the
/// newest windows this machine's chats saved for its folder (`hub/account_usage.rs`).
async fn claude(
    hub: &Arc<Hub>,
    id: String,
    home: Option<PathBuf>,
    params: &Value,
) -> Result<Value, RpcError> {
    let passed = params
        .get("claudeCredentials")
        .and_then(Value::as_str)
        .map(|text| zeroize::Zeroizing::new(text.to_owned()));
    let folder = home.clone();
    let credentials = match passed {
        Some(text) => claude_usage::parse(&text),
        None => tokio::task::spawn_blocking(move || claude_usage::from_file(folder.as_deref()))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?,
    };
    let key = home.clone().unwrap_or_else(|| PathBuf::from("claude-login"));
    let Some(credentials) = credentials else {
        // No credentials here (the picker asks without them): this run's last read, else the one
        // kept on disk, else what the chats saved.
        if let Some(kept) = last(&key) {
            return Ok(json!({"id": id, "usageLimits": kept.limits, "updatedAt": kept.at_ms}));
        }
        let kept = kept_only(&id).await;
        if kept.get("usageLimits").is_some_and(|limits| !limits.is_null()) {
            return Ok(kept);
        }
        let saved = hub.claude_account_usage(home.as_deref(), now_ms() / 1000).await;
        return Ok(json!({"id": id, "usageLimits": saved}));
    };
    let read = claude_usage::read(&credentials, now_ms());
    let fallback_home = home;
    cached(&id, key, read, move || async move {
        Some(
            hub.claude_account_usage(fallback_home.as_deref(), now_ms() / 1000)
                .await
                .unwrap_or(Value::Null),
        )
    })
    .await
}

/// Antigravity's own login's usage: agy's answer, read again only after [`FRESH`]. agy not
/// installed, signed out, or agent launches turned off answer `skipped` and start nothing.
async fn antigravity(
    hub: &Arc<Hub>,
    id: String,
    account_home: Option<PathBuf>,
) -> Result<Value, RpcError> {
    use crate::agent_login::Agent;
    if crate::launch_policy::agent_launch_disabled() {
        return Ok(json!({"id": id, "usageLimits": null, "skipped": "launchesOff"}));
    }
    let cli = {
        let config = hub.config.read().await;
        super::super::agent_login::cli_for(&config, Agent::Antigravity, None)
    };
    let Some(cli) = cli else {
        return Ok(json!({"id": id, "usageLimits": null, "skipped": "notInstalled"}));
    };
    let store = account_home.clone().unwrap_or_else(|| cli.store(Agent::Antigravity));
    // A Google sign-in only: a Gemini key has no plan quota to read.
    let check = store.clone();
    let signed_in = tokio::task::spawn_blocking(move || {
        check.join("antigravity-cli/antigravity-oauth-token").is_file()
            || check.join("antigravity-acp/acp_token.json").is_file()
            || crate::agent_login::antigravity_keychain::present(&check)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?;
    if !signed_in {
        return Ok(json!({"id": id, "usageLimits": null, "skipped": "signedOut"}));
    }
    let read = async {
        let _turn = AGY_READS.acquire().await.map_err(|e| e.to_string())?;
        let home = dirs::home_dir().unwrap_or_else(|| store.clone());
        antigravity_usage::read(&cli, &home, account_home.as_deref()).await.map_err(|e| e.message)
    };
    cached(&id, store.clone(), read, no_fallback).await
}

/// The login folder of account `id`, or why its usage is not read.
fn target(dir: Option<&Path>, id: &str) -> Result<Target, RpcError> {
    if id == super::CLAUDE_LOGIN_ID {
        return Ok(Target::Claude(None));
    }
    if id == antigravity_usage::LOGIN_ID {
        return Ok(Target::Antigravity(None));
    }
    let route = routes::find(dir, id).map_err(|e| crate::hub::route_error(&e))?;
    let builtin = id == routes::CODEX_LOGIN_ROUTE_ID;
    if route.file.kind != RouteKind::DirectSubscription
        || (!builtin && route.file.account_home.is_none())
    {
        return Err(RpcError::invalid_params(format!("{id} is not an account")));
    }
    match route.file.families.as_slice() {
        [f] if f == "codex" => {}
        [f] if f == "claude" => {
            return Ok(Target::Claude(route.file.account_home.clone().map(PathBuf::from)));
        }
        [f] if f == "antigravity" => {
            return Ok(Target::Antigravity(route.file.account_home.clone().map(PathBuf::from)));
        }
        _ if builtin => {}
        _ => return Err(RpcError::invalid_params(format!("{id} is not an account"))),
    }
    let home = route.file.account_home.clone().map(PathBuf::from);
    let Some(home) = home.or_else(crate::route_shadow::codex_base) else {
        return Ok(Target::Skip("signedOut"));
    };
    Ok(readable(&home))
}

/// Whether the Codex login in `home` may be read: never one that would start Codex while
/// launches are off, a signed-out one, or one that may ask the keychain.
fn readable(home: &Path) -> Target {
    if crate::launch_policy::agent_launch_disabled() {
        return Target::Skip("launchesOff");
    }
    if !crate::agent_login::signed_in_at(crate::agent_login::Agent::Codex, home) {
        return Target::Skip("signedOut");
    }
    match crate::harness_health::codex_usage_unreadable(home) {
        Some(why) => Target::Skip(why),
        None => Target::Read(home.to_path_buf()),
    }
}

/// The Codex a Codex harness profile runs (`CODEX_PATH` of the profile, else of its defaults
/// (`defaults.codex.env`), as its launch and its model list pick it; the `codex` profile first),
/// or None for the one on PATH. `${home}`, `${model}` and `~/` expand as a chat launch expands
/// them (`hub::expand_env_value`) with `home` and the family's default model; a read at rest has
/// no directory, so a `${cwd}` one, or one with a variable left over, is not a path.
fn codex_path(config: &crate::config::Config, home: &Path) -> Option<String> {
    let own = |name: &str, profile: &crate::config::HarnessProfile| {
        let defaults = config.defaults_for(name);
        let path = profile.env.get("CODEX_PATH").or_else(|| defaults.env.get("CODEX_PATH"))?;
        if path.contains("${cwd}") {
            return None;
        }
        let model = defaults.model.unwrap_or_default();
        let path = crate::hub::expand_env_value(path, home, home, &model);
        (!path.is_empty() && !path.contains("${")).then_some(path)
    };
    let mut codex = config.harnesses.iter().filter(|(name, profile)| {
        profile.kind == crate::config::HarnessKind::Acp
            && crate::config::derive_family(name, profile) == "codex"
    });
    config
        .harnesses
        .get("codex")
        .and_then(|p| own("codex", p))
        .or_else(|| codex.find_map(|(name, p)| own(name, p)))
}

/// One `account/rateLimits/read` in `home` with `configured` Codex (else the one on PATH): its
/// `usageLimits`, null when Codex reports no plan limit. A Codex that cannot be found, does not
/// start or does not answer is an error.
async fn read(configured: Option<String>, home: &Path) -> Result<Value, RpcError> {
    let codex = configured
        .or_else(crate::managed_codex::codex_binary)
        .ok_or_else(|| RpcError::invalid_params("Codex is not installed"))?;
    read_with(vec![codex], home, BTreeMap::new()).await
}

/// [`read`] with `program` as the Codex command line before its options, and `env` added.
async fn read_with(
    program: Vec<String>,
    home: &Path,
    mut env: BTreeMap<String, String>,
) -> Result<Value, RpcError> {
    let _turn = CODEX_READS.acquire().await.map_err(|e| RpcError::internal(e.to_string()))?;
    let mut argv = program;
    argv.extend(["-c".to_owned(), "cli_auth_credentials_store=\"file\"".to_owned()]);
    env.insert("CODEX_HOME".to_owned(), home.display().to_string());
    let result = crate::live_models::codex_rate_limits(&argv, &env, home, READ_TIMEOUT)
        .await
        .map_err(|e| RpcError::internal(format!("Codex usage limits: {e}")))?;
    Ok(crate::codex_app_server::read_usage_limits(&result).unwrap_or(Value::Null))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "usage_tests.rs"]
mod tests;

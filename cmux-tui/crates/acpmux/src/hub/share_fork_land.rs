//! `_acpmux/share_fork_land {origin, share_id, fork_id, claim}` (or `{link}`, the guest page's
//! `<scheme>://share-fork?origin=..&share=..&fork=..&claim=..`): a guest of someone's shared chat
//! lands their fork of it as a new chat of their own (RFD 0115 step 4, cmux-platform
//! `docs/chat-share-fork.md`).
//!
//! It reads the bundle the owner's cmux uploaded (`GET {origin}/v1/chat-shares/{share}/forks/{fork}`,
//! `Bearer <claim>`; a 202 is waited on for [`PENDING_FOR`]), then makes a chat with a new id:
//! - history: the bundle's `records`, numbered again from 1, through an `acpmux.bundle.v1` import
//!   (`transfer.rs` `import`), and the agent told it starts from that transcript (`rehydrate`, as a
//!   fork onto another harness is, `fork.rs`);
//! - folder: `repo.remote_url` cloned at `repo.head` with `repo.diff` applied, or `git init` and the
//!   diff alone when the owner's folder had no pushed remote;
//! - env: `env.setup` is kept in the folder's git dir, never run here (it is another person's
//!   script); the agent's briefing names it;
//! - provenance: one `mux` `forked` record, `from: "share"`, which the pane shows as "Forked from
//!   Ana's session at turn 14" (`direct.ts` `forkedShare`).
//!
//! Then it asks Auto to keep the chat in the person's Cloud (`chat_place::Place::Cloud`, the
//! `_acpmux/chat_move` path). A daemon with no Cloud keeps it here and says why.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{Value, json};

use super::{Hub, Session};
use crate::rpc::RpcError;
use crate::store::EventRecord;

/// The bundle format this lands.
pub const FORMAT: &str = "cmux.share-fork.v1";
/// The largest bundle the room stores (the contract's limit).
pub const MAX_BUNDLE: usize = 16 << 20;
/// How long a fork the owner's cmux has not uploaded yet (202) is waited on.
pub const PENDING_FOR: Duration = Duration::from_secs(60);
/// Between two reads of a pending fork.
const POLL_EVERY: Duration = Duration::from_secs(2);
/// timeout: one read of the bundle; a room that never answers fails the landing, which the
/// person can start again within the claim's hour.
const READ_TIMEOUT: Duration = Duration::from_secs(30);
/// timeout: a clone of the owner's repository; a larger one fails the landing with a reason.
const CLONE_TIMEOUT: Duration = Duration::from_secs(600);
/// timeout: one local git step (checkout, init, apply).
const GIT_TIMEOUT: Duration = Duration::from_secs(120);

/// Which fork to land.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub origin: String,
    pub share_id: String,
    pub fork_id: String,
    pub claim: String,
}

/// A share or fork id, or a claim, as the room mints them: URL-safe and bounded.
fn plain_token(s: &str) -> bool {
    (8..=128).contains(&s.len())
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// A room this daemon may read forks from: a declared platform deployment's origin or share host,
/// or loopback for local development. A crafted link to any other host is refused, so a click
/// never lands a chat from a server that is not cmux's.
pub fn known_origin(origin: &str) -> bool {
    use cmux_cloud_environment as env;
    let declared = [
        env::DEVELOPMENT_PLATFORM,
        env::STAGING_PLATFORM,
        env::PRODUCTION_PLATFORM,
        env::DEVELOPMENT_SHARE,
        env::STAGING_SHARE,
        env::PRODUCTION_SHARE,
    ];
    if declared.contains(&origin) {
        return true;
    }
    let Some(rest) = origin.strip_prefix("http://") else { return false };
    let host = rest.rsplit_once(':').map_or(rest, |(host, port)| {
        if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) { host } else { rest }
    });
    matches!(host, "localhost" | "127.0.0.1" | "[::1]")
}

impl Target {
    fn checked(origin: &str, share: &str, fork: &str, claim: &str) -> Result<Self, String> {
        let origin = origin.trim_end_matches('/');
        if !known_origin(origin) {
            return Err(format!("{origin:?} is not a cmux share room"));
        }
        for (what, v) in [("share_id", share), ("fork_id", fork), ("claim", claim)] {
            if !plain_token(v) {
                return Err(format!("{what} is not a plain id"));
            }
        }
        Ok(Self {
            origin: origin.to_owned(),
            share_id: share.to_owned(),
            fork_id: fork.to_owned(),
            claim: claim.to_owned(),
        })
    }

    /// `<scheme>://share-fork?origin=..&share=..&fork=..&claim=..`, the guest page's
    /// "Open in cmux" (`guest/appLink.ts` `forkAppUrl`). Each key once; no others.
    pub fn from_link(raw: &str) -> Result<Self, String> {
        let (scheme, rest) = raw.split_once("://").ok_or("not a cmux link")?;
        if !crate_scheme(scheme) {
            return Err("not a cmux link".into());
        }
        let (host, query) = rest.split_once('?').ok_or("the link has no fork")?;
        if host.trim_end_matches('/') != "share-fork" {
            return Err("not a share-fork link".into());
        }
        let query = query.split('#').next().unwrap_or_default();
        let mut found: [Option<String>; 4] = Default::default();
        for pair in query.split('&').filter(|p| !p.is_empty()) {
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            let slot = match key {
                "origin" => 0,
                "share" => 1,
                "fork" => 2,
                "claim" => 3,
                _ => return Err(format!("the link names {key:?}")),
            };
            if found[slot].is_some() {
                return Err(format!("the link names {key:?} twice"));
            }
            found[slot] = Some(decode(value).ok_or("the link is not valid")?);
        }
        let [Some(origin), Some(share), Some(fork), Some(claim)] = found else {
            return Err("the link misses origin, share, fork or claim".into());
        };
        Self::checked(&origin, &share, &fork, &claim)
    }

    /// The request's params: `link`, or `origin`, `share_id`, `fork_id` and `claim`.
    pub fn from_params(params: &Value) -> Result<Self, String> {
        if let Some(link) = params.get("link").and_then(Value::as_str) {
            return Self::from_link(link);
        }
        let field = |k: &str| {
            params.get(k).and_then(Value::as_str).ok_or_else(|| format!("{k} is required"))
        };
        Self::checked(field("origin")?, field("share_id")?, field("fork_id")?, field("claim")?)
    }

    pub fn url(&self) -> String {
        format!("{}/v1/chat-shares/{}/forks/{}", self.origin, self.share_id, self.fork_id)
    }
}

/// `cmux`, `cmux-dev`, `cmux-nightly`, `cmux.<name>`: a cmux build's own scheme (the guest page's
/// `appScheme`, the daemon's `is_cmux_scheme`).
fn crate_scheme(scheme: &str) -> bool {
    let Some(rest) = scheme.strip_prefix("cmux") else { return false };
    rest.is_empty()
        || (rest.starts_with(['-', '.'])
            && rest[1..].split(['-', '.']).all(|run| {
                !run.is_empty() && run.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            }))
}

/// A query value, `%XX` and `+` decoded; None for a broken escape or non-UTF-8.
fn decode(v: &str) -> Option<String> {
    let mut out = Vec::with_capacity(v.len());
    let mut bytes = v.bytes();
    while let Some(b) = bytes.next() {
        match b {
            b'+' => out.push(b' '),
            b'%' => {
                let hi = (bytes.next()? as char).to_digit(16)?;
                let lo = (bytes.next()? as char).to_digit(16)?;
                out.push((hi * 16 + lo) as u8);
            }
            b => out.push(b),
        }
    }
    String::from_utf8(out).ok()
}

/// `cmux.share-fork.v1`, as the forker reads it (the owner's body and the room's `forked_from`).
#[derive(Debug, Clone, Deserialize, PartialEq)]
pub struct Bundle {
    pub format: String,
    #[serde(default)]
    pub source: Source,
    #[serde(default)]
    pub records: Vec<Value>,
    #[serde(default)]
    pub repo: Option<Repo>,
    #[serde(default)]
    pub env: Option<Env>,
    #[serde(default)]
    pub forked_from: Option<Value>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Source {
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub owner_name: Option<String>,
    #[serde(default)]
    pub harness: Option<String>,
    #[serde(default)]
    pub turn: Option<u64>,
    #[serde(default)]
    pub through_seq: Option<u64>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Repo {
    #[serde(default)]
    pub remote_url: Option<String>,
    #[serde(default)]
    pub head: Option<String>,
    #[serde(default)]
    pub branch: Option<String>,
    #[serde(default)]
    pub diff: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Env {
    #[serde(default)]
    pub setup: Option<String>,
}

/// One line of text from a bundle: no control characters, at most `max` characters.
fn one_line(s: &str, max: usize) -> String {
    let flat: String = s.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    flat.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(max).collect()
}

/// Whose chat it was, as the provenance names them.
pub fn owner_of(source: &Source) -> String {
    let named = one_line(source.owner_name.as_deref().unwrap_or_default(), 80);
    if named.is_empty() { "someone".into() } else { named }
}

/// "forked from Ana's session at turn 14": the provenance the chat and its agent are told.
pub fn provenance_line(source: &Source) -> String {
    let owner = owner_of(source);
    match source.turn {
        Some(turn) => format!("forked from {owner}'s session at turn {turn}"),
        None => format!("forked from {owner}'s session"),
    }
}

/// The `mux` `forked` record the new chat starts its own history with.
pub fn provenance_record(bundle: &Bundle, target: &Target) -> Value {
    let source = &bundle.source;
    let mut share = json!({
        "owner": owner_of(source),
        "origin": target.origin,
        "shareId": target.share_id,
        "forkId": target.fork_id,
    });
    if let Some(turn) = source.turn {
        share["turn"] = json!(turn);
    }
    if let Some(through) = source.through_seq {
        share["throughSeq"] = json!(through);
    }
    if let Some(title) = source.title.as_deref().map(|t| one_line(t, 200)).filter(|t| !t.is_empty())
    {
        share["title"] = json!(title);
    }
    if let Some(stamp) = &bundle.forked_from {
        share["forkedFrom"] = stamp.clone();
    }
    json!({"from": "share", "note": provenance_line(source), "share": share})
}

/// The bundle's records as this chat's history: the guest-visible relay records in order,
/// numbered again from 1. A record the relay cut short (`truncated`), or one that is not a chat
/// record (no `dir`, `kind` or object `msg`), is left out, as the guest page leaves it out.
pub fn chat_records(records: &[Value]) -> Vec<EventRecord> {
    let mut out = Vec::with_capacity(records.len());
    for r in records {
        if r.get("truncated").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let Some(dir) = r.get("dir").and_then(Value::as_str) else { continue };
        if !matches!(dir, "in" | "out" | "mux" | "peer") {
            continue;
        }
        let Some(kind) = r.get("kind").and_then(Value::as_str).filter(|k| !k.is_empty()) else {
            continue;
        };
        let Some(msg) = r.get("msg").filter(|m| m.is_object()) else { continue };
        out.push(EventRecord {
            seq: out.len() as u64 + 1,
            at: r.get("at").and_then(Value::as_f64).map_or(0, |at| at.max(0.0) as u64),
            dir: dir.to_owned(),
            kind: kind.to_owned(),
            msg: msg.clone(),
            host_seq: None,
        });
    }
    out
}

/// The new chat's `session.json`: a new id, the source's title, the harness it runs here and the
/// landed folder. Nothing else of the owner's chat (no agent session id: its agent starts fresh).
pub fn session_meta(id: &str, source: &Source, harness: &str, cwd: &Path, now: u64) -> Value {
    let short: String = id.chars().filter(char::is_ascii_alphanumeric).rev().take(8).collect();
    let short: String = short.chars().rev().collect();
    let mut meta = json!({
        "schema": "acpmux.session.v1", "id": id, "name": format!("fork-{short}"),
        "status": "idle", "createdAt": now, "updatedAt": now,
        "harness": harness, "cwd": cwd,
    });
    if let Some(title) = source.title.as_deref().map(|t| one_line(t, 200)).filter(|t| !t.is_empty())
    {
        meta["title"] = json!(title);
    }
    meta
}

/// Where the owner's environment recipe is kept in the landed folder (its git dir: never a file
/// of the repository, and never run on landing).
pub fn setup_path(cwd: &Path) -> PathBuf {
    cwd.join(".git").join("cmux-share-fork-setup.sh")
}

/// What the new chat's agent is told with the transcript.
pub fn briefing(bundle: &Bundle, has_setup: bool) -> String {
    let source = &bundle.source;
    let harness = one_line(source.harness.as_deref().unwrap_or("another agent"), 40);
    let title = one_line(source.title.as_deref().unwrap_or_default(), 200);
    let chat = if title.is_empty() { String::new() } else { format!(" \"{title}\"") };
    let mut note = format!(
        "this chat was {} (a {harness} chat{chat} the person was a guest of), copied into the person's own cloud; the conversation so far is below and the earlier replies are that chat's agent's, not yours; the folder holds its repository at that turn; carry on from where it ended; tool state was not restored",
        provenance_line(source)
    );
    if has_setup {
        note.push_str(
            "; the owner's environment recipe is in .git/cmux-share-fork-setup.sh and has not been run: read it before running any of it",
        );
    }
    note
}

/// A remote the forker's machine may clone: `https://` with no credentials in it.
pub fn cloneable(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else { return false };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    !authority.is_empty()
        && !authority.contains('@')
        && !url.chars().any(|c| c.is_control() || c.is_whitespace())
}

/// A commit id: 7 to 64 hex digits.
pub fn commit_id(head: &str) -> bool {
    (7..=64).contains(&head.len()) && head.bytes().all(|b| b.is_ascii_hexdigit())
}

fn refused(reason: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"reason": reason}))
}

/// The bundle, once the owner's cmux uploaded it.
async fn read_bundle(target: &Target) -> Result<Value, RpcError> {
    let client = crate::happy_dial::http_client()
        .timeout(READ_TIMEOUT)
        .build()
        .map_err(|e| RpcError::internal(format!("http client: {e}")))?;
    let deadline = Instant::now() + PENDING_FOR;
    loop {
        let reply = client
            .get(target.url())
            .bearer_auth(&target.claim)
            .send()
            .await
            .map_err(|e| refused("share.unreachable", format!("the share room: {e}")))?;
        match reply.status().as_u16() {
            200 => return body(reply).await,
            202 if Instant::now() + POLL_EVERY < deadline => tokio::time::sleep(POLL_EVERY).await,
            202 => {
                return Err(refused(
                    "share.fork_pending",
                    "the owner's cmux has not made the copy yet; try again in a minute",
                ));
            }
            409 => {
                let why = body(reply).await.unwrap_or_default();
                let reason = why.get("reason").and_then(Value::as_str).unwrap_or("share.refused");
                let reason = if reason.starts_with("share.") { reason } else { "share.refused" };
                return Err(refused(reason, "the owner's cmux did not make a copy"));
            }
            404 => {
                return Err(refused(
                    "share.fork_gone",
                    "this fork is unknown or past its hour; ask for a new one from the shared chat",
                ));
            }
            status => {
                return Err(refused(
                    "share.unreachable",
                    format!("the share room answered {status}"),
                ));
            }
        }
    }
}

/// A reply's JSON body, at most [`MAX_BUNDLE`] bytes.
async fn body(mut reply: reqwest::Response) -> Result<Value, RpcError> {
    if reply.content_length().is_some_and(|n| n as usize > MAX_BUNDLE) {
        return Err(refused("share.fork_too_large", "the fork is larger than 16 MiB"));
    }
    let mut bytes = Vec::new();
    while let Some(chunk) =
        reply.chunk().await.map_err(|e| refused("share.unreachable", format!("read: {e}")))?
    {
        if bytes.len() + chunk.len() > MAX_BUNDLE {
            return Err(refused("share.fork_too_large", "the fork is larger than 16 MiB"));
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes)
        .map_err(|e| refused("share.fork_invalid", format!("the fork is not JSON: {e}")))
}

/// One git step in `cwd`, bounded by `timeout`; its stderr in the error.
async fn git(cwd: &Path, args: &[&str], timeout: Duration) -> Result<(), String> {
    let mut cmd = tokio::process::Command::new("git");
    cmd.args(["-c", "protocol.allow=never", "-c", "protocol.https.allow=always"])
        .args(args)
        .current_dir(cwd)
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let run = cmd.output();
    let out = tokio::time::timeout(timeout, run)
        .await
        .map_err(|_| format!("git {} took over {} s", args[0], timeout.as_secs()))?
        .map_err(|e| format!("git {}: {e}", args[0]))?;
    if out.status.success() {
        return Ok(());
    }
    let err = String::from_utf8_lossy(&out.stderr);
    Err(format!("git {}: {}", args[0], one_line(&err, 400)))
}

/// The folder at the fork's turn: the owner's remote at `head` with the diff applied, or a new
/// repository holding the diff alone. `setup` is kept in its git dir.
async fn land_folder(dir: &Path, repo: Option<&Repo>, setup: Option<&str>) -> Result<(), String> {
    let parent = dir.parent().ok_or("no parent folder")?;
    std::fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
    let name = dir.file_name().and_then(|n| n.to_str()).ok_or("a folder name")?;
    let remote = repo.and_then(|r| r.remote_url.as_deref()).filter(|u| !u.is_empty());
    match remote {
        Some(url) => {
            if !cloneable(url) {
                return Err("the owner's remote is not an https address cmux clones".into());
            }
            git(parent, &["clone", "--quiet", "--no-checkout", "--", url, name], CLONE_TIMEOUT)
                .await?;
            let head = repo.and_then(|r| r.head.as_deref()).unwrap_or_default();
            if !commit_id(head) {
                return Err("the fork's head is not a commit id".into());
            }
            git(dir, &["checkout", "--quiet", "--detach", head], GIT_TIMEOUT).await?;
        }
        None => {
            std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
            git(dir, &["init", "--quiet"], GIT_TIMEOUT).await?;
        }
    }
    let diff = repo.and_then(|r| r.diff.as_deref()).filter(|d| !d.trim().is_empty());
    if let Some(diff) = diff {
        let patch = dir.join(".git").join("cmux-share-fork.diff");
        std::fs::write(&patch, diff).map_err(|e| format!("{}: {e}", patch.display()))?;
        let patch = patch.to_string_lossy().into_owned();
        git(dir, &["apply", "--binary", "--whitespace=nowarn", &patch], GIT_TIMEOUT).await?;
    }
    if let Some(setup) = setup.filter(|s| !s.trim().is_empty()) {
        let path = setup_path(dir);
        std::fs::write(&path, setup).map_err(|e| format!("{}: {e}", path.display()))?;
    }
    Ok(())
}

/// Writes the new chat as an `acpmux.bundle.v1` folder `import` reads.
fn write_import(
    staged: &Path,
    id: &str,
    meta: &Value,
    records: &[EventRecord],
) -> std::io::Result<()> {
    use std::io::Write;
    std::fs::create_dir_all(staged.join("events"))?;
    std::fs::write(staged.join("session.json"), meta.to_string())?;
    let manifest = json!({
        "schema": "acpmux.bundle.v1", "id": id, "eventCount": records.len(),
        "lastSeq": records.len(), "native": [], "harness": [],
    });
    std::fs::write(staged.join("manifest.json"), manifest.to_string())?;
    let mut log = std::io::BufWriter::new(std::fs::File::create(
        staged.join("events").join("000001.ndjson"),
    )?);
    for record in records {
        writeln!(log, "{}", serde_json::to_string(record)?)?;
    }
    log.flush()
}

/// The harness the chat runs here: the owner's when this daemon has it, else this daemon's
/// default, else its first.
async fn harness_here(hub: &Hub, wanted: Option<&str>) -> Result<String, RpcError> {
    let config = hub.config.read().await;
    if let Some(h) = wanted.filter(|h| config.harnesses.contains_key(*h)) {
        return Ok(h.to_owned());
    }
    if let Some(h) = config.default_harness.as_deref().filter(|h| config.harnesses.contains_key(*h))
    {
        return Ok(h.to_owned());
    }
    config
        .harnesses
        .keys()
        .min()
        .cloned()
        .ok_or_else(|| RpcError::internal("no agent is configured on this host"))
}

/// `_acpmux/share_fork_land`. Only the person asks (`server/auto_gate.rs`).
pub(crate) async fn land(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let target = Target::from_params(params).map_err(|e| refused("share.not_a_link", e))?;
    let raw = read_bundle(&target).await?;
    let bundle: Bundle = serde_json::from_value(raw)
        .map_err(|e| refused("share.fork_invalid", format!("the fork: {e}")))?;
    if bundle.format != FORMAT {
        return Err(refused("share.fork_invalid", format!("the fork is {:?}", bundle.format)));
    }
    let id = uuid::Uuid::now_v7().to_string();
    let root = crate::config::home().join("share-forks");
    let cwd = root.join(&id);
    let setup = bundle.env.as_ref().and_then(|e| e.setup.as_deref());
    land_folder(&cwd, bundle.repo.as_ref(), setup)
        .await
        .map_err(|e| refused("share.fork_folder", format!("the fork's folder: {e}")))?;
    let harness = harness_here(hub, bundle.source.harness.as_deref()).await?;
    let records = chat_records(&bundle.records);
    let meta = session_meta(&id, &bundle.source, &harness, &cwd, crate::store::now_ms());
    let staged = root.join(".import").join(&id);
    write_import(&staged, &id, &meta, &records)
        .map_err(|e| RpcError::internal(format!("stage the fork: {e}")))?;
    let imported = hub.import(&staged, None).await;
    // The staged folder is this call's own; the chat's log is the store's copy now.
    let _ = std::fs::remove_dir_all(&staged);
    let s: Arc<Session> = imported?;
    hub.append(&s, "mux", "forked", provenance_record(&bundle, &target));
    if !records.is_empty() {
        let has_setup = setup.is_some_and(|s| !s.trim().is_empty());
        *s.rehydrate_note.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(briefing(&bundle, has_setup));
        s.rehydrate.store(true, Ordering::SeqCst);
    }
    let cloud = if params.get("cloud").and_then(Value::as_bool) == Some(false) {
        json!({"status": "here"})
    } else {
        to_cloud(hub, &s).await
    };
    Ok(json!({
        "session": hub.session_summary(&s),
        "provenance": provenance_line(&bundle.source),
        "cwd": cwd,
        "cloud": cloud,
    }))
}

/// Auto keeps the chat in the person's Cloud, as `_acpmux/chat_move --on cloud` would; a daemon
/// with no Cloud keeps it here and says why.
async fn to_cloud(hub: &Arc<Hub>, s: &Arc<Session>) -> Value {
    use crate::auto_session::surface::{Ask, chat};
    let set = crate::chat_place::Place::Cloud.set_params(&s.id);
    match chat(hub, s, &set, Ask::Set).await {
        Ok(answer) => {
            let row = answer.get("autoSession").cloned().unwrap_or(Value::Null);
            let status = if row.get("moving").is_some() { "moving" } else { "moved" };
            json!({"status": status, "autoSession": row})
        }
        Err(e) => json!({"status": "here", "error": e.message}),
    }
}

#[cfg(test)]
#[path = "share_fork_land_tests.rs"]
mod tests;

//! A guest forks the shared chat into its own cloud (RFD 0115 build step 4; cmux-platform
//! `docs/chat-share-fork.md`). The room sends the host `guest_fork {fork_id, guest_id, through?}`;
//! this daemon decides and either answers `fork_refused {fork_id, reason}` or uploads the bundle,
//! `PUT {room}/v1/chat-shares/{share}/forks/{fork_id}` with the host token.
//!
//! Who may fork: an active guest whose role is Talk or Drive ([`role_of`]); a View guest never
//! (`share.forbidden`). What the bundle holds, `cmux.share-fork.v1`, is built from an allowlist:
//! `source` (title, harness, turn, through seq), the records the guest itself is relayed (read
//! over a guest-bound connection, so the daemon's own guest filter applies, each cut as the relay
//! cuts it), the folder's git state (`head`, `branch`, a remote with no credentials, and the
//! working tree's `git diff --binary` from a pushed commit) and `env`. Every string of the records,
//! the title and the diff goes through the secret masker the binary installs
//! ([`Mux::set_share_fork_masker`], acpmux's `secret_scan::mask`); with none installed a fork is
//! refused. Never the machine image, the home directory, logins, environment values, spawn
//! arguments or native harness files. A bundle over [`MAX_BUNDLE`] is refused, `share.too_large`;
//! any other failure `share.refused`.
//!
//! The work runs off the host socket's task; its refusal comes back to the socket as
//! [`relay::Out::Room`].

use crate::server::MuxControlClientsExt as _;
use std::io::Read as _;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, OnceLock};
use std::time::Duration;

use cmux_json::JsonSet as _;
use cmux_process::{Command, Stdio};
use cmux_scope::Scope;
use serde_json::{Map, Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::sync::mpsc;

use super::super::{GuestState, Role, ShareState, role_of};
use super::{call, change, relay, shares};
use cmux_tui_core::mux::Mux;
use crate::server::{RenderService, claim_connection, handle_connection_with_permit, transport};

/// The bundle's format.
pub(super) const FORMAT: &str = "cmux.share-fork.v1";
/// The largest bundle the room takes.
pub(super) const MAX_BUNDLE: usize = 16 * 1024 * 1024;
/// Forks this daemon builds at once (each holds up to [`MAX_BUNDLE`] twice); past it, `share.busy`.
const MAX_FORKS: usize = 2;
/// Reading the records and the folder, and the upload.
const READ: Duration = Duration::from_secs(60);
const UPLOAD: Duration = Duration::from_secs(120);

static MASK: OnceLock<fn(&str) -> String> = OnceLock::new();
static FORKS: AtomicUsize = AtomicUsize::new(0);
/// The owner of the forks being built: a fork is work of this daemon, not of the socket that
/// asked (its refusal goes to whichever socket is open then).
static WORK: LazyLock<Scope> = LazyLock::new(|| Scope::new("share-fork"));

pub trait MuxShareForkExt {
    /// Installs the secret masker a fork's bundle goes through (the cmux-tui binary installs
    /// acpmux's `secret_scan::mask`). With none, every fork is refused.
    fn set_share_fork_masker(&self, mask: fn(&str) -> String);
}

impl MuxShareForkExt for Mux {
    fn set_share_fork_masker(&self, mask: fn(&str) -> String) {
        let _ = MASK.set(mask);
    }
}

fn masker() -> Option<fn(&str) -> String> {
    MASK.get().copied()
}

/// The frame that refuses `fork_id`.
pub(super) fn refused(fork_id: &str, reason: &str) -> Value {
    json!({"v": 1, "t": "fork_refused", "fork_id": fork_id, "reason": reason})
}

/// A fork id goes in the upload's path: the room mints it URL-safe.
fn valid_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// What a fork needs of its share: the chat, and the room to upload to.
struct Ask {
    session: String,
    url: String,
    host_token: zeroize::Zeroizing<String>,
}

/// Whether a guest of this state and role may fork: an active Talk or Drive guest.
pub(super) fn may_fork(state: GuestState, role: Role) -> bool {
    state == GuestState::Active && matches!(role, Role::Talk | Role::Drive)
}

/// `guest`'s fork of the active share `share_id`, if it may fork; `Err` with the refusal.
fn ask(mux: &Mux, share_id: &str, guest: &str) -> Result<Ask, &'static str> {
    let ask = change(mux, share_id, |s| {
        let may = s.state == ShareState::Active
            && s.guests
                .iter()
                .any(|g| g.guest_id == guest && may_fork(g.state, role_of(g, &s.invitees)));
        if !may {
            return (Err("share.forbidden"), false);
        }
        let room = (s.room_str("url"), s.room_str("host_token"));
        let (Some(url), Some(token)) = room else { return (Err("share.refused"), false) };
        let ask = Ask {
            session: s.session.clone(),
            url: url.to_owned(),
            host_token: zeroize::Zeroizing::new(token.to_owned()),
        };
        (Ok(ask), false)
    });
    ask.unwrap_or(Err("share.forbidden"))
}

/// One fork being built; dropping it frees its place.
struct Slot;

impl Slot {
    fn take() -> Option<Self> {
        FORKS
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| (n < MAX_FORKS).then_some(n + 1))
            .ok()
            .map(|_| Self)
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        FORKS.fetch_sub(1, Ordering::AcqRel);
    }
}

/// The room's `guest_fork`: refused at once (what to send back), or built and uploaded off this
/// task, its refusal sent through `out`.
pub(super) fn guest_fork(
    mux: &Arc<Mux>,
    share_id: &str,
    frame: &Value,
    out: &mpsc::UnboundedSender<relay::Out>,
) -> Vec<Value> {
    let Some(fork_id) = frame.get("fork_id").and_then(Value::as_str).filter(|id| valid_id(id))
    else {
        return Vec::new();
    };
    let guest = frame.get("guest_id").and_then(Value::as_str).unwrap_or_default();
    let through = frame.get("through").and_then(Value::as_u64);
    let ask = match ask(mux, share_id, guest) {
        Ok(ask) => ask,
        Err(reason) => return vec![refused(fork_id, reason)],
    };
    let Some(mask) = masker() else { return vec![refused(fork_id, "share.refused")] };
    let Some(slot) = Slot::take() else { return vec![refused(fork_id, "share.busy")] };
    let (mux, share_id, guest, fork_id) =
        (mux.clone(), share_id.to_owned(), guest.to_owned(), fork_id.to_owned());
    let out = out.clone();
    WORK.spawn_until_cancelled("share-fork", async move {
        let _slot = slot;
        let done = upload(&mux, (&share_id, &guest, &fork_id), through, ask, mask).await;
        if let Err(reason) = done {
            let _ = out.send(relay::Out::Room(refused(&fork_id, reason)));
        }
    });
    Vec::new()
}

async fn upload(
    mux: &Arc<Mux>,
    (share_id, guest, fork_id): (&str, &str, &str),
    through: Option<u64>,
    ask: Ask,
    mask: fn(&str) -> String,
) -> Result<(), &'static str> {
    let read = tokio::time::timeout(READ, history(mux, share_id, guest, through));
    let history = read.await.map_err(|_| "share.refused")??;
    let (folder_mux, session) = (mux.clone(), ask.session.clone());
    let folder = tokio::task::spawn_blocking(move || folder(&folder_mux, &session));
    let (info, repo) = tokio::time::timeout(READ, folder)
        .await
        .map_err(|_| "share.refused")?
        .map_err(|_| "share.refused")??;
    let text = |value: &Value, key: &str| {
        value.get(key).and_then(Value::as_str).filter(|t| !t.is_empty()).map(str::to_owned)
    };
    let session = &history.session;
    let source = Source {
        title: text(session, "title")
            .or_else(|| text(session, "name"))
            .or_else(|| text(&info, "title"))
            .or_else(|| text(&info, "name")),
        harness: text(session, "harness").or_else(|| text(&info, "harness")),
    };
    let body = bundle(&source, history.records, through, repo, mask)?;
    let url = format!("{}/v1/chat-shares/{share_id}/forks/{fork_id}", ask.url);
    match call(reqwest::Method::PUT, &url, &ask.host_token, Some(&body), UPLOAD).await {
        Some((200..=299, _)) => Ok(()),
        Some((413, _)) => Err("share.too_large"),
        _ => Err("share.refused"),
    }
}

/// What `source` says of the chat besides what the records give.
#[derive(Default)]
pub(super) struct Source {
    pub(super) title: Option<String>,
    pub(super) harness: Option<String>,
}

/// The chat's folder's git state.
#[derive(Debug, PartialEq)]
pub(super) struct Repo {
    pub(super) remote_url: Option<String>,
    pub(super) head: String,
    pub(super) branch: Option<String>,
    pub(super) diff: String,
}

/// Every string of `value` masked.
fn masked(value: Value, mask: fn(&str) -> String) -> Value {
    match value {
        Value::String(text) => Value::String(mask(&text)),
        Value::Array(items) => items.into_iter().map(|item| masked(item, mask)).collect(),
        Value::Object(map) => {
            Value::Object(map.into_iter().map(|(key, item)| (key, masked(item, mask))).collect())
        }
        other => other,
    }
}

fn seq(record: &Value) -> Option<u64> {
    record.get("seq").and_then(Value::as_u64)
}

/// The `cmux.share-fork.v1` bundle: only its allowlisted keys, the records through `through` (all
/// when absent) oldest first, each cut and masked, the diff masked; `share.too_large` past
/// [`MAX_BUNDLE`].
pub(super) fn bundle(
    source: &Source,
    records: Vec<Value>,
    through: Option<u64>,
    repo: Option<Repo>,
    mask: fn(&str) -> String,
) -> Result<Value, &'static str> {
    let mut records: Vec<Value> = records
        .into_iter()
        .filter(|record| seq(record).is_some_and(|s| through.is_none_or(|through| s <= through)))
        .collect();
    records.sort_by_key(|record| seq(record).unwrap_or(0));
    records.dedup_by_key(|record| seq(record));
    let through_seq = records.last().and_then(seq).or(through).unwrap_or(0);
    let turn = records
        .iter()
        .filter(|record| record.get("kind").and_then(Value::as_str) == Some("user_message"))
        .count();
    let records: Vec<Value> =
        records.into_iter().map(|record| masked(relay::cut(record), mask)).collect();
    let mut chat = Map::new();
    if let Some(title) = &source.title {
        chat.insert("title".into(), json!(mask(title)));
    }
    if let Some(harness) = &source.harness {
        chat.insert("harness".into(), json!(harness));
    }
    chat.insert("turn".into(), json!(turn));
    chat.insert("through_seq".into(), json!(through_seq));
    let mut body = json!({"format": FORMAT, "source": chat, "records": records, "env": {}});
    if let Some(repo) = repo {
        let mut out = json!({"head": repo.head, "diff": mask(&repo.diff)});
        if let Some(remote) = repo.remote_url {
            out.set("remote_url", json!(mask(&remote)));
        }
        if let Some(branch) = repo.branch {
            out.set("branch", json!(branch));
        }
        body.set("repo", out);
    }
    let size = serde_json::to_vec(&body).map_or(usize::MAX, |bytes| bytes.len());
    if size > MAX_BUNDLE {
        return Err("share.too_large");
    }
    Ok(body)
}

/// The records the guest is relayed, through `through`, and the chat the attachment names.
struct History {
    records: Vec<Value>,
    session: Value,
}

/// Reads the guest's records over a guest-bound connection, as its relay does: bound, attached,
/// then paged back to the first. `share.too_large` once those through `through` pass
/// [`MAX_BUNDLE`].
async fn history(
    mux: &Arc<Mux>,
    share_id: &str,
    guest: &str,
    through: Option<u64>,
) -> Result<History, &'static str> {
    let bridge = &shares(mux).bridge;
    let render = bridge.render.get_or_init(|| Arc::new(RenderService::new())).clone();
    let permit = claim_connection(mux.connection_stats()).ok_or("share.busy")?;
    let (ours, daemons) = std::os::unix::net::UnixStream::pair().map_err(|_| "share.refused")?;
    ours.set_nonblocking(true).map_err(|_| "share.refused")?;
    let ours = tokio::net::UnixStream::from_std(ours).map_err(|_| "share.refused")?;
    let serve_mux = mux.clone();
    let serve = move || {
        let stream: Box<dyn transport::Stream> = Box::new(daemons);
        handle_connection_with_permit(serve_mux, stream, render, Some(permit));
    };
    std::thread::Builder::new()
        .name("mux-share-fork".into())
        .spawn(serve)
        .map_err(|_| "share.refused")?;
    let (read, mut write) = ours.into_split();
    let mut lines = BufReader::new(read).lines();
    let mut next = 0u64;
    let mut ask = async |mut frame: Value| -> Result<Value, &'static str> {
        next += 1;
        frame.set("id", json!(next));
        let mut line = frame.to_string();
        line.push('\n');
        write.write_all(line.as_bytes()).await.map_err(|_| "share.refused")?;
        loop {
            let line = lines.next_line().await.ok().flatten().ok_or("share.refused")?;
            let Ok(reply) = serde_json::from_str::<Value>(&line) else { continue };
            if let Some(event) = reply.get("event").and_then(Value::as_str) {
                if event == "agent-session-closed" {
                    return Err("share.refused");
                }
                continue;
            }
            if reply.get("id").and_then(Value::as_u64) != Some(next) {
                continue;
            }
            if reply.get("ok") != Some(&Value::Bool(true)) {
                return Err("share.refused");
            }
            return Ok(reply.get("data").cloned().unwrap_or(Value::Null));
        }
    };
    let bind = json!({"cmd": "agent-session-proxy-bind",
        "link_guest": {"share_id": share_id, "guest_id": guest}});
    ask(bind).await?;
    let attach = json!({"cmd": "agent-session-attach", "surface": 0, "limit": relay::PAGE,
        "kinds": ["transcript"]});
    let mut data = ask(attach).await?;
    let session = data.get("session").cloned().unwrap_or(Value::Null);
    let mut records = Vec::new();
    let mut bytes = 0usize;
    loop {
        let page = relay::ordered(&data);
        let more = data.get("hasMore") == Some(&Value::Bool(true));
        let Some(oldest) = page.first().and_then(seq) else { break };
        for record in page {
            if seq(&record).is_some_and(|s| through.is_none_or(|through| s <= through)) {
                bytes = bytes.saturating_add(relay::cut(record.clone()).to_string().len());
                if bytes > MAX_BUNDLE {
                    return Err("share.too_large");
                }
                records.push(record);
            }
        }
        if !more || oldest <= 1 {
            break;
        }
        let older = json!({"cmd": "agent-session-events", "surface": 0, "before_seq": oldest,
            "limit": relay::PAGE, "kinds": ["transcript"]});
        data = ask(older).await?;
    }
    Ok(History { records, session })
}

/// The chat's row (`_acpmux/info`, `row: true`) and its folder's git state: none for a chat with
/// no folder, or one that is no git work tree with a commit.
fn folder(mux: &Mux, session: &str) -> Result<(Value, Option<Repo>), &'static str> {
    use crate::server::agent_session_attach::agent_session_link::AcpmuxLink;
    let socket = mux.control_clients().agent_sessions.socket().ok_or("share.refused")?;
    let link = AcpmuxLink::connect(&socket, |_| {}).map_err(|_| "share.refused")?;
    let params = json!({"sessionId": session, "row": true, "waitLogs": false});
    let info = link.call("_acpmux/info", params, Duration::from_secs(5));
    link.close();
    let info = info.map_err(|_| "share.refused")?;
    let cwd = info.get("cwd").and_then(Value::as_str).filter(|cwd| !cwd.is_empty());
    let repo = match cwd {
        Some(cwd) => repo_of(Path::new(cwd))?,
        None => None,
    };
    Ok((info, repo))
}

/// `git -C dir ARGS`'s output, at most `limit` bytes (`Err` past it); `None` when it fails. No
/// pager, prompt, optional lock or fsmonitor hook.
fn git(dir: &Path, args: &[&str], limit: usize) -> Option<Result<Vec<u8>, &'static str>> {
    let mut child = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "core.fsmonitor=false", "-c", "core.pager=cat", "--no-pager"])
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut out = Vec::new();
    let read = child.stdout.take()?.take(limit as u64 + 1).read_to_end(&mut out);
    if read.is_err() || out.len() > limit {
        let _ = child.kill();
        let _ = child.wait();
        return Some(Err("share.too_large")).filter(|_| read.is_ok());
    }
    child.wait().ok()?.success().then_some(Ok(out))
}

/// One line of git's output.
fn line(dir: &Path, args: &[&str]) -> Option<String> {
    let out = git(dir, args, 4096)?.ok()?;
    let text = String::from_utf8(out).ok()?.trim().to_owned();
    (!text.is_empty()).then_some(text)
}

/// A remote's URL with no credentials: an `https://user:token@host/...` loses its user and
/// password, query and fragment; an scp-like `git@host:o/r.git` stays.
pub(super) fn clean_remote(raw: &str) -> Option<String> {
    if !raw.contains("://") {
        // scp-like `[user@]host:path`; anything else is a path on this machine.
        // Only a `git@` user stays (a `user:token@host:path` loses its user and token).
        let (user_host, path) = raw.split_once(':')?;
        let (user, host) = user_host.rsplit_once('@').unwrap_or(("", user_host));
        let fine = !host.is_empty()
            && !host.contains('/')
            && !path.is_empty()
            && !path.split('/').next().unwrap_or_default().contains('@');
        let user = if user == "git" { "git@" } else { "" };
        return fine.then(|| format!("{user}{host}:{path}"));
    }
    let mut url = url::Url::parse(raw).ok()?;
    if !matches!(url.scheme(), "https" | "http" | "ssh" | "git") {
        return None;
    }
    url.set_username("").ok()?;
    url.set_password(None).ok()?;
    url.set_query(None);
    url.set_fragment(None);
    Some(url.to_string())
}

/// `dir`'s git state: `head` a commit its remote has where one does (HEAD when pushed, else its
/// merge base with the upstream or the remote's default branch), and the working tree's diff from
/// it, so a forker who fetches the remote lands the folder as it is. With no such commit the remote
/// is left out and `head` is HEAD.
pub(super) fn repo_of(dir: &Path) -> Result<Option<Repo>, &'static str> {
    let Some(head) = line(dir, &["rev-parse", "--verify", "-q", "HEAD^{commit}"]) else {
        return Ok(None);
    };
    let branch = line(dir, &["symbolic-ref", "--short", "-q", "HEAD"]);
    let remote_name = branch
        .as_ref()
        .and_then(|branch| line(dir, &["config", "--get", &format!("branch.{branch}.remote")]))
        .unwrap_or_else(|| "origin".to_owned());
    let remote = line(dir, &["remote", "get-url", &remote_name]).and_then(|url| clean_remote(&url));
    let refs = format!("refs/remotes/{remote_name}");
    let pushed = remote.as_ref().and_then(|_| {
        if line(dir, &["for-each-ref", "--count=1", "--contains", &head, &refs]).is_some() {
            return Some(head.clone());
        }
        ["@{upstream}", &format!("{refs}/HEAD")]
            .into_iter()
            .find_map(|base| line(dir, &["merge-base", &head, base]))
    });
    let (head, remote_url) = match pushed {
        Some(base) => (base, remote),
        None => (head, None),
    };
    let diff =
        match git(dir, &["diff", "--binary", "--no-color", "--no-ext-diff", &head], MAX_BUNDLE) {
            Some(Ok(diff)) => String::from_utf8_lossy(&diff).into_owned(),
            Some(Err(reason)) => return Err(reason),
            None => return Err("share.refused"),
        };
    Ok(Some(Repo { remote_url, head, branch, diff }))
}

#[cfg(test)]
#[path = "agent_session_share_fork_tests.rs"]
mod tests;

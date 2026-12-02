//! The laptop's live sync of a chat's folder with the Cloud machine that holds it
//! ([`super::super::runtime::live`]), through the bundled CLI (`CMUX_BIN`).
//!
//! Start: `cmux carrier serve --machine M --socket S` gives the machine's daemon a local socket,
//! signed in as the person (the app's token, renewed on its stdin before it expires), then
//! `cmux link live start --socket S --at REMOTE --chat ID FOLDER` starts the folder's sync, which
//! answers after the first catch-up and runs on in a process of its own. REMOTE is where the
//! machine keeps the chat: `~/Projects/auto/<chat id>` of its user.
//!
//! Stop: `cmux link live stop --chat ID`, then the carrier. A start for a chat that already
//! syncs with that machine does nothing; one for another machine stops the old one first.
//!
//! Each chat has one worker that runs its asks in the order made, so a stop asked before an
//! import is done before the import waits ends ([`LiveSync::settled`]).

use std::collections::HashMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_cloud_api::auto_sessions::OwnerSignIn;
use futures::future::BoxFuture;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

use crate::auto_session::runtime::live::{LiveSync, LiveTo};

/// Where a Cloud machine keeps the chats it holds (`machine::chats_root` of its user).
pub(crate) const MACHINE_CHATS: &str = "/home/cmux/Projects/auto";

/// How long the carrier may take to listen.
const CARRIER_READY: Duration = Duration::from_secs(30);

/// How long the first catch-up may take.
const START_WAIT: Duration = Duration::from_secs(600);

/// How long a stop may take (`link live stop` waits for its server, then signals it).
const STOP_WAIT: Duration = Duration::from_secs(30);

/// How often the carrier gets a fresh token: well inside the app's ten-minute tokens.
const TOKEN_EVERY: Duration = Duration::from_secs(240);

/// One ask of a chat's worker.
enum Ask {
    Set(Option<LiveTo>),
    Settled(oneshot::Sender<()>),
}

/// The carrier of a chat that syncs now.
struct Carrier {
    machine: String,
    child: Child,
    /// Ends the carrier's helper (its stderr and its token renewals).
    helper: CancellationToken,
}

/// The live sync of every chat on this laptop, through `cmux`.
pub(crate) struct CliLive<S> {
    inner: Arc<Inner<S>>,
    workers: Mutex<HashMap<String, mpsc::UnboundedSender<Ask>>>,
}

struct Inner<S> {
    cmux: OsString,
    sign_in: S,
    /// Holds the carriers' sockets: only this user may write it.
    dir: PathBuf,
    /// Where the machine keeps the chats.
    remote_root: String,
    scope: cmux_scope::Scope,
}

impl<S: OwnerSignIn + Send + Sync + 'static> CliLive<S> {
    /// `cmux` is the CLI, `dir` the folder for the carriers' sockets, `scope` owns the workers.
    pub(crate) fn new(
        cmux: OsString,
        sign_in: S,
        dir: PathBuf,
        remote_root: &str,
        scope: cmux_scope::Scope,
    ) -> CliLive<S> {
        let remote_root = remote_root.trim_end_matches('/').to_owned();
        CliLive {
            inner: Arc::new(Inner { cmux, sign_in, dir, remote_root, scope }),
            workers: Mutex::new(HashMap::new()),
        }
    }

    fn tell(&self, chat: &str, ask: Ask) {
        let mut workers = self.workers.lock().unwrap_or_else(|e| e.into_inner());
        let sender = workers.entry(chat.to_owned()).or_insert_with(|| {
            let (tx, rx) = mpsc::unbounded_channel();
            let inner = self.inner.clone();
            let chat = chat.to_owned();
            drop(self.inner.scope.spawn_until_cancelled("auto-session live sync", async move {
                worker(inner, chat, rx).await;
            }));
            tx
        });
        // The worker ends only with the scope, and then nobody waits for it.
        let _ = sender.send(ask);
    }
}

impl<S: OwnerSignIn + Send + Sync + 'static> LiveSync for CliLive<S> {
    fn set(&self, chat: &str, to: Option<LiveTo>) {
        self.tell(chat, Ask::Set(to));
    }

    fn settled(&self, chat: &str) -> BoxFuture<'static, ()> {
        let (tx, rx) = oneshot::channel();
        self.tell(chat, Ask::Settled(tx));
        Box::pin(async move {
            let _ = rx.await;
        })
    }
}

async fn worker<S: OwnerSignIn + Send + Sync + 'static>(
    inner: Arc<Inner<S>>,
    chat: String,
    mut asks: mpsc::UnboundedReceiver<Ask>,
) {
    let mut carrier: Option<Carrier> = None;
    while let Some(ask) = asks.recv().await {
        match ask {
            Ask::Settled(done) => {
                let _ = done.send(());
            }
            Ask::Set(None) => stop(&inner, &chat, &mut carrier).await,
            Ask::Set(Some(to)) => {
                if carrier.as_ref().is_some_and(|c| c.machine == to.machine) {
                    continue;
                }
                stop(&inner, &chat, &mut carrier).await;
                match start(&inner, &chat, &to).await {
                    Ok(started) => carrier = Some(started),
                    Err(error) => {
                        tracing::warn!(session = %chat, machine = %to.machine,
                            "auto session: live sync did not start: {error}");
                    }
                }
            }
        }
    }
    stop(&inner, &chat, &mut carrier).await;
}

/// Ends the chat's sync and its carrier, when it has one.
async fn stop<S>(inner: &Inner<S>, chat: &str, carrier: &mut Option<Carrier>) {
    let Some(mut running) = carrier.take() else { return };
    let mut cmd = Command::new(&inner.cmux);
    cmd.args(["link", "live", "stop", "--chat", chat]);
    if let Err(error) = run(cmd, STOP_WAIT).await {
        tracing::warn!(session = %chat, "auto session: live sync did not stop: {error}");
    }
    running.helper.cancel();
    let _ = running.child.start_kill();
    let _ = tokio::time::timeout(STOP_WAIT, running.child.wait()).await;
    tracing::info!(session = %chat, machine = %running.machine, "auto session: live sync stopped");
}

/// The carrier's socket for `chat`.
fn socket_of(dir: &Path, chat: &str) -> PathBuf {
    // Short: a Unix socket's path has room for about 100 bytes.
    let name: String = chat.chars().filter(char::is_ascii_alphanumeric).take(24).collect();
    dir.join(format!("{name}.sock"))
}

/// Starts the carrier and the chat's sync.
async fn start<S: OwnerSignIn + Send + Sync + 'static>(
    inner: &Arc<Inner<S>>,
    chat: &str,
    to: &LiveTo,
) -> Result<Carrier, String> {
    make_private_dir(&inner.dir).map_err(|e| format!("{}: {e}", inner.dir.display()))?;
    let signed = inner.sign_in.sign_in().await?;
    let socket = socket_of(&inner.dir, chat);
    let mut cmd = Command::new(&inner.cmux);
    cmd.args(["carrier", "serve", "--machine", &to.machine, "--socket"])
        .arg(&socket)
        .args(["--cloud-api", &signed.api]);
    if let Some(team) = to.team.as_ref().or(signed.team.as_ref()) {
        cmd.args(["--team", team]);
    }
    cmd.env("CMUX_CLOUD_ACCESS_TOKEN", &signed.credential)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd.spawn().map_err(|e| format!("carrier: {e}"))?;
    let stderr = child.stderr.take().ok_or("carrier: no stderr")?;
    let stdin = child.stdin.take().ok_or("carrier: no stdin")?;
    let mut lines = BufReader::new(stderr).lines();
    let ready = tokio::time::timeout(CARRIER_READY, async {
        while let Ok(Some(line)) = lines.next_line().await {
            if is_ready(&line) {
                return Ok(());
            }
            if line.contains("\"ok\":false") {
                return Err(format!("carrier: {line}"));
            }
        }
        Err("carrier: ended before it listened".to_owned())
    })
    .await
    .unwrap_or_else(|_| Err("carrier: did not listen in time".to_owned()));
    if let Err(error) = ready {
        let _ = child.start_kill();
        return Err(error);
    }
    let helper = CancellationToken::new();
    let stopped = helper.clone();
    let renew = inner.clone();
    let name = chat.to_owned();
    drop(inner.scope.spawn_named("auto-session live carrier", async move {
        tokio::select! {
            () = stopped.cancelled() => {}
            () = carrier_helper(renew, name, stdin, lines) => {}
        }
    }));
    let remote = format!("{}/{chat}", inner.remote_root);
    let mut cmd = Command::new(&inner.cmux);
    cmd.args(["link", "live", "start", "--socket"])
        .arg(&socket)
        .args(["--at", &remote, "--chat", chat])
        .arg(&to.folder);
    if let Err(error) = run(cmd, START_WAIT).await {
        helper.cancel();
        let _ = child.start_kill();
        return Err(error);
    }
    tracing::info!(session = %chat, machine = %to.machine, "auto session: live sync started");
    Ok(Carrier { machine: to.machine.clone(), child, helper })
}

/// The carrier's ready line: `{"ok":true,"socket":PATH,"route":"carrier"}`.
fn is_ready(line: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(line).is_ok_and(|v| {
        v.get("ok").and_then(serde_json::Value::as_bool) == Some(true) && v.get("socket").is_some()
    })
}

/// Reads the carrier's stderr (a full pipe would stop it) and hands it a fresh token in time.
async fn carrier_helper<S: OwnerSignIn + Send + Sync + 'static>(
    inner: Arc<Inner<S>>,
    chat: String,
    mut stdin: ChildStdin,
    mut lines: tokio::io::Lines<BufReader<tokio::process::ChildStderr>>,
) {
    let mut every = tokio::time::interval(TOKEN_EVERY);
    every.tick().await;
    loop {
        tokio::select! {
            line = lines.next_line() => match line {
                Ok(Some(line)) if line.contains("\"ok\":false") => {
                    tracing::debug!(session = %chat, "auto session: live carrier: {line}");
                }
                Ok(Some(_)) => {}
                Ok(None) | Err(_) => return,
            },
            _ = every.tick() => {
                if let Ok(signed) = inner.sign_in.sign_in().await {
                    let line = serde_json::json!({"access_token": signed.credential});
                    if stdin.write_all(format!("{line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            }
        }
    }
}

/// Runs one CLI call: ok when it exits 0 within `limit`.
async fn run(mut cmd: Command, limit: Duration) -> Result<(), String> {
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
    match tokio::time::timeout(limit, cmd.output()).await {
        Err(_) => Err("cmux did not answer in time".to_owned()),
        Ok(Err(error)) => Err(format!("cmux: {error}")),
        Ok(Ok(out)) if out.status.success() => Ok(()),
        Ok(Ok(out)) => {
            let text = String::from_utf8_lossy(&out.stdout);
            Err(text.lines().next().unwrap_or("cmux failed").chars().take(300).collect())
        }
    }
}

fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(all(test, unix, acpmux_tests_rest))]
#[path = "live_tests.rs"]
mod tests;

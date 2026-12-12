//! The standby helper, `cmux-mobile-host standby --bundle-id <id>` (PROTOCOL.md "Starting cmux from a
//! phone"): a launchd agent of the app that, while `standby.json` exists, holds this Mac's standby
//! socket with the standby key and answers each wake. It holds no account credential, and the only
//! thing it ever starts is the app `standby.json` names, hidden and never activated.

use std::path::{Path, PathBuf};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio_tungstenite::tungstenite::Message;

use crate::standby::{
    Judge, Refusal, StandbyConfig, StandbyKey, Verdict, WakeRecord, WakeRequest, WakeResult, append_wake,
};

/// How often the helper looks for `standby.json` while it has none (the setting is off).
const IDLE_LOOK: Duration = Duration::from_secs(10);
/// How often it pings the service and re-reads `standby.json` while connected.
const PING_EVERY: Duration = Duration::from_secs(25);
const CONFIG_LOOK: Duration = Duration::from_secs(5);

/// What starts the app, as a seam for tests.
pub trait Launcher: Send + Sync {
    fn running(&self, app: &Path) -> bool;
    fn open(&self, app: &Path) -> Result<(), String>;
}

/// LaunchServices through `/usr/bin/open -g -j` (hidden, not activated).
pub struct SystemLauncher;

impl Launcher for SystemLauncher {
    fn running(&self, app: &Path) -> bool {
        crate::standby::app_running(app)
    }

    fn open(&self, app: &Path) -> Result<(), String> {
        let (program, args) = crate::standby::open_command(app);
        let status =
            std::process::Command::new(program).args(args).status().map_err(|error| error.to_string())?;
        if status.success() { Ok(()) } else { Err(format!("open exited with {status}")) }
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| i64::try_from(elapsed.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// Judges one wake and, when it passes, starts the app. Records every judged wake in `wakes.jsonl`.
pub fn answer(
    dir: &Path,
    judge: &mut Judge,
    launcher: &dyn Launcher,
    request: &WakeRequest,
    now: i64,
) -> (WakeResult, Option<Refusal>) {
    let config = StandbyConfig::read(dir);
    let (result, reason) = match &config {
        // The setting went off between the socket's open and this wake.
        None => (WakeResult::Refused, Some(Refusal::NotPaired)),
        Some(config) => match judge.judge(config, request, now) {
            Verdict::Refused(reason) => (WakeResult::Refused, Some(reason)),
            Verdict::Open => {
                let app = PathBuf::from(&config.app);
                if !app.join("Contents/Info.plist").is_file() {
                    (WakeResult::Refused, Some(Refusal::AppMissing))
                } else if launcher.running(&app) {
                    (WakeResult::Running, None)
                } else {
                    match launcher.open(&app) {
                        Ok(()) => {
                            judge.started(now);
                            (WakeResult::Starting, None)
                        }
                        Err(error) => {
                            tracing::warn!("opening the app failed: {error}");
                            (WakeResult::Refused, Some(Refusal::LaunchFailed))
                        }
                    }
                }
            }
        },
    };
    let name = config
        .as_ref()
        .and_then(|config| {
            config.phones.iter().find(|phone| phone.id.eq_ignore_ascii_case(&request.phone_device_id))
        })
        .map(|phone| phone.name.clone())
        .unwrap_or_default();
    let record = WakeRecord {
        at_ms: now,
        phone_device_id: request.phone_device_id.to_lowercase().chars().take(64).collect(),
        name,
        result,
        reason,
    };
    if let Err(error) = append_wake(dir, &record) {
        tracing::warn!("recording the wake failed: {error}");
    }
    tracing::info!(phone = %record.phone_device_id, ?result, ?reason, "wake judged");
    (result, reason)
}

/// Runs until the process is stopped: holds the standby socket while the setting is on.
pub async fn run(dir: PathBuf, launcher: std::sync::Arc<dyn Launcher>) {
    let mut judge = Judge::new();
    let mut backoff = Duration::from_secs(1);
    let mut last_issued = 0i64;
    loop {
        let (Some(config), Some(key)) = (StandbyConfig::read(&dir), StandbyKey::load(&dir)) else {
            tokio::time::sleep(IDLE_LOOK).await;
            continue;
        };
        // Strictly later than the last open: the service refuses a repeated or older one as a replay.
        last_issued = now_ms().max(last_issued + 1);
        let space = config.build_space.clone().unwrap_or_default();
        let Some(header) = key.header(&config.device_id, &space, last_issued) else {
            tokio::time::sleep(IDLE_LOOK).await;
            continue;
        };
        let opened = std::time::Instant::now();
        match cmux_mobile_link::signaling::connect_standby(
            &config.base_url,
            &config.device_id,
            &header,
            config.build_space.as_deref(),
        )
        .await
        {
            Ok(socket) => {
                tracing::info!(device = %config.device_id, "standby socket open");
                let reason = serve(&dir, &config, socket, &mut judge, launcher.as_ref()).await;
                tracing::info!(reason, "standby socket ended");
                backoff =
                    if opened.elapsed() > Duration::from_secs(20) { Duration::from_secs(1) } else { backoff };
            }
            Err(error) => tracing::warn!("standby socket failed: {error}"),
        }
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(Duration::from_secs(60));
    }
}

/// Serves one socket until it closes or `standby.json` changes (the setting went off, the key or
/// the Mac changed); returns why.
async fn serve<S>(
    dir: &Path,
    config: &StandbyConfig,
    socket: tokio_tungstenite::WebSocketStream<S>,
    judge: &mut Judge,
    launcher: &dyn Launcher,
) -> String
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let (mut sink, mut source) = socket.split();
    let mut ping = tokio::time::interval(PING_EVERY);
    let mut look = tokio::time::interval(CONFIG_LOOK);
    loop {
        tokio::select! {
            frame = source.next() => {
                let text = match frame {
                    Some(Ok(Message::Text(text))) => text.to_string(),
                    Some(Ok(Message::Close(close))) => return format!("closed: {close:?}"),
                    Some(Ok(_)) => continue,
                    Some(Err(error)) => return format!("error: {error}"),
                    None => return "ended".into(),
                };
                if text == "pong" {
                    continue;
                }
                let Ok(frame) = serde_json::from_str::<serde_json::Value>(&text) else { continue };
                match frame.get("type").and_then(serde_json::Value::as_str) {
                    Some("wake") => {
                        let id = frame.get("id").and_then(serde_json::Value::as_str).unwrap_or_default().to_owned();
                        let Some(request) = frame.get("request").cloned().and_then(|r| serde_json::from_value::<WakeRequest>(r).ok()) else {
                            continue;
                        };
                        let (result, reason) = answer(dir, judge, launcher, &request, now_ms());
                        let reply = serde_json::json!({ "type": "wake_result", "id": id, "result": result, "reason": reason });
                        if sink.send(Message::Text(reply.to_string().into())).await.is_err() {
                            return "send failed".into();
                        }
                    }
                    Some("standby_hello") => tracing::info!("standby accepted"),
                    Some("error") => tracing::warn!(frame = %text, "the service refused a frame"),
                    _ => {}
                }
            }
            _ = ping.tick() => {
                if sink.send(Message::Text(cmux_mobile_link::signaling::APP_PING.into())).await.is_err() {
                    return "ping failed".into();
                }
            }
            _ = look.tick() => {
                let now = StandbyConfig::read(dir);
                let same = now.as_ref().is_some_and(|c| c.device_id == config.device_id && c.base_url == config.base_url && c.build_space == config.build_space)
                    && dir.join(crate::standby::KEY_FILE).exists();
                if !same {
                    let _ = sink.send(Message::Close(None)).await;
                    return "standby.json changed".into();
                }
            }
        }
    }
}

/// `cmux-mobile-host standby --bundle-id <id> [--dir <dir>]`.
pub async fn main(args: &[String]) -> anyhow::Result<()> {
    let mut bundle_id = None;
    let mut dir = None;
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--bundle-id" => bundle_id = rest.next().cloned(),
            "--dir" => dir = rest.next().map(PathBuf::from),
            other => anyhow::bail!("unknown standby argument {other}"),
        }
    }
    let dir = match (dir, bundle_id) {
        (Some(dir), _) => dir,
        (None, Some(id)) if crate::standby::valid_bundle_id(&id) => {
            let home = std::env::var_os("HOME").map_or_else(|| PathBuf::from("."), PathBuf::from);
            crate::standby::default_dir(&home, &id)
        }
        _ => anyhow::bail!("standby needs --bundle-id <app bundle id> (or --dir)"),
    };
    tracing::info!(dir = %dir.display(), "standby helper");
    run(dir, std::sync::Arc::new(SystemLauncher)).await;
    Ok(())
}

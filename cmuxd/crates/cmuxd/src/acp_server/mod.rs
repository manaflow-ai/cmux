//! Built-in ACP + `_acpmux/*` Unix-socket & loopback WebSocket server (`cmuxd daemon run`).

mod chats_rpc;
#[cfg(unix)]
mod fd_unix;
pub mod format;
pub mod rpc;
pub mod ws;

use crate::acp_server::format::{
    format_chat_row, format_session_info, transcript_entry_to_notifications,
};
use crate::acp_server::rpc::{AcpConnState, dispatch_acp_rpc};
use crate::acp_server::ws::WsStream;
use crate::runtime::DaemonRuntime;
use cmuxd_net::LocalServer;
use cmuxd_proto::MAX_FRAME_BYTES;
use cmuxd_rpc::write_json_line;
use serde_json::{Value, json};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, BufReader};
use tokio::net::TcpListener;
use tokio::sync::watch;

/// Configuration for `cmuxd daemon run` (replacing `acpmux daemon run` natively inside `cmuxd`).
#[derive(Debug, Clone)]
pub struct AcpServerConfig {
    pub home_dir: PathBuf,
    pub socket_path: PathBuf,
    pub listen_addr: String,
    pub ready_fd: Option<i32>,
    pub person_key_fd: Option<i32>,
    pub owner_app_pid: Option<u32>,
}

/// Live handle to an embedded ACP + `_acpmux/*` server (used by `cmuxd daemon run` and tests).
pub struct AcpServer {
    local_server: LocalServer,
    tcp_listener: TcpListener,
    runtime: Arc<DaemonRuntime>,
    web_url: String,
    dashboard_token: String,
    local_app_token: String,
}

impl AcpServer {
    pub async fn bind(cfg: &AcpServerConfig) -> io::Result<Self> {
        std::fs::create_dir_all(&cfg.home_dir)?;
        let run_dir = cfg.home_dir.join("run");
        std::fs::create_dir_all(&run_dir)?;

        let state_dir = cfg.home_dir.join("cmuxd-v2-state");
        std::fs::create_dir_all(&state_dir)?;

        let dashboard_token = random_hex_64();
        let local_app_token = random_hex_64();
        let token_path = run_dir.join("localapp.token");
        std::fs::write(&token_path, format!("{local_app_token}\n"))?;
        #[cfg(unix)]
        fd_unix::chmod_0600(&token_path);

        let local_server =
            LocalServer::bind(&cfg.socket_path).map_err(|e| io::Error::other(e.to_string()))?;
        let tcp_listener = TcpListener::bind(&cfg.listen_addr).await?;
        let bound_port = tcp_listener.local_addr()?.port();
        let web_url = format!("http://127.0.0.1:{bound_port}/#token={dashboard_token}");

        let runtime = Arc::new(DaemonRuntime::with_session(
            local_server.path().to_path_buf(),
            Some(&state_dir),
            "cmuxd-acp".to_string(),
        )?);

        Ok(Self {
            local_server,
            tcp_listener,
            runtime,
            web_url,
            dashboard_token,
            local_app_token,
        })
    }

    pub fn web_url(&self) -> &str {
        &self.web_url
    }

    pub fn socket_path(&self) -> &Path {
        self.local_server.path()
    }

    pub fn dashboard_token(&self) -> &str {
        &self.dashboard_token
    }

    pub fn local_app_token(&self) -> &str {
        &self.local_app_token
    }

    pub fn runtime(&self) -> &Arc<DaemonRuntime> {
        &self.runtime
    }

    pub fn ready_line_json(&self) -> String {
        json!({
            "ready": true,
            "pid": std::process::id(),
            "socket": self.local_server.path().display().to_string(),
            "listen": self.tcp_listener.local_addr().map(|a| a.to_string()).unwrap_or_default(),
            "webUrl": self.web_url,
            "lockHeld": false,
            "daemon": "cmuxd-v2",
        })
        .to_string()
    }

    pub async fn run_until_shutdown(self, mut shutdown: watch::Receiver<bool>) -> io::Result<()> {
        let (local_tx, mut local_rx) = watch::channel(false);
        let local_token = Arc::new(self.local_app_token);
        let dash_token = Arc::new(self.dashboard_token);
        let web_url = Arc::new(self.web_url);

        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                _ = local_rx.changed() => {
                    if *local_rx.borrow() {
                        break;
                    }
                }
                accepted = self.local_server.accept_raw() => {
                    let stream = accepted?;
                    let rt = Arc::clone(&self.runtime);
                    let tok = Arc::clone(&local_token);
                    let url = Arc::clone(&web_url);
                    let tx = local_tx.clone();
                    tokio::spawn(async move {
                        let _ = serve_ndjson_acp_conn(stream, rt, &tok, &url, tx).await;
                    });
                }
                tcp = self.tcp_listener.accept() => {
                    let (stream, _) = tcp?;
                    let rt = Arc::clone(&self.runtime);
                    let dtok = Arc::clone(&dash_token);
                    let ltok = Arc::clone(&local_token);
                    let url = Arc::clone(&web_url);
                    let tx = local_tx.clone();
                    tokio::spawn(async move {
                        if let Ok(ws) = WsStream::accept(stream, &dtok).await {
                            let _ = serve_ws_acp_conn(ws, rt, &ltok, &url, tx).await;
                        }
                    });
                }
            }
        }

        self.runtime.agents.shutdown_all();
        self.runtime.terminals.close_all();
        self.runtime.compact_all();
        Ok(())
    }
}

/// Entrypoint for `cmuxd daemon run --ready-fd <n> [--person-key-fd <m>] [--listen <addr>]`.
pub async fn run_acp_daemon(cfg: AcpServerConfig, shutdown: watch::Receiver<bool>) -> i32 {
    #[cfg(unix)]
    if let Some(kfd) = cfg.person_key_fd {
        let _ = fd_unix::drain_fd(kfd);
    }

    // Coalesce cleanly if another `cmuxd daemon run` already owns `cfg.socket_path`.
    if let Some(existing_line) = probe_running_acp_daemon(&cfg.socket_path).await {
        emit_ready_line(cfg.ready_fd, &existing_line);
        return 0;
    }

    let server = match AcpServer::bind(&cfg).await {
        Ok(s) => s,
        Err(e) => {
            if let Some(existing_line) = probe_running_acp_daemon(&cfg.socket_path).await {
                emit_ready_line(cfg.ready_fd, &existing_line);
                return 0;
            }
            eprintln!("cmuxd daemon run: failed to bind: {e}");
            emit_ready_line(
                cfg.ready_fd,
                &json!({ "ready": false, "refused": e.to_string() }).to_string(),
            );
            return 1;
        }
    };

    emit_ready_line(cfg.ready_fd, &server.ready_line_json());

    if let Err(e) = server.run_until_shutdown(shutdown).await {
        eprintln!("cmuxd daemon run: server error: {e}");
        return 1;
    }
    0
}

fn emit_ready_line(ready_fd: Option<i32>, line: &str) {
    #[cfg(unix)]
    if let Some(rfd) = ready_fd {
        let _ = fd_unix::write_ready_fd(rfd, line);
    } else {
        println!("{line}");
    }
    #[cfg(not(unix))]
    {
        let _ = ready_fd;
        println!("{line}");
    }
}

async fn probe_running_acp_daemon(socket: &Path) -> Option<String> {
    let stream = cmuxd_net::connect_local_raw(socket).await.ok()?;
    let (r, mut w) = tokio::io::split(stream);
    use tokio::io::AsyncWriteExt;
    w.write_all(b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_acpmux/status\",\"params\":{}}\n")
        .await
        .ok()?;
    w.flush().await.ok()?;
    let mut line = String::new();
    let mut br = BufReader::new(r);
    let n = tokio::time::timeout(std::time::Duration::from_secs(2), br.read_line(&mut line))
        .await
        .ok()?
        .ok()?;
    if n == 0 {
        return None;
    }
    let val: Value = serde_json::from_str(&line).ok()?;
    let res = val.get("result")?;
    let pid = res.get("pid").and_then(Value::as_u64)?;
    let web_url = res.get("webUrl").and_then(Value::as_str)?;
    Some(
        json!({
            "ready": true,
            "pid": pid,
            "socket": socket.display().to_string(),
            "webUrl": web_url,
            "lockHeld": true,
            "daemon": "cmuxd-v2",
        })
        .to_string(),
    )
}

async fn serve_ndjson_acp_conn<S>(
    stream: S,
    rt: Arc<DaemonRuntime>,
    local_token: &str,
    web_url: &str,
    shutdown_tx: watch::Sender<bool>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let (read_half, mut write_half) = tokio::io::split(stream);
    let mut reader = BufReader::new(read_half);
    let mut conn = AcpConnState::default();
    let mut agent_rx = rt.agents.subscribe();
    let mut raw = Vec::new();

    loop {
        tokio::select! {
            read_res = reader.read_until(b'\n', &mut raw) => {
                let n = read_res?;
                if n == 0 {
                    break;
                }
                let line_buf = std::mem::take(&mut raw);
                if line_buf.len() > MAX_FRAME_BYTES || line_buf.iter().all(|b| b.is_ascii_whitespace()) {
                    continue;
                }
                let Ok(msg) = serde_json::from_slice::<Value>(&line_buf) else {
                    continue;
                };
                let outcome = dispatch_acp_rpc(&rt, &mut conn, local_token, web_url, &msg);
                if let Some(rep) = outcome.reply {
                    write_json_line(&mut write_half, &rep).await?;
                }
                for note in outcome.extra_notifications {
                    write_json_line(&mut write_half, &note).await?;
                }
                if outcome.shutdown_requested {
                    let _ = shutdown_tx.send(true);
                    break;
                }
            }
            ev_res = agent_rx.recv() => {
                if let Ok(entry) = ev_res {
                    for note in notifications_for_conn(&rt, &conn, &entry) {
                        write_json_line(&mut write_half, &note).await?;
                    }
                }
            }
        }
    }
    Ok(())
}

async fn serve_ws_acp_conn<S>(
    mut ws: WsStream<S>,
    rt: Arc<DaemonRuntime>,
    local_token: &str,
    web_url: &str,
    shutdown_tx: watch::Sender<bool>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let mut conn = AcpConnState::default();
    let mut agent_rx = rt.agents.subscribe();

    loop {
        tokio::select! {
            text_res = ws.read_text() => {
                let Some(text) = text_res? else {
                    break;
                };
                let Ok(msg) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                let outcome = dispatch_acp_rpc(&rt, &mut conn, local_token, web_url, &msg);
                if let Some(rep) = outcome.reply {
                    ws.write_text(&rep.to_string()).await?;
                }
                for note in outcome.extra_notifications {
                    ws.write_text(&note.to_string()).await?;
                }
                if outcome.shutdown_requested {
                    let _ = shutdown_tx.send(true);
                    break;
                }
            }
            ev_res = agent_rx.recv() => {
                if let Ok(entry) = ev_res {
                    for note in notifications_for_conn(&rt, &conn, &entry) {
                        ws.write_text(&note.to_string()).await?;
                    }
                }
            }
        }
    }
    Ok(())
}

fn notifications_for_conn(
    rt: &DaemonRuntime,
    conn: &AcpConnState,
    entry: &cmuxd_agent::TranscriptEntry,
) -> Vec<Value> {
    let sid = entry.session_id.as_str();
    let mut notes = Vec::new();
    if conn.attached_sessions.contains(sid) {
        notes.extend(transcript_entry_to_notifications(entry));
    }
    if (conn.watching_sessions || conn.watching_chats)
        && let Ok(st) = rt.agents.status(&entry.session_id)
    {
        if conn.watching_sessions {
            notes.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/session_changed",
                "params": format_session_info(&st),
            }));
        }
        if conn.watching_chats {
            notes.push(json!({
                "jsonrpc": "2.0",
                "method": "_acpmux/chat_changed",
                "params": format_chat_row(&st),
            }));
        }
    }
    notes
}

fn random_hex_64() -> String {
    use sha2::{Digest, Sha256};
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let seq = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut hasher = Sha256::new();
    hasher.update(nanos.to_le_bytes());
    hasher.update(std::process::id().to_le_bytes());
    hasher.update(seq.to_le_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

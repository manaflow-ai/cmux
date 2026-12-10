//! A forwarded loopback connection on a resumable tunnel stream (`tunnel-resume-v1`).
//!
//! A [`Service::TcpTunnel`] open with `loopback-host` and `loopback-port` in place of a
//! `route` is the binary form of `loopback-open`: one tunnel stream per forwarded
//! connection, raw bytes in tunnel-lane frames with the stream's own window, never base64
//! and never on the lane that carries terminal output. The session daemon decides and
//! connects, under `loopback-open`'s own checks and audit (cmux-tui-core
//! `loopback_splice.rs`): this end only stamps the grant's role on a fresh unix connection,
//! as for `mux-control`, sends the one `loopback-splice` line, and splices the bytes.
//!
//! It needs the `mux-control` authority as well (`ServiceMultiplexerServer::authorize_service`)
//! and a session that resumes tunnels: on any other the open is refused, and the client
//! keeps `loopback-open` on `mux-control`. A daemon from before the splice answers its line
//! with an unknown-command error, refused here as `unsupported`, so the client falls back.
//!
//! The open goes through three types, [`LoopbackOpen`] (checked metadata), [`Spliced`] (the
//! daemon connected) and the running pump, each made by consuming the one before.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use cmux_remote_protocol::{
    Lane, Service, TCP_TUNNEL_LOOPBACK_HOST, TCP_TUNNEL_LOOPBACK_PORT, TCP_TUNNEL_REMOTE_EGRESS,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::{ServicesError, connect_owned_unix_socket, pump_stream};
use crate::service::ServiceStream;

/// The daemon's connect timeout (3 s) and a stamp, with room for a busy daemon.
const SPLICE_ANSWER_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_ANSWER_BYTES: usize = 4096;
const MAX_HOST_BYTES: usize = 255;
/// The error code the client takes as "keep `loopback-open` on mux-control"
/// (`bridge_loopback.rs`).
const UNSUPPORTED: &str = "unsupported";

/// The open asks for a loopback forward rather than a route.
pub(super) fn requested(metadata: &BTreeMap<String, String>) -> bool {
    metadata.contains_key(TCP_TUNNEL_LOOPBACK_HOST)
        || metadata.contains_key(TCP_TUNNEL_LOOPBACK_PORT)
}

/// Serves one loopback tunnel stream; returns when both directions ended.
pub(super) async fn serve(
    mux_socket: Option<PathBuf>,
    mux_role: Option<Option<cmux_link::token::VmKind>>,
    stream: ServiceStream,
    metadata: BTreeMap<String, String>,
) -> Result<(), ServicesError> {
    let open = match LoopbackOpen::parse(&metadata) {
        Ok(open) => open,
        Err(message) => {
            stream.reject("invalid-argument".into(), message.into()).await?;
            return Ok(());
        }
    };
    if !stream.resumes() {
        let message = "loopback tunnels need a session that resumes tunnels";
        stream.reject(UNSUPPORTED.into(), message.into()).await?;
        return Ok(());
    }
    let Some(mux_socket) = mux_socket else {
        let message = "mux control socket is not configured";
        stream.reject("unavailable".into(), message.into()).await?;
        return Ok(());
    };
    let spliced = match open.splice(&mux_socket, mux_role, stream.id()).await {
        Ok(spliced) => spliced,
        Err((code, message)) => {
            stream.reject(code, message).await?;
            return Ok(());
        }
    };
    spliced.run(stream).await
}

/// Checked open metadata.
struct LoopbackOpen {
    host: String,
    port: u16,
    /// The client declared `remote-egress-v1` ([`TCP_TUNNEL_REMOTE_EGRESS`]).
    egress: bool,
}

/// The daemon connected the target; the socket now carries its bytes.
struct Spliced {
    socket: tokio::net::UnixStream,
    address: String,
}

impl LoopbackOpen {
    fn parse(metadata: &BTreeMap<String, String>) -> Result<Self, &'static str> {
        if metadata.keys().any(|key| {
            key != TCP_TUNNEL_LOOPBACK_HOST
                && key != TCP_TUNNEL_LOOPBACK_PORT
                && key != TCP_TUNNEL_REMOTE_EGRESS
        }) {
            return Err(
                "a loopback tunnel takes only loopback-host, loopback-port and remote-egress",
            );
        }
        let egress = match metadata.get(TCP_TUNNEL_REMOTE_EGRESS).map(String::as_str) {
            None => false,
            Some("1") => true,
            Some(_) => return Err("remote-egress is \"1\" or absent"),
        };
        let host = metadata
            .get(TCP_TUNNEL_LOOPBACK_HOST)
            .filter(|host| !host.is_empty() && host.len() <= MAX_HOST_BYTES)
            .ok_or("a loopback tunnel needs loopback-host")?
            .clone();
        let port = metadata
            .get(TCP_TUNNEL_LOOPBACK_PORT)
            .and_then(|port| port.parse::<u16>().ok())
            .filter(|port| *port != 0)
            .ok_or("a loopback tunnel needs loopback-port")?;
        Ok(Self { host, port, egress })
    }

    /// Stamps the grant's role, sends the splice line and reads the daemon's answer.
    async fn splice(
        self,
        mux_socket: &std::path::Path,
        mux_role: Option<Option<cmux_link::token::VmKind>>,
        stream: u64,
    ) -> Result<Spliced, (String, String)> {
        let unavailable = |message: String| ("unavailable".to_owned(), message);
        let mut socket = connect_owned_unix_socket(mux_socket)
            .await
            .map_err(|error| unavailable(error.to_string()))?;
        if let Some(role) = mux_role
            && crate::mux_carrier_role::stamp(&mut socket, role).await.is_err()
        {
            return Err((
                "permission-denied".into(),
                "loopback.role_not_taken: the session daemon did not take this grant's role".into(),
            ));
        }
        let line = serde_json::json!({
            "id": 1, "cmd": "loopback-splice", "host": self.host, "port": self.port,
            "stream": stream, "egress": self.egress,
        });
        let answer = tokio::time::timeout(SPLICE_ANSWER_TIMEOUT, exchange(&mut socket, &line))
            .await
            .map_err(|_| unavailable("the session daemon did not answer the splice".into()))?
            .map_err(unavailable)?;
        if answer.get("ok").and_then(serde_json::Value::as_bool) == Some(true) {
            let address = answer
                .pointer("/data/address")
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
                .to_owned();
            return Ok(Spliced { socket, address });
        }
        let code = answer.get("error_code").and_then(serde_json::Value::as_str).unwrap_or("");
        let message = answer
            .get("error")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("the session daemon refused the loopback connection")
            .to_owned();
        // `loopback.*` is the daemon's decision; anything else is a daemon without the splice.
        let code = if code.starts_with("loopback.") { code } else { UNSUPPORTED };
        Err((code.to_owned(), message))
    }
}

impl Spliced {
    async fn run(self, stream: ServiceStream) -> Result<(), ServicesError> {
        let opened = serde_json::to_vec(&serde_json::json!({
            "type": "opened", "service": Service::TcpTunnel, "address": self.address,
        }))?;
        stream.send_on(Lane::Tunnel, Bytes::from(opened)).await?;
        let (reader, writer) = self.socket.into_split();
        pump_stream(Arc::new(stream), reader, writer).await
    }
}

/// Writes `line`, then reads one answer line a byte at a time, so no spliced byte after
/// it is consumed here.
async fn exchange(
    socket: &mut tokio::net::UnixStream,
    line: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    let mut bytes = serde_json::to_vec(line).map_err(|error| error.to_string())?;
    bytes.push(b'\n');
    socket.write_all(&bytes).await.map_err(|error| error.to_string())?;
    socket.flush().await.map_err(|error| error.to_string())?;
    let mut answer = Vec::with_capacity(128);
    let mut byte = [0_u8; 1];
    loop {
        let read = socket.read(&mut byte).await;
        let [next] = byte;
        match read {
            Ok(1) if next == b'\n' => break,
            Ok(1) if answer.len() < MAX_ANSWER_BYTES => answer.push(next),
            Ok(_) => return Err("the session daemon ended the splice before answering".into()),
            Err(error) => return Err(error.to_string()),
        }
    }
    serde_json::from_slice(&answer).map_err(|error| error.to_string())
}

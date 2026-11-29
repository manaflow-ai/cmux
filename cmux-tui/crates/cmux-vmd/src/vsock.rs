//! Host side of the guest agent: Firecracker's vsock bridge on the VM's `v.sock`, then one framed
//! request and reply (see [`crate::proto`]).

use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

use crate::proto::{FRAME_PREALLOC, GUEST_AGENT_PORT, GuestRequest, GuestResponse, frame_len};

/// Send `req` to the guest agent behind `vsock_uds` and wait up to `timeout` for its reply.
pub async fn request(
    vsock_uds: &Path,
    req: &GuestRequest,
    timeout: Duration,
) -> Result<GuestResponse> {
    Ok(exchange(vsock_uds, req, &[], timeout).await?.0)
}

/// Send `req` and the raw `body` it names ([`GuestRequest::body_len`]), and wait up to
/// `timeout` for the reply and the raw body that reply names ([`GuestResponse::body_len`]).
///
/// The body is written while the reply is read: a guest that refuses the request after its
/// frame (one from before [`GuestRequest::WriteFileRaw`]) answers and closes without reading
/// the body, and that answer is what comes back, not the broken pipe of the unread rest.
pub async fn exchange(
    vsock_uds: &Path,
    req: &GuestRequest,
    body: &[u8],
    timeout: Duration,
) -> Result<(GuestResponse, Vec<u8>)> {
    tokio::time::timeout(timeout, exchange_inner(vsock_uds, req, body))
        .await
        .context("guest agent did not answer in time")?
}

async fn exchange_inner(
    vsock_uds: &Path,
    req: &GuestRequest,
    body: &[u8],
) -> Result<(GuestResponse, Vec<u8>)> {
    if req.body_len() != body.len() as u64 {
        bail!("request names {} body bytes, {} given", req.body_len(), body.len());
    }
    let stream = UnixStream::connect(vsock_uds)
        .await
        .with_context(|| format!("connect {}", vsock_uds.display()))?;
    let (rd, mut wr) = stream.into_split();
    let mut rd = BufReader::new(rd);
    wr.write_all(format!("CONNECT {GUEST_AGENT_PORT}\n").as_bytes()).await?;
    let mut line = String::new();
    rd.read_line(&mut line).await?;
    if !line.starts_with("OK ") {
        bail!("vsock bridge refused: {:?}", line.trim());
    }
    let frame = serde_json::to_vec(req)?;
    let len = u32::try_from(frame.len()).context("request too large")?;
    let mut head = Vec::with_capacity(4 + frame.len());
    head.extend_from_slice(&len.to_be_bytes());
    head.extend_from_slice(&frame);
    let send = async {
        wr.write_all(&head).await?;
        if !body.is_empty() {
            wr.write_all(body).await?;
        }
        wr.flush().await
    };
    let recv = async {
        // The guest is not trusted: its reply (frame and raw body together) is capped per
        // operation, and each buffer grows only as bytes arrive, so a length alone allocates
        // nothing.
        let limit = req.reply_limit();
        let mut len = [0u8; 4];
        rd.read_exact(&mut len).await?;
        let len = frame_len(len, limit).context("guest reply")?;
        let frame = read_capped(&mut rd, len).await.context("guest reply")?;
        let reply: GuestResponse = serde_json::from_slice(&frame)?;
        let raw_len = reply.body_len();
        if raw_len > (limit - len) as u64 {
            bail!("guest reply's raw body of {raw_len} bytes is over the {limit}-byte reply limit");
        }
        let raw = read_capped(&mut rd, raw_len as usize).await.context("the reply's raw body")?;
        Ok((reply, raw))
    };
    let (sent, got) = tokio::join!(send, recv);
    match (sent, got) {
        (_, Ok(reply)) => Ok(reply),
        (Err(w), Err(r)) => Err(r.context(format!("send failed too: {w}"))),
        (Ok(()), Err(r)) => Err(r),
    }
}

/// Read exactly `len` bytes, the buffer growing as they arrive ([`FRAME_PREALLOC`] up front).
async fn read_capped<R: tokio::io::AsyncRead + Unpin>(r: &mut R, len: usize) -> Result<Vec<u8>> {
    let mut buf = Vec::with_capacity(len.min(FRAME_PREALLOC));
    r.take(len as u64).read_to_end(&mut buf).await?;
    if buf.len() != len {
        bail!("cut short: {} of {len} bytes", buf.len());
    }
    Ok(buf)
}

/// Step the guest's realtime clock to the host's ([`GuestRequest::SetClock`]); returns how far
/// it moved, in nanoseconds. The host time is read as the request is built, so the guest ends up
/// within one vsock round trip of the host.
pub async fn set_clock(vsock_uds: &Path, timeout: Duration) -> Result<i64> {
    let unix_ns = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .context("host clock before 1970")?
        .as_nanos();
    let unix_ns = u64::try_from(unix_ns).context("host clock past 2554")?;
    match request(vsock_uds, &GuestRequest::SetClock { unix_ns }, timeout).await? {
        GuestResponse::Clock { stepped_ns } => Ok(stepped_ns),
        GuestResponse::Error { message } => bail!("guest: {message}"),
        other => bail!("unexpected set-clock reply: {other:?}"),
    }
}

/// One ping: the guest's health when its agent reports it, `None` from an older agent.
pub async fn ping(
    vsock_uds: &Path,
    timeout: Duration,
) -> Result<Option<crate::proto::GuestHealth>> {
    match request(vsock_uds, &GuestRequest::Ping, timeout).await? {
        GuestResponse::Pong { health, .. } => Ok(health),
        other => bail!("unexpected ping reply: {other:?}"),
    }
}

/// Ping the agent until it answers or `deadline` passes; returns the guest's uptime in ms.
pub async fn wait_ready(vsock_uds: &Path, deadline: Duration) -> Result<u64> {
    let start = Instant::now();
    loop {
        match request(vsock_uds, &GuestRequest::Ping, Duration::from_millis(500)).await {
            Ok(GuestResponse::Pong { uptime_ms, .. }) => return Ok(uptime_ms),
            Ok(other) => bail!("unexpected ping reply: {other:?}"),
            Err(e) if start.elapsed() >= deadline => {
                return Err(e.context(format!("guest agent not ready after {deadline:?}")));
            }
            Err(_) => tokio::time::sleep(Duration::from_millis(5)).await,
        }
    }
}

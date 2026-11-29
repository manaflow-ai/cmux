//! Host side of the guest agent: Firecracker's vsock bridge on the VM's `v.sock`, then one framed
//! request and reply (see [`crate::proto`]).

use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

<<<<<<< ours
use crate::proto::{FRAME_PREALLOC, GUEST_AGENT_PORT, GuestRequest, GuestResponse, frame_len};
=======
use crate::proto::{GUEST_AGENT_PORT, GuestRequest, GuestResponse, MAX_FRAME, body_size};
>>>>>>> theirs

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
<<<<<<< ours
    let body = serde_json::to_vec(req)?;
    let len = u32::try_from(body.len()).context("request too large")?;
    stream.get_mut().write_all(&len.to_be_bytes()).await?;
    stream.get_mut().write_all(&body).await?;
    // The guest is not trusted: its reply is capped per operation, and the buffer grows only as
    // bytes arrive, so a length prefix alone allocates nothing.
    let mut len = [0u8; 4];
    stream.read_exact(&mut len).await?;
    let len = frame_len(len, req.reply_limit()).context("guest reply")?;
    let mut body = Vec::with_capacity(len.min(FRAME_PREALLOC));
    (&mut stream).take(len as u64).read_to_end(&mut body).await?;
    if body.len() != len {
        bail!("guest reply cut short: {} of {len} bytes", body.len());
=======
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
        let mut len = [0u8; 4];
        rd.read_exact(&mut len).await?;
        let len = u32::from_be_bytes(len) as usize;
        if len > MAX_FRAME {
            bail!("guest reply of {len} bytes is over the frame limit");
        }
        let mut frame = vec![0u8; len];
        rd.read_exact(&mut frame).await?;
        let reply: GuestResponse = serde_json::from_slice(&frame)?;
        let mut raw = vec![0u8; body_size(reply.body_len())?];
        rd.read_exact(&mut raw).await.context("read the reply's raw body")?;
        Ok((reply, raw))
    };
    let (sent, got) = tokio::join!(send, recv);
    match (sent, got) {
        (_, Ok(reply)) => Ok(reply),
        (Err(w), Err(r)) => Err(r.context(format!("send failed too: {w}"))),
        (Ok(()), Err(r)) => Err(r),
>>>>>>> theirs
    }
<<<<<<< ours
    Ok(serde_json::from_slice(&body)?)
=======
>>>>>>> theirs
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

/// Ping the agent until it answers or `deadline` passes; returns the guest's uptime in ms.
pub async fn wait_ready(vsock_uds: &Path, deadline: Duration) -> Result<u64> {
    let start = Instant::now();
    loop {
        match request(vsock_uds, &GuestRequest::Ping, Duration::from_millis(500)).await {
            Ok(GuestResponse::Pong { uptime_ms }) => return Ok(uptime_ms),
            Ok(other) => bail!("unexpected ping reply: {other:?}"),
            Err(e) if start.elapsed() >= deadline => {
                return Err(e.context(format!("guest agent not ready after {deadline:?}")));
            }
            Err(_) => tokio::time::sleep(Duration::from_millis(5)).await,
        }
    }
}

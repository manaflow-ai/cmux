use crate::router::{RpcContext, RpcRouter};
use cmuxd_proto::{
    BINARY_HEADER_BYTES, MAX_FRAME_BYTES, Request, Response, StreamFrame, decode_binary_json,
    decode_json_line, encode_binary_json, encode_json_line, parse_binary_header,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::io;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

/// Wire framing mode for an RPC transport connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WireMode {
    JsonLine,
    Binary,
}

/// Read a single NDJSON line from an async buffered reader with `MAX_FRAME_BYTES` protection.
pub async fn read_json_line<R, T>(reader: &mut BufReader<R>) -> io::Result<Option<T>>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    let mut line = Vec::new();
    let n = reader.read_until(b'\n', &mut line).await?;
    if n == 0 {
        return Ok(None);
    }
    if line.len() > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("line exceeds MAX_FRAME_BYTES ({MAX_FRAME_BYTES})"),
        ));
    }
    let decoded = decode_json_line(&line)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    Ok(Some(decoded))
}

/// Write a single NDJSON line and flush.
pub async fn write_json_line<W, T>(writer: &mut W, value: &T) -> io::Result<()>
where
    W: AsyncWrite + Unpin,
    T: Serialize,
{
    let bytes = encode_json_line(value)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    writer.write_all(&bytes).await?;
    writer.flush().await
}

/// Read a single `CMX2` binary JSON frame.
pub async fn read_binary_frame<R, T>(reader: &mut R) -> io::Result<Option<T>>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    let mut header = [0u8; BINARY_HEADER_BYTES];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let (_, payload_len, _) = parse_binary_header(&header)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    let mut full = vec![0u8; BINARY_HEADER_BYTES + payload_len];
    full[..BINARY_HEADER_BYTES].copy_from_slice(&header);
    reader.read_exact(&mut full[BINARY_HEADER_BYTES..]).await?;
    let value = decode_binary_json(&full)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    Ok(Some(value))
}

/// Write a single `CMX2` binary JSON frame and flush.
pub async fn write_binary_frame<W, T>(writer: &mut W, value: &T) -> io::Result<()>
where
    W: AsyncWrite + Unpin,
    T: Serialize,
{
    let framed = encode_binary_json(value)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    writer.write_all(&framed).await?;
    writer.flush().await
}

/// Serve an RPC connection over any `AsyncRead + AsyncWrite + Unpin` stream.
pub async fn serve_connection<S>(
    stream: S,
    router: Arc<RpcRouter>,
    ctx: RpcContext,
    mode: WireMode,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    match mode {
        WireMode::JsonLine => serve_json_lines(stream, router, ctx).await,
        WireMode::Binary => serve_binary(stream, router, ctx).await,
    }
}

async fn serve_json_lines<S>(stream: S, router: Arc<RpcRouter>, ctx: RpcContext) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (read_half, mut write_half) = tokio::io::split(stream);
    let mut reader = BufReader::new(read_half);

    loop {
        let mut raw = Vec::new();
        let n = reader.read_until(b'\n', &mut raw).await?;
        if n == 0 {
            break;
        }
        if raw.len() > MAX_FRAME_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "JSON line frame too large",
            ));
        }
        if raw.iter().all(|b| b.is_ascii_whitespace()) {
            continue;
        }

        // Accept either bare `Request` JSON or multiplexed `StreamFrame::Request`.
        if let Ok(req) = decode_json_line::<Request>(&raw) {
            let resp = router.dispatch(ctx.clone(), req).await;
            write_json_line(&mut write_half, &resp).await?;
        } else if let Ok(StreamFrame::Request(req)) = decode_json_line::<StreamFrame>(&raw) {
            let resp = router.dispatch(ctx.clone(), req).await;
            write_json_line(&mut write_half, &StreamFrame::Response(resp)).await?;
        } else {
            let err = Response::err(
                "",
                cmuxd_proto::ErrorEnvelope::invalid_params("malformed JSON request frame"),
            );
            write_json_line(&mut write_half, &err).await?;
        }
    }
    Ok(())
}

async fn serve_binary<S>(stream: S, router: Arc<RpcRouter>, ctx: RpcContext) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (mut read_half, mut write_half) = tokio::io::split(stream);
    while let Some(frame) = read_binary_frame::<_, StreamFrame>(&mut read_half).await? {
        if let StreamFrame::Request(req) = frame {
            let resp = router.dispatch(ctx.clone(), req).await;
            write_binary_frame(&mut write_half, &StreamFrame::Response(resp)).await?;
        }
    }
    Ok(())
}

//! Zero-dependency RFC 6455 loopback WebSocket server with RFC 3174 SHA-1 handshake.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use std::io;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_WS_PAYLOAD: usize = 32 * 1024 * 1024;

/// Authenticated HTTP -> WebSocket upgrade over any async byte stream.
pub(crate) struct WsStream<S> {
    reader: BufReader<tokio::io::ReadHalf<S>>,
    writer: tokio::io::WriteHalf<S>,
}

impl<S: AsyncRead + AsyncWrite + Unpin> WsStream<S> {
    /// Perform RFC 6455 server handshake validating Bearer token and allowed Origin.
    pub(crate) async fn accept(stream: S, expected_token: &str) -> io::Result<Self> {
        let (read_half, mut write_half) = tokio::io::split(stream);
        let mut reader = BufReader::new(read_half);

        let mut request_line = String::new();
        let n = reader.read_line(&mut request_line).await?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "empty upgrade",
            ));
        }

        let path = request_line.split_whitespace().nth(1).unwrap_or("/");
        let query_token = extract_query_token(path);

        let mut ws_key: Option<String> = None;
        let mut auth_header: Option<String> = None;
        let mut origin: Option<String> = None;

        loop {
            let mut line = String::new();
            let r = reader.read_line(&mut line).await?;
            if r == 0 || line == "\r\n" || line == "\n" {
                break;
            }
            if let Some((k, v)) = line.split_once(':') {
                let key_l = k.trim().to_ascii_lowercase();
                let val = v.trim().to_string();
                match key_l.as_str() {
                    "sec-websocket-key" => ws_key = Some(val),
                    "authorization" => auth_header = Some(val),
                    "origin" => origin = Some(val),
                    _ => {}
                }
            }
        }

        let bearer_ok = auth_header
            .as_deref()
            .and_then(|h| {
                h.strip_prefix("Bearer ")
                    .or_else(|| h.strip_prefix("bearer "))
            })
            .map(|t| constant_time_eq(t.trim(), expected_token))
            .unwrap_or(false);
        let query_ok = query_token
            .as_deref()
            .map(|t| constant_time_eq(t, expected_token))
            .unwrap_or(false);

        if !expected_token.is_empty() && !bearer_ok && !query_ok {
            let _ = write_half
                .write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
                .await;
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "invalid WebSocket token",
            ));
        }

        if let Some(ref orig) = origin
            && !is_allowed_origin(orig)
        {
            let _ = write_half
                .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                .await;
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("disallowed WebSocket origin `{orig}`"),
            ));
        }

        let Some(key) = ws_key else {
            let _ = write_half
                .write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
                .await;
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "missing Sec-WebSocket-Key",
            ));
        };

        let accept = compute_accept_key(&key);
        let resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Accept: {accept}\r\n\r\n"
        );
        write_half.write_all(resp.as_bytes()).await?;
        write_half.flush().await?;

        Ok(Self {
            reader,
            writer: write_half,
        })
    }

    /// Read the next complete UTF-8 text message (handling fragmentation & Ping/Pong).
    pub(crate) async fn read_text(&mut self) -> io::Result<Option<String>> {
        let mut assembled = Vec::new();
        let mut expecting_continuation = false;

        loop {
            let mut hdr = [0u8; 2];
            match self.reader.read_exact(&mut hdr).await {
                Ok(_) => {}
                Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
                Err(e) => return Err(e),
            }

            let fin = (hdr[0] & 0x80) != 0;
            let opcode = hdr[0] & 0x0F;
            let masked = (hdr[1] & 0x80) != 0;
            let mut len = u64::from(hdr[1] & 0x7F);

            if len == 126 {
                let mut ext = [0u8; 2];
                self.reader.read_exact(&mut ext).await?;
                len = u64::from(u16::from_be_bytes(ext));
            } else if len == 127 {
                let mut ext = [0u8; 8];
                self.reader.read_exact(&mut ext).await?;
                len = u64::from_be_bytes(ext);
            }

            if len as usize > MAX_WS_PAYLOAD || assembled.len() + (len as usize) > MAX_WS_PAYLOAD {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "WebSocket frame exceeds 32 MiB limit",
                ));
            }

            let mask = if masked {
                let mut m = [0u8; 4];
                self.reader.read_exact(&mut m).await?;
                Some(m)
            } else {
                None
            };

            let mut payload = vec![0u8; len as usize];
            self.reader.read_exact(&mut payload).await?;
            if let Some(m) = mask {
                for (i, b) in payload.iter_mut().enumerate() {
                    *b ^= m[i & 3];
                }
            }

            match opcode {
                0x8 => {
                    let _ = self.write_frame(0x8, &[]).await;
                    return Ok(None);
                }
                0x9 => {
                    self.write_frame(0xA, &payload).await?;
                }
                0xA => {}
                0x1 | 0x2 => {
                    assembled.clear();
                    assembled.extend_from_slice(&payload);
                    if fin {
                        let text = String::from_utf8(assembled).map_err(|e| {
                            io::Error::new(io::ErrorKind::InvalidData, e.to_string())
                        })?;
                        return Ok(Some(text));
                    }
                    expecting_continuation = true;
                }
                0x0 if expecting_continuation => {
                    assembled.extend_from_slice(&payload);
                    if fin {
                        let text = String::from_utf8(assembled).map_err(|e| {
                            io::Error::new(io::ErrorKind::InvalidData, e.to_string())
                        })?;
                        return Ok(Some(text));
                    }
                }
                _ => {}
            }
        }
    }

    /// Write one unmasked RFC 6455 text frame.
    pub(crate) async fn write_text(&mut self, text: &str) -> io::Result<()> {
        self.write_frame(0x1, text.as_bytes()).await
    }

    async fn write_frame(&mut self, opcode: u8, payload: &[u8]) -> io::Result<()> {
        let mut hdr = Vec::with_capacity(10);
        hdr.push(0x80 | (opcode & 0x0F));
        let len = payload.len();
        if len < 126 {
            hdr.push(len as u8);
        } else if len <= u16::MAX as usize {
            hdr.push(126);
            hdr.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            hdr.push(127);
            hdr.extend_from_slice(&(len as u64).to_be_bytes());
        }
        self.writer.write_all(&hdr).await?;
        self.writer.write_all(payload).await?;
        self.writer.flush().await
    }
}

fn is_allowed_origin(origin: &str) -> bool {
    origin == "cmux-agent://pane"
        || origin.starts_with("cmux-")
        || origin.starts_with("http://127.0.0.1")
        || origin.starts_with("http://localhost")
        || origin.starts_with("https://127.0.0.1")
        || origin.starts_with("https://localhost")
}

fn extract_query_token(path: &str) -> Option<String> {
    let (_, query) = path.split_once('?')?;
    for pair in query.split('&') {
        if let Some(val) = pair.strip_prefix("token=") {
            return Some(val.to_string());
        }
    }
    None
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn compute_accept_key(client_key: &str) -> String {
    let mut input = Vec::with_capacity(client_key.len() + WS_GUID.len());
    input.extend_from_slice(client_key.trim().as_bytes());
    input.extend_from_slice(WS_GUID.as_bytes());
    B64.encode(sha1_digest(&input))
}

/// Pure-Rust RFC 3174 SHA-1 used solely for RFC 6455 `Sec-WebSocket-Accept`.
fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [
        0x6745_2301,
        0xEFCD_AB89,
        0x98BA_DCFE,
        0x1032_5476,
        0xC3D2_E1F0,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for (i, word) in chunk.chunks_exact(4).enumerate() {
            w[i] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let [mut a, mut b, mut c, mut d, mut e] = h;
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }

    let mut out = [0u8; 20];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

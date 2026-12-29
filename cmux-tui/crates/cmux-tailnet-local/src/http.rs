//! Sans-I/O HTTP/1.1 for the LocalAPI: one GET request, one response with a
//! body that is `Content-Length`, chunked, or read to close. The transport
//! feeds bytes in; this module says when the response is complete and
//! refuses one larger than the cap before reading on.

use base64::Engine;

use crate::Error;

/// The Host header tailscaled's LocalAPI expects on every transport.
pub const LOCALAPI_HOST: &str = "local-tailscaled.sock";
/// Largest response head (status line and headers).
pub const MAX_HEAD: usize = 16 * 1024;

/// The read-only endpoints this crate may call. A closed set, so no caller
/// can reach a mutating LocalAPI route through it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Endpoint {
    Status,
    Prefs,
    ProfileCurrent,
    /// `whois?addr=IP` (an address, optionally with a port).
    WhoIs(String),
}

impl Endpoint {
    fn push_path(&self, out: &mut String) {
        match self {
            Self::Status => out.push_str("/localapi/v0/status"),
            Self::Prefs => out.push_str("/localapi/v0/prefs"),
            Self::ProfileCurrent => out.push_str("/localapi/v0/profiles/current"),
            Self::WhoIs(addr) => {
                out.push_str("/localapi/v0/whois?addr=");
                push_encoded_query(out, addr);
            }
        }
    }

    pub fn path(&self) -> String {
        match self {
            Self::Status => "/localapi/v0/status".into(),
            Self::Prefs => "/localapi/v0/prefs".into(),
            Self::ProfileCurrent => "/localapi/v0/profiles/current".into(),
            Self::WhoIs(addr) => {
                let mut out = String::with_capacity(24usize.saturating_add(addr.len()));
                self.push_path(&mut out);
                out
            }
        }
    }
}

/// The request bytes. `token` is the macOS same-user token (sent as Basic
/// auth with an empty user, as tailscale's safesocket does).
pub fn request(endpoint: &Endpoint, token: Option<&str>) -> Vec<u8> {
    let path_extra = match endpoint {
        Endpoint::WhoIs(addr) => addr.len().saturating_add(24),
        _ => 32,
    };
    let auth_extra = token
        .map_or(0, |t| t.len().saturating_add(1).div_ceil(3).saturating_mul(4).saturating_add(26));
    let mut req =
        String::with_capacity(112usize.saturating_add(path_extra).saturating_add(auth_extra));
    req.push_str("GET ");
    endpoint.push_path(&mut req);
    req.push_str(" HTTP/1.1\r\nHost: ");
    req.push_str(LOCALAPI_HOST);
    req.push_str(
        "\r\nSec-Tailscale: localapi\r\nAccept-Encoding: identity\r\nConnection: close\r\n",
    );
    if let Some(token) = token {
        let mut raw = Vec::with_capacity(token.len().saturating_add(1));
        raw.push(b':');
        raw.extend_from_slice(token.as_bytes());
        req.push_str("Authorization: Basic ");
        base64::engine::general_purpose::STANDARD.encode_string(&raw, &mut req);
        req.push_str("\r\n");
    }
    req.push_str("\r\n");
    req.into_bytes()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Framing {
    Length(usize),
    Chunked,
    Close,
}

#[derive(Debug)]
struct Head {
    status: u16,
    body_start: usize,
    framing: Framing,
}

#[derive(Clone, Copy, Debug)]
enum ChunkPhase {
    SizeLine,
    Data(usize),
    Trailers,
}

/// Accumulates one response.
#[derive(Debug)]
pub struct ResponseReader {
    buf: Vec<u8>,
    head: Option<Head>,
    max_body: usize,
    chunk_cursor: usize,
    chunk_phase: ChunkPhase,
    chunk_out: Vec<u8>,
}

/// What the reader needs next.
#[derive(Debug, PartialEq, Eq)]
pub enum Progress {
    More,
    /// Complete: status and decoded body.
    Done {
        status: u16,
        body: Vec<u8>,
    },
}

impl ResponseReader {
    pub fn new(max_body: usize) -> Self {
        Self {
            buf: Vec::new(),
            head: None,
            max_body,
            chunk_cursor: 0,
            chunk_phase: ChunkPhase::SizeLine,
            chunk_out: Vec::new(),
        }
    }

    fn take_body_in_place(&mut self, start: usize, len: usize) -> Vec<u8> {
        let mut out = std::mem::take(&mut self.buf);
        if start > 0 {
            let end = start.saturating_add(len).min(out.len());
            out.drain(..start.min(end));
        }
        out.truncate(len);
        out
    }

    fn advance_chunked(&mut self) -> Result<bool, Error> {
        loop {
            let rest = self.buf.get(self.chunk_cursor..).unwrap_or_default();
            match self.chunk_phase {
                ChunkPhase::SizeLine => {
                    let Some((size_line, _)) = split_after(rest, b"\r\n") else {
                        return Ok(false);
                    };
                    let raw_line = size_line.strip_suffix(b"\r\n").unwrap_or(size_line);
                    let size_text = std::str::from_utf8(raw_line)
                        .map_err(|_| Error::Http("bad chunk size".into()))?;
                    let size_text = size_text.split(';').next().unwrap_or("").trim();
                    let size = usize::from_str_radix(size_text, 16)
                        .map_err(|_| Error::Http("bad chunk size".into()))?;
                    if self.chunk_out.len().saturating_add(size) > self.max_body {
                        return Err(Error::TooLarge);
                    }
                    self.chunk_cursor = self.chunk_cursor.saturating_add(size_line.len());
                    if size == 0 {
                        self.chunk_phase = ChunkPhase::Trailers;
                    } else {
                        self.chunk_phase = ChunkPhase::Data(size);
                    }
                }
                ChunkPhase::Data(size) => {
                    let Some((data, after)) = rest.split_at_checked(size) else {
                        return Ok(false);
                    };
                    if after.starts_with(b"\r\n") {
                        self.chunk_out.extend_from_slice(data);
                        self.chunk_cursor =
                            self.chunk_cursor.saturating_add(size).saturating_add(2);
                        self.chunk_phase = ChunkPhase::SizeLine;
                    } else if after.len() < 2 {
                        return Ok(false);
                    } else {
                        return Err(Error::Http("bad chunk end".into()));
                    }
                }
                ChunkPhase::Trailers => {
                    // Trailers end with an empty line; tailscaled sends none.
                    return Ok(split_after(rest, b"\r\n").is_some());
                }
            }
        }
    }

    /// Feeds bytes read from the connection; `eof` when the peer closed.
    pub fn feed(&mut self, bytes: &[u8], eof: bool) -> Result<Progress, Error> {
        self.buf.extend_from_slice(bytes);
        if self.head.is_none() {
            match split_after(&self.buf, b"\r\n\r\n") {
                Some((head, _)) => {
                    let parsed = parse_head(head)?;
                    self.chunk_cursor = parsed.body_start;
                    self.head = Some(parsed);
                }
                None if self.buf.len() > MAX_HEAD => {
                    return Err(Error::Http("response head too large".into()));
                }
                None if eof => return Err(Error::Http("connection closed before headers".into())),
                None => return Ok(Progress::More),
            }
        }
        let Some(head) = self.head.as_ref() else { return Ok(Progress::More) };
        let status = head.status;
        let body_start = head.body_start;
        let framing = head.framing;
        let body_len = self.buf.len().saturating_sub(body_start);
        // Raw bytes past the cap (with room for chunk framing) are refused
        // before reading on, whatever the framing says.
        let slack = (self.max_body / 8).saturating_add(1024);
        if body_len > self.max_body.saturating_add(slack) {
            return Err(Error::TooLarge);
        }
        match framing {
            Framing::Length(n) => {
                if n > self.max_body {
                    return Err(Error::TooLarge);
                }
                if body_len >= n {
                    let body = self.take_body_in_place(body_start, n);
                    return Ok(Progress::Done { status, body });
                }
                if eof {
                    return Err(Error::Http("connection closed mid-body".into()));
                }
                Ok(Progress::More)
            }
            Framing::Close => {
                if body_len > self.max_body {
                    return Err(Error::TooLarge);
                }
                if eof {
                    let body = self.take_body_in_place(body_start, body_len);
                    return Ok(Progress::Done { status, body });
                }
                Ok(Progress::More)
            }
            Framing::Chunked => match self.advance_chunked()? {
                true => {
                    let decoded = std::mem::take(&mut self.chunk_out);
                    Ok(Progress::Done { status, body: decoded })
                }
                false if eof => Err(Error::Http("connection closed mid-chunk".into())),
                false => Ok(Progress::More),
            },
        }
    }
}

/// `hay` split just past the first `needle`: (up to and including it, the rest).
fn split_after<'a>(hay: &'a [u8], needle: &[u8]) -> Option<(&'a [u8], &'a [u8])> {
    let first = *needle.first()?;
    let mut offset = 0usize;
    while let Some(rest) = hay.get(offset..) {
        let rel = rest.iter().position(|&b| b == first)?;
        let at = offset.checked_add(rel)?;
        let end = at.checked_add(needle.len())?;
        if hay.get(at..end) == Some(needle) {
            return hay.split_at_checked(end);
        }
        offset = at.checked_add(1)?;
    }
    None
}

fn parse_head(head: &[u8]) -> Result<Head, Error> {
    let text = std::str::from_utf8(head).map_err(|_| Error::Http("non-UTF-8 head".into()))?;
    let mut lines = text.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let mut parts = status_line.splitn(3, ' ');
    let version = parts.next().unwrap_or("");
    if !version.starts_with("HTTP/1.") {
        return Err(Error::Http("not an HTTP/1.x response".into()));
    }
    let status: u16 = parts
        .next()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| Error::Http("bad status line".into()))?;
    let mut framing = Framing::Close;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else { continue };
        let value = value.trim();
        if name.eq_ignore_ascii_case("transfer-encoding") {
            if value.as_bytes().windows(7).any(|w| w.eq_ignore_ascii_case(b"chunked")) {
                framing = Framing::Chunked;
            }
        } else if name.eq_ignore_ascii_case("content-length") && framing != Framing::Chunked {
            let n = value.parse().map_err(|_| Error::Http("bad Content-Length".into()))?;
            framing = Framing::Length(n);
        }
    }
    if status == 204 || status == 304 {
        framing = Framing::Length(0);
    }
    Ok(Head { status, body_start: head.len(), framing })
}

#[inline]
fn push_encoded_query(out: &mut String, value: &str) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let bytes = value.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_') {
            continue;
        }
        if let Some(chunk) = value.get(start..i) {
            out.push_str(chunk);
        }
        out.push('%');
        out.push(char::from(HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0')));
        out.push(char::from(HEX.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0')));
        start = i.saturating_add(1);
    }
    if let Some(tail) = value.get(start..) {
        out.push_str(tail);
    }
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn incremental_chunked_and_query_encoding_match_baseline() {
        assert_eq!(
            Endpoint::WhoIs("[fd7a:115c:a1e0::1]:44321".into()).path(),
            "/localapi/v0/whois?addr=%5Bfd7a%3A115c%3Aa1e0%3A%3A1%5D%3A44321"
        );
        let wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
        // Feed 1 byte at a time to exercise every incremental phase boundary.
        let mut reader = ResponseReader::new(1024);
        let mut got = None;
        for (i, b) in wire.iter().enumerate() {
            let eof = i + 1 == wire.len();
            match reader.feed(std::slice::from_ref(b), eof).expect("valid chunked") {
                Progress::More => {}
                Progress::Done { status, body } => {
                    got = Some((status, body));
                    break;
                }
            }
        }
        assert_eq!(got, Some((200, b"hello world".to_vec())));
    }
}

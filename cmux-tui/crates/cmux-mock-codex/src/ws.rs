//! The server half of a WebSocket (RFC 6455), as much of it as `codex app-server --listen
//! unix://PATH` speaks to acpmux's pool: the opening handshake, text frames each way, pings and
//! the close. Written out here over any `Read` and `Write` so the mock keeps `serde_json` as its
//! only dependency; [`crate::listen`] is the one place a socket is opened.

use std::io::{self, BufRead, Read, Write};

/// The longest message taken (acpmux's relay sends at most this much on one line).
pub const MAX_MESSAGE: usize = 64 << 20;
/// The most header bytes read before the opening request must have ended.
const MAX_HEAD: usize = 16 << 10;
/// What the accept key is made with (RFC 6455, 1.3).
const GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

const OP_CONTINUE: u8 = 0x0;
const OP_TEXT: u8 = 0x1;
const OP_BINARY: u8 = 0x2;
const OP_CLOSE: u8 = 0x8;
const OP_PING: u8 = 0x9;
const OP_PONG: u8 = 0xA;

/// Streaming stack-allocated SHA-1 (FIPS 180-4) with zero heap allocations.
struct Sha1 {
    h: [u32; 5],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

impl Sha1 {
    fn new() -> Self {
        Self {
            h: [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0],
            buf: [0u8; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_len = self.total_len.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let need = 64 - self.buf_len;
            let take = need.min(data.len());
            if let (Some(dst), Some(src)) =
                (self.buf.get_mut(self.buf_len..self.buf_len + take), data.get(..take))
            {
                dst.copy_from_slice(src);
            }
            self.buf_len += take;
            data = data.get(take..).unwrap_or(&[]);
            if self.buf_len == 64 {
                Self::compress(&mut self.h, &self.buf);
                self.buf_len = 0;
            }
        }
        let mut chunks = data.chunks_exact(64);
        for block in &mut chunks {
            Self::compress(&mut self.h, block);
        }
        let rem = chunks.remainder();
        if !rem.is_empty() {
            if let Some(dst) = self.buf.get_mut(..rem.len()) {
                dst.copy_from_slice(rem);
            }
            self.buf_len = rem.len();
        }
    }

    fn compress(h: &mut [u32; 5], block: &[u8]) {
        let mut w = [0u32; 16];
        for (dst, bytes) in w.iter_mut().zip(block.chunks_exact(4)) {
            if let &[b0, b1, b2, b3] = bytes {
                *dst = u32::from_be_bytes([b0, b1, b2, b3]);
            }
        }
        let [mut a, mut b, mut c, mut d, mut e] = *h;
        // Each next word is made of the ones 3, 8, 14 and 16 back, kept in a rolling 16-word
        // stack window and read with `.get()` so no index can go out of bounds (the panic
        // ratchet's indexing_slicing).
        for i in 0..80usize {
            let slot = i & 15;
            let word = if i < 16 {
                w.get(slot).copied().unwrap_or(0)
            } else {
                let w3 = w.get((i + 13) & 15).copied().unwrap_or(0);
                let w8 = w.get((i + 8) & 15).copied().unwrap_or(0);
                let w14 = w.get((i + 2) & 15).copied().unwrap_or(0);
                let w16 = w.get(slot).copied().unwrap_or(0);
                let next = (w3 ^ w8 ^ w14 ^ w16).rotate_left(1);
                if let Some(cell) = w.get_mut(slot) {
                    *cell = next;
                }
                next
            };
            let (f, k) = match i {
                0..=19 => ((b & c) | (!b & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let next =
                a.rotate_left(5).wrapping_add(f).wrapping_add(e).wrapping_add(k).wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = next;
        }
        for (sum, add) in h.iter_mut().zip([a, b, c, d, e]) {
            *sum = sum.wrapping_add(add);
        }
    }

    fn finish(mut self) -> [u8; 20] {
        let bit_len = self.total_len.wrapping_mul(8);
        if let Some(slot) = self.buf.get_mut(self.buf_len) {
            *slot = 0x80;
        }
        self.buf_len += 1;
        if self.buf_len > 56 {
            if let Some(rest) = self.buf.get_mut(self.buf_len..) {
                rest.fill(0);
            }
            Self::compress(&mut self.h, &self.buf);
            self.buf_len = 0;
        }
        if let Some(zeros) = self.buf.get_mut(self.buf_len..56) {
            zeros.fill(0);
        }
        if let Some(len_dst) = self.buf.get_mut(56..64) {
            len_dst.copy_from_slice(&bit_len.to_be_bytes());
        }
        Self::compress(&mut self.h, &self.buf);
        let mut out = [0u8; 20];
        for (bytes, word) in out.chunks_exact_mut(4).zip(self.h) {
            bytes.copy_from_slice(&word.to_be_bytes());
        }
        out
    }
}

/// SHA-1 of `data` (FIPS 180-4): the handshake's accept key needs it, nothing else here does.
pub fn sha1(data: &[u8]) -> [u8; 20] {
    let mut hasher = Sha1::new();
    hasher.update(data);
    hasher.finish()
}

/// `data` in base64 with padding.
pub fn base64(data: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::with_capacity(data.len().div_ceil(3) * 4);
    let mut chunks = data.chunks_exact(3);
    for chunk in &mut chunks {
        let &[b0, b1, b2] = chunk else { continue };
        let n = (u32::from(b0) << 16) | (u32::from(b1) << 8) | u32::from(b2);
        out.push(ALPHABET.get(((n >> 18) & 0x3f) as usize).copied().unwrap_or(b'='));
        out.push(ALPHABET.get(((n >> 12) & 0x3f) as usize).copied().unwrap_or(b'='));
        out.push(ALPHABET.get(((n >> 6) & 0x3f) as usize).copied().unwrap_or(b'='));
        out.push(ALPHABET.get((n & 0x3f) as usize).copied().unwrap_or(b'='));
    }
    match *chunks.remainder() {
        [b0] => {
            let n = u32::from(b0) << 16;
            out.push(ALPHABET.get(((n >> 18) & 0x3f) as usize).copied().unwrap_or(b'='));
            out.push(ALPHABET.get(((n >> 12) & 0x3f) as usize).copied().unwrap_or(b'='));
            out.push(b'=');
            out.push(b'=');
        }
        [b0, b1] => {
            let n = (u32::from(b0) << 16) | (u32::from(b1) << 8);
            out.push(ALPHABET.get(((n >> 18) & 0x3f) as usize).copied().unwrap_or(b'='));
            out.push(ALPHABET.get(((n >> 12) & 0x3f) as usize).copied().unwrap_or(b'='));
            out.push(ALPHABET.get(((n >> 6) & 0x3f) as usize).copied().unwrap_or(b'='));
            out.push(b'=');
        }
        _ => {}
    }
    String::from_utf8(out).unwrap_or_default()
}

/// The `Sec-WebSocket-Accept` value for a client's `Sec-WebSocket-Key`.
pub fn accept_key(key: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(key.as_bytes());
    hasher.update(GUID.as_bytes());
    base64(&hasher.finish())
}

fn bad(why: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, why.to_owned())
}

/// Reads the client's opening request from `input` and answers it on `output`: the connection
/// speaks frames from here on.
pub fn accept(input: &mut impl BufRead, output: &mut impl Write) -> io::Result<()> {
    let mut key = None;
    let mut read = 0;
    let mut line = String::with_capacity(128);
    loop {
        line.clear();
        let n = input.by_ref().take((MAX_HEAD - read) as u64 + 1).read_line(&mut line)?;
        read += n;
        if n == 0 || read > MAX_HEAD {
            return Err(bad("the opening request did not end"));
        }
        let trimmed = line.trim_end();
        if trimmed.is_empty() {
            break;
        }
        if let Some((name, value)) = trimmed.split_once(':')
            && name.trim().eq_ignore_ascii_case("sec-websocket-key")
        {
            key = Some(value.trim().to_owned());
        }
    }
    let key = key.ok_or_else(|| bad("no Sec-WebSocket-Key in the opening request"))?;
    write!(
        output,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Accept: {}\r\n\r\n",
        accept_key(&key)
    )?;
    output.flush()
}

/// What a client sent.
#[derive(Debug, PartialEq, Eq)]
pub enum Message {
    Text(String),
    Ping(Vec<u8>),
    /// A pong or a binary message: nothing the app-server protocol uses.
    Other,
    Close,
}

#[inline]
fn unmask_in_place(payload: &mut [u8], mask: [u8; 4]) {
    let [m0, m1, m2, m3] = mask;
    let mask8 = u64::from_ne_bytes([m0, m1, m2, m3, m0, m1, m2, m3]);
    let mut chunks = payload.chunks_exact_mut(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <&mut [u8; 8]>::try_from(chunk) {
            let v = u64::from_ne_bytes(*arr) ^ mask8;
            *arr = v.to_ne_bytes();
        }
    }
    for (i, b) in chunks.into_remainder().iter_mut().enumerate() {
        *b ^= mask.get(i & 3).copied().unwrap_or(0);
    }
}

/// The next message from `input`, its fragments joined and its mask taken off.
pub fn read(input: &mut impl Read) -> io::Result<Message> {
    let mut text: Option<Vec<u8>> = None;
    loop {
        let mut head = [0u8; 2];
        input.read_exact(&mut head)?;
        let (fin, op) = (head[0] & 0x80 != 0, head[0] & 0x0f);
        let masked = head[1] & 0x80 != 0;
        let len = match head[1] & 0x7f {
            126 => {
                let mut b = [0u8; 2];
                input.read_exact(&mut b)?;
                u64::from(u16::from_be_bytes(b))
            }
            127 => {
                let mut b = [0u8; 8];
                input.read_exact(&mut b)?;
                u64::from_be_bytes(b)
            }
            n => u64::from(n),
        };
        let held = text.as_ref().map_or(0, Vec::len) as u64;
        if len.saturating_add(held) > MAX_MESSAGE as u64 {
            return Err(bad("a message longer than the mock takes"));
        }
        let mut mask = [0u8; 4];
        if masked {
            input.read_exact(&mut mask)?;
        }
        let mut payload = vec![0u8; len as usize];
        input.read_exact(&mut payload)?;
        if masked {
            unmask_in_place(&mut payload, mask);
        }
        match op {
            OP_CLOSE => return Ok(Message::Close),
            OP_PING => return Ok(Message::Ping(payload)),
            OP_PONG => return Ok(Message::Other),
            OP_TEXT | OP_CONTINUE if op == OP_TEXT || text.is_some() => {
                let whole = match text.take() {
                    Some(mut prev) => {
                        prev.extend_from_slice(&payload);
                        prev
                    }
                    None => payload,
                };
                if fin {
                    return String::from_utf8(whole)
                        .map(Message::Text)
                        .map_err(|_| bad("a text message that is not UTF-8"));
                }
                text = Some(whole);
            }
            OP_BINARY | OP_CONTINUE => {
                if fin {
                    return Ok(Message::Other);
                }
            }
            _ => return Err(bad("an unknown frame")),
        }
    }
}

fn frame(output: &mut impl Write, op: u8, payload: &[u8]) -> io::Result<()> {
    let mut head = [0u8; 10];
    head[0] = 0x80 | op;
    let head_len = match payload.len() {
        n if n < 126 => {
            head[1] = n as u8;
            2
        }
        n if n <= usize::from(u16::MAX) => {
            head[1] = 126;
            let b = (n as u16).to_be_bytes();
            head[2] = b[0];
            head[3] = b[1];
            4
        }
        n => {
            head[1] = 127;
            if let Some(dst) = head.get_mut(2..10) {
                dst.copy_from_slice(&(n as u64).to_be_bytes());
            }
            10
        }
    };
    if let Some(hdr) = head.get(..head_len) {
        output.write_all(hdr)?;
    }
    output.write_all(payload)?;
    output.flush()
}

/// A `Write` that sends each complete line written to it as one text message, without the line
/// end: the server writes JSON lines, as it does on stdout, and each arrives as a message.
pub struct Lines<S: Write> {
    stream: S,
    line: Vec<u8>,
}

impl<S: Write> Lines<S> {
    pub fn new(stream: S) -> Self {
        Self { stream, line: Vec::new() }
    }

    /// Answers a ping.
    pub fn pong(&mut self, payload: &[u8]) -> io::Result<()> {
        frame(&mut self.stream, OP_PONG, payload)
    }

    /// Says the connection is closing.
    pub fn close(&mut self) -> io::Result<()> {
        frame(&mut self.stream, OP_CLOSE, &[])
    }
}

impl<S: Write> Write for Lines<S> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.line.is_empty() {
            let mut start = 0usize;
            while let Some(rest) = bytes.get(start..) {
                let Some(rel) = rest.iter().position(|&b| b == b'\n') else { break };
                if let Some(msg) = rest.get(..rel) {
                    frame(&mut self.stream, OP_TEXT, msg)?;
                }
                start += rel + 1;
            }
            if let Some(rem) = bytes.get(start..)
                && !rem.is_empty()
            {
                self.line.extend_from_slice(rem);
            }
            return Ok(bytes.len());
        }

        self.line.extend_from_slice(bytes);
        let mut start = 0usize;
        let mut result = Ok(bytes.len());
        while let Some(rest) = self.line.get(start..) {
            let Some(rel) = rest.iter().position(|&b| b == b'\n') else { break };
            if let Some(msg) = rest.get(..rel)
                && let Err(err) = frame(&mut self.stream, OP_TEXT, msg)
            {
                start += rel + 1;
                result = Err(err);
                break;
            }
            start += rel + 1;
        }
        if start == self.line.len() {
            self.line.clear();
        } else if start > 0 {
            self.line.drain(..start);
        }
        result
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stream.flush()
    }
}

#[cfg(test)]
#[path = "ws_tests.rs"]
mod tests;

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

/// SHA-1 of `data` (FIPS 180-4): the handshake's accept key needs it, nothing else here does.
pub fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0];
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&((data.len() as u64) * 8).to_be_bytes());
    for block in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for (word, bytes) in w.iter_mut().zip(block.chunks_exact(4)) {
            *word = bytes.iter().fold(0u32, |acc, b| (acc << 8) | u32::from(*b));
        }
        // The message schedule without indexing (the panic ratchet denies it in production code):
        // word i is built from words i-3, i-8, i-14 and i-16, all already set.
        for i in 16..80 {
            let word = match (w.get(i - 3), w.get(i - 8), w.get(i - 14), w.get(i - 16)) {
                (Some(a), Some(b), Some(c), Some(d)) => (a ^ b ^ c ^ d).rotate_left(1),
                _ => 0,
            };
            if let Some(slot) = w.get_mut(i) {
                *slot = word;
            }
        }
        let [mut a, mut b, mut c, mut d, mut e] = h;
        for (i, word) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | (!b & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let next = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(*word);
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
    let mut out = [0u8; 20];
    for (bytes, word) in out.chunks_exact_mut(4).zip(h) {
        bytes.copy_from_slice(&word.to_be_bytes());
    }
    out
}

/// `data` in base64 with padding.
pub fn base64(data: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let mut n = 0u32;
        for (i, b) in chunk.iter().enumerate() {
            n |= u32::from(*b) << (16 - 8 * i);
        }
        for i in 0..4 {
            if i <= chunk.len() {
                let index = ((n >> (18 - 6 * i)) & 0x3f) as usize;
                out.push(ALPHABET.get(index).copied().map_or('=', char::from));
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// The `Sec-WebSocket-Accept` value for a client's `Sec-WebSocket-Key`.
pub fn accept_key(key: &str) -> String {
    base64(&sha1(format!("{key}{GUID}").as_bytes()))
}

fn bad(why: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, why.to_owned())
}

/// Reads the client's opening request from `input` and answers it on `output`: the connection
/// speaks frames from here on.
pub fn accept(input: &mut impl BufRead, output: &mut impl Write) -> io::Result<()> {
    let mut key = None;
    let mut read = 0;
    loop {
        let mut line = String::new();
        let n = input.by_ref().take((MAX_HEAD - read) as u64 + 1).read_line(&mut line)?;
        read += n;
        if n == 0 || read > MAX_HEAD {
            return Err(bad("the opening request did not end"));
        }
        let line = line.trim_end();
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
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
            for (b, m) in payload.iter_mut().zip(mask.iter().cycle()) {
                *b ^= m;
            }
        }
        match op {
            OP_CLOSE => return Ok(Message::Close),
            OP_PING => return Ok(Message::Ping(payload)),
            OP_PONG => return Ok(Message::Other),
            OP_TEXT | OP_CONTINUE if op == OP_TEXT || text.is_some() => {
                let mut whole = text.take().unwrap_or_default();
                whole.extend_from_slice(&payload);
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
    let mut head = vec![0x80 | op];
    match payload.len() {
        n if n < 126 => head.push(n as u8),
        n if n <= usize::from(u16::MAX) => {
            head.push(126);
            head.extend_from_slice(&(n as u16).to_be_bytes());
        }
        n => {
            head.push(127);
            head.extend_from_slice(&(n as u64).to_be_bytes());
        }
    }
    output.write_all(&head)?;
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
        self.line.extend_from_slice(bytes);
        while let Some(end) = self.line.iter().position(|b| *b == b'\n') {
            let line: Vec<u8> = self.line.drain(..=end).collect();
            frame(&mut self.stream, OP_TEXT, line.strip_suffix(b"\n").unwrap_or(&line))?;
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stream.flush()
    }
}

#[cfg(test)]
#[path = "ws_tests.rs"]
mod tests;

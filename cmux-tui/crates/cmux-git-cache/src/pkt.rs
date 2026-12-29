//! pkt-line parsing of an upload-pack request: the want lines of a fetch (protocol v0 and v2).

#[derive(Debug, PartialEq, Eq)]
pub enum Pkt<'a> {
    Data(&'a [u8]),
    Flush,
    Delim,
    End,
}

const HEX_DECODE: [u8; 256] = [
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
];

#[inline]
fn hex_nibble(b: u8) -> Option<usize> {
    let v = HEX_DECODE.get(usize::from(b)).copied().unwrap_or(0xff);
    (v < 16).then_some(usize::from(v))
}

#[inline]
fn parse_hex4(head: &[u8; 4]) -> Option<usize> {
    let &[h0, h1, h2, h3] = head;
    Some(
        (hex_nibble(h0)? << 12) | (hex_nibble(h1)? << 8) | (hex_nibble(h2)? << 4) | hex_nibble(h3)?,
    )
}

struct PktIter<'a> {
    buf: &'a [u8],
}

impl<'a> PktIter<'a> {
    #[inline]
    fn new(buf: &'a [u8]) -> Self {
        Self { buf }
    }

    #[inline]
    fn next_pkt(&mut self) -> Option<Result<Pkt<'a>, ()>> {
        if self.buf.is_empty() {
            return None;
        }
        let Some((head, _)) = self.buf.split_first_chunk::<4>() else {
            self.buf = &[];
            return Some(Err(()));
        };
        let Some(len) = parse_hex4(head) else {
            self.buf = &[];
            return Some(Err(()));
        };
        let pkt = match len {
            0 => Pkt::Flush,
            1 => Pkt::Delim,
            2 => Pkt::End,
            3 => {
                self.buf = &[];
                return Some(Err(()));
            }
            n => match self.buf.get(4..n) {
                Some(data) => Pkt::Data(data),
                None => {
                    self.buf = &[];
                    return Some(Err(()));
                }
            },
        };
        match self.buf.get(len.max(4)..) {
            Some(rest) => self.buf = rest,
            None => {
                self.buf = &[];
                return Some(Err(()));
            }
        }
        Some(Ok(pkt))
    }
}

/// Every pkt-line of `buf`; `None` when it is not a whole pkt-line stream.
pub fn parse(buf: &[u8]) -> Option<Vec<Pkt<'_>>> {
    let mut out = Vec::new();
    let mut iter = PktIter::new(buf);
    while let Some(res) = iter.next_pkt() {
        out.push(res.ok()?);
    }
    Some(out)
}

/// What an upload-pack request asks for.
#[derive(Debug, PartialEq, Eq)]
pub enum Request {
    /// A fetch that names these objects; the cache may answer it.
    Fetch { wants: Vec<String> },
    /// Anything else (`ls-refs`, `want-ref`, a body this parser does not know): upstream.
    Upstream,
}

#[inline]
fn line(data: &[u8]) -> &[u8] {
    data.strip_suffix(b"\n").unwrap_or(data)
}

fn oid(rest: &[u8]) -> Option<String> {
    let end = rest.iter().position(|b| *b == b' ' || *b == 0).unwrap_or(rest.len());
    let id = rest.get(..end)?;
    if (id.len() != 40 && id.len() != 64) || !id.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    let mut out = String::with_capacity(id.len());
    for &b in id {
        out.push(char::from(b.to_ascii_lowercase()));
    }
    Some(out)
}

/// Classifies a (decompressed) `git-upload-pack` request body.
pub fn classify(body: &[u8], v2: bool) -> Request {
    let mut iter = PktIter::new(body);
    let mut wants = Vec::new();
    let mut saw_first_data = false;
    while let Some(res) = iter.next_pkt() {
        let Ok(pkt) = res else { return Request::Upstream };
        let Pkt::Data(d) = pkt else { continue };
        let l = line(d);
        if !saw_first_data {
            saw_first_data = true;
            if v2 {
                if l != b"command=fetch" {
                    return Request::Upstream;
                }
                continue;
            }
        }
        if l.starts_with(b"want-ref ") {
            return Request::Upstream;
        }
        if let Some(rest) = l.strip_prefix(b"want ") {
            match oid(rest) {
                Some(id) => wants.push(id),
                None => return Request::Upstream,
            }
        }
    }
    if wants.is_empty() { Request::Upstream } else { Request::Fetch { wants } }
}

fn want_has_sideband(l: &[u8]) -> bool {
    l.split(|b| *b == b' ' || *b == 0).any(|cap| cap == b"side-band" || cap == b"side-band-64k")
}

/// Whether upload-pack's answer to this fetch ends in a sideband-multiplexed pack: the request
/// says `done` (so a pack follows, not a negotiation round), and it is protocol v2 (whose
/// `packfile` section is always multiplexed) or a v0 request whose first want asks for
/// `side-band` or `side-band-64k`. Only then may a progress line go before the final flush.
pub fn sideband_pack(body: &[u8], v2: bool) -> bool {
    let mut iter = PktIter::new(body);
    let mut done = false;
    let mut sideband = v2;
    let mut saw_want = v2;
    while let Some(res) = iter.next_pkt() {
        let Ok(pkt) = res else { return false };
        let Pkt::Data(d) = pkt else { continue };
        let l = line(d);
        if l == b"done" {
            done = true;
        }
        if !saw_want && l.starts_with(b"want ") {
            saw_want = true;
            sideband = want_has_sideband(l);
        }
    }
    done && sideband
}

/// Whether this fetch is a whole clone whose answer the mirror may keep: a pack follows on the
/// sideband (`sideband_pack`), and nothing makes it less than the full closure of its wants (no
/// `have`, `shallow`, `deepen*` or `filter` line). Only such a pack, written into the mirror,
/// leaves it holding everything a later clone of the same wants needs.
pub fn whole_clone(body: &[u8], v2: bool) -> bool {
    let mut iter = PktIter::new(body);
    let mut done = false;
    let mut sideband = v2;
    let mut saw_want = v2;
    while let Some(res) = iter.next_pkt() {
        let Ok(pkt) = res else { return false };
        let Pkt::Data(d) = pkt else { continue };
        let l = line(d);
        if l.starts_with(b"have ")
            || l.starts_with(b"shallow ")
            || l.starts_with(b"deepen")
            || l.starts_with(b"filter")
        {
            return false;
        }
        if l == b"done" {
            done = true;
        }
        if !saw_want && l.starts_with(b"want ") {
            saw_want = true;
            sideband = want_has_sideband(l);
        }
    }
    done && sideband
}

/// Whether this fetch asks a partial clone (`filter ...`, as `git clone --filter=blob:none` does).
pub fn filtered(body: &[u8]) -> bool {
    let mut iter = PktIter::new(body);
    let mut found = false;
    while let Some(res) = iter.next_pkt() {
        let Ok(pkt) = res else { return false };
        if !found && matches!(pkt, Pkt::Data(d) if line(d).starts_with(b"filter ")) {
            found = true;
        }
    }
    found
}

/// Pulls the pack out of an upload-pack answer as it streams by: the pkt-lines before the
/// pack (v0 `NAK`/`ACK`, v2 `acknowledgments`/`shallow-info` and the `packfile` header) are
/// skipped, then band 1 is the pack, band 2 progress and band 3 an error.
#[derive(Default)]
pub struct PackDemux {
    v2: bool,
    pending: Vec<u8>,
    in_pack: bool,
    /// A flush came after pack bytes: the pack is whole on the wire.
    ended: bool,
    pack_bytes: u64,
}

impl PackDemux {
    pub fn new(v2: bool) -> Self {
        Self { v2, ..Self::default() }
    }

    fn demux_slice(&mut self, buf: &[u8], out: &mut Vec<u8>) -> Result<usize, String> {
        let mut at = 0;
        while let Some((head, _)) = buf.get(at..).and_then(|rest| rest.split_first_chunk::<4>()) {
            let len = parse_hex4(head).ok_or("not a pkt-line stream")?;
            if len < 4 {
                if len == 3 {
                    return Err("bad pkt-line length".to_owned());
                }
                if self.in_pack && len == 0 {
                    self.ended = true;
                }
                at = at.saturating_add(4);
                continue;
            }
            let Some(data) = buf.get(at.saturating_add(4)..at.saturating_add(len)) else { break };
            if !self.in_pack {
                if self.v2 {
                    self.in_pack = line(data) == b"packfile";
                    at = at.saturating_add(len);
                    continue;
                }
                // v0: the acknowledgments are text; the first band byte starts the pack.
                self.in_pack = matches!(data.first(), Some(1..=3));
            }
            if self.in_pack {
                match data.split_first() {
                    Some((1, pack)) => {
                        if out.is_empty() && buf.len() > at {
                            out.reserve(buf.len().saturating_sub(at));
                        }
                        self.pack_bytes = self
                            .pack_bytes
                            .saturating_add(u64::try_from(pack.len()).unwrap_or(u64::MAX));
                        out.extend_from_slice(pack);
                    }
                    Some((2, _)) => {}
                    Some((3, msg)) => {
                        return Err(format!(
                            "upstream error: {}",
                            String::from_utf8_lossy(msg).trim()
                        ));
                    }
                    _ => return Err("unknown sideband".to_owned()),
                }
            }
            at = at.saturating_add(len);
        }
        Ok(at)
    }

    /// The pack bytes in `chunk` (with what an earlier chunk left unfinished), or why this
    /// answer is not a pack the mirror can keep.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<u8>, String> {
        let cap = if self.in_pack { self.pending.len().saturating_add(chunk.len()) } else { 0 };
        let mut out = Vec::with_capacity(cap);
        if self.pending.is_empty() {
            let at = self.demux_slice(chunk, &mut out)?;
            if let Some(rem) = chunk.get(at..)
                && !rem.is_empty()
            {
                self.pending.extend_from_slice(rem);
            }
            return Ok(out);
        }
        let mut buf = std::mem::take(&mut self.pending);
        buf.extend_from_slice(chunk);
        let res = self.demux_slice(&buf, &mut out);
        match res {
            Ok(at) => {
                if at >= buf.len() {
                    buf.clear();
                } else {
                    buf.drain(..at);
                }
                self.pending = buf;
                Ok(out)
            }
            Err(err) => {
                self.pending = buf;
                Err(err)
            }
        }
    }

    /// Whether the pack ended with its closing flush and no bytes trail it.
    pub fn whole(&self) -> bool {
        self.ended && self.pending.is_empty() && self.pack_bytes > 0
    }

    pub fn pack_bytes(&self) -> u64 {
        self.pack_bytes
    }
}

/// A sideband progress pkt-line (band 2): git prints it as `remote: <msg>`.
pub fn progress(msg: &str) -> Vec<u8> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let len = msg.len().saturating_add(5);
    if len <= 0xffff {
        let mut out = Vec::with_capacity(len);
        for shift in [12u32, 8, 4, 0] {
            if let Some(&ch) = HEX.get((len >> shift) & 0xf) {
                out.push(ch);
            }
        }
        out.push(2);
        out.extend_from_slice(msg.as_bytes());
        return out;
    }
    let mut out = format!("{len:04x}").into_bytes();
    out.push(2);
    out.extend_from_slice(msg.as_bytes());
    out
}

/// One pkt-line (tests and the fake upstream).
pub fn encode(data: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let len = data.len().saturating_add(4);
    if len <= 0xffff {
        let mut out = String::with_capacity(len);
        for shift in [12u32, 8, 4, 0] {
            if let Some(&ch) = HEX.get((len >> shift) & 0xf) {
                out.push(char::from(ch));
            }
        }
        out.push_str(data);
        return out;
    }
    format!("{len:04x}{data}")
}

#[cfg(test)]
#[path = "pkt_tests.rs"]
mod tests;

//! A segment's lines to its chunks' bytes and back (the layout is in `lib.rs`).
//!
//! The events chunk is `[head column length, u32 LE][head column][remainders]`. The head column
//! has one line per log line: `<seq - previous seq> <at - previous at> <dir> <kind>` for a line
//! that starts `{"seq":N,"at":N,"dir":"D","kind":"K",` exactly (an acpmux record), `!` for any
//! other. The remainders are what follows that start (the whole line for a `!` one), each ended
//! by a newline, ordered by kind and then by line. In a remainder, byte 1 then digits then `;`
//! stands for the blob of that number, and byte 1 twice for a byte 1 of the log.
//!
//! The blob table is 21 bytes a blob: its length in the blobs chunk (u32 LE), its encoding (0 as
//! in the log, 1 decoded from base64) and the first 16 bytes of the BLAKE3 hash of the string as
//! the log has it.

use crate::Result;
use crate::manifest::Params;
use crate::store::Blake3BuildHasher;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use std::collections::HashMap;

const ESC: u8 = 1;
const ENTRY: usize = 21;
const ENC_RAW: u8 = 0;
const ENC_B64: u8 = 1;
/// A string shorter than this is not tried as base64.
const B64_MIN: usize = 1024;

const DIGITS2: &[u8; 200] = b"0001020304050607080910111213141516171819\
2021222324252627282930313233343536373839\
4041424344454647484950515253545556575859\
6061626364656667686970717273747576777879\
8081828384858687888990919293949596979899";

/// The blobs a session holds so far: each string's hash to its number.
#[derive(Default)]
pub struct BlobIndex {
    map: HashMap<[u8; 16], u64, Blake3BuildHasher>,
    /// The next new blob's number.
    pub next: u64,
}

impl BlobIndex {
    /// Adds a sealed segment's blobs, the first numbered `first`.
    pub fn add_table(&mut self, first: u64, table: &[u8]) -> Result<()> {
        if !table.len().is_multiple_of(ENTRY) {
            return Err("a blob table's length is not a whole number of entries".into());
        }
        let mut n = first;
        for e in table.chunks_exact(ENTRY) {
            let h = *e.last_chunk::<16>().ok_or("a blob table entry is short")?;
            self.map.insert(h, n);
            n = n.saturating_add(1);
        }
        self.next = self.next.max(n);
        Ok(())
    }

    /// Room for `more` blobs, so adding a long chat's tables grows the map once.
    pub fn reserve(&mut self, more: usize) {
        self.map.reserve(more);
    }

    /// How many blobs it holds.
    pub fn len(&self) -> usize {
        self.map.len()
    }

    /// Whether it holds no blob.
    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }

    /// Drops every blob numbered `end` or later: the index as the segments before them made it.
    pub fn cut_at(&mut self, end: u64) {
        self.map.retain(|_, n| *n < end);
        self.next = self.next.min(end);
    }

    fn intern(&mut self, s: &[u8], blobs: &mut Vec<u8>, table: &mut Vec<u8>) -> Option<u64> {
        let h = *blake3::hash(s).as_bytes().first_chunk::<16>()?;
        if let Some(n) = self.map.get(&h) {
            return Some(*n);
        }
        // Reject non-base64 text blobs before allocating a decode buffer.
        // `STANDARD` enforces canonical padding and rejects non-zero trailing bits, so any
        // `is_b64_candidate(s)` slice accepted by `STANDARD.decode(s)` is bijective with
        // `STANDARD.encode(&decoded)` without a second full-buffer re-encode pass.
        let decoded = (s.len() >= B64_MIN && s.len().is_multiple_of(4) && is_b64_candidate(s))
            .then(|| STANDARD.decode(s).ok())
            .flatten();
        let (enc, body) = match &decoded {
            Some(d) => (ENC_B64, d.as_slice()),
            None => (ENC_RAW, s),
        };
        let len = u32::try_from(body.len()).ok()?;
        blobs.extend_from_slice(body);
        table.extend_from_slice(&len.to_le_bytes());
        table.push(enc);
        table.extend_from_slice(&h);
        let n = self.next;
        self.next = self.next.saturating_add(1);
        self.map.insert(h, n);
        Some(n)
    }
}

struct Head<'a> {
    seq: u64,
    at: u64,
    dir: &'a [u8],
    kind: &'a [u8],
    rest: usize,
}

/// Fast zero-allocation pre-check for standard padded base64 strings.
fn is_b64_candidate(s: &[u8]) -> bool {
    let n = s.len();
    if n < 4 || !n.is_multiple_of(4) {
        return false;
    }
    let data_end = if s.ends_with(b"==") {
        n.saturating_sub(2)
    } else if s.ends_with(b"=") {
        n.saturating_sub(1)
    } else {
        n
    };
    let Some(data) = s.get(..data_end) else {
        return false;
    };
    data.iter().all(|&b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/')
}

#[inline]
fn parse_u64_ascii(b: &[u8]) -> Option<u64> {
    if b.is_empty() {
        return None;
    }
    let mut v = 0u64;
    for &c in b {
        let d = c.checked_sub(b'0')?;
        if d > 9 {
            return None;
        }
        v = v.checked_mul(10)?.checked_add(u64::from(d))?;
    }
    Some(v)
}

#[inline]
fn parse_i128_ascii(b: &[u8]) -> Option<i128> {
    let (neg, digits) = match b.strip_prefix(b"-") {
        Some(rest) => (true, rest),
        None => (false, b.strip_prefix(b"+").unwrap_or(b)),
    };
    if digits.is_empty() {
        return None;
    }
    if digits.len() <= 18 {
        let mut mag = 0u64;
        for &c in digits {
            let d = c.checked_sub(b'0')?;
            if d > 9 {
                return None;
            }
            mag = mag.wrapping_mul(10).wrapping_add(u64::from(d));
        }
        let val = i128::from(mag);
        return Some(if neg { val.wrapping_neg() } else { val });
    }
    let mut v = 0i128;
    if neg {
        for &c in digits {
            let d = c.checked_sub(b'0')?;
            if d > 9 {
                return None;
            }
            v = v.checked_mul(10)?.checked_sub(i128::from(d))?;
        }
    } else {
        for &c in digits {
            let d = c.checked_sub(b'0')?;
            if d > 9 {
                return None;
            }
            v = v.checked_mul(10)?.checked_add(i128::from(d))?;
        }
    }
    Some(v)
}

#[inline]
fn push_u64(out: &mut Vec<u8>, mut v: u64) {
    let mut buf = [0u8; 20];
    let mut idx = buf.len();
    while v >= 100 {
        let pair = usize::try_from(v % 100).unwrap_or(0).saturating_mul(2);
        v /= 100;
        idx = idx.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(idx..idx.saturating_add(2)), DIGITS2.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    }
    if v >= 10 {
        let pair = usize::try_from(v).unwrap_or(0).saturating_mul(2);
        idx = idx.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(idx..idx.saturating_add(2)), DIGITS2.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    } else {
        idx = idx.saturating_sub(1);
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0'.saturating_add(u8::try_from(v).unwrap_or(0));
        }
    }
    if let Some(slice) = buf.get(idx..) {
        out.extend_from_slice(slice);
    }
}

#[inline]
fn push_i128(out: &mut Vec<u8>, v: i128) {
    if v < 0 {
        out.push(b'-');
    }
    let mag = v.unsigned_abs();
    if let Ok(v64) = u64::try_from(mag) {
        push_u64(out, v64);
        return;
    }
    let mut rem = mag;
    let mut buf = [0u8; 40];
    let mut idx = buf.len();
    loop {
        idx = idx.saturating_sub(1);
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0'.saturating_add(u8::try_from(rem % 10).unwrap_or(0));
        }
        rem /= 10;
        if rem == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(idx..) {
        out.extend_from_slice(slice);
    }
}

fn number(b: &[u8], i: &mut usize) -> Option<u64> {
    let tail = b.get(*i..)?;
    let d = tail.get(..tail.iter().take_while(|c| c.is_ascii_digit()).count())?;
    *i = i.saturating_add(d.len());
    if d.is_empty() || d.len() > 19 || (d.len() > 1 && d.first() == Some(&b'0')) {
        return None;
    }
    parse_u64_ascii(d)
}

fn token<'a>(b: &'a [u8], i: &mut usize) -> Option<&'a [u8]> {
    let tail = b.get(*i..)?;
    let n = tail
        .iter()
        .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'/' | b'-'))
        .count();
    *i = i.saturating_add(n);
    tail.get(..n).filter(|t| !t.is_empty())
}

fn eat(b: &[u8], i: &mut usize, lit: &[u8]) -> Option<()> {
    b.get(*i..)?.starts_with(lit).then(|| *i = i.saturating_add(lit.len()))
}

fn parse_head(line: &[u8]) -> Option<Head<'_>> {
    let mut i = 0;
    eat(line, &mut i, b"{\"seq\":")?;
    let seq = number(line, &mut i)?;
    eat(line, &mut i, b",\"at\":")?;
    let at = number(line, &mut i)?;
    eat(line, &mut i, b",\"dir\":\"")?;
    let dir = token(line, &mut i)?;
    eat(line, &mut i, b"\",\"kind\":\"")?;
    let kind = token(line, &mut i)?;
    eat(line, &mut i, b"\",")?;
    Some(Head { seq, at, dir, kind, rest: i })
}

fn push_escaped(out: &mut Vec<u8>, mut span: &[u8]) {
    while let Some(p) = memchr::memchr(ESC, span)
        && let Some((text, tail)) = span.split_at_checked(p.saturating_add(1))
    {
        out.extend_from_slice(text);
        out.push(ESC);
        span = tail;
    }
    out.extend_from_slice(span);
}

/// Appends `rest` with each long string replaced by its blob's number into `out`.
fn slim_into(
    rest: &[u8],
    min: usize,
    index: &mut BlobIndex,
    blobs: &mut Vec<u8>,
    table: &mut Vec<u8>,
    out: &mut Vec<u8>,
) {
    // A quoted string of length `>= min` requires at least `min + 2` bytes.
    if rest.len() < min.saturating_add(2) {
        push_escaped(out, rest);
        return;
    }
    let (mut copied, mut i) = (0usize, 0usize);
    while let Some(q) = rest.get(i..).and_then(|r| memchr::memchr(b'"', r)) {
        let start = i.saturating_add(q).saturating_add(1);
        let mut j = start;
        let end = loop {
            let Some(tail) = rest.get(j..) else { break None };
            match memchr::memchr2(b'"', b'\\', tail) {
                None => break None,
                Some(p) if tail.get(p) == Some(&b'"') => break Some(j.saturating_add(p)),
                Some(p) => j = j.saturating_add(p).saturating_add(2),
            }
        };
        let Some(end) = end else { break };
        if end.saturating_sub(start) >= min
            && let Some(before) = rest.get(copied..start)
            && let Some(s) = rest.get(start..end)
            && let Some(n) = index.intern(s, blobs, table)
        {
            push_escaped(out, before);
            out.push(ESC);
            push_u64(out, n);
            out.push(b';');
            copied = end;
        }
        i = end.saturating_add(1);
    }
    if let Some(tail) = rest.get(copied..) {
        push_escaped(out, tail);
    }
}

/// A segment's chunks before compression, and what the manifest says of it.
pub struct Encoded {
    pub events: Vec<u8>,
    pub blobs: Vec<u8>,
    pub table: Vec<u8>,
    pub seq: Option<(u64, u64)>,
    pub marks: Vec<u64>,
}

/// Encodes a segment's lines (each without its newline), the first of them line `first_line`.
pub fn encode_segment(
    lines: &[&[u8]],
    first_line: u64,
    params: &Params,
    index: &mut BlobIndex,
) -> Encoded {
    let mut head = Vec::with_capacity(lines.len().saturating_mul(24));
    // Each line's kind and `(start, end)` span in the single flat `scratch` buffer.
    let mut rows: Vec<(&[u8], usize, usize)> = Vec::with_capacity(lines.len());
    let mut scratch: Vec<u8> = Vec::with_capacity(lines.len().saturating_mul(64));
    let (mut blobs, mut table) = (Vec::new(), Vec::new());
    let (mut prev_seq, mut prev_at) = (0u64, 0u64);
    let mut seq: Option<(u64, u64)> = None;
    let mut marks = Vec::new();
    let min = params.blob_min as usize;
    for (i, line) in lines.iter().enumerate() {
        let (kind, rest) = match parse_head(line).and_then(|h| Some((line.get(h.rest..)?, h))) {
            Some((rest, h)) => {
                let (ds, da) = (
                    i128::from(h.seq).wrapping_sub(i128::from(prev_seq)),
                    i128::from(h.at).wrapping_sub(i128::from(prev_at)),
                );
                push_i128(&mut head, ds);
                head.push(b' ');
                push_i128(&mut head, da);
                head.push(b' ');
                head.extend_from_slice(h.dir);
                head.push(b' ');
                head.extend_from_slice(h.kind);
                head.push(b'\n');
                (prev_seq, prev_at) = (h.seq, h.at);
                seq = Some(seq.map_or((h.seq, h.seq), |(lo, hi)| (lo.min(h.seq), hi.max(h.seq))));
                if params.marks.iter().any(|m| m.as_bytes() == h.kind) {
                    marks.push(first_line.saturating_add(u64::try_from(i).unwrap_or(u64::MAX)));
                }
                (h.kind, rest)
            }
            None => {
                head.extend_from_slice(b"!\n");
                if crate::claude::starts_turn(line) {
                    marks.push(first_line.saturating_add(u64::try_from(i).unwrap_or(u64::MAX)));
                }
                (&b""[..], *line)
            }
        };
        let row_start = scratch.len();
        slim_into(rest, min, index, &mut blobs, &mut table, &mut scratch);
        rows.push((kind, row_start, scratch.len()));
    }
    // O(N + K log K) stable bucket sort by kind (a segment typically has <20 distinct kinds).
    let order = stable_kind_order(rows.len(), |i| rows.get(i).map_or(&b""[..], |r| r.0));
    let body = scratch.len().saturating_add(rows.len());
    let mut events = Vec::with_capacity(4usize.saturating_add(head.len()).saturating_add(body));
    let head_len_u32 = u32::try_from(head.len()).unwrap_or(u32::MAX);
    events.extend_from_slice(&head_len_u32.to_le_bytes());
    events.extend_from_slice(&head);
    for idx in order {
        if let Some(&(_, start, end)) = rows.get(idx) {
            if let Some(s) = scratch.get(start..end) {
                events.extend_from_slice(s);
            }
            events.push(b'\n');
        }
    }
    Encoded { events, blobs, table, seq, marks }
}

/// Returns `0..len` stably ordered by `kind(i)` in O(N + K log K) when the
/// number of distinct kinds is small (falling back to standard sort if >256).
fn stable_kind_order<'a>(len: usize, kind: impl Fn(usize) -> &'a [u8]) -> Vec<usize> {
    if len <= 1 {
        return (0..len).collect();
    }
    let mut unique: Vec<&'a [u8]> = Vec::with_capacity(16);
    let mut counts: Vec<usize> = Vec::with_capacity(16);
    let mut ids: Vec<u8> = Vec::with_capacity(len);
    let mut last_k: &'a [u8] = &[];
    let mut last_id: usize = usize::MAX;
    let mut overflow = false;
    for i in 0..len {
        let k = kind(i);
        let id = if last_id != usize::MAX && k == last_k {
            last_id
        } else if let Some(pos) = unique.iter().position(|&u| u == k) {
            last_k = k;
            last_id = pos;
            pos
        } else if unique.len() < 256 {
            let pos = unique.len();
            unique.push(k);
            counts.push(0);
            last_k = k;
            last_id = pos;
            pos
        } else {
            overflow = true;
            break;
        };
        if let Some(c) = counts.get_mut(id) {
            *c = c.saturating_add(1);
        }
        ids.push(u8::try_from(id).unwrap_or(0));
    }
    if overflow {
        let mut order: Vec<usize> = (0..len).collect();
        order.sort_by_key(|&i| kind(i));
        return order;
    }
    let mut rank: Vec<usize> = (0..unique.len()).collect();
    rank.sort_by(|&a, &b| unique.get(a).cmp(&unique.get(b)));
    let mut offsets = vec![0usize; unique.len()];
    let mut sum = 0usize;
    for &uid in &rank {
        if let Some(slot) = offsets.get_mut(uid) {
            *slot = sum;
        }
        sum = sum.saturating_add(counts.get(uid).copied().unwrap_or(0));
    }
    let mut order = vec![0usize; len];
    for (i, &id) in ids.iter().enumerate() {
        let uid = usize::from(id);
        if let Some(off) = offsets.get_mut(uid) {
            let dst = *off;
            *off = off.saturating_add(1);
            if let Some(slot) = order.get_mut(dst) {
                *slot = i;
            }
        }
    }
    order
}

/// Zero-copy metadata for one acpmux line's head column entry, pointing directly into `payload`.
#[derive(Clone, Copy)]
enum LineHead {
    Plain,
    Acpmux { seq: i128, at: i128, dir: (u32, u32), kind: (u32, u32) },
}

/// A decoded events chunk.
///
/// Prefix JSON is reconstructed lazily inside [`Events::line`] directly into the caller's output
/// buffer, so decoding a chunk for filtering (`scan_seqs`, `by_seq`, `needed`, `lacking`) or
/// partial-range reads allocates zero prefix buffer memory and formats zero unused lines.
pub struct Events {
    payload: Vec<u8>,
    heads: Vec<LineHead>,
    rests: Vec<(usize, usize)>,
    /// Each line's `seq`, when it is an acpmux record.
    pub seqs: Vec<Option<u64>>,
}

impl Events {
    /// Reads an events chunk's bytes without eagerly materializing JSON prefixes.
    pub fn decode(payload: Vec<u8>) -> Result<Self> {
        let bad = || "an events chunk is damaged";
        let head_len =
            usize::try_from(u32::from_le_bytes(*payload.first_chunk::<4>().ok_or_else(bad)?))
                .map_err(|_| bad())?;
        let head_end = 4usize.checked_add(head_len).ok_or_else(bad)?;
        let head = payload.get(4..head_end).ok_or_else(bad)?;
        let est = head_len.checked_div(24).unwrap_or(0).max(16);
        let mut heads: Vec<LineHead> = Vec::with_capacity(est);
        let mut kinds: Vec<&[u8]> = Vec::with_capacity(est);
        let mut seqs: Vec<Option<u64>> = Vec::with_capacity(est);
        let (mut prev_seq, mut prev_at) = (0i128, 0i128);
        let mut hpos = 0usize;
        for nl in memchr::memchr_iter(b'\n', head) {
            let row = head.get(hpos..nl).ok_or_else(bad)?;
            let row_payload_off = 4usize.saturating_add(hpos);
            hpos = nl.saturating_add(1);
            if row == b"!" {
                heads.push(LineHead::Plain);
                kinds.push(&b""[..]);
                seqs.push(None);
                continue;
            }
            let s1 = memchr::memchr(b' ', row).ok_or_else(bad)?;
            let after_s1_off = s1.saturating_add(1);
            let after_s1 = row.get(after_s1_off..).ok_or_else(bad)?;
            let s2 = memchr::memchr(b' ', after_s1).ok_or_else(bad)?;
            let after_s2_off = after_s1_off.saturating_add(s2).saturating_add(1);
            let after_s2 = row.get(after_s2_off..).ok_or_else(bad)?;
            let s3 = memchr::memchr(b' ', after_s2).ok_or_else(bad)?;
            let ds = parse_i128_ascii(row.get(..s1).ok_or_else(bad)?).ok_or_else(bad)?;
            let da = parse_i128_ascii(after_s1.get(..s2).ok_or_else(bad)?).ok_or_else(bad)?;
            prev_seq = prev_seq.checked_add(ds).ok_or_else(bad)?;
            prev_at = prev_at.checked_add(da).ok_or_else(bad)?;
            let dir_start = row_payload_off.saturating_add(after_s2_off);
            let dir_end = dir_start.saturating_add(s3);
            let kind_rel = after_s2_off.saturating_add(s3).saturating_add(1);
            let kind_slice = row.get(kind_rel..).ok_or_else(bad)?;
            let kind_len = memchr::memchr(b' ', kind_slice).unwrap_or(kind_slice.len());
            let kind = kind_slice.get(..kind_len).ok_or_else(bad)?;
            let kind_start = row_payload_off.saturating_add(kind_rel);
            let kind_end = kind_start.saturating_add(kind_len);
            heads.push(LineHead::Acpmux {
                seq: prev_seq,
                at: prev_at,
                dir: (
                    u32::try_from(dir_start).map_err(|_| bad())?,
                    u32::try_from(dir_end).map_err(|_| bad())?,
                ),
                kind: (
                    u32::try_from(kind_start).map_err(|_| bad())?,
                    u32::try_from(kind_end).map_err(|_| bad())?,
                ),
            });
            kinds.push(kind);
            seqs.push(u64::try_from(prev_seq).ok());
        }
        if hpos != head.len() {
            return Err(bad().into());
        }
        let order = stable_kind_order(kinds.len(), |i| kinds.get(i).copied().unwrap_or(&b""[..]));
        let mut rests = vec![(0, 0); order.len()];
        let mut at = head_end;
        for i in order {
            let rel = payload.get(at..).and_then(|t| memchr::memchr(b'\n', t)).ok_or_else(bad)?;
            let end = at.saturating_add(rel);
            *rests.get_mut(i).ok_or_else(bad)? = (at, end);
            at = end.saturating_add(1);
        }
        if at != payload.len() {
            return Err(bad().into());
        }
        Ok(Self { payload, heads, rests, seqs })
    }

    /// How many lines it holds.
    pub fn len(&self) -> usize {
        self.rests.len()
    }

    /// The `kind` value of acpmux record `i` from its head column, if present (O(1) zero-copy).
    #[inline]
    pub fn kind(&self, i: usize) -> Option<&[u8]> {
        match *self.heads.get(i)? {
            LineHead::Plain => None,
            LineHead::Acpmux { kind: (ks, ke), .. } => {
                let ks = usize::try_from(ks).ok()?;
                let ke = usize::try_from(ke).ok()?;
                self.payload.get(ks..ke)
            }
        }
    }

    /// The numbers of the blobs line `i` names, appended to `out`.
    /// A line past the chunk names none.
    pub fn blob_refs(&self, i: usize, out: &mut Vec<u64>) {
        let Some(mut span) = self.rest(i) else { return };
        while let Some(p) = memchr::memchr(ESC, span)
            && let Some(tail) = span.get(p.saturating_add(1)..)
        {
            span = tail;
            if let [ESC, after @ ..] = span {
                span = after;
            } else if let Some(end) = memchr::memchr(b';', span)
                && let Some((d, after)) = span.split_at_checked(end)
                && let Some(n) = parse_u64_ascii(d)
            {
                out.push(n);
                span = after.get(1..).unwrap_or_default();
            }
        }
    }

    /// Line `i`'s remainder, as the chunk holds it.
    fn rest(&self, i: usize) -> Option<&[u8]> {
        let (s, e) = *self.rests.get(i)?;
        self.payload.get(s..e)
    }

    /// Appends line `i` (without a newline) to `out`; `blob` appends a blob by its number.
    pub fn line(
        &self,
        i: usize,
        blob: &mut dyn FnMut(u64, &mut Vec<u8>) -> Result<()>,
        out: &mut Vec<u8>,
    ) -> Result<()> {
        let past = "a line number past its events chunk";
        let head = *self.heads.get(i).ok_or(past)?;
        let mut span = self.rest(i).ok_or(past)?;
        match head {
            LineHead::Plain => out.reserve(span.len()),
            LineHead::Acpmux { seq, at, dir: (ds, de), kind: (ks, ke) } => {
                let dir = usize::try_from(ds)
                    .ok()
                    .zip(usize::try_from(de).ok())
                    .and_then(|(s, e)| self.payload.get(s..e))
                    .unwrap_or_default();
                let kind = usize::try_from(ks)
                    .ok()
                    .zip(usize::try_from(ke).ok())
                    .and_then(|(s, e)| self.payload.get(s..e))
                    .unwrap_or_default();
                let est = 56usize
                    .saturating_add(dir.len())
                    .saturating_add(kind.len())
                    .saturating_add(span.len());
                out.reserve(est);
                out.extend_from_slice(b"{\"seq\":");
                push_i128(out, seq);
                out.extend_from_slice(b",\"at\":");
                push_i128(out, at);
                out.extend_from_slice(b",\"dir\":\"");
                out.extend_from_slice(dir);
                out.extend_from_slice(b"\",\"kind\":\"");
                out.extend_from_slice(kind);
                out.extend_from_slice(b"\",");
            }
        }
        let damaged = "a blob reference is damaged";
        while let Some(p) = memchr::memchr(ESC, span) {
            let (text, tail) = span.split_at_checked(p).ok_or(damaged)?;
            out.extend_from_slice(text);
            span = tail.get(1..).ok_or(damaged)?;
            if let [ESC, after @ ..] = span {
                out.push(ESC);
                span = after;
                continue;
            }
            let end = memchr::memchr(b';', span).ok_or(damaged)?;
            let (d, after) = span.split_at_checked(end).ok_or(damaged)?;
            let n = parse_u64_ascii(d).ok_or(damaged)?;
            blob(n, out)?;
            span = after.get(1..).ok_or(damaged)?;
        }
        out.extend_from_slice(span);
        Ok(())
    }
}

/// A segment's own blobs: its decoded blobs chunk and table.
pub struct Blobs {
    bytes: Vec<u8>,
    entries: Vec<(usize, u32, u8)>,
}

impl Blobs {
    /// Reads a blobs chunk and its table.
    pub fn decode(bytes: Vec<u8>, table: &[u8]) -> Result<Self> {
        if !table.len().is_multiple_of(ENTRY) {
            return Err("a blob table's length is not a whole number of entries".into());
        }
        let mut at = 0usize;
        let mut entries = Vec::with_capacity(table.len().checked_div(ENTRY).unwrap_or(0));
        for e in table.chunks_exact(ENTRY) {
            let &[a, b, c, d, enc, ..] = e else {
                return Err("a blob table entry is short".into());
            };
            let len = u32::from_le_bytes([a, b, c, d]);
            entries.push((at, len, enc));
            let len_usize = usize::try_from(len)
                .map_err(|_| "a blob table entry exceeds addressable memory")?;
            at = at.checked_add(len_usize).ok_or("a blob table overflows its blobs chunk")?;
        }
        if at != bytes.len() {
            return Err("a blob table does not add up to its blobs chunk".into());
        }
        Ok(Self { bytes, entries })
    }

    /// Appends the segment's `i`th blob, as the log has it, to `out`.
    pub fn get(&self, i: usize, out: &mut Vec<u8>) -> Result<()> {
        let (at, len, enc) =
            *self.entries.get(i).ok_or("a blob number past its segment's blobs")?;
        let end = usize::try_from(len)
            .ok()
            .and_then(|l| at.checked_add(l))
            .ok_or("a blob past its blobs chunk's end")?;
        let body = self.bytes.get(at..end).ok_or("a blob past its blobs chunk's end")?;
        match enc {
            ENC_RAW => out.extend_from_slice(body),
            ENC_B64 => {
                let encoded_len = body.len().div_ceil(3).saturating_mul(4);
                out.reserve(encoded_len);
                let mut stack = [0u8; 4096];
                for chunk in body.chunks(3072) {
                    let written = STANDARD
                        .encode_slice(chunk, &mut stack)
                        .map_err(|e| format!("base64 encode failed: {e}"))?;
                    if let Some(encoded) = stack.get(..written) {
                        out.extend_from_slice(encoded);
                    }
                }
            }
            other => {
                return Err(
                    format!("a blob has encoding {other}, which this build does not read").into()
                );
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod perf_tests {
    use super::*;

    #[test]
    fn base64_candidate_and_standard_decode_is_canonical() {
        for raw_len in [768usize, 769, 770, 1023, 1024, 1025] {
            let raw: Vec<u8> = (0..raw_len).map(|i| ((i * 53 + 11) & 0xff) as u8).collect();
            let enc = STANDARD.encode(&raw);
            assert!(is_b64_candidate(enc.as_bytes()));
            let dec = STANDARD.decode(enc.as_bytes()).unwrap();
            assert_eq!(dec, raw);
            assert_eq!(STANDARD.encode(&dec), enc);
        }
        // Non-canonical trailing bits must be rejected by STANDARD.decode.
        let mut non_canon_2 = "A".repeat(1021);
        non_canon_2.push_str("B==");
        assert!(is_b64_candidate(non_canon_2.as_bytes()));
        assert!(STANDARD.decode(non_canon_2.as_bytes()).is_err());

        let mut non_canon_1 = "A".repeat(1022);
        non_canon_1.push_str("B=");
        assert!(is_b64_candidate(non_canon_1.as_bytes()));
        assert!(STANDARD.decode(non_canon_1.as_bytes()).is_err());
    }

    #[test]
    fn push_u64_digits2_matches_display() {
        for v in [0u64, 1, 9, 10, 42, 99, 100, 101, 999, 1000, 123_456_789, u64::MAX / 2, u64::MAX]
        {
            let mut out = Vec::new();
            push_u64(&mut out, v);
            assert_eq!(std::str::from_utf8(&out).unwrap(), v.to_string());
        }
    }

    #[test]
    fn events_kind_o1_matches_encoded_records() {
        let lines: [&[u8]; 3] = [
            br#"{"seq":1,"at":100,"dir":"in","kind":"turn_started","msg":{}}"#,
            br#"plain non-acpmux line"#,
            br#"{"seq":2,"at":200,"dir":"out","kind":"tool_call_update","msg":{}}"#,
        ];
        let mut idx = BlobIndex::default();
        let enc = encode_segment(&lines, 0, &Params::default(), &mut idx);
        let ev = Events::decode(enc.events).unwrap();
        assert_eq!(ev.kind(0), Some(&b"turn_started"[..]));
        assert_eq!(ev.kind(1), None);
        assert_eq!(ev.kind(2), Some(&b"tool_call_update"[..]));
    }
}

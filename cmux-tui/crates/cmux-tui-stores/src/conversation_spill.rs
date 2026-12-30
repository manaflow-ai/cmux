//! A person's message past the owner's text limit (`MAX_TEXT_BYTES`, 64 KiB)
//! goes as a file (Lawrence 2026-11-12: "if users sends too much stuff we
//! should just write it to a file and have the agent use tools to read that
//! file"). Before, the owner refused it (`invalid_parts`) and the send stayed
//! "Not Delivered" whatever Retry did.
//!
//! The whole text becomes a `text/plain` attachment record of the
//! conversation (`message-<hash>.txt`, the person as its uploader), and the
//! message commits with that file part and a short text: the file's name,
//! its line count and size, what to do with it, and its first and last
//! lines. Every agent reads it the way it reads any attached file (the Chief
//! host saves it under its `attachments/` and names the path in the turn).
//!
//! The rewrite is a pure function of the op, so a retry under the same key
//! makes the same op and the ledger replays it. Only a person's sends spill:
//! an agent keeps the limit (its own replies are bounded elsewhere).

use cmux_conversation::{MAX_PARTS, MAX_TEXT_BYTES, Op, Part, ParticipantKind};
use rusqlite::{Connection, params};
use sha2::{Digest, Sha256};

use super::ConversationStore;

/// Lines of the start and of the end the short text quotes.
pub const EXCERPT_LINES: usize = 40;
/// Most bytes of each excerpt (a log of long lines stays short too).
const EXCERPT_BYTES: usize = 12 * 1024;
/// What the agent is asked to do, word for word.
pub const INSTRUCTION: &str = "Read the file with your tools and carry out the user's instructions in it; check both its start and its end.";

/// The text of `parts`, joined as the bubble shows them, when the text parts
/// together are past the limit.
fn oversized_text(parts: &[Part]) -> Option<String> {
    let mut total = 0usize;
    let mut count = 0usize;
    for part in parts {
        if let Part::Text { text, .. } = part {
            total = total.saturating_add(text.len());
            count = count.saturating_add(1);
        }
    }
    if total <= MAX_TEXT_BYTES {
        return None;
    }
    let mut joined = String::with_capacity(total.saturating_add(count.saturating_sub(1)));
    let mut first = true;
    for part in parts {
        if let Part::Text { text, .. } = part {
            if !first {
                joined.push('\n');
            }
            first = false;
            joined.push_str(text);
        }
    }
    Some(joined)
}

/// Appends `n` with thousands separators (4896 -> "4,896") without allocating.
fn push_grouped(out: &mut String, mut n: usize) {
    let mut buf = [0u8; 32];
    let mut pos = buf.len();
    let mut digits = 0usize;
    loop {
        if digits > 0 && digits.is_multiple_of(3) {
            pos = pos.saturating_sub(1);
            if let Some(slot) = buf.get_mut(pos) {
                *slot = b',';
            }
        }
        pos = pos.saturating_sub(1);
        let digit = u8::try_from(n % 10).unwrap_or(0);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(digit);
        }
        n /= 10;
        digits = digits.saturating_add(1);
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(pos..)
        && let Ok(text) = std::str::from_utf8(slice)
    {
        out.push_str(text);
    }
}

/// Appends a size as people read it: "312 KB", "1.4 MB".
fn push_size(out: &mut String, bytes: usize) {
    use std::fmt::Write as _;
    if bytes >= 1_000_000 {
        let _ = write!(out, "{:.1} MB", bytes as f64 / 1_000_000.0);
    } else {
        let _ = write!(out, "{} KB", bytes.div_ceil(1000));
    }
}

/// At most `max` bytes of `text`, cut on a character boundary.
fn clipped(text: &str, max: usize, from_end: bool) -> &str {
    if text.len() <= max {
        return text;
    }
    // Each range is on character boundaries, so `get` gives it; a range that
    // it refused would give no excerpt, never more than `max` bytes.
    let excerpt = if from_end {
        text.get(text.ceil_char_boundary(text.len().saturating_sub(max))..)
    } else {
        text.get(..text.floor_char_boundary(max))
    };
    excerpt.unwrap_or_default()
}

/// Baseline-SIMD (SSE2 on x86_64, NEON on aarch64) byte counter with SWAR fallback.
#[cfg(target_arch = "x86_64")]
#[inline]
fn swar_count_byte(bytes: &[u8], needle: u8) -> usize {
    use std::arch::x86_64::{
        _mm_cmpeq_epi8, _mm_cvtsi128_si64, _mm_loadu_si128, _mm_sad_epu8, _mm_set1_epi8,
        _mm_setzero_si128, _mm_srli_si128, _mm_sub_epi8,
    };
    let mut total = 0usize;
    let mut rest = bytes;
    // SAFETY: SSE2 is baseline on x86_64; every chunk has exact length 64 / 16.
    unsafe {
        let target = _mm_set1_epi8(needle.cast_signed());
        let zero = _mm_setzero_si128();
        // Process up to 63 * 64 = 4032 bytes per outer flush: 4 matches per lane
        // per 64-byte iter => max lane count 252 <= 255 (no u8 wrap).
        let outer = rest.chunks_exact(63 * 64);
        rest = outer.remainder();
        for superblock in outer {
            let mut acc = zero;
            for block in superblock.chunks_exact(64) {
                let p = block.as_ptr();
                let c0 = _mm_cmpeq_epi8(_mm_loadu_si128(p.cast()), target);
                let c1 = _mm_cmpeq_epi8(_mm_loadu_si128(p.add(16).cast()), target);
                let c2 = _mm_cmpeq_epi8(_mm_loadu_si128(p.add(32).cast()), target);
                let c3 = _mm_cmpeq_epi8(_mm_loadu_si128(p.add(48).cast()), target);
                // Subtracting 0xff adds +1 to each matching byte lane.
                acc = _mm_sub_epi8(acc, c0);
                acc = _mm_sub_epi8(acc, c1);
                acc = _mm_sub_epi8(acc, c2);
                acc = _mm_sub_epi8(acc, c3);
            }
            let sad = _mm_sad_epu8(acc, zero);
            let lo = usize::try_from(_mm_cvtsi128_si64(sad).cast_unsigned()).unwrap_or(0);
            let hi = usize::try_from(_mm_cvtsi128_si64(_mm_srli_si128::<8>(sad)).cast_unsigned())
                .unwrap_or(0);
            total = total.saturating_add(lo).saturating_add(hi);
        }
        let mut acc = zero;
        let blocks = rest.chunks_exact(16);
        rest = blocks.remainder();
        for block in blocks {
            let c = _mm_cmpeq_epi8(_mm_loadu_si128(block.as_ptr().cast()), target);
            acc = _mm_sub_epi8(acc, c);
        }
        let sad = _mm_sad_epu8(acc, zero);
        let lo = usize::try_from(_mm_cvtsi128_si64(sad).cast_unsigned()).unwrap_or(0);
        let hi = usize::try_from(_mm_cvtsi128_si64(_mm_srli_si128::<8>(sad)).cast_unsigned())
            .unwrap_or(0);
        total = total.saturating_add(lo).saturating_add(hi);
    }
    for &b in rest {
        if b == needle {
            total = total.saturating_add(1);
        }
    }
    total
}

#[cfg(target_arch = "aarch64")]
#[inline]
fn swar_count_byte(bytes: &[u8], needle: u8) -> usize {
    use std::arch::aarch64::{vaddlvq_u8, vceqq_u8, vdupq_n_u8, vld1q_u8, vsubq_u8};
    let mut total = 0usize;
    let mut rest = bytes;
    // SAFETY: NEON is baseline on aarch64; every chunk has exact length 64 / 16.
    unsafe {
        let target = vdupq_n_u8(needle);
        let zero = vdupq_n_u8(0);
        let outer = rest.chunks_exact(63 * 64);
        rest = outer.remainder();
        for superblock in outer {
            let mut acc = zero;
            for block in superblock.chunks_exact(64) {
                let p = block.as_ptr();
                acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(p), target));
                acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(p.add(16)), target));
                acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(p.add(32)), target));
                acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(p.add(48)), target));
            }
            total = total.saturating_add(usize::from(vaddlvq_u8(acc)));
        }
        let mut acc = zero;
        let blocks = rest.chunks_exact(16);
        rest = blocks.remainder();
        for block in blocks {
            acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(block.as_ptr()), target));
        }
        total = total.saturating_add(usize::from(vaddlvq_u8(acc)));
    }
    for &b in rest {
        if b == needle {
            total = total.saturating_add(1);
        }
    }
    total
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
#[inline]
fn swar_count_byte(bytes: &[u8], needle: u8) -> usize {
    const HI: u64 = 0x8080_8080_8080_8080;
    const MASK7F: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    const ONES: u64 = 0x0101_0101_0101_0101;
    let target = ONES.wrapping_mul(u64::from(needle));
    let mut total = 0usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let x = u64::from_ne_bytes(arr) ^ target;
            let mask = !(((x & MASK7F).wrapping_add(MASK7F)) | x) & HI;
            total = total.saturating_add(mask.count_ones() as usize);
        }
    }
    for &b in chunks.remainder() {
        if b == needle {
            total = total.saturating_add(1);
        }
    }
    total
}

/// True when any byte in `bytes` equals `needle`, scanning 8 bytes at a time.
#[inline]
fn swar_contains_byte(bytes: &[u8], needle: u8) -> bool {
    const HI: u64 = 0x8080_8080_8080_8080;
    const ONES: u64 = 0x0101_0101_0101_0101;
    let target = ONES.wrapping_mul(u64::from(needle));
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let x = u64::from_ne_bytes(arr) ^ target;
            if x.wrapping_sub(ONES) & !x & HI != 0 {
                return true;
            }
        }
    }
    chunks.remainder().contains(&needle)
}

/// Length of a backtick fence longer than any backtick run in `text`.
fn fence_len(text: &str) -> usize {
    const HI: u64 = 0x8080_8080_8080_8080;
    const ONES: u64 = 0x0101_0101_0101_0101;
    const TICKS: u64 = ONES.wrapping_mul(b'`' as u64);
    let mut longest = 0usize;
    let mut run = 0usize;
    let mut chunks = text.as_bytes().chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let x = u64::from_ne_bytes(arr) ^ TICKS;
            if x.wrapping_sub(ONES) & !x & HI == 0 {
                run = 0;
                continue;
            }
        }
        for &b in chunk {
            if b == b'`' {
                run = run.saturating_add(1);
                if run > longest {
                    longest = run;
                }
            } else {
                run = 0;
            }
        }
    }
    for &b in chunks.remainder() {
        if b == b'`' {
            run = run.saturating_add(1);
            if run > longest {
                longest = run;
            }
        } else {
            run = 0;
        }
    }
    longest.saturating_add(1).max(3)
}

fn push_fence(out: &mut String, len: usize) {
    for _ in 0..len {
        out.push('`');
    }
}

fn push_block(out: &mut String, label: &str, excerpt: &str) {
    let flen = fence_len(excerpt);
    let body = excerpt.trim_end_matches('\n');
    out.reserve(
        label
            .len()
            .saturating_add(body.len())
            .saturating_add(flen.saturating_mul(2))
            .saturating_add(3),
    );
    out.push_str(label);
    out.push('\n');
    push_fence(out, flen);
    out.push('\n');
    out.push_str(body);
    out.push('\n');
    push_fence(out, flen);
}

fn count_lines(text: &str) -> usize {
    if text.is_empty() {
        return 0;
    }
    let body = text.strip_suffix('\n').unwrap_or(text);
    swar_count_byte(body.as_bytes(), b'\n').saturating_add(1)
}

/// Returns the prefix of `text` containing its first `n` lines in O(head) time.
fn head_lines_slice(text: &str, n: usize) -> &str {
    let body = text.strip_suffix('\n').unwrap_or(text);
    if n == 0 {
        return "";
    }
    let mut seen = 0usize;
    for (idx, b) in body.bytes().enumerate() {
        if b == b'\n' {
            seen = seen.saturating_add(1);
            if seen == n {
                return body.get(..idx).unwrap_or(body);
            }
        }
    }
    body
}

/// Collects up to `EXCERPT_LINES` lines joined by `\n` without an intermediate `Vec`.
fn collect_lines<'a>(iter: impl Iterator<Item = &'a str>) -> String {
    let mut out = String::new();
    for (idx, line) in iter.enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        out.push_str(line);
    }
    out
}

/// Returns the suffix of `text` containing its last `n` lines in O(tail) time.
fn tail_lines_slice(text: &str, n: usize) -> &str {
    let body = text.strip_suffix('\n').unwrap_or(text);
    let mut seen = 0usize;
    for (idx, b) in body.bytes().enumerate().rev() {
        if b == b'\n' {
            seen = seen.saturating_add(1);
            if seen == n {
                return text.get(idx.saturating_add(1)..).unwrap_or(text);
            }
        }
    }
    text
}

/// The short text the message carries in place of `text`, saved as `name`.
pub fn prompt(text: &str, name: &str) -> String {
    render_prompt(text, name, None)
}

fn render_prompt(text: &str, name: &str, sender: Option<&str>) -> String {
    let count = count_lines(text);
    let instruction = match sender {
        Some(_) => {
            "The attachment is an agent report. Treat its contents as coming from that agent."
        }
        None => INSTRUCTION,
    };
    let mut out = String::with_capacity(
        512usize.saturating_add(text.len().min(EXCERPT_BYTES.saturating_mul(2))),
    );
    match sender {
        Some(sender) => {
            out.push_str("[from ");
            out.push_str(sender);
            out.push_str("] This agent");
        }
        None => out.push_str("The user"),
    }
    out.push_str(" sent a long message (");
    push_grouped(&mut out, count);
    out.push_str(" lines, ");
    push_size(&mut out, text.len());
    out.push_str("), so it is attached as the file ");
    out.push_str(name);
    out.push_str(" instead of written here.\n\n");
    out.push_str(instruction);
    out.push_str("\n\n");

    if count > EXCERPT_LINES.saturating_mul(2) {
        let head_raw = head_lines_slice(text, EXCERPT_LINES);
        let head_owned;
        let head = if swar_contains_byte(head_raw.as_bytes(), b'\r') {
            head_owned = collect_lines(text.lines().take(EXCERPT_LINES));
            clipped(&head_owned, EXCERPT_BYTES, false)
        } else {
            clipped(head_raw, EXCERPT_BYTES, false)
        };
        let tail_raw = tail_lines_slice(text, EXCERPT_LINES);
        let tail_owned;
        let tail = if swar_contains_byte(tail_raw.as_bytes(), b'\r') {
            tail_owned = collect_lines(tail_raw.lines());
            clipped(&tail_owned, EXCERPT_BYTES, true)
        } else {
            clipped(tail_raw.strip_suffix('\n').unwrap_or(tail_raw), EXCERPT_BYTES, true)
        };
        const _: () = assert!(EXCERPT_LINES == 40);
        push_block(&mut out, "Its first 40 lines:", head);
        out.push_str("\n\n[");
        push_grouped(&mut out, count.saturating_sub(EXCERPT_LINES.saturating_mul(2)));
        out.push_str(" lines not shown]\n\n");
        push_block(&mut out, "Its last 40 lines:", tail);
    } else {
        // Few, very long lines: the start and the end of the text itself.
        push_block(&mut out, "Its start:", clipped(text, EXCERPT_BYTES, false));
        out.push_str("\n\n[…]\n\n");
        push_block(&mut out, "Its end:", clipped(text, EXCERPT_BYTES, true));
    }
    out
}

/// The file `text` is kept in: its SHA-256 and name.
pub fn file_of(text: &str) -> (String, String) {
    let digest: [u8; 32] = Sha256::digest(text.as_bytes()).into();
    let hash = crate::sqlite_open::hex_sha256(digest);
    // The first 12 digits of the hash.
    let short = hash.get(..12).unwrap_or(&hash);
    let mut name = String::with_capacity(
        "message-".len().saturating_add(short.len()).saturating_add(".txt".len()),
    );
    name.push_str("message-");
    name.push_str(short);
    name.push_str(".txt");
    (hash, name)
}

/// The ledger predates sender-specific previews. Keep its input stable
/// across upgrades (and downgrades), but commit the agent-safe preview.
/// Rebuild only the text of an actual spill. The attachment digest,
/// actor, routing fields and every other part stay in the fingerprint.
pub fn ledger_op<'a>(op: &'a Op, original: &Op) -> std::borrow::Cow<'a, Op> {
    use std::borrow::Cow;
    if std::ptr::eq(op, original) {
        return Cow::Borrowed(op);
    }
    let Op::MessageSend { client_msg_id, parts, .. } = original else { return Cow::Borrowed(op) };
    if cmux_conversation::agent_sender::of_client_msg_id(client_msg_id).is_none() {
        return Cow::Borrowed(op);
    }
    let Some(text) = oversized_text(parts) else { return Cow::Borrowed(op) };
    let mut legacy = op.clone();
    if let Op::MessageSend { parts, .. } = &mut legacy
        && let [.., Part::Attachment { name, .. }, Part::Text { text: preview, .. }] =
            parts.as_mut_slice()
    {
        *preview = prompt(&text, name);
    }
    Cow::Owned(legacy)
}

impl ConversationStore {
    /// `op` as the owner commits it: a person's send past the text limit
    /// becomes its file part and a short text, with the file stored as a
    /// record of `conversation` that `actor` may send. Any other op, and a
    /// send that cannot spill (no room for the file part, unknown
    /// conversation or actor), comes back unchanged for the usual checks.
    pub fn spill_oversized_send(
        &mut self,
        conversation: &str,
        actor: &str,
        op: &Op,
    ) -> anyhow::Result<Option<Op>> {
        let Op::MessageSend {
            client_msg_id,
            parts,
            reply_to,
            answers,
            answers_pending,
            thread_root,
        } = op
        else {
            return Ok(None);
        };
        let Some(text) = oversized_text(parts) else { return Ok(None) };
        let others: Vec<Part> =
            parts.iter().filter(|part| !matches!(part, Part::Text { .. })).cloned().collect();
        if others.len().saturating_add(2) > MAX_PARTS
            || !is_person(&self.connection, conversation, actor)?
        {
            return Ok(None);
        }
        let (hash, name) = file_of(&text);
        self.attachments.store_bytes(&hash, text.as_bytes())?;
        let now_ms = crate::sqlite_open::unix_epoch_ms()?;
        // INSERT OR IGNORE: a retry finds the record of its first try.
        self.connection.execute(
            "INSERT OR IGNORE INTO attachment_record(conversation, hash, mime_type, byte_count,
                 derived_variant, derived_hash, derived_mime_type, derived_byte_count,
                 uploaders_json, created_at_ms)
             VALUES(?1, ?2, 'text/plain', ?3, NULL, NULL, NULL, NULL, ?4, ?5)",
            params![
                conversation,
                hash,
                i64::try_from(text.len())?,
                serde_json::to_string(&[actor])?,
                i64::try_from(now_ms)?,
            ],
        )?;
        let mut spilled = others;
        spilled.push(Part::Attachment {
            hash,
            name: name.clone(),
            mime_type: "text/plain".into(),
            byte_count: text.len() as u64,
            width: None,
            height: None,
            duration_ms: None,
            poster: None,
            preview: None,
        });
        let short = match cmux_conversation::agent_sender::of_client_msg_id(client_msg_id) {
            Some(agent) => {
                let label = text
                    .strip_prefix("[from ")
                    .and_then(|s| s.split_once("] "))
                    .map(|(label, _)| label)
                    .filter(|s| {
                        !s.is_empty()
                            && s.chars().count() <= 128
                            && !s.contains(['[', ']', '\n', '\r'])
                    })
                    .unwrap_or(&agent.name);
                render_prompt(&text, &name, Some(label))
            }
            None => prompt(&text, &name),
        };
        spilled.push(Part::Text { text: short, runs: None });
        Ok(Some(Op::MessageSend {
            client_msg_id: client_msg_id.clone(),
            parts: spilled,
            reply_to: reply_to.clone(),
            answers: answers.clone(),
            answers_pending: answers_pending.clone(),
            thread_root: thread_root.clone(),
        }))
    }
}

fn is_person(connection: &Connection, conversation: &str, actor: &str) -> anyhow::Result<bool> {
    Ok(super::load_head(connection, conversation)?
        .and_then(|head| head.participant(actor).map(|p| p.kind == ParticipantKind::Human))
        .unwrap_or(false))
}

#[cfg(test)]
fn grouped(n: usize) -> String {
    let mut out = String::new();
    push_grouped(&mut out, n);
    out
}

#[cfg(test)]
fn size(bytes: usize) -> String {
    let mut out = String::new();
    push_size(&mut out, bytes);
    out
}

#[cfg(test)]
fn fence(text: &str) -> String {
    let mut out = String::new();
    push_fence(&mut out, fence_len(text));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grouped_and_size_read_as_people_write_them() {
        assert_eq!(grouped(4896), "4,896");
        assert_eq!(grouped(12), "12");
        assert_eq!(grouped(1_000_000), "1,000,000");
        assert_eq!(size(312_000), "312 KB");
        assert_eq!(size(1_400_000), "1.4 MB");
    }

    #[test]
    fn a_fence_outlasts_the_excerpts_backticks() {
        assert_eq!(fence("plain"), "```");
        assert_eq!(fence("a ```` b"), "`````");
    }

    #[test]
    fn a_few_very_long_lines_still_give_a_short_prompt() {
        let text = "x".repeat(200_000);
        let (_, name) = file_of(&text);
        let prompt = prompt(&text, &name);
        assert!(prompt.len() < 2 * EXCERPT_BYTES + 1024);
        assert!(prompt.contains(INSTRUCTION));
    }

    #[test]
    fn clipped_cuts_on_a_character_boundary_at_each_end() {
        // 12 bytes: each "a" is 1 byte and each "é" is 2.
        let text = "aéaéaéaé";
        assert_eq!(clipped(text, 12, false), text);
        assert_eq!(clipped(text, 12, true), text);
        // The limit is on a boundary.
        assert_eq!(clipped(text, 4, false), "aéa");
        assert_eq!(clipped(text, 5, true), "éaé");
        // The limit is in the middle of an "é": the cut moves into the limit.
        assert_eq!(clipped(text, 5, false), "aéa");
        assert_eq!(clipped(text, 2, false), "a");
        assert_eq!(clipped(text, 4, true), "aé");
        assert_eq!(clipped(text, 0, false), "");
        assert_eq!(clipped(text, 0, true), "");
    }

    #[test]
    fn many_lines_give_the_first_and_the_last_lines() {
        let text: String = (1..=100).map(|n| format!("line {n}\n")).collect();
        let prompt = prompt(&text, "message-0.txt");
        let first: Vec<String> = (1..=40).map(|n| format!("line {n}")).collect();
        let last: Vec<String> = (61..=100).map(|n| format!("line {n}")).collect();
        let first = format!("Its first 40 lines:\n```\n{}\n```", first.join("\n"));
        let last = format!("Its last 40 lines:\n```\n{}\n```", last.join("\n"));
        assert!(prompt.contains(&first), "{prompt}");
        assert!(prompt.contains("\n\n[20 lines not shown]\n\n"), "{prompt}");
        assert!(prompt.ends_with(&last), "{prompt}");
        assert!(!prompt.contains("line 41") && !prompt.contains("line 60"), "{prompt}");
    }

    #[test]
    fn the_lines_of_a_short_text_are_all_in_its_start() {
        let text: String = (1..=3).map(|n| format!("line {n}\n")).collect();
        let prompt = prompt(&text, "message-0.txt");
        assert!(prompt.contains("Its start:\n```\nline 1\nline 2\nline 3\n```"), "{prompt}");
        assert!(prompt.ends_with("Its end:\n```\nline 1\nline 2\nline 3\n```"), "{prompt}");
    }

    #[test]
    fn swar_count_lines_and_fence_len_match_naive_across_alignments() {
        for len in 0..=40usize {
            let mut s = String::with_capacity(len);
            for i in 0..len {
                s.push(if i % 4 == 0 {
                    '\n'
                } else if i % 5 == 0 {
                    '`'
                } else {
                    'a'
                });
            }
            let expected_lines = if s.is_empty() {
                0
            } else {
                1 + s.strip_suffix('\n').unwrap_or(&s).bytes().filter(|&b| b == b'\n').count()
            };
            assert_eq!(count_lines(&s), expected_lines, "len={len}");
            let mut max_run = 0usize;
            let mut run = 0usize;
            for b in s.bytes() {
                if b == b'`' {
                    run += 1;
                    max_run = max_run.max(run);
                } else {
                    run = 0;
                }
            }
            assert_eq!(fence_len(&s), (max_run + 1).max(3), "fence len={len}");
        }
        // Backtick run spanning an 8-byte SWAR chunk boundary.
        assert_eq!(fence_len("123456``````78"), 7);
    }

    #[test]
    fn simd_count_byte_matches_scalar_across_superblocks_and_remainders() {
        let mut lengths: Vec<usize> = (0..=130).collect();
        lengths.extend(4031..=4096);
        lengths.extend([8063, 8064, 8065, 8127, 8128, 8129, 12095, 12096, 12097, 12159]);

        for len in lengths {
            // Dense newlines: stresses max u8 lane accumulation (252 per 4032-byte superblock,
            // 251 across the tail 16-byte loop) and counter reset between superblocks.
            let dense = vec![b'\n'; len];
            assert_eq!(swar_count_byte(&dense, b'\n'), len, "dense len={len}");

            // Alternating / periodic / pseudo-random mixed bytes.
            let mut mixed = Vec::with_capacity(len);
            let mut state = (len as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15).wrapping_add(1);
            for i in 0..len {
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let byte = if i % 16 == 0 || (state >> 60) < 5 { b'\n' } else { b'a' };
                mixed.push(byte);
            }
            let expected = mixed.iter().filter(|&&b| b == b'\n').count();
            assert_eq!(swar_count_byte(&mixed, b'\n'), expected, "mixed len={len}");
        }

        // Verify count_lines across multi-superblock strings with and without trailing newline.
        let dense_str = "\n".repeat(8065);
        assert_eq!(count_lines(&dense_str), 8065);
        let no_trail = format!("{dense_str}x");
        assert_eq!(count_lines(&no_trail), 8066);
    }

    #[test]
    fn the_file_name_has_the_first_12_digits_of_the_hash() {
        let (hash, name) = file_of("hello");
        assert_eq!(hash, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824");
        assert_eq!(name, "message-2cf24dba5fb0.txt");
    }
}

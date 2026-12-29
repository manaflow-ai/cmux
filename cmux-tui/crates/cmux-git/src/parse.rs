//! Parsers for git's machine output: `diff --name-status -z`, `diff --numstat
//! -z`, a unified patch split per file, and `status --porcelain=v2 --branch`
//! headers.

use std::collections::HashMap;

/// One changed file from `git diff --name-status -z`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NameStatus {
    pub path: String,
    pub previous_path: Option<String>,
    pub status: &'static str,
}

/// Added and deleted line counts from `git diff --numstat -z`; `None` for a
/// binary file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LineCounts {
    pub additions: u64,
    pub deletions: u64,
}

pub fn name_status(bytes: &[u8]) -> Vec<NameStatus> {
    let mut tokens = NulTokens::new(bytes);
    let mut files = Vec::with_capacity(bytes.len() / 48);
    while let Some(code) = tokens.next() {
        let Some(&lead) = code.first() else {
            continue;
        };
        // Renames and copies name the old path, then the new one.
        let paired = lead == b'R' || lead == b'C';
        let Some(first) = tokens.next() else { break };
        let (previous_path, path) = if paired {
            let Some(second) = tokens.next() else { break };
            // A copy is a new file; its source is unchanged, so skip decoding `first`.
            let prev = (lead == b'R').then(|| decode_lossy(first));
            (prev, decode_lossy(second))
        } else {
            (None, decode_lossy(first))
        };
        let status = match lead {
            b'A' | b'C' => "added",
            b'D' => "deleted",
            b'R' => "renamed",
            _ => "modified",
        };
        files.push(NameStatus { path, previous_path, status });
    }
    files
}

/// Counts by the file's (new) path.
pub fn numstat(bytes: &[u8]) -> HashMap<String, Option<LineCounts>> {
    let mut tokens = NulTokens::new(bytes);
    let mut counts = HashMap::with_capacity(bytes.len() / 48);
    while let Some(token) = tokens.next() {
        if token.is_empty() {
            continue;
        }
        let Some(t1) = find_byte(token, b'\t') else { continue };
        let rest1 = token.get(t1.saturating_add(1)..).unwrap_or_default();
        let Some(t2) = find_byte(rest1, b'\t') else { continue };
        let additions = token.get(..t1).unwrap_or_default();
        let deletions = rest1.get(..t2).unwrap_or_default();
        let path_bytes = rest1.get(t2.saturating_add(1)..).unwrap_or_default();
        // A rename leaves the path empty and names old, then new, next.
        let path = if path_bytes.is_empty() {
            let _old = tokens.next();
            match tokens.next() {
                Some(new) => decode_lossy(new),
                None => break,
            }
        } else {
            decode_lossy(path_bytes)
        };
        let lines = match (parse_ascii_u64(additions), parse_ascii_u64(deletions)) {
            (Some(additions), Some(deletions)) => Some(LineCounts { additions, deletions }),
            _ => None,
        };
        counts.insert(path, lines);
    }
    counts
}

/// Each file's patch from its first `@@` line, in output order, with the path
/// its `+++` (or, for a deletion, `---`) line names. A file without hunks
/// (binary, mode-only or an exact rename) has no entry. The diff must use the
/// `a/` and `b/` prefixes.
/// Per-file unified patches and git blob fingerprints parsed in a single pass.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct DiffSections {
    pub patches: Vec<(String, String)>,
    pub fingerprints: Vec<(String, String)>,
}

pub fn patches(bytes: &[u8]) -> Vec<(String, String)> {
    parse_diff_sections(bytes, true, false).patches
}

/// Each file's git blob identity from the `index` and mode lines in a patch.
/// This survives the hunk-only patch shape sent to agent panes and also covers
/// binary sections, which have no `@@` body.
pub fn blob_fingerprints(bytes: &[u8]) -> Vec<(String, String)> {
    parse_diff_sections(bytes, false, true).fingerprints
}

/// Parses both per-file unified patches (same as [`patches`]) and per-file git
/// blob fingerprints (same as [`blob_fingerprints`]) in a single pass over raw
/// bytes without splitting or scanning hunk body lines.
pub fn patches_and_fingerprints(bytes: &[u8]) -> DiffSections {
    parse_diff_sections(bytes, true, true)
}

fn parse_diff_sections(bytes: &[u8], want_patches: bool, want_fingerprints: bool) -> DiffSections {
    if bytes.is_empty() {
        return DiffSections::default();
    }
    let mut out = DiffSections::default();
    let mut sec_start = 0usize;
    while sec_start < bytes.len() {
        let sec_end = next_section_start(bytes, sec_start).unwrap_or(bytes.len());
        let section = bytes.get(sec_start..sec_end).unwrap_or_default();
        parse_section(
            section,
            want_patches,
            want_fingerprints,
            &mut out.patches,
            &mut out.fingerprints,
        );
        sec_start = sec_end;
    }
    out
}

/// Byte offset of the next `diff --git ` or `diff --cc ` line strictly after
/// `from`, scanning raw bytes with SWAR newline search so hunk bodies are
/// skipped without UTF-8 validation or line splitting.
fn next_section_start(bytes: &[u8], from: usize) -> Option<usize> {
    let mut pos = from;
    while let Some(rel) = find_byte(bytes.get(pos..)?, b'\n') {
        let cand = pos.saturating_add(rel).saturating_add(1);
        let tail = bytes.get(cand..).unwrap_or_default();
        if tail.first() == Some(&b'd')
            && (tail.starts_with(b"diff --git ") || tail.starts_with(b"diff --cc "))
        {
            return Some(cand);
        }
        pos = cand;
    }
    None
}

fn parse_section(
    section: &[u8],
    want_patches: bool,
    want_fingerprints: bool,
    patches: &mut Vec<(String, String)>,
    fingerprints: &mut Vec<(String, String)>,
) {
    let mut index_line: Option<&[u8]> = None;
    let mut inline_modes: [&[u8]; 4] = [&[]; 4];
    let mut inline_modes_len = 0usize;
    let mut extra_modes: Vec<&[u8]> = Vec::new();
    // The first header line of each kind that names a path, as the per-line parsers this
    // replaced found it: a `+++`/`---`/`Binary files` line that names none (no `b/`/`a/`
    // prefix, an unterminated quote) does not stop the search.
    let mut plus_path: Option<String> = None;
    let mut minus_path: Option<String> = None;
    let mut binary_found: Option<String> = None;
    let mut git_raw: Option<&[u8]> = None;
    let mut hunk_offset: Option<usize> = None;

    let mut offset = 0usize;
    while offset < section.len() {
        let rest = section.get(offset..).unwrap_or_default();
        let line_len = match find_byte(rest, b'\n') {
            Some(nl) => nl.saturating_add(1),
            None => rest.len(),
        };
        let line = rest.get(..line_len).unwrap_or_default();
        if line.starts_with(b"@@") {
            hunk_offset = Some(offset);
            break;
        }
        if line.starts_with(b"+++ ") {
            if plus_path.is_none() && !line.starts_with(b"+++ /dev/null") {
                plus_path = header_path_bytes(line, "+++ ", "b/");
            }
        } else if line.starts_with(b"--- ") {
            if plus_path.is_none() && minus_path.is_none() && !line.starts_with(b"--- /dev/null") {
                minus_path = header_path_bytes(line, "--- ", "a/");
            }
        } else if want_fingerprints {
            if index_line.is_none() && line.starts_with(b"index ") {
                index_line = Some(trim_ascii_end(line));
            } else if line.starts_with(b"old mode ")
                || line.starts_with(b"new mode ")
                || line.starts_with(b"new file mode ")
                || line.starts_with(b"deleted file mode ")
            {
                let trimmed = trim_ascii_end(line);
                if let Some(slot) = inline_modes.get_mut(inline_modes_len) {
                    *slot = trimmed;
                    inline_modes_len = inline_modes_len.saturating_add(1);
                } else {
                    extra_modes.push(trimmed);
                }
            } else if binary_found.is_none() && line.starts_with(b"Binary files ") {
                binary_found = binary_path(&String::from_utf8_lossy(line));
            } else if git_raw.is_none() && line.starts_with(b"diff --git ") {
                git_raw = Some(line);
            }
        }
        offset = offset.saturating_add(line_len);
    }

    let need_patch = want_patches && hunk_offset.is_some();
    let need_fp = want_fingerprints && index_line.is_some();
    if !need_patch && !need_fp {
        return;
    }

    let mut header_resolved = plus_path.or(minus_path);

    if need_fp && let Some(index) = index_line {
        let base_path = if need_patch { header_resolved.clone() } else { header_resolved.take() };
        let fp_path = base_path
            .or(binary_found)
            .or_else(|| git_raw.and_then(|l| git_header_path(&String::from_utf8_lossy(l))));
        if let Some(path) = fp_path {
            let mut hash = fnv1a_update_bytes(0x811c9dc5, index);
            for &mode in inline_modes
                .get(..inline_modes_len)
                .unwrap_or_default()
                .iter()
                .chain(extra_modes.iter())
            {
                hash = fnv1a_byte(hash, b'\n');
                hash = fnv1a_update_bytes(hash, mode);
            }
            fingerprints.push((path, format_blob_fingerprint(hash)));
        }
    }

    if let (true, Some(hunk_off), Some(path)) = (need_patch, hunk_offset, header_resolved) {
        let body = decode_lossy(section.get(hunk_off..).unwrap_or_default());
        patches.push((path, body));
    }
}

fn header_path_bytes(line: &[u8], marker: &str, prefix: &str) -> Option<String> {
    let text = String::from_utf8_lossy(line);
    header_path(&text, marker, prefix)
}

fn binary_path(line: &str) -> Option<String> {
    let rest = line.strip_prefix("Binary files ")?.trim_end();
    let (old, new) = rest.rsplit_once(" and ")?;
    let new = new.strip_suffix(" differ")?.trim();
    let _ = old;
    new.strip_prefix("b/").map(str::to_string)
}

/// Binary diffs have no `---`/`+++` headers. Decode the two paths from the
/// `diff --git` header instead; Git quotes each path as one shell-like token.
fn git_header_path(line: &str) -> Option<String> {
    let rest = line.strip_prefix("diff --git ")?.trim_end();
    let (old, remainder) = git_path_token(rest)?;
    let (new, _) = git_path_token(remainder.trim_start())?;
    let _ = old;
    new.strip_prefix("b/").map(str::to_string)
}

fn git_path_token(input: &str) -> Option<(String, &str)> {
    if input.starts_with('"') {
        let mut escaped = false;
        for (index, byte) in input.bytes().enumerate().skip(1) {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                let (quoted, rest) = input.split_at_checked(index.saturating_add(1))?;
                return Some((unquote(quoted)?, rest));
            }
        }
        None
    } else {
        let end = input.find(' ').unwrap_or(input.len());
        let (token, rest) = input.split_at_checked(end)?;
        Some((token.to_string(), rest))
    }
}

#[inline]
fn trim_ascii_end(mut bytes: &[u8]) -> &[u8] {
    while let Some(&last) = bytes.last() {
        // `str::trim_end`'s ASCII whitespace (the parser this replaced trimmed with it), which,
        // unlike `u8::is_ascii_whitespace`, includes the vertical tab.
        if matches!(last, b'\t' | b'\n' | 0x0b | 0x0c | b'\r' | b' ') {
            bytes = bytes.get(..bytes.len().saturating_sub(1)).unwrap_or_default();
        } else {
            break;
        }
    }
    bytes
}

#[inline]
fn format_blob_fingerprint(hash: u32) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(13);
    out.push_str("blob:");
    for shift in (0..8).rev() {
        let nibble = ((hash >> (shift << 2)) & 0x0f) as usize;
        if let Some(&ch) = HEX.get(nibble) {
            out.push(char::from(ch));
        }
    }
    out
}

#[inline]
fn fnv1a_byte(mut hash: u32, byte: u8) -> u32 {
    hash ^= u32::from(byte);
    hash.wrapping_mul(0x01000193)
}

#[inline]
fn fnv1a_update_bytes(mut hash: u32, bytes: &[u8]) -> u32 {
    if bytes.is_ascii() {
        for &b in bytes {
            hash ^= u32::from(b);
            hash = hash.wrapping_mul(0x01000193);
        }
    } else {
        let text = String::from_utf8_lossy(bytes);
        for unit in text.trim_end().encode_utf16() {
            hash ^= u32::from(unit);
            hash = hash.wrapping_mul(0x01000193);
        }
    }
    hash
}

/// The path in a `--- a/x` or `+++ b/x` line, unquoted; `None` for
/// `/dev/null`.
fn header_path(line: &str, marker: &str, prefix: &str) -> Option<String> {
    let rest = line.strip_prefix(marker)?.trim_end_matches(['\n', '\r']);
    if rest.starts_with('"') {
        let name = unquote(rest)?;
        name.strip_prefix(prefix).map(str::to_string)
    } else {
        // git ends an unquoted name with a tab when it contains a space.
        let name = rest.strip_suffix('\t').unwrap_or(rest);
        name.strip_prefix(prefix).map(str::to_string)
    }
}

/// Undoes git's C-style quoting of a path.
fn unquote(quoted: &str) -> Option<String> {
    let inner = quoted.strip_prefix('"')?;
    let mut bytes = Vec::with_capacity(inner.len());
    let mut chars = inner.bytes();
    while let Some(byte) = chars.next() {
        match byte {
            b'"' => return String::from_utf8(bytes).ok(),
            b'\\' => {
                let escaped = chars.next()?;
                let value = match escaped {
                    b'n' => b'\n',
                    b't' => b'\t',
                    b'r' => b'\r',
                    b'a' => 0x07,
                    b'b' => 0x08,
                    b'f' => 0x0c,
                    b'v' => 0x0b,
                    b'0'..=b'7' => {
                        let second = chars.next()?;
                        let third = chars.next()?;
                        let digits = [escaped, second, third];
                        u8::from_str_radix(std::str::from_utf8(&digits).ok()?, 8).ok()?
                    }
                    other => other,
                };
                bytes.push(value);
            }
            other => bytes.push(other),
        }
    }
    None
}

/// Cuts a patch to at most `limit` bytes at a line end (or, for a single
/// long line, a character boundary). Returns whether it was cut.
pub fn truncate_patch(patch: &mut String, limit: usize) -> bool {
    if patch.len() <= limit {
        return false;
    }
    let end = match patch
        .as_bytes()
        .get(..limit)
        .and_then(|head| head.iter().rposition(|&byte| byte == b'\n'))
    {
        Some(newline) => newline.saturating_add(1),
        None => {
            let mut end = limit;
            while !patch.is_char_boundary(end) {
                end = end.saturating_sub(1);
            }
            end
        }
    };
    patch.truncate(end);
    true
}

/// The branch headers of `git status --porcelain=v2 --branch -z`.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct BranchHeaders {
    pub head: Option<String>,
    pub branch: Option<String>,
    pub upstream: Option<String>,
    pub ahead: u64,
    pub behind: u64,
}

pub fn branch_headers(bytes: &[u8]) -> BranchHeaders {
    let mut headers = BranchHeaders::default();
    for raw in NulTokens::new(bytes) {
        let Some(rest) = raw.strip_prefix(b"# branch.") else { continue };
        let header = String::from_utf8_lossy(rest);
        let Some((key, value)) = header.split_once(' ') else { continue };
        match key {
            "oid" if value != "(initial)" => headers.head = Some(value.to_string()),
            "head" if value != "(detached)" => headers.branch = Some(value.to_string()),
            "upstream" => headers.upstream = Some(value.to_string()),
            "ab" => {
                for count in value.split(' ') {
                    if let Some(ahead) = count.strip_prefix('+') {
                        headers.ahead = ahead.parse().unwrap_or(0);
                    } else if let Some(behind) = count.strip_prefix('-') {
                        headers.behind = behind.parse().unwrap_or(0);
                    }
                }
            }
            _ => {}
        }
    }
    headers
}

/// NUL-separated paths from `git ls-files -z`, without nested repositories
/// (which git lists as a folder, ending in `/`).
pub fn file_list(bytes: &[u8]) -> Vec<String> {
    let mut files = Vec::with_capacity(bytes.len() / 48);
    for raw in NulTokens::new(bytes) {
        if raw.is_empty() || raw.ends_with(b"/") {
            continue;
        }
        files.push(decode_lossy(raw));
    }
    files
}

/// Safe SWAR byte search (8 bytes per step) for `\0`, `\n`, and `\t` delimiters.
#[inline(always)]
pub(crate) fn find_byte(bytes: &[u8], needle: u8) -> Option<usize> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let splat = u64::from_le_bytes([needle; 8]);
    let chunks = bytes.chunks_exact(8);
    let rem = chunks.remainder();
    let mut offset = 0usize;
    for chunk in chunks {
        let arr: [u8; 8] = chunk.try_into().unwrap_or([0; 8]);
        let eq = u64::from_le_bytes(arr) ^ splat;
        let has_zero = eq.wrapping_sub(LO) & !eq & HI;
        if has_zero != 0 {
            return Some(offset.wrapping_add((has_zero.trailing_zeros() as usize) >> 3));
        }
        offset = offset.wrapping_add(8);
    }
    rem.iter().position(|&b| b == needle).map(|p| offset.wrapping_add(p))
}

struct NulTokens<'a> {
    rest: Option<&'a [u8]>,
}

impl<'a> NulTokens<'a> {
    #[inline]
    fn new(bytes: &'a [u8]) -> Self {
        Self { rest: Some(bytes) }
    }
}

impl<'a> Iterator for NulTokens<'a> {
    type Item = &'a [u8];

    #[inline]
    fn next(&mut self) -> Option<&'a [u8]> {
        let rest = self.rest?;
        match find_byte(rest, 0) {
            Some(pos) => {
                let token = rest.get(..pos).unwrap_or_default();
                self.rest = Some(rest.get(pos.saturating_add(1)..).unwrap_or_default());
                Some(token)
            }
            None => {
                self.rest = None;
                Some(rest)
            }
        }
    }
}

#[inline]
fn decode_lossy(raw: &[u8]) -> String {
    match std::str::from_utf8(raw) {
        Ok(s) => s.to_owned(),
        Err(_) => String::from_utf8_lossy(raw).into_owned(),
    }
}

#[inline]
fn parse_ascii_u64(bytes: &[u8]) -> Option<u64> {
    // As `str::parse::<u64>` (the parser this replaced): one leading `+` is allowed.
    let digits = bytes.strip_prefix(b"+").unwrap_or(bytes);
    if digits.is_empty() {
        return None;
    }
    let mut acc = 0u64;
    for &b in digits {
        if !b.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(u64::from(b.wrapping_sub(b'0')))?;
    }
    Some(acc)
}

#[cfg(test)]
#[path = "parse_tests.rs"]
mod tests;

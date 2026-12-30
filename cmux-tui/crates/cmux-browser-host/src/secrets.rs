//! Secret vault and output masking, below the agent's JS VM.
//!
//! The VM holds only handles (`{__secret: name}`). The host types a secret's
//! value only into a frame whose URL matches the secret's domains, computes
//! TOTP codes itself, and masks every value variant in all text that leaves
//! the host. Passwords are not secrets here: agents use the Secure sign-in
//! sheet and never see them (plans/cmux-next/browser-host.md section 4).

use crate::policy::{DomainPattern, PolicyError};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;
use url::Url;

struct Entry {
    value: String,
    domains: Vec<DomainPattern>,
    totp: bool,
    /// Set from agent code: the agent already knows the value; masking only.
    agent_known: bool,
}

impl fmt::Debug for Entry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Entry")
            .field("value", &"<redacted>")
            .field("domains", &self.domains.iter().map(|d| d.raw.as_str()).collect::<Vec<_>>())
            .field("totp", &self.totp)
            .field("agent_known", &self.agent_known)
            .finish()
    }
}

/// What the VM may learn about a secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SecretInfo {
    pub name: String,
    pub domains: Vec<String>,
    pub totp: bool,
    pub agent_known: bool,
}

#[derive(Debug, Default)]
pub struct Vault {
    entries: BTreeMap<String, Entry>,
}

impl Vault {
    /// Adds or replaces a secret. `totp` values must be base32.
    pub fn set(
        &mut self,
        name: &str,
        value: &str,
        domains: &[String],
        totp: bool,
        agent_known: bool,
    ) -> Result<(), PolicyError> {
        let valid_name = !name.is_empty()
            && name.len() <= 64
            && name.chars().all(|c| c.is_ascii_alphanumeric() || "_.-".contains(c));
        if !valid_name {
            return Err(PolicyError(format!(
                "name: expected letters, digits, _, . or - (at most 64), got {name:?}"
            )));
        }
        if value.is_empty() {
            return Err(PolicyError(format!("{name}: value: expected a non-empty string")));
        }
        if domains.is_empty() {
            return Err(PolicyError(format!(
                "{name}: domains: expected the domains it may be typed into; a secret without domains is not accepted"
            )));
        }
        let totp = totp || name.ends_with("bu_2fa_code");
        if totp && base32_decode(value).is_none() {
            return Err(PolicyError(format!("{name}: a TOTP secret must be base32")));
        }
        let domains =
            domains.iter().map(|d| DomainPattern::parse(d)).collect::<Result<Vec<_>, _>>()?;
        self.entries
            .insert(name.to_owned(), Entry { value: value.to_owned(), domains, totp, agent_known });
        Ok(())
    }

    /// Whether `name` was set by agent code (`None`: no such secret).
    pub fn agent_known(&self, name: &str) -> Option<bool> {
        self.entries.get(name).map(|entry| entry.agent_known)
    }

    pub fn delete(&mut self, name: &str) -> bool {
        self.entries.remove(name).is_some()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    pub fn list(&self) -> Vec<SecretInfo> {
        self.entries
            .iter()
            .map(|(name, entry)| SecretInfo {
                name: name.clone(),
                domains: entry.domains.iter().map(|d| d.raw.clone()).collect(),
                totp: entry.totp,
                agent_known: entry.agent_known,
            })
            .collect()
    }

    /// The text to type for a handle into a frame at `frame_url`: the value,
    /// or the current TOTP code. Refused when the frame is not on one of the
    /// secret's domains (https only, http on loopback).
    pub fn text_for_frame(
        &self,
        name: &str,
        frame_url: &str,
        unix_ms: u64,
    ) -> Result<String, PolicyError> {
        let entry = self
            .entries
            .get(name)
            .ok_or_else(|| PolicyError(format!("secret {name:?} does not exist")))?;
        let url = Url::parse(frame_url)
            .map_err(|_| PolicyError(format!("secret {name:?}: the focused frame has no URL")))?;
        if !entry.domains.iter().any(|d| d.matches(&url, true)) {
            let place = frame_url.split(['?', '#']).next().unwrap_or(frame_url);
            let list: Vec<&str> = entry.domains.iter().map(|d| d.raw.as_str()).collect();
            return Err(PolicyError(format!(
                "secret {name:?} may not be typed into {place}; its domains are {}",
                list.join(", ")
            )));
        }
        if entry.totp {
            let key = base32_decode(&entry.value)
                .ok_or_else(|| PolicyError("TOTP secret is not base32".into()))?;
            return Ok(totp(&key, unix_ms, 6, 30));
        }
        Ok(entry.value.clone())
    }

    /// A masker for the current secrets (rebuild after every change, and
    /// for every use: TOTP codes change every 30 s). Every value is masked,
    /// a TOTP seed included, and so is every code a server still accepts
    /// (the windows before, at and after now), as a whole number.
    pub fn masker(&self) -> Masker {
        let mut masker = Masker::for_secrets(
            self.entries.iter().map(|(name, entry)| (name.as_str(), entry.value.as_str())),
        );
        let now = now_ms();
        for (name, entry) in self.entries.iter().filter(|(_, entry)| entry.totp) {
            if let Some(key) = base32_decode(&entry.value) {
                masker.add_totp_codes(name, &key, now);
            }
        }
        masker
    }

    /// The decoded key of a TOTP secret, for the per-tab record.
    pub fn totp_key(&self, name: &str) -> Option<Vec<u8>> {
        self.entries
            .get(name)
            .filter(|entry| entry.totp)
            .and_then(|entry| base32_decode(&entry.value))
    }

    /// The value of a non-TOTP secret, for the per-tab record of typed
    /// secrets ([`TabSecrets`]); `None` for a TOTP or unknown secret.
    pub fn typed_value(&self, name: &str) -> Option<&str> {
        self.entries.get(name).filter(|entry| !entry.totp).map(|entry| entry.value.as_str())
    }
}

/// Secrets typed into tabs, shared by every session of one host: once any
/// session types a secret into a tab, every session's results and events
/// from that tab mask it (frame.observe reads a tab another session holds).
/// The record of a tab ends when the tab closes.
/// No `Debug`: it holds secret values.
#[derive(Default)]
pub struct TabSecrets {
    typed: std::sync::Mutex<BTreeMap<String, BTreeMap<String, String>>>,
    /// TOTP secrets typed into tabs: tab -> name -> key; their current codes
    /// are masked for the tab like typed values.
    totp: std::sync::Mutex<BTreeMap<String, BTreeMap<String, Vec<u8>>>>,
}

impl TabSecrets {
    fn typed(&self) -> std::sync::MutexGuard<'_, BTreeMap<String, BTreeMap<String, String>>> {
        self.typed.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn record(&self, target: &str, name: &str, value: &str) {
        self.typed()
            .entry(target.to_owned())
            .or_default()
            .insert(name.to_owned(), value.to_owned());
    }

    pub fn record_totp(&self, target: &str, name: &str, key: Vec<u8>) {
        self.totp
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entry(target.to_owned())
            .or_default()
            .insert(name.to_owned(), key);
    }

    pub fn forget(&self, target: &str) {
        self.typed().remove(target);
        self.totp.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(target);
    }

    /// The masker for one tab's typed secrets, `None` when it has none.
    pub fn masker(&self, target: &str) -> Option<Masker> {
        let typed = self.typed();
        let totp = self.totp.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !typed.contains_key(target) && !totp.contains_key(target) {
            return None;
        }
        let mut masker = Masker::for_secrets(
            typed.get(target).into_iter().flatten().map(|(n, v)| (n.as_str(), v.as_str())),
        );
        let now = now_ms();
        for (name, key) in totp.get(target).into_iter().flatten() {
            masker.add_totp_codes(name, key, now);
        }
        Some(masker)
    }

    /// One masker for every tab's typed secrets (files and other output
    /// that belongs to no single tab).
    pub fn all_masker(&self) -> Masker {
        let typed = self.typed();
        let mut masker =
            Masker::for_secrets(typed.values().flatten().map(|(n, v)| (n.as_str(), v.as_str())));
        let now = now_ms();
        let totp = self.totp.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        for (name, key) in totp.values().flatten() {
            masker.add_totp_codes(name, key, now);
        }
        masker
    }
}

impl Masker {
    /// Masks each `(name, value)` secret's variants as `<secret:name>`.
    pub fn for_secrets<'a>(secrets: impl Iterator<Item = (&'a str, &'a str)>) -> Masker {
        let mut pairs: Vec<(String, String)> = Vec::new();
        for (name, value) in secrets {
            let mask = format!("<secret:{name}>");
            let uri = uri_component(value);
            let mut variants = Vec::with_capacity(5);
            variants.push(value.to_owned());
            if uri.contains("%20") {
                variants.push(uri.replace("%20", "+"));
            }
            variants.push(uri);
            variants.push(json_escaped(value));
            variants.push(html_escaped(value));
            variants.sort_unstable();
            variants.dedup();
            for variant in variants.into_iter().filter(|v| !v.is_empty()) {
                pairs.push((variant, mask.clone()));
            }
        }
        pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        let min_len = pairs.last().map_or(usize::MAX, |(v, _)| v.len());
        Masker { pairs, numbers: Vec::new(), min_len }
    }
}

/// Replaces secret value variants with `<secret:name>`, longest first, and
/// TOTP codes as whole numbers.
#[derive(Debug, Clone)]
pub struct Masker {
    pairs: Vec<(String, String)>,
    /// TOTP codes a server still accepts: masked only where no digit is
    /// next to them (inside a longer number they are another number).
    numbers: Vec<(String, String)>,
    /// Byte length of the shortest needle in `pairs` or `numbers` (`usize::MAX`
    /// when empty), used to short-circuit strings too short to match.
    min_len: usize,
}

impl Default for Masker {
    fn default() -> Self {
        Self { pairs: Vec::new(), numbers: Vec::new(), min_len: usize::MAX }
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// `text` with every whole-number occurrence of `code` replaced by `mask`.
fn replace_number(text: &str, code: &str, mask: &str) -> Option<String> {
    if code.is_empty() || text.len() < code.len() {
        return None;
    }
    let bytes = text.as_bytes();
    let mut out = String::new();
    let mut last = 0usize;
    let mut from = 0usize;
    while let Some(found) = text.get(from..).and_then(|s| find_str(s, code)) {
        let at = from.saturating_add(found);
        let end = at.saturating_add(code.len());
        let digit_before =
            at > 0 && bytes.get(at.saturating_sub(1)).is_some_and(u8::is_ascii_digit);
        let digit_after = bytes.get(end).is_some_and(u8::is_ascii_digit);
        if !digit_before && !digit_after {
            if out.is_empty() {
                out.reserve(text.len());
            }
            if let Some(chunk) = text.get(last..at) {
                out.push_str(chunk);
            }
            out.push_str(mask);
            last = end;
        }
        from = at.saturating_add(1);
    }
    (!out.is_empty()).then(|| {
        if let Some(tail) = text.get(last..) {
            out.push_str(tail);
        }
        out
    })
}

/// Substring search avoiding std `str::find`'s Two-Way preprocessing overhead
/// when scanning short strings (such as individual JSON fields).
#[inline]
fn find_str(text: &str, needle: &str) -> Option<usize> {
    let hay = text.as_bytes();
    let pat = needle.as_bytes();
    if pat.is_empty() {
        return Some(0);
    }
    if hay.len() < pat.len() {
        return None;
    }
    if hay.len() < 256 {
        return find_bytes_short(hay, pat);
    }
    text.find(needle)
}

#[inline]
fn find_bytes_short(hay: &[u8], pat: &[u8]) -> Option<usize> {
    let (&first, rest) = pat.split_first()?;
    let Some(&last) = rest.last() else {
        return hay.iter().position(|&b| b == first);
    };
    let end = hay.len().checked_sub(pat.len())?;
    let scan = hay.get(..=end)?;
    let mut offset = 0usize;
    while let Some(slice) = scan.get(offset..) {
        let rel = slice.iter().position(|&b| b == first)?;
        let at = offset.saturating_add(rel);
        if hay.get(at.saturating_add(rest.len())).copied() == Some(last)
            && hay.get(at..at.saturating_add(pat.len())) == Some(pat)
        {
            return Some(at);
        }
        offset = at.saturating_add(1);
    }
    None
}

fn replace_from_first(text: &str, needle: &str, replacement: &str) -> Option<String> {
    let first = find_str(text, needle)?;
    let mut out = String::with_capacity(text.len());
    let mut last = 0usize;
    let mut at = first;
    loop {
        if let Some(chunk) = text.get(last..at) {
            out.push_str(chunk);
        }
        out.push_str(replacement);
        last = at.saturating_add(needle.len());
        match text.get(last..).and_then(|rest| find_str(rest, needle)) {
            Some(rel) => at = last.saturating_add(rel),
            None => break,
        }
    }
    if let Some(tail) = text.get(last..) {
        out.push_str(tail);
    }
    Some(out)
}

#[inline]
fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    let first = *needle.first()?;
    if needle.len() == 1 {
        return hay.iter().position(|&b| b == first);
    }
    let mut offset = 0usize;
    while let Some(rest) = hay.get(offset..) {
        let rel = rest.iter().position(|&b| b == first)?;
        let at = offset.saturating_add(rel);
        let end = at.saturating_add(needle.len());
        if hay.get(at..end) == Some(needle) {
            return Some(at);
        }
        offset = at.saturating_add(1);
    }
    None
}

impl Masker {
    pub fn is_empty(&self) -> bool {
        self.pairs.is_empty() && self.numbers.is_empty()
    }

    /// Adds the codes of a TOTP secret for the windows before, at and after
    /// `now_ms` (30 s, 6 digits).
    pub fn add_totp_codes(&mut self, name: &str, key: &[u8], now_ms: u64) {
        let mask = format!("<secret:{name}>");
        for at in [now_ms.saturating_sub(30_000), now_ms, now_ms.saturating_add(30_000)] {
            let code = totp(key, at, 6, 30);
            if !self.numbers.iter().any(|(c, _)| c == &code) {
                self.min_len = self.min_len.min(code.len());
                self.numbers.push((code, mask.clone()));
            }
        }
    }

    /// The texts a capture hides: every value variant and every TOTP code.
    pub fn capture_needles(&self) -> Vec<String> {
        let mut out: Vec<String> = self
            .pairs
            .iter()
            .chain(self.numbers.iter())
            .map(|(variant, _)| variant.clone())
            .collect();
        out.sort();
        out.dedup();
        out
    }

    /// Adds another masker's values (a tab's typed secrets).
    pub fn merge(&mut self, other: &Masker) {
        self.pairs.extend(other.pairs.iter().cloned());
        self.pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        self.numbers.extend(other.numbers.iter().cloned());
        self.min_len = self.min_len.min(other.min_len);
    }

    fn contains_any(&self, text: &str) -> bool {
        if text.len() < self.min_len {
            return false;
        }
        self.pairs.iter().any(|(variant, _)| find_str(text, variant).is_some())
            || self.numbers.iter().any(|(code, _)| find_str(text, code).is_some())
    }

    fn longest(&self) -> usize {
        let pairs = self.pairs.first().map(|(v, _)| v.len()).unwrap_or(0);
        // A code is whole only once the next character is known.
        let numbers = self.numbers.iter().map(|(c, _)| c.len() + 1).max().unwrap_or(0);
        pairs.max(numbers)
    }

    pub fn mask<'a>(&self, text: &'a str) -> Cow<'a, str> {
        if self.is_empty() || text.len() < self.min_len {
            return Cow::Borrowed(text);
        }
        let mut out = Cow::Borrowed(text);
        for (variant, mask) in &self.pairs {
            if let Some(replaced) = replace_from_first(&out, variant.as_str(), mask) {
                out = Cow::Owned(replaced);
            }
        }
        for (code, mask) in &self.numbers {
            if let Some(replaced) = replace_number(&out, code, mask) {
                out = Cow::Owned(replaced);
            }
        }
        out
    }

    /// Masks bytes: UTF-8 text as text; other bytes by each value
    /// variant's UTF-8 bytes (a value inside a binary body or file).
    pub fn mask_bytes(&self, bytes: &[u8]) -> Vec<u8> {
        if self.is_empty() {
            return bytes.to_vec();
        }
        if let Ok(text) = std::str::from_utf8(bytes) {
            return self.mask(text).into_owned().into_bytes();
        }
        let mut out = bytes.to_vec();
        for (variant, mask) in self.pairs.iter().chain(self.numbers.iter()) {
            let needle = variant.as_bytes();
            let Some(first) = find_bytes(&out, needle) else {
                continue;
            };
            let mask_bytes = mask.as_bytes();
            let mut next = Vec::with_capacity(out.len());
            let mut copied = 0usize;
            let mut at = first;
            loop {
                if let Some(chunk) = out.get(copied..at) {
                    next.extend_from_slice(chunk);
                }
                next.extend_from_slice(mask_bytes);
                copied = at.saturating_add(needle.len());
                match out.get(copied..).and_then(|rest| find_bytes(rest, needle)) {
                    Some(rel) => at = copied.saturating_add(rel),
                    None => break,
                }
            }
            if let Some(tail) = out.get(copied..) {
                next.extend_from_slice(tail);
            }
            out = next;
        }
        out
    }

    /// Masks every string inside JSON text (keys included) and keeps the
    /// rest byte for byte: key order, number text and untouched strings
    /// stay as the engine wrote them (a9 raw_value). Each string literal is
    /// decoded first, so a value behind a JSON escape is masked too.
    pub fn mask_json_text(&self, json: &str) -> String {
        if self.is_empty() || json.len() < self.min_len {
            return json.to_owned();
        }
        let bytes = json.as_bytes();
        // When the JSON contains no backslash escapes, every valid string
        // literal's decoded value is a verbatim substring of `json`; if no
        // needle appears anywhere in `json`, nothing can match.
        if !bytes.contains(&b'\\') && !self.contains_any(json) {
            return json.to_owned();
        }
        let mut out = String::new();
        let mut copied = 0usize;
        let mut at = 0usize;
        while let Some(rest) = bytes.get(at..) {
            let Some(rel_quote) = rest.iter().position(|&b| b == b'"') else {
                break;
            };
            // A string literal: up to the next unescaped quote. Quotes and
            // backslashes are ASCII, so the slice bounds are char bounds.
            let start = at.saturating_add(rel_quote);
            let mut cursor = start.saturating_add(1);
            let mut has_escape = false;
            let mut has_ctrl = false;
            while let Some(&b) = bytes.get(cursor) {
                if b == b'"' {
                    break;
                }
                if b == b'\\' {
                    has_escape = true;
                    cursor = cursor.saturating_add(2);
                } else {
                    if b < 0x20 {
                        has_ctrl = true;
                    }
                    cursor = cursor.saturating_add(1);
                }
            }
            let closed = bytes.get(cursor) == Some(&b'"');
            let end = cursor.saturating_add(1).min(bytes.len());
            at = end;
            let masked_opt = if !has_escape && !has_ctrl && closed {
                // Fast zero-alloc path: valid unescaped JSON string literal.
                json.get(start.saturating_add(1)..cursor).and_then(|inner| match self.mask(inner) {
                    Cow::Owned(masked) => Some(masked),
                    Cow::Borrowed(_) => None,
                })
            } else {
                json.get(start..end)
                    .and_then(|literal| serde_json::from_str::<String>(literal).ok())
                    .and_then(|text| match self.mask(&text) {
                        Cow::Owned(masked) => Some(masked),
                        Cow::Borrowed(_) => None,
                    })
            };
            if let Some(masked) = masked_opt {
                if out.is_empty() {
                    out.reserve(json.len());
                }
                if let Some(prefix) = json.get(copied..start) {
                    out.push_str(prefix);
                }
                push_json_string(&mut out, &masked);
                copied = end;
            }
        }
        if out.is_empty() {
            return json.to_owned();
        }
        if let Some(tail) = json.get(copied..) {
            out.push_str(tail);
        }
        out
    }

    /// Masks every string inside a JSON value (keys included).
    pub fn mask_value(&self, value: &Value) -> Value {
        if self.is_empty() {
            return value.clone();
        }
        match value {
            Value::String(text) => Value::String(self.mask(text).into_owned()),
            Value::Array(items) => Value::Array(items.iter().map(|v| self.mask_value(v)).collect()),
            Value::Object(map) => Value::Object(
                map.iter().map(|(k, v)| (self.mask(k).into_owned(), self.mask_value(v))).collect(),
            ),
            other => other.clone(),
        }
    }

    /// A masker for a text stream written in pieces (REPL print output), so a
    /// value split across two writes is still masked.
    pub fn stream(&self) -> StreamMasker {
        StreamMasker { masker: self.clone(), pending: String::new() }
    }
}

/// Holds back the tail that could start a secret until the next write.
#[derive(Debug)]
pub struct StreamMasker {
    masker: Masker,
    pending: String,
}

impl StreamMasker {
    /// Text that is safe to emit now.
    pub fn write(&mut self, chunk: &str) -> String {
        self.pending.push_str(chunk);
        let keep = self.masker.longest().saturating_sub(1);
        match self.masker.mask(&self.pending) {
            Cow::Borrowed(_) => {
                if keep == 0 {
                    return std::mem::take(&mut self.pending);
                }
                if self.pending.len() <= keep {
                    return String::new();
                }
                let mut cut = self.pending.len().saturating_sub(keep);
                while !self.pending.is_char_boundary(cut) {
                    cut = cut.saturating_sub(1);
                }
                if let Some(prefix) = self.pending.get(..cut)
                    && let Some(open) = prefix.rfind("<secret:")
                    && self.pending.get(open..cut).is_some_and(|span| !span.contains('>'))
                {
                    cut = open;
                }
                let emitted = self.pending.get(..cut).unwrap_or("").to_owned();
                self.pending.drain(..cut);
                emitted
            }
            Cow::Owned(mut masked) => {
                if keep == 0 || masked.len() <= keep {
                    if keep == 0 || masked != self.pending {
                        self.pending.clear();
                        return masked;
                    }
                    return String::new();
                }
                let mut cut = masked.len().saturating_sub(keep);
                while !masked.is_char_boundary(cut) {
                    cut = cut.saturating_sub(1);
                }
                // Never split inside a mask that was just inserted.
                if let Some(prefix) = masked.get(..cut)
                    && let Some(open) = prefix.rfind("<secret:")
                    && masked.get(open..cut).is_some_and(|span| !span.contains('>'))
                {
                    cut = open;
                }
                self.pending.clear();
                if let Some(tail) = masked.get(cut..) {
                    self.pending.push_str(tail);
                }
                masked.truncate(cut);
                masked
            }
        }
    }

    /// The rest, at the end of the stream.
    pub fn finish(&mut self) -> String {
        let rest = self.masker.mask(&self.pending).into_owned();
        self.pending.clear();
        rest
    }
}

#[inline]
fn hex_digit_upper(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'A' + (nibble - 10) }
}

pub(crate) fn uri_component(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut run_start = 0usize;
    for (idx, &byte) in text.as_bytes().iter().enumerate() {
        let unreserved = byte.is_ascii_alphanumeric()
            || matches!(byte, b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')');
        if !unreserved {
            if let Some(plain) = text.get(run_start..idx) {
                out.push_str(plain);
            }
            let enc = [b'%', hex_digit_upper(byte >> 4), hex_digit_upper(byte & 0x0f)];
            if let Ok(escaped) = std::str::from_utf8(&enc) {
                out.push_str(escaped);
            }
            run_start = idx + 1;
        }
    }
    if let Some(tail) = text.get(run_start..) {
        out.push_str(tail);
    }
    out
}

fn push_json_escaped(out: &mut String, text: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut start = 0usize;
    for (i, &b) in text.as_bytes().iter().enumerate() {
        let esc = match b {
            b'"' => "\\\"",
            b'\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            b'\n' => "\\n",
            b'\r' => "\\r",
            b'\t' => "\\t",
            0x00..=0x1f => {
                if let Some(chunk) = text.get(start..i) {
                    out.push_str(chunk);
                }
                out.push_str("\\u00");
                out.push(char::from(HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0')));
                out.push(char::from(HEX.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0')));
                start = i.saturating_add(1);
                continue;
            }
            _ => continue,
        };
        if let Some(chunk) = text.get(start..i) {
            out.push_str(chunk);
        }
        out.push_str(esc);
        start = i.saturating_add(1);
    }
    if let Some(tail) = text.get(start..) {
        out.push_str(tail);
    }
}

fn push_json_string(out: &mut String, text: &str) {
    out.push('"');
    push_json_escaped(out, text);
    out.push('"');
}

fn json_escaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    push_json_escaped(&mut out, text);
    out
}

pub(crate) fn html_escaped(text: &str) -> String {
    let bytes = text.as_bytes();
    let Some(first) = bytes.iter().position(|&b| matches!(b, b'&' | b'<' | b'>' | b'"')) else {
        return text.to_owned();
    };
    let mut out = String::with_capacity(text.len() + 16);
    if let Some(head) = text.get(..first) {
        out.push_str(head);
    }
    let mut run_start = first;
    for (idx, &b) in bytes.iter().enumerate().skip(first) {
        let replacement = match b {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            _ => continue,
        };
        if let Some(plain) = text.get(run_start..idx) {
            out.push_str(plain);
        }
        out.push_str(replacement);
        run_start = idx + 1;
    }
    if let Some(tail) = text.get(run_start..) {
        out.push_str(tail);
    }
    out
}

/// RFC 4648 base32 (no padding needed, case-insensitive, spaces ignored).
pub fn base32_decode(text: &str) -> Option<Vec<u8>> {
    let mut bits: u64 = 0;
    let mut count = 0;
    let mut out = Vec::new();
    for c in text.chars().filter(|c| !c.is_whitespace() && *c != '=') {
        let v = match c.to_ascii_uppercase() {
            c @ 'A'..='Z' => u64::from(u32::from(c) - u32::from('A')),
            c @ '2'..='7' => u64::from(u32::from(c) - u32::from('2')) + 26,
            _ => return None,
        };
        bits = (bits << 5) | v;
        count += 5;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
            bits &= (1 << count) - 1;
        }
    }
    (!out.is_empty()).then_some(out)
}

/// RFC 6238 TOTP with HMAC-SHA1.
pub fn totp(key: &[u8], unix_ms: u64, digits: u32, period_s: u64) -> String {
    use hmac::{Hmac, Mac};
    let counter = (unix_ms / 1000) / period_s;
    let Ok(mut mac) = <Hmac<sha1::Sha1> as Mac>::new_from_slice(key) else {
        return "0".repeat(usize::try_from(digits).unwrap_or(0));
    };
    mac.update(&counter.to_be_bytes());
    let hash = mac.finalize().into_bytes();
    let offset = usize::from(hash.last().copied().unwrap_or(0) & 0x0f);
    let b0 = hash.get(offset).copied().unwrap_or(0) & 0x7f;
    let b1 = hash.get(offset.saturating_add(1)).copied().unwrap_or(0);
    let b2 = hash.get(offset.saturating_add(2)).copied().unwrap_or(0);
    let b3 = hash.get(offset.saturating_add(3)).copied().unwrap_or(0);
    let code = (u32::from(b0) << 24) | (u32::from(b1) << 16) | (u32::from(b2) << 8) | u32::from(b3);
    let modulus = 10u32.pow(digits);
    format!("{:0width$}", code % modulus, width = usize::try_from(digits).unwrap_or(0))
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;

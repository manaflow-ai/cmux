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
            let mut variants = vec![
                value.to_owned(),
                uri_component(value),
                uri_component(value).replace("%20", "+"),
                json_escaped(value),
                html_escaped(value),
            ];
            variants.sort();
            variants.dedup();
            for variant in variants.into_iter().filter(|v| !v.is_empty()) {
                pairs.push((variant, mask.clone()));
            }
        }
        pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        Masker { pairs, numbers: Vec::new() }
    }
}

/// Replaces secret value variants with `<secret:name>`, longest first, and
/// TOTP codes as whole numbers.
#[derive(Debug, Clone, Default)]
pub struct Masker {
    pairs: Vec<(String, String)>,
    /// TOTP codes a server still accepts: masked only where no digit is
    /// next to them (inside a longer number they are another number).
    numbers: Vec<(String, String)>,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// `text` with every whole-number occurrence of `code` replaced by `mask`.
fn replace_number(text: &str, code: &str, mask: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut last = 0;
    let mut changed = false;
    let mut from = 0;
    while let Some(found) = text[from..].find(code) {
        let at = from + found;
        let end = at + code.len();
        let digit_before = at > 0 && bytes[at - 1].is_ascii_digit();
        let digit_after = end < bytes.len() && bytes[end].is_ascii_digit();
        if !digit_before && !digit_after {
            out.push_str(&text[last..at]);
            out.push_str(mask);
            last = end;
            changed = true;
        }
        from = at + 1;
    }
    changed.then(|| {
        out.push_str(&text[last..]);
        out
    })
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
    }

    fn longest(&self) -> usize {
        let pairs = self.pairs.first().map(|(v, _)| v.len()).unwrap_or(0);
        // A code is whole only once the next character is known.
        let numbers = self.numbers.iter().map(|(c, _)| c.len() + 1).max().unwrap_or(0);
        pairs.max(numbers)
    }

    pub fn mask<'a>(&self, text: &'a str) -> Cow<'a, str> {
        let mut out = Cow::Borrowed(text);
        for (variant, mask) in &self.pairs {
            if out.contains(variant.as_str()) {
                out = Cow::Owned(out.replace(variant.as_str(), mask));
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
            if needle.is_empty() || !out.windows(needle.len()).any(|w| w == needle) {
                continue;
            }
            let mut next = Vec::with_capacity(out.len());
            let mut i = 0;
            while i < out.len() {
                if out[i..].starts_with(needle) {
                    next.extend_from_slice(mask.as_bytes());
                    i += needle.len();
                } else {
                    next.push(out[i]);
                    i += 1;
                }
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
        if self.is_empty() {
            return json.to_owned();
        }
        let bytes = json.as_bytes();
        let mut out = String::with_capacity(json.len());
        let (mut copied, mut at) = (0, 0);
        while at < bytes.len() {
            if bytes[at] != b'"' {
                at += 1;
                continue;
            }
            // A string literal: up to the next unescaped quote. Quotes and
            // backslashes are ASCII, so the slice bounds are char bounds.
            let start = at;
            at += 1;
            while at < bytes.len() && bytes[at] != b'"' {
                at += if bytes[at] == b'\\' { 2 } else { 1 };
            }
            let end = (at + 1).min(bytes.len());
            at = end;
            let literal = &json[start..end];
            let Ok(text) = serde_json::from_str::<String>(literal) else { continue };
            if let Cow::Owned(masked) = self.mask(&text) {
                out.push_str(&json[copied..start]);
                out.push_str(&Value::String(masked).to_string());
                copied = end;
            }
        }
        out.push_str(&json[copied..]);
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
        let masked = self.masker.mask(&self.pending).into_owned();
        if keep == 0 || masked.len() <= keep {
            if keep == 0 {
                self.pending.clear();
                return masked;
            }
            // Everything could still be a secret prefix; emit nothing yet,
            // unless masking already changed it.
            if masked != self.pending {
                self.pending.clear();
                return masked;
            }
            return String::new();
        }
        let mut cut = masked.len() - keep;
        while !masked.is_char_boundary(cut) {
            cut -= 1;
        }
        // Never split inside a mask that was just inserted.
        if let Some(open) = masked[..cut].rfind("<secret:")
            && !masked[open..cut].contains('>')
        {
            cut = open;
        }
        let emit = masked[..cut].to_owned();
        self.pending = masked[cut..].to_owned();
        emit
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

fn json_escaped(text: &str) -> String {
    let quoted = serde_json::to_string(text).unwrap_or_default();
    quoted.get(1..quoted.len().saturating_sub(1)).unwrap_or("").to_owned()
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
    let mut mac =
        <Hmac<sha1::Sha1> as Mac>::new_from_slice(key).expect("HMAC takes any key length");
    mac.update(&counter.to_be_bytes());
    let hash = mac.finalize().into_bytes();
    let offset = (hash[hash.len() - 1] & 0x0f) as usize;
    let code = (u32::from(hash[offset] & 0x7f) << 24)
        | (u32::from(hash[offset + 1]) << 16)
        | (u32::from(hash[offset + 2]) << 8)
        | u32::from(hash[offset + 3]);
    let modulus = 10u32.pow(digits);
    format!("{:0width$}", code % modulus, width = digits as usize)
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;

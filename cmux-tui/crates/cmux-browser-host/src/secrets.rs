//! Secret vault and output masking, below the agent's JS VM.
//!
//! The VM holds only handles (`{__secret: name}`). The host types a secret's
//! value only into a frame whose URL matches the secret's domains, computes
//! TOTP codes itself, and masks every value variant in all text that leaves
//! the host. Passwords are not secrets here: agents use the Secure sign-in
//! sheet and never see them (plans/cmux-next/browser-host.md section 4).

#[path = "secrets_codec.rs"]
mod codec;

pub use codec::{base32_decode, totp};

use crate::policy::{DomainPattern, PolicyError};
use codec::{MaskIndex, find_bytes, mask_with_index, secret_variants};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, PoisonError};
use url::Url;

struct Entry {
    value: String,
    variants: Vec<String>,
    domains: Vec<DomainPattern>,
    totp: bool,
    totp_key: Option<Vec<u8>>,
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

#[derive(Default)]
struct MaskerCache(Mutex<Option<(Option<u64>, Masker)>>);

impl fmt::Debug for MaskerCache {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<masker-cache>")
    }
}

#[derive(Debug, Default)]
pub struct Vault {
    entries: BTreeMap<String, Entry>,
    has_totp: bool,
    cache: MaskerCache,
}

impl Vault {
    fn invalidate_cache(&mut self) {
        self.has_totp = self.entries.values().any(|e| e.totp_key.is_some());
        *self.cache.0.get_mut().unwrap_or_else(PoisonError::into_inner) = None;
    }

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
            && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'));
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
        let totp_key = if totp {
            let Some(key) = base32_decode(value) else {
                return Err(PolicyError(format!("{name}: a TOTP secret must be base32")));
            };
            Some(key)
        } else {
            None
        };
        let domains =
            domains.iter().map(|d| DomainPattern::parse(d)).collect::<Result<Vec<_>, _>>()?;
        let variants = secret_variants(value);
        self.entries.insert(
            name.to_owned(),
            Entry { value: value.to_owned(), variants, domains, totp, totp_key, agent_known },
        );
        self.invalidate_cache();
        Ok(())
    }

    /// Whether `name` was set by agent code (`None`: no such secret).
    pub fn agent_known(&self, name: &str) -> Option<bool> {
        self.entries.get(name).map(|entry| entry.agent_known)
    }

    pub fn delete(&mut self, name: &str) -> bool {
        let removed = self.entries.remove(name).is_some();
        if removed {
            self.invalidate_cache();
        }
        removed
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.invalidate_cache();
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
            let key = entry
                .totp_key
                .as_deref()
                .ok_or_else(|| PolicyError("TOTP secret is not base32".into()))?;
            return Ok(totp(key, unix_ms, 6, 30));
        }
        Ok(entry.value.clone())
    }

    /// A masker for the current secrets (rebuild after every change, and
    /// for every use: TOTP codes change every 30 s). Every value is masked,
    /// a TOTP seed included, and so is every code a server still accepts
    /// (the windows before, at and after now), as a whole number.
    pub fn masker(&self) -> Masker {
        if self.entries.is_empty() {
            return Masker::default();
        }
        let now = self.has_totp.then(now_ms);
        let bucket = now.map(|ts| ts / 30_000);
        {
            let guard = self.cache.0.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some((cached_bucket, cached_masker)) = guard.as_ref()
                && *cached_bucket == bucket
            {
                return cached_masker.clone();
            }
        }
        let total_variants: usize = self.entries.values().map(|e| e.variants.len()).sum();
        let mut pairs: Vec<(String, String)> = Vec::with_capacity(total_variants);
        for (name, entry) in &self.entries {
            let mask = format!("<secret:{name}>");
            for variant in &entry.variants {
                pairs.push((variant.clone(), mask.clone()));
            }
        }
        pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        let mut inner = MaskerInner { pairs, numbers: Vec::new(), index: MaskIndex::default() };
        if let Some(ts) = now {
            for (name, entry) in &self.entries {
                if let Some(key) = entry.totp_key.as_deref() {
                    inner.add_totp_codes_unindexed(name, key, ts);
                }
            }
        }
        inner.rebuild_index();
        let masker = Masker { inner: Some(Arc::new(inner)) };
        *self.cache.0.lock().unwrap_or_else(PoisonError::into_inner) =
            Some((bucket, masker.clone()));
        masker
    }

    /// The decoded key of a TOTP secret, for the per-tab record.
    pub fn totp_key(&self, name: &str) -> Option<Vec<u8>> {
        self.entries.get(name).and_then(|entry| entry.totp_key.clone())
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
    typed: Mutex<BTreeMap<String, BTreeMap<String, String>>>,
    /// TOTP secrets typed into tabs: tab -> name -> key; their current codes
    /// are masked for the tab like typed values.
    totp: Mutex<BTreeMap<String, BTreeMap<String, Vec<u8>>>>,
}

impl TabSecrets {
    fn typed(&self) -> std::sync::MutexGuard<'_, BTreeMap<String, BTreeMap<String, String>>> {
        self.typed.lock().unwrap_or_else(PoisonError::into_inner)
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
            .unwrap_or_else(PoisonError::into_inner)
            .entry(target.to_owned())
            .or_default()
            .insert(name.to_owned(), key);
    }

    pub fn forget(&self, target: &str) {
        self.typed().remove(target);
        self.totp.lock().unwrap_or_else(PoisonError::into_inner).remove(target);
    }

    /// The masker for one tab's typed secrets, `None` when it has none.
    pub fn masker(&self, target: &str) -> Option<Masker> {
        let typed = self.typed();
        let totp = self.totp.lock().unwrap_or_else(PoisonError::into_inner);
        if !typed.contains_key(target) && !totp.contains_key(target) {
            return None;
        }
        let mut masker = Masker::for_secrets(
            typed.get(target).into_iter().flatten().map(|(n, v)| (n.as_str(), v.as_str())),
        );
        if let Some(totp_map) = totp.get(target)
            && !totp_map.is_empty()
        {
            let now = now_ms();
            let inner = masker.inner_mut();
            for (name, key) in totp_map {
                inner.add_totp_codes_unindexed(name, key, now);
            }
            inner.rebuild_index();
        }
        Some(masker)
    }

    /// One masker for every tab's typed secrets (files and other output
    /// that belongs to no single tab).
    pub fn all_masker(&self) -> Masker {
        let typed = self.typed();
        let mut masker =
            Masker::for_secrets(typed.values().flatten().map(|(n, v)| (n.as_str(), v.as_str())));
        let totp = self.totp.lock().unwrap_or_else(PoisonError::into_inner);
        if totp.values().any(|m| !m.is_empty()) {
            let now = now_ms();
            let inner = masker.inner_mut();
            for (name, key) in totp.values().flatten() {
                inner.add_totp_codes_unindexed(name, key, now);
            }
            inner.rebuild_index();
        }
        masker
    }
}

#[derive(Debug, Clone, Default)]
struct MaskerInner {
    pairs: Vec<(String, String)>,
    numbers: Vec<(String, String)>,
    index: MaskIndex,
}

impl MaskerInner {
    fn rebuild_index(&mut self) {
        self.index.rebuild(&self.pairs, &self.numbers);
    }

    fn add_totp_codes_unindexed(&mut self, name: &str, key: &[u8], now_ms: u64) {
        let mask = format!("<secret:{name}>");
        for offset in [-30_000i64, 0, 30_000] {
            let at = now_ms.saturating_add_signed(offset);
            let code = totp(key, at, 6, 30);
            if !self.numbers.iter().any(|(existing, _)| existing == &code) {
                self.numbers.push((code, mask.clone()));
            }
        }
    }
}

/// Replaces secret value variants with `<secret:name>`, longest first, and
/// TOTP codes as whole numbers.
#[derive(Debug, Clone, Default)]
pub struct Masker {
    inner: Option<Arc<MaskerInner>>,
}

impl Masker {
    fn inner_mut(&mut self) -> &mut MaskerInner {
        Arc::make_mut(self.inner.get_or_insert_with(|| Arc::new(MaskerInner::default())))
    }

    /// Masks each `(name, value)` secret's variants as `<secret:name>`.
    pub fn for_secrets<'a>(secrets: impl Iterator<Item = (&'a str, &'a str)>) -> Masker {
        let mut pairs: Vec<(String, String)> = Vec::new();
        for (name, value) in secrets {
            let variants = secret_variants(value);
            if variants.is_empty() {
                continue;
            }
            let mask = format!("<secret:{name}>");
            for variant in variants {
                pairs.push((variant, mask.clone()));
            }
        }
        if pairs.is_empty() {
            return Masker::default();
        }
        pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        let mut inner = MaskerInner { pairs, numbers: Vec::new(), index: MaskIndex::default() };
        inner.rebuild_index();
        Masker { inner: Some(Arc::new(inner)) }
    }

    pub fn is_empty(&self) -> bool {
        self.inner.as_ref().is_none_or(|i| i.pairs.is_empty() && i.numbers.is_empty())
    }

    /// Adds the TOTP codes around `now_ms` (previous, current and next 30 s
    /// windows) as whole-number masks.
    pub fn add_totp_codes(&mut self, name: &str, key: &[u8], now_ms: u64) {
        let inner = self.inner_mut();
        inner.add_totp_codes_unindexed(name, key, now_ms);
        inner.rebuild_index();
    }

    /// Raw strings to search for in captures (screenshots, PDFs) so a secret
    /// shown on screen is caught even when OCR splits words.
    pub fn capture_needles(&self) -> Vec<String> {
        let Some(inner) = self.inner.as_deref() else {
            return Vec::new();
        };
        let mut out: Vec<String> = inner
            .pairs
            .iter()
            .chain(inner.numbers.iter())
            .map(|(value, _)| value.clone())
            .filter(|value| value.len() >= 4)
            .collect();
        out.sort();
        out.dedup();
        out
    }

    /// Adds another masker's values (a tab's typed secrets).
    pub fn merge(&mut self, other: &Masker) {
        let Some(other_inner) = other.inner.as_deref() else {
            return;
        };
        if other_inner.pairs.is_empty() && other_inner.numbers.is_empty() {
            return;
        }
        if self.is_empty() {
            self.inner = other.inner.clone();
            return;
        }
        let inner = self.inner_mut();
        inner.pairs.extend(other_inner.pairs.iter().cloned());
        inner.pairs.sort_by_key(|(variant, _)| std::cmp::Reverse(variant.len()));
        inner.numbers.extend(other_inner.numbers.iter().cloned());
        inner.rebuild_index();
    }

    fn longest(&self) -> usize {
        let Some(inner) = self.inner.as_deref() else {
            return 0;
        };
        let pairs = inner.pairs.first().map_or(0, |(v, _)| v.len());
        // A code is whole only once the next character is known.
        let numbers =
            inner.numbers.iter().map(|(c, _)| c.len().saturating_add(1)).max().unwrap_or(0);
        pairs.max(numbers)
    }

    pub fn mask<'a>(&self, text: &'a str) -> Cow<'a, str> {
        let Some(inner) = self.inner.as_deref() else {
            return Cow::Borrowed(text);
        };
        mask_with_index(&inner.pairs, &inner.numbers, &inner.index, text)
    }

    /// Masks bytes: UTF-8 text as text; other bytes by each value
    /// variant's UTF-8 bytes (a value inside a binary body or file).
    pub fn mask_bytes(&self, bytes: &[u8]) -> Vec<u8> {
        let Some(inner) = self.inner.as_deref() else {
            return bytes.to_vec();
        };
        if inner.pairs.is_empty() && inner.numbers.is_empty() {
            return bytes.to_vec();
        }
        if let Ok(text) = std::str::from_utf8(bytes) {
            return mask_with_index(&inner.pairs, &inner.numbers, &inner.index, text)
                .into_owned()
                .into_bytes();
        }
        let mut present = [false; 256];
        for &b in bytes {
            if let Some(slot) = present.get_mut(usize::from(b)) {
                *slot = true;
            }
        }
        let mut out = bytes.to_vec();
        let mut mutated = false;
        for (variant, mask) in inner.pairs.iter().chain(inner.numbers.iter()) {
            let needle = variant.as_bytes();
            let Some(&first) = needle.first() else {
                continue;
            };
            if needle.len() > out.len() {
                continue;
            }
            if !mutated && !present.get(usize::from(first)).copied().unwrap_or(true) {
                continue;
            }
            let Some(first_match) = find_bytes(&out, needle) else {
                continue;
            };
            let mask_bytes = mask.as_bytes();
            let mut next = Vec::with_capacity(out.len());
            let mut copied = 0usize;
            let mut pos = first_match;
            loop {
                if let Some(chunk) = out.get(copied..pos) {
                    next.extend_from_slice(chunk);
                }
                next.extend_from_slice(mask_bytes);
                copied = pos.saturating_add(needle.len());
                let Some(rest) = out.get(copied..) else { break };
                match find_bytes(rest, needle) {
                    Some(rel) => pos = copied.saturating_add(rel),
                    None => break,
                }
            }
            if let Some(tail) = out.get(copied..) {
                next.extend_from_slice(tail);
            }
            out = next;
            mutated = true;
        }
        out
    }

    /// Masks every string inside JSON text (keys included) and keeps the
    /// rest byte for byte: key order, number text and untouched strings
    /// stay as the engine wrote them (a9 raw_value). Each string literal is
    /// decoded first, so a value behind a JSON escape is masked too.
    pub fn mask_json_text(&self, json: &str) -> String {
        let Some(inner) = self.inner.as_deref() else {
            return json.to_owned();
        };
        if inner.pairs.is_empty() && inner.numbers.is_empty() {
            return json.to_owned();
        }
        let min_any = inner.index.min_any_len;
        let bytes = json.as_bytes();
        let mut out: Option<String> = None;
        let mut copied = 0usize;
        let mut at = 0usize;
        while let Some(rest) = bytes.get(at..) {
            let Some(q_rel) = rest.iter().position(|&b| b == b'"') else {
                break;
            };
            let start = at.saturating_add(q_rel);
            let inner_start = start.saturating_add(1);
            let mut scan = inner_start;
            let mut has_escape = false;
            let mut closed = false;
            while let Some(tail) = bytes.get(scan..) {
                let Some(rel) = tail.iter().position(|&b| b == b'"' || b == b'\\') else {
                    scan = bytes.len();
                    break;
                };
                let hit = scan.saturating_add(rel);
                if bytes.get(hit) == Some(&b'\\') {
                    has_escape = true;
                    scan = hit.saturating_add(2);
                } else {
                    scan = hit;
                    closed = true;
                    break;
                }
            }
            let end = if closed { scan.saturating_add(1) } else { bytes.len() };
            at = end;
            let masked_opt: Option<String> = if !has_escape && closed {
                let raw_len = scan.saturating_sub(inner_start);
                if raw_len < min_any {
                    None
                } else {
                    let Some(raw) = json.get(inner_start..scan) else { continue };
                    if raw.bytes().any(|b| b < 0x20) {
                        let Some(literal) = json.get(start..end) else { continue };
                        let Ok(text) = serde_json::from_str::<String>(literal) else { continue };
                        match mask_with_index(&inner.pairs, &inner.numbers, &inner.index, &text) {
                            Cow::Owned(masked) => Some(masked),
                            Cow::Borrowed(_) => None,
                        }
                    } else {
                        match mask_with_index(&inner.pairs, &inner.numbers, &inner.index, raw) {
                            Cow::Owned(masked) => Some(masked),
                            Cow::Borrowed(_) => None,
                        }
                    }
                }
            } else {
                let Some(literal) = json.get(start..end) else { continue };
                let Ok(text) = serde_json::from_str::<String>(literal) else { continue };
                match mask_with_index(&inner.pairs, &inner.numbers, &inner.index, &text) {
                    Cow::Owned(masked) => Some(masked),
                    Cow::Borrowed(_) => None,
                }
            };
            if let Some(masked) = masked_opt {
                let buf = out.get_or_insert_with(|| String::with_capacity(json.len()));
                if let Some(prefix) = json.get(copied..start) {
                    buf.push_str(prefix);
                }
                if let Ok(encoded) = serde_json::to_string(&masked) {
                    buf.push_str(&encoded);
                }
                copied = end;
            }
        }
        match out {
            Some(mut buf) => {
                if let Some(tail) = json.get(copied..) {
                    buf.push_str(tail);
                }
                buf
            }
            None => json.to_owned(),
        }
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

    /// A streaming masker for incremental output (logs, SSE chunks) that
    /// keeps a tail buffer so a secret split across chunks is still masked.
    pub fn stream(&self) -> StreamMasker {
        StreamMasker { masker: self.clone(), pending: String::new() }
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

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
        let mut cut = masked.len().saturating_sub(keep);
        while cut > 0 && !masked.is_char_boundary(cut) {
            cut = cut.saturating_sub(1);
        }
        // Never split inside a mask that was just inserted.
        if let Some(head) = masked.get(..cut)
            && let Some(open) = head.rfind("<secret:")
            && masked.get(open..cut).is_some_and(|s| !s.contains('>'))
        {
            cut = open;
        }
        let emit = masked.get(..cut).unwrap_or("").to_owned();
        self.pending = masked.get(cut..).unwrap_or("").to_owned();
        emit
    }

    /// The rest, at the end of the stream.
    pub fn finish(&mut self) -> String {
        let rest = self.masker.mask(&self.pending).into_owned();
        self.pending.clear();
        rest
    }
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;

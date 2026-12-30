//! The pin of a server's tools (threat model T10): the SHA-256 of each tool
//! as the model sees it, so a description or schema that changes after the
//! person approved holds that tool until they approve again.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::io::{self, Write};

use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::command::{hex_sha256, hex_sha256_string};

/// Each approved tool's digest, by name.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ToolPin {
    pub tools: BTreeMap<String, String>,
}

/// What changed between a pin and a new `tools/list`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Diff {
    /// New names: held until approved.
    pub added: Vec<String>,
    /// Same name, different text or schema: held until approved.
    pub changed: Vec<String>,
    /// Gone from the list: dropped, nothing to approve.
    pub removed: Vec<String>,
}

impl Diff {
    /// Whether the person must look again before these tools are listed.
    pub fn needs_approval(&self) -> bool {
        !self.added.is_empty() || !self.changed.is_empty()
    }
}

/// Stack-buffered `Write` adapter feeding bytes directly into `Sha256`.
struct Sha256Buf {
    hasher: Sha256,
    buf: [u8; 512],
    len: usize,
}

impl Sha256Buf {
    fn new() -> Self {
        Self { hasher: Sha256::new(), buf: [0u8; 512], len: 0 }
    }

    #[inline]
    fn flush_buf(&mut self) {
        if self.len > 0 {
            if let Some(filled) = self.buf.get(..self.len) {
                self.hasher.update(filled);
            }
            self.len = 0;
        }
    }

    #[inline]
    fn push_byte(&mut self, b: u8) {
        if self.len == self.buf.len() {
            self.flush_buf();
        }
        if let Some(slot) = self.buf.get_mut(self.len) {
            *slot = b;
            self.len = self.len.saturating_add(1);
        }
    }

    #[inline]
    fn push_bytes(&mut self, bytes: &[u8]) {
        if bytes.len() <= self.buf.len().saturating_sub(self.len) {
            let end = self.len.saturating_add(bytes.len());
            if let Some(dst) = self.buf.get_mut(self.len..end) {
                dst.copy_from_slice(bytes);
                self.len = end;
            }
            return;
        }
        self.flush_buf();
        if bytes.len() < self.buf.len() {
            if let Some(dst) = self.buf.get_mut(..bytes.len()) {
                dst.copy_from_slice(bytes);
                self.len = bytes.len();
            }
        } else {
            self.hasher.update(bytes);
        }
    }

    fn finish(mut self) -> [u8; 32] {
        self.flush_buf();
        self.hasher.finalize().into()
    }
}

impl Write for Sha256Buf {
    #[inline]
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.push_bytes(buf);
        Ok(buf.len())
    }

    #[inline]
    fn flush(&mut self) -> io::Result<()> {
        self.flush_buf();
        Ok(())
    }
}

#[inline]
fn write_json_str(s: &str, out: &mut Sha256Buf) {
    let bytes = s.as_bytes();
    if bytes.iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\') {
        let total = bytes.len().saturating_add(2);
        let end = out.len.saturating_add(total);
        if total <= out.buf.len().saturating_sub(out.len)
            && let Some([first, mid @ .., last]) = out.buf.get_mut(out.len..end)
        {
            *first = b'"';
            mid.copy_from_slice(bytes);
            *last = b'"';
            out.len = end;
            return;
        }
        out.push_byte(b'"');
        out.push_bytes(bytes);
        out.push_byte(b'"');
    } else {
        let _ = serde_json::to_writer(&mut *out, s);
    }
}

/// `value` written with object keys sorted at every level directly into the
/// digest stream, so two lists that differ only in key order have one digest.
fn canonical(value: &Value, out: &mut Sha256Buf) {
    match value {
        Value::Object(map) => {
            out.push_byte(b'{');
            let mut already_sorted = true;
            if map.len() > 1 {
                let mut prev: Option<&str> = None;
                for k in map.keys() {
                    if prev.is_some_and(|p| p > k.as_str()) {
                        already_sorted = false;
                        break;
                    }
                    prev = Some(k.as_str());
                }
            }
            if already_sorted {
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 {
                        out.push_byte(b',');
                    }
                    write_json_str(k, out);
                    out.push_byte(b':');
                    canonical(v, out);
                }
            } else {
                let mut entries: Vec<(&str, &Value)> =
                    map.iter().map(|(k, v)| (k.as_str(), v)).collect();
                entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                for (i, (k, v)) in entries.into_iter().enumerate() {
                    if i > 0 {
                        out.push_byte(b',');
                    }
                    write_json_str(k, out);
                    out.push_byte(b':');
                    canonical(v, out);
                }
            }
            out.push_byte(b'}');
        }
        Value::Array(items) => {
            out.push_byte(b'[');
            for (i, v) in items.iter().enumerate() {
                if i > 0 {
                    out.push_byte(b',');
                }
                canonical(v, out);
            }
            out.push_byte(b']');
        }
        Value::String(s) => write_json_str(s, out),
        Value::Null => out.push_bytes(b"null"),
        Value::Bool(true) => out.push_bytes(b"true"),
        Value::Bool(false) => out.push_bytes(b"false"),
        Value::Number(n) => {
            let _ = serde_json::to_writer(&mut *out, n);
        }
    }
}

/// Top-level tool fields included in the digest, pre-sorted in canonical key order.
const DIGEST_FIELDS: [&str; 5] = ["annotations", "description", "inputSchema", "name", "title"];

fn tool_digest_raw(tool: &Value) -> [u8; 32] {
    let mut out = Sha256Buf::new();
    out.push_byte(b'{');
    let mut first = true;
    for k in DIGEST_FIELDS {
        if let Some(v) = tool.get(k) {
            if !first {
                out.push_byte(b',');
            }
            first = false;
            out.push_byte(b'"');
            out.push_bytes(k.as_bytes());
            out.push_bytes(b"\":");
            canonical(v, &mut out);
        }
    }
    out.push_byte(b'}');
    out.finish()
}

/// The digest of one tool: its name, title, description, input schema and
/// annotations (what reaches the model or decides the policy).
pub fn tool_digest(tool: &Value) -> String {
    hex_sha256_string(&tool_digest_raw(tool))
}

impl ToolPin {
    /// The pin of a `tools/list` result's `tools` array.
    pub fn of(tools: &[Value]) -> Self {
        Self {
            tools: tools
                .iter()
                .filter_map(|t| Some((t.get("name")?.as_str()?.to_owned(), tool_digest(t))))
                .collect(),
        }
    }

    /// What `tools` changes against this pin.
    pub fn diff(&self, tools: &[Value]) -> Diff {
        let mut latest: Vec<(&str, &Value)> = Vec::with_capacity(tools.len());
        for t in tools {
            if let Some(name) = t.get("name").and_then(Value::as_str) {
                latest.push((name, t));
            }
        }
        // Stable sort preserves last-write-wins for duplicate names, matching `BTreeMap::collect`.
        latest.sort_by(|a, b| a.0.cmp(b.0));
        let mut deduped: Vec<(&str, &Value)> = Vec::with_capacity(latest.len());
        for (name, tool) in latest {
            if let Some(last) = deduped.last_mut()
                && last.0 == name
            {
                last.1 = tool;
            } else {
                deduped.push((name, tool));
            }
        }

        let mut d = Diff::default();
        let mut old_iter = self.tools.iter().peekable();
        let mut new_iter = deduped.into_iter().peekable();

        while let (Some(&(old_name, old_digest)), Some(&(new_name, new_tool))) =
            (old_iter.peek(), new_iter.peek())
        {
            match old_name.as_str().cmp(new_name) {
                Ordering::Less => {
                    d.removed.push(old_name.clone());
                    old_iter.next();
                }
                Ordering::Greater => {
                    d.added.push(new_name.to_owned());
                    new_iter.next();
                }
                Ordering::Equal => {
                    let new_hex = hex_sha256(&tool_digest_raw(new_tool));
                    if old_digest.as_bytes() != new_hex.as_slice() {
                        d.changed.push(new_name.to_owned());
                    }
                    old_iter.next();
                    new_iter.next();
                }
            }
        }
        for (old_name, _) in old_iter {
            d.removed.push(old_name.clone());
        }
        for (new_name, _) in new_iter {
            d.added.push(new_name.to_owned());
        }
        d
    }

    /// The tools of `tools` that may be listed to the agent: pinned and
    /// unchanged. Everything else waits for the person.
    pub fn approved<'a>(&self, tools: &'a [Value]) -> Vec<&'a Value> {
        tools
            .iter()
            .filter(|t| {
                t.get("name")
                    .and_then(Value::as_str)
                    .and_then(|n| self.tools.get(n))
                    .is_some_and(|d| d.as_bytes() == hex_sha256(&tool_digest_raw(t)).as_slice())
            })
            .collect()
    }
}

//! The ceilings a classic session must stay under before anything is built
//! from it, so a corrupt or hostile file cannot take unbounded memory.
//!
//! Classic reads its own session with no cap. A heavy quit save (classic
//! keeps 400,000 characters of scrollback per terminal, up to 12 windows of
//! 128 workspaces) passes 64 MB at about 150 full terminals, so the file cap
//! sits far above what classic writes in practice.

use std::io::Read;
use std::path::Path;

use serde_json::{Map, Value};

use crate::decode::Error;

pub const MAX_SNAPSHOT_BYTES: usize = 512 * 1024 * 1024;
pub const MAX_WINDOWS: usize = 64;
pub const MAX_WORKSPACES: usize = 1_000;
pub const MAX_PANELS_PER_WORKSPACE: usize = 256;
const MAX_TOTAL_PANELS: usize = 4_096;
const MAX_LAYOUT_DEPTH: usize = 64;
const MAX_LAYOUT_NODES: usize = 8_192;
/// Room for [`MAX_TOTAL_PANELS`] panels of about 100 values each, twice over.
const MAX_JSON_NODES: usize = 1_000_000;
const MAX_ENCODED_JSON_TOKENS: usize = 2_000_000;
const MAX_JSON_DEPTH: usize = 128;
const MAX_METADATA_STRING_BYTES: usize = 64 * 1024;
pub const MAX_SCROLLBACK_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_TOTAL_SCROLLBACK_BYTES: usize = 128 * 1024 * 1024;
/// What one decode has spent so far.
#[derive(Default)]
pub struct Budget {
    panels: usize,
    layout_nodes: usize,
    json_nodes: usize,
    scrollback_bytes: usize,
    /// Whether a scrollback was too big to bring: the save carried its own all the same.
    pub dropped_scrollback: bool,
}

impl Budget {
    /// Whether a string of `length` bytes under `key` comes over, counting it when it does.
    fn keeps(&mut self, key: Option<&str>, length: usize) -> bool {
        if key != Some("scrollback") {
            return length <= MAX_METADATA_STRING_BYTES;
        }
        let fits = length <= MAX_SCROLLBACK_BYTES
            && self.scrollback_bytes.saturating_add(length) <= MAX_TOTAL_SCROLLBACK_BYTES;
        if fits {
            self.scrollback_bytes = self.scrollback_bytes.saturating_add(length);
        }
        self.dropped_scrollback |= !fits;
        fits
    }
}

/// `value`'s array when every element is an object; none otherwise (a
/// mixed array counts as absent, as classic's own reader takes it).
pub fn objects(value: Option<&Value>) -> Option<Vec<&Map<String, Value>>> {
    value?.as_array()?.iter().map(Value::as_object).collect()
}

/// `value`'s array when every element is a string.
pub fn strings(value: Option<&Value>) -> Option<Vec<&str>> {
    value?.as_array()?.iter().map(Value::as_str).collect()
}

fn too_complex<T>() -> Result<T, Error> {
    Err(Error::TooComplex)
}

/// The panel and layout ceilings of one workspace.
pub fn validate_workspace(
    workspace: &Map<String, Value>,
    budget: &mut Budget,
) -> Result<(), Error> {
    let panels = objects(workspace.get("panels")).unwrap_or_default();
    if panels.len() > MAX_PANELS_PER_WORKSPACE {
        return too_complex();
    }
    budget.panels = budget.panels.saturating_add(panels.len());
    if budget.panels > MAX_TOTAL_PANELS {
        return too_complex();
    }
    let Some(root) = workspace.get("layout").and_then(Value::as_object) else { return Ok(()) };
    let mut layouts = vec![(root, 0usize)];
    while let Some((value, depth)) = layouts.pop() {
        if depth > MAX_LAYOUT_DEPTH {
            return too_complex();
        }
        budget.layout_nodes = budget.layout_nodes.saturating_add(1);
        if budget.layout_nodes > MAX_LAYOUT_NODES {
            return too_complex();
        }
        if value.get("type").and_then(Value::as_str) == Some("split") {
            let split = value.get("split").and_then(Value::as_object).unwrap_or(value);
            for side in ["first", "second"] {
                if let Some(side) = split.get(side).and_then(Value::as_object) {
                    layouts.push((side, depth.saturating_add(1)));
                }
            }
        } else {
            let pane = value.get("pane").and_then(Value::as_object).unwrap_or(value);
            let ids = strings(pane.get("panelIds")).or_else(|| strings(pane.get("panel_ids")));
            if ids.is_some_and(|ids| ids.len() > MAX_PANELS_PER_WORKSPACE) {
                return too_complex();
            }
        }
    }
    Ok(())
}

/// Bounds the decoded nodes, and drops the values too big to bring: one long
/// `data:` page, a browser's saved state or a terminal's scrollback costs that
/// value, never the session it is in. Classic's file and its backup keep them.
pub fn trim_json(root: &mut Value, budget: &mut Budget) -> Result<(), Error> {
    let mut pending: Vec<(&mut Value, Option<&str>)> = Vec::with_capacity(64);
    pending.push((root, None));
    while let Some((value, key)) = pending.pop() {
        budget.json_nodes = budget.json_nodes.saturating_add(1);
        if budget.json_nodes > MAX_JSON_NODES {
            return too_complex();
        }
        if let Value::String(text) = value {
            if !budget.keeps(key, text.len()) {
                *value = Value::Null;
            }
            continue;
        }
        match value {
            Value::Object(object) => {
                object.retain(|name, _| name.len() <= MAX_METADATA_STRING_BYTES);
                if budget.json_nodes.saturating_add(pending.len()).saturating_add(object.len())
                    > MAX_JSON_NODES
                {
                    return too_complex();
                }
                pending.extend(object.iter_mut().map(|(name, value)| (value, Some(name.as_str()))));
            }
            Value::Array(array) => {
                if budget.json_nodes.saturating_add(pending.len()).saturating_add(array.len())
                    > MAX_JSON_NODES
                {
                    return too_complex();
                }
                pending.extend(array.iter_mut().map(|value| (value, key)));
            }
            _ => {}
        }
    }
    Ok(())
}

#[inline]
fn swar_has_zero_mask(word: u64) -> u64 {
    word.wrapping_sub(0x0101_0101_0101_0101) & !word & 0x8080_8080_8080_8080
}

#[inline]
fn swar_string_special_mask(word: u64) -> u64 {
    swar_has_zero_mask(word)
        | swar_has_zero_mask(word ^ 0x2222_2222_2222_2222)
        | swar_has_zero_mask(word ^ 0x5c5c_5c5c_5c5c_5c5c)
}

/// Rejects large token graphs before the parser builds anything. Classic
/// writes UTF-8 JSON; NUL-bearing input (UTF-16) is not taken here.
pub fn validate_encoded(bytes: &[u8], maximum: usize) -> Result<(), Error> {
    if bytes.len() > maximum {
        return Err(Error::TooLarge { actual: bytes.len(), maximum });
    }
    let is_separator = |byte: u8| matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | b',' | b':');
    let (mut index, mut depth, mut tokens) = (0usize, 0usize, 0usize);
    while let Some(&byte) = bytes.get(index) {
        match byte {
            0 => return Err(Error::NotASnapshot),
            b'"' => {
                tokens = tokens.saturating_add(1);
                if tokens > MAX_ENCODED_JSON_TOKENS {
                    return too_complex();
                }
                index = index.saturating_add(1);
                let mut closed = false;
                loop {
                    // Tight 8-byte SWAR loop with direct tzcnt jump to the first `"`, `\`, or NUL.
                    while let Some(chunk) = bytes.get(index..).and_then(|s| s.first_chunk::<8>()) {
                        let mask = swar_string_special_mask(u64::from_ne_bytes(*chunk));
                        if mask == 0 {
                            index = index.saturating_add(8);
                            continue;
                        }
                        #[cfg(target_endian = "little")]
                        {
                            index = index.saturating_add((mask.trailing_zeros() >> 3) as usize);
                        }
                        break;
                    }
                    let Some(&b) = bytes.get(index) else {
                        break;
                    };
                    match b {
                        b'"' => {
                            index = index.saturating_add(1);
                            closed = true;
                            break;
                        }
                        b'\\' => {
                            if index.saturating_add(1) >= bytes.len() {
                                return Err(Error::NotASnapshot);
                            }
                            index = index.saturating_add(2);
                        }
                        0 => return Err(Error::NotASnapshot),
                        _ => index = index.saturating_add(1),
                    }
                }
                if !closed {
                    return Err(Error::NotASnapshot);
                }
            }
            b'{' | b'[' => {
                tokens = tokens.saturating_add(1);
                depth = depth.saturating_add(1);
                if tokens > MAX_ENCODED_JSON_TOKENS || depth > MAX_JSON_DEPTH {
                    return too_complex();
                }
                index = index.saturating_add(1);
            }
            b'}' | b']' => {
                depth = depth.saturating_sub(1);
                index = index.saturating_add(1);
            }
            byte if is_separator(byte) => index = index.saturating_add(1),
            _ => {
                tokens = tokens.saturating_add(1);
                if tokens > MAX_ENCODED_JSON_TOKENS {
                    return too_complex();
                }
                let mut token_bytes = 0usize;
                while let Some(&byte) = bytes.get(index) {
                    if is_separator(byte) || matches!(byte, b'{' | b'}' | b'[' | b']') {
                        break;
                    }
                    if byte == 0 {
                        return Err(Error::NotASnapshot);
                    }
                    token_bytes = token_bytes.saturating_add(1);
                    index = index.saturating_add(1);
                    if token_bytes > MAX_METADATA_STRING_BYTES {
                        return too_complex();
                    }
                }
            }
        }
    }
    Ok(())
}

/// Reads one file that may be changing through one descriptor, never holding
/// more than `maximum` bytes plus the one that proves it was exceeded. None
/// when there is no file.
pub fn read_capped(path: &Path, maximum: usize) -> Result<Option<Vec<u8>>, Error> {
    let file = match std::fs::File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(Error::Io(error.to_string())),
    };
    let hint = file
        .metadata()
        .ok()
        .and_then(|meta| usize::try_from(meta.len()).ok())
        .map_or(0, |len| len.min(maximum).min(64 * 1024 * 1024));
    let mut data = Vec::with_capacity(hint.saturating_add(1));
    file.take((maximum as u64).saturating_add(1))
        .read_to_end(&mut data)
        .map_err(|error| Error::Io(error.to_string()))?;
    if data.len() > maximum {
        return Err(Error::TooLarge { actual: data.len(), maximum });
    }
    Ok(Some(data))
}

#[cfg(test)]
#[path = "limits_tests.rs"]
mod tests;

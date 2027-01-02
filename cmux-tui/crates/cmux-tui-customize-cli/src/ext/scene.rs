//! The text outline of a view's first scene: what `ext dev --once` and
//! `ext shot` show an author (or an agent) of what their script rendered,
//! without a window.
//!
//! A mount's scene arrives as op batches (`cmux-app-host/js/src/materialize.ts`:
//! `create`, `update`, `children`, `remove`, `root`). The outline applies them
//! and prints the tree from the root, one node per line, indented by depth:
//! the node type, then the props a person reads (`title`, `text`, `label`,
//! ...) and the `tint` and `icon` that say how it looks.

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::hash::{BuildHasherDefault, Hasher};

use serde_json::{Map, Value};

use super::Field as _;

/// Lines the outline prints at most; past it one line says how many more.
pub(super) const MAX_LINES: usize = 200;

/// Depth past which the outline stops descending (the runtime's own cap).
const MAX_DEPTH: usize = 64;

/// Props shown in quotes, in this order: the words on screen.
const WORDS: [&str; 7] = ["title", "text", "label", "subtitle", "message", "value", "placeholder"];

/// Props shown as `name=value`: how the node looks or acts.
const LOOKS: [&str; 6] = ["icon", "tint", "tone", "font", "style", "count"];

/// A quoted prop is cut to this many characters.
const MAX_WORDS: usize = 80;

/// 128 spaces for O(1) indentation slicing up to `MAX_DEPTH` (64 * 2 = 128).
const INDENT_SPACES: &str = "                                                                                                                                ";

/// Fast 64-bit FNV-1a hasher for internal `&str` scene node tables (zero SipHash overhead).
#[derive(Default)]
pub(super) struct FnvHasher(u64);

impl Hasher for FnvHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = if self.0 == 0 { 0xcbf2_9ce4_8422_2325 } else { self.0 };
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        self.0 = h;
    }
}

pub(super) type FnvBuildHasher = BuildHasherDefault<FnvHasher>;
pub(super) type FnvMap<K, V> = HashMap<K, V, FnvBuildHasher>;
pub(super) type FnvSet<T> = HashSet<T, FnvBuildHasher>;

pub(super) struct Node<'a> {
    pub kind: &'a str,
    base_props: Option<&'a Map<String, Value>>,
    overrides: Option<Vec<(&'a str, Option<&'a Value>)>>,
    pub children: Vec<&'a str>,
}

impl<'a> Node<'a> {
    /// Reads prop `key` with zero `serde_json::Map` cloning on `create`.
    #[inline]
    pub(super) fn prop(&self, key: &str) -> Option<&'a Value> {
        if let Some(overrides) = self.overrides.as_deref()
            && let Some((_, value)) = overrides.iter().find(|(k, _)| *k == key)
        {
            return *value;
        }
        self.base_props.and_then(|props| props.get(key))
    }

    #[inline]
    fn set_override(&mut self, key: &'a str, value: Option<&'a Value>) {
        let overrides = self.overrides.get_or_insert_with(Vec::new);
        if let Some((_, slot)) = overrides.iter_mut().find(|(k, _)| *k == key) {
            *slot = value;
        } else {
            overrides.push((key, value));
        }
    }
}

/// Fast O(N) check for whether `batches` name a root without materializing the node map.
pub(super) fn has_root(batches: &[&Value]) -> bool {
    for op in batches.iter().flat_map(|batch| batch.as_array().into_iter().flatten()) {
        if op.field("id").as_str().is_some() && op.field("op").as_str() == Some("root") {
            return true;
        }
    }
    false
}

/// The scene the op batches `batches` build: its root and its borrowed nodes.
pub(super) fn apply<'a>(batches: &[&'a Value]) -> (Option<&'a str>, FnvMap<&'a str, Node<'a>>) {
    let op_count: usize = batches.iter().filter_map(|b| b.as_array()).map(Vec::len).sum();
    let mut nodes: FnvMap<&'a str, Node<'a>> =
        FnvMap::with_capacity_and_hasher(op_count / 2, FnvBuildHasher::default());
    let mut root: Option<&'a str> = None;
    for op in batches.iter().flat_map(|batch| batch.as_array().into_iter().flatten()) {
        let Some(id) = op.field("id").as_str() else { continue };
        match op.field("op").as_str().unwrap_or("") {
            "create" => {
                let node = Node {
                    kind: op.field("type").as_str().unwrap_or("?"),
                    base_props: op.field("props").as_object(),
                    overrides: None,
                    children: Vec::new(),
                };
                nodes.insert(id, node);
            }
            "update" => {
                if let Some(node) = nodes.get_mut(id) {
                    for (key, value) in op.field("props").as_object().into_iter().flatten() {
                        if value.is_null() {
                            node.set_override(key.as_str(), None);
                        } else {
                            node.set_override(key.as_str(), Some(value));
                        }
                    }
                }
            }
            "children" => {
                if let Some(node) = nodes.get_mut(id) {
                    node.children.clear();
                    if let Some(items) = op.field("children").as_array() {
                        node.children.reserve(items.len());
                        node.children.extend(items.iter().filter_map(Value::as_str));
                    }
                }
            }
            "remove" => {
                nodes.remove(id);
            }
            "root" => root = Some(id),
            _ => {}
        }
    }
    (root, nodes)
}

/// Appends one `char` using exact `str::fmt::Debug` escaping (note `'` is not escaped inside `"..."`).
#[inline]
fn push_str_debug_char(out: &mut String, ch: char) {
    match ch {
        '\t' => out.push_str("\\t"),
        '\r' => out.push_str("\\r"),
        '\n' => out.push_str("\\n"),
        '\\' => out.push_str("\\\\"),
        '"' => out.push_str("\\\""),
        '\x20'..='\x7e' => out.push(ch),
        _ => {
            for esc in ch.escape_debug() {
                out.push(esc);
            }
        }
    }
}

/// Appends `text` with whitespace collapsed, truncated to `MAX_WORDS` chars (+ `…`), formatted
/// identically to `format!("{:?}", ...)` with zero intermediate heap allocations.
fn push_quoted_words(out: &mut String, raw: &str) {
    out.push('"');
    let mut emitted = 0usize;
    let mut truncated = false;
    let mut first_word = true;
    for word in raw.split_whitespace() {
        if !first_word {
            if emitted >= MAX_WORDS {
                truncated = true;
                break;
            }
            out.push(' ');
            emitted = emitted.saturating_add(1);
        }
        first_word = false;
        let bytes = word.as_bytes();
        let remaining = MAX_WORDS.saturating_sub(emitted);
        if bytes.len() <= remaining
            && bytes.iter().all(|&b| matches!(b, 0x20..=0x7e) && b != b'"' && b != b'\\')
        {
            out.push_str(word);
            emitted = emitted.saturating_add(bytes.len());
            continue;
        }
        for ch in word.chars() {
            if emitted >= MAX_WORDS {
                truncated = true;
                break;
            }
            push_str_debug_char(out, ch);
            emitted = emitted.saturating_add(1);
        }
        if truncated {
            break;
        }
    }
    if truncated {
        out.push('…');
    }
    out.push('"');
}

/// Appends one node's line (without indent) directly into `text`.
pub(super) fn line_into(node: &Node<'_>, text: &mut String) {
    text.push_str(node.kind);
    for key in WORDS {
        if let Some(words) = node.prop(key).and_then(Value::as_str) {
            text.push(' ');
            text.push_str(key);
            text.push('=');
            push_quoted_words(text, words);
        }
    }
    for key in LOOKS {
        match node.prop(key) {
            Some(Value::String(value)) => {
                text.push(' ');
                text.push_str(key);
                text.push('=');
                text.push_str(value);
            }
            Some(value @ (Value::Number(_) | Value::Bool(_))) => {
                let _ = write!(text, " {key}={value}");
            }
            _ => {}
        }
    }
}

/// One node's line, without its indent.
pub(super) fn line(node: &Node<'_>) -> String {
    let mut text = String::with_capacity(node.kind.len().saturating_add(32));
    line_into(node, &mut text);
    text
}

/// The outline of the scene `batches` build, one line per node from the
/// root, two spaces per level. Empty when the batches name no root.
pub(super) fn outline(batches: &[&Value]) -> Vec<String> {
    let (root, nodes) = apply(batches);
    let Some(root) = root else { return Vec::new() };
    let mut lines = Vec::with_capacity(nodes.len().min(MAX_LINES));
    let mut more = 0usize;
    let mut seen: FnvSet<&str> =
        FnvSet::with_capacity_and_hasher(nodes.len(), FnvBuildHasher::default());
    let mut stack: Vec<(&str, usize)> = Vec::with_capacity(32);
    stack.push((root, 0));
    while let Some((id, depth)) = stack.pop() {
        let Some(node) = nodes.get(id) else { continue };
        if !seen.insert(id) {
            continue;
        }
        if lines.len() >= MAX_LINES {
            more = more.saturating_add(1);
        } else {
            let indent_len = depth.saturating_mul(2);
            let mut row = String::with_capacity(
                indent_len.saturating_add(node.kind.len()).saturating_add(32),
            );
            if let Some(spaces) = INDENT_SPACES.get(..indent_len) {
                row.push_str(spaces);
            } else {
                for _ in 0..depth {
                    row.push_str("  ");
                }
            }
            line_into(node, &mut row);
            lines.push(row);
        }
        if depth < MAX_DEPTH {
            let next_depth = depth.saturating_add(1);
            stack.extend(node.children.iter().rev().map(|&child| (child, next_depth)));
        }
    }
    if more > 0 {
        lines.push(format!("… {more} more"));
    }
    lines
}

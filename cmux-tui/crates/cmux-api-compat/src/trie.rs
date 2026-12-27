//! The compiled form of a change chain: a trie keyed by JSON path tokens.
//!
//! A whole chain (one rule or ten thousand) folds into one trie, so a message
//! is rewritten in a single forward pass whatever the chain length. Each node
//! describes what happens to the members of the object (or the elements of the
//! array) at its path, in *input* coordinates:
//!
//! - `members`: specific input keys, each with its output name (`None` =
//!   deleted), its own sub-trie, and an optional default emitted when the key
//!   is absent from the input.
//! - `wild`: the sub-trie for every array element and every object member
//!   without a specific entry.
//! - `value_map`: composed leaf literal renames (`RenameValue`) applied
//!   directly without full JSON parsing on canonical values.
//! - `slow`: operations the trie cannot express in streaming form (type
//!   changes, moves across parents). A node with slow operations is
//!   materialized: its subtree is parsed, edited, and re-serialized. Every
//!   other byte of the message is copied as-is.

use std::borrow::Borrow;
use std::collections::{HashMap, HashSet};
use std::hash::{BuildHasher, Hash, Hasher};

use serde_json::Value;

use crate::change::{Conversion, Op, apply_op, apply_op_at, compose_map_value};
use crate::pointer::WILDCARD;

/// Fast non-cryptographic hasher for compiled schema lookup tables
/// (keys come exclusively from the static `Schema`, never untrusted runtime input).
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct FxBuildHasher;

impl BuildHasher for FxBuildHasher {
    type Hasher = FxHasher;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        FxHasher(0)
    }
}

pub(crate) struct FxHasher(u64);

const FX_K: u64 = 0x517c_c1b7_2722_0a95;

impl FxHasher {
    #[inline]
    fn add_word(&mut self, word: u64) {
        self.0 = (self.0.rotate_left(5) ^ word).wrapping_mul(FX_K);
    }
}

impl Hasher for FxHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut chunks = bytes.chunks_exact(8);
        for chunk in &mut chunks {
            if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
                self.add_word(u64::from_le_bytes(arr));
            }
        }
        let rem = chunks.remainder();
        if !rem.is_empty() {
            let mut tail = [0u8; 8];
            if let Some(dst) = tail.get_mut(..rem.len()) {
                dst.copy_from_slice(rem);
            }
            self.add_word(u64::from_le_bytes(tail));
        }
        self.add_word(bytes.len() as u64);
    }
}

/// Owned UTF-8 key that borrows as `&[u8]` with consistent byte-slice hashing,
/// avoiding UTF-8 re-validation on ASCII fast paths and avoiding table rebuilds
/// in `Node::finish`.
#[derive(Clone, Debug, Eq, PartialEq)]
struct ByteKey(String);

impl Borrow<[u8]> for ByteKey {
    #[inline]
    fn borrow(&self) -> &[u8] {
        self.0.as_bytes()
    }
}

impl Hash for ByteKey {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.0.as_bytes().hash(state);
    }
}

/// Compact 8-byte first-byte folded bitmap prefilter for fast negative membership checks.
#[derive(Clone, Copy, Debug, Default)]
struct KeyPrefilter(u64);

impl KeyPrefilter {
    #[inline]
    fn bit(key: &[u8]) -> u64 {
        match key.first() {
            Some(&b) => 1u64 << (b & 63),
            None => 1u64,
        }
    }

    #[inline]
    fn insert(&mut self, key: &[u8]) {
        self.0 |= Self::bit(key);
    }

    #[inline]
    fn might_contain(&self, key: &[u8]) -> bool {
        (self.0 & Self::bit(key)) != 0
    }
}

/// One pre-encoded entry in a leaf value-map (`RenameValue` chain).
#[derive(Clone, Debug)]
pub(crate) struct ValueMapEntry {
    pub(crate) from: Value,
    pub(crate) to: Value,
    pub(crate) from_json: Vec<u8>,
    pub(crate) to_json: Vec<u8>,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Node {
    pub(crate) members: Vec<Member>,
    by_input: HashMap<ByteKey, usize, FxBuildHasher>,
    by_output: HashMap<ByteKey, usize, FxBuildHasher>,
    input_filter: KeyPrefilter,
    pub(crate) wild: Option<Box<Node>>,
    pub(crate) slow: Vec<Op>,
    /// Indices into `slow` with distinct commutation signatures (compile-time only; cleared in `finish`).
    slow_sigs: Vec<usize>,
    /// Composed leaf `RenameValue` mappings (populated by `finish` when the node has no other ops).
    pub(crate) value_map: Vec<ValueMapEntry>,
    /// Input keys that are dropped and match no member.
    dropped: HashSet<ByteKey, FxBuildHasher>,
    dropped_filter: KeyPrefilter,
    /// Set by `finish`: some member carries a default.
    pub(crate) has_defaults: bool,
}

#[derive(Clone, Debug)]
pub(crate) struct Member {
    /// The input key this member matches; `None` for a pure insertion whose
    /// input key was renamed or deleted earlier in the chain.
    pub(crate) input: Option<String>,
    /// The output key; `None` means the member is dropped.
    pub(crate) output: Option<String>,
    pub(crate) node: Node,
    /// Emitted (already in output form) when the input lacks the member.
    pub(crate) default: Option<Value>,
    /// Set by `finish`: `"output":` as JSON bytes.
    pub(crate) output_json: Vec<u8>,
    /// Set by `finish`: `"output":<default>` as JSON bytes when `default` and `output` are both set.
    pub(crate) default_entry_json: Vec<u8>,
}

impl Member {
    fn new(input: Option<String>, output: Option<String>, node: Node) -> Self {
        Self {
            input,
            output,
            node,
            default: None,
            output_json: Vec::new(),
            default_entry_json: Vec::new(),
        }
    }
}

impl Node {
    /// True when the node changes nothing (its subtree can be copied raw).
    #[inline]
    pub(crate) fn is_identity(&self) -> bool {
        self.members.is_empty()
            && self.wild.is_none()
            && self.slow.is_empty()
            && self.value_map.is_empty()
            && self.dropped.is_empty()
    }

    /// True when this node has only leaf `value_map` rewrites (valid after `finish`).
    #[inline]
    pub(crate) fn is_value_map_only(&self) -> bool {
        !self.value_map.is_empty()
            && self.slow.is_empty()
            && self.members.is_empty()
            && self.wild.is_none()
            && self.dropped.is_empty()
    }

    /// True when input key `key` has an entry already (a member or a drop).
    fn touched(&self, key: &str) -> bool {
        let bytes = key.as_bytes();
        self.by_input.contains_key(bytes) || self.dropped.contains(bytes)
    }

    /// True when untouched input key `key` (as UTF-8 bytes) is dropped. Valid after `finish`.
    #[inline]
    pub(crate) fn drops_bytes(&self, key: &[u8]) -> bool {
        !self.dropped.is_empty()
            && self.dropped_filter.might_contain(key)
            && self.dropped.contains(key)
    }

    /// Adds one operation (in chain order) to the trie.
    pub(crate) fn apply(&mut self, op: Op) {
        self.apply_at(op, 0);
    }

    fn apply_at(&mut self, op: Op, depth: usize) {
        // Once a node is materialized, a later rule that touches what a
        // materializing rule touched runs on the value, in order. One that
        // commutes with all of them stays in the trie (which runs first).
        if !self.slow_sigs.is_empty()
            && self.slow_sigs.iter().any(|&idx| {
                self.slow.get(idx).is_some_and(|slow| !slow.commutes_with_at(&op, depth))
            })
        {
            self.push_slow(op.strip_prefix(depth));
            return;
        }
        match op.token_at(depth) {
            None => self.apply_local(op, depth),
            Some(token) if token == WILDCARD => {
                let next_depth = depth.saturating_add(1);
                if self.members.is_empty() {
                    self.wild.get_or_insert_default().apply_at(op, next_depth);
                } else {
                    for member in self.members.iter_mut().filter(|m| m.output.is_some()) {
                        member.node.apply_at(op.clone(), next_depth);
                        if let Some(default) = &mut member.default {
                            apply_op_at(default, &op, next_depth);
                        }
                    }
                    self.wild.get_or_insert_default().apply_at(op, next_depth);
                }
            }
            Some(token) => {
                let token = token.to_owned();
                let next_depth = depth.saturating_add(1);
                if let Some(index) = self.live_member(&token)
                    && let Some(member) = self.members.get_mut(index)
                {
                    if let Some(default) = &mut member.default {
                        apply_op_at(default, &op, next_depth);
                    }
                    member.node.apply_at(op, next_depth);
                }
            }
        }
    }

    fn push_slow(&mut self, op: Op) {
        if let Op::Convert { ref path, conv: Conversion::MapValue { ref from, ref to } } = op
            && path.is_empty()
        {
            if let Some(Op::MapValues { path: prev_path, entries }) = self.slow.last_mut()
                && prev_path.is_empty()
            {
                compose_map_value(entries, from.clone(), to.clone());
                if entries.is_empty() {
                    let popped = self.slow.len().saturating_sub(1);
                    self.slow.pop();
                    if self.slow_sigs.last().copied() == Some(popped) {
                        self.slow_sigs.pop();
                    }
                }
                return;
            }
            if from == to {
                return;
            }
            let folded =
                Op::MapValues { path: Vec::new(), entries: vec![(from.clone(), to.clone())] };
            self.push_slow_raw(folded);
            return;
        }
        self.push_slow_raw(op);
    }

    fn push_slow_raw(&mut self, op: Op) {
        let is_new_sig = !self
            .slow_sigs
            .iter()
            .any(|&idx| self.slow.get(idx).is_some_and(|s| s.same_commutation_sig(&op)));
        let idx = self.slow.len();
        self.slow.push(op);
        if is_new_sig {
            self.slow_sigs.push(idx);
        }
    }

    /// The member that currently produces output key `key`, created as a
    /// pass-through when the input key has not been touched yet. `None` when
    /// `key` cannot appear in the output (renamed away or deleted).
    fn live_member(&mut self, key: &str) -> Option<usize> {
        if let Some(&index) = self.by_output.get(key.as_bytes()) {
            return Some(index);
        }
        if self.touched(key) {
            return None;
        }
        Some(self.push_member(Member::new(
            Some(key.to_owned()),
            Some(key.to_owned()),
            self.wild_clone(),
        )))
    }

    fn wild_clone(&self) -> Node {
        self.wild.as_deref().cloned().unwrap_or_default()
    }

    fn push_member(&mut self, member: Member) -> usize {
        let index = self.members.len();
        if let Some(input) = &member.input {
            self.by_input.insert(ByteKey(input.clone()), index);
        }
        if let Some(output) = &member.output {
            self.by_output.insert(ByteKey(output.clone()), index);
        }
        self.members.push(member);
        index
    }

    fn apply_local(&mut self, op: Op, depth: usize) {
        match op {
            Op::Rename { from, to, .. } => {
                if from == to {
                    return;
                }
                let source = if let Some(index) = self.by_output.remove(from.as_bytes()) {
                    Some(index)
                } else if !self.touched(&from) {
                    Some(self.push_member(Member::new(Some(from), None, self.wild_clone())))
                } else {
                    None
                };
                // The rename replaces its target: what produced `to` so far is dropped.
                self.drop_output(to.clone());
                if let Some(index) = source
                    && let Some(member) = self.members.get_mut(index)
                {
                    member.output = Some(to.clone());
                    self.by_output.insert(ByteKey(to), index);
                }
            }
            Op::Delete { key, .. } => self.drop_output(key),
            Op::Insert { key, value, .. } => {
                if let Some(&index) = self.by_output.get(key.as_bytes()) {
                    if let Some(member) = self.members.get_mut(index)
                        && member.input.is_some()
                        && member.default.is_none()
                    {
                        // A pure insertion is always present already; otherwise fill the gap.
                        member.default = Some(value);
                    }
                } else if self.touched(&key) {
                    let mut member = Member::new(None, Some(key), Node::default());
                    member.default = Some(value);
                    self.push_member(member);
                } else {
                    let mut member = Member::new(Some(key.clone()), Some(key), self.wild_clone());
                    member.default = Some(value);
                    self.push_member(member);
                }
            }
            Op::Convert { .. } | Op::MapValues { .. } | Op::Move { .. } => {
                self.push_slow(op.strip_prefix(depth));
            }
        }
    }

    /// Removes output key `key`: the member producing it is dropped, or an
    /// untouched input key of that name is deleted.
    fn drop_output(&mut self, key: String) {
        if let Some(index) = self.by_output.remove(key.as_bytes()) {
            if let Some(member) = self.members.get_mut(index) {
                member.output = None;
                member.default = None;
                member.node = Node::default();
            }
        } else if !self.touched(&key) {
            self.dropped.insert(ByteKey(key));
        }
    }

    /// Drops no-op entries, folds dropped members into `dropped`,
    /// promotes leaf `MapValues`, and precomputes output bytes.
    pub(crate) fn finish(&mut self) {
        if let Some(wild) = &mut self.wild {
            wild.finish();
            if wild.is_identity() {
                self.wild = None;
            }
        }
        let wild_is_none = self.wild.is_none();
        for member in &mut self.members {
            member.node.finish();
        }
        let before = self.members.len();
        let fold_dropped = before > LINEAR_LOOKUP_MAX;
        let needs_compact = self.members.iter().any(|m| {
            (fold_dropped && m.output.is_none())
                || (m.input.is_none() && m.output.is_none())
                || (wild_is_none
                    && m.input.is_some()
                    && m.output == m.input
                    && m.default.is_none()
                    && m.node.is_identity())
        });
        if needs_compact {
            let mut kept = Vec::with_capacity(before);
            for member in std::mem::take(&mut self.members) {
                // On wide nodes, fold dropped members (`output: None`) into `dropped`
                // so `members` stays small (inline SeenMask + linear lookup).
                if member.output.is_none() && (fold_dropped || member.input.is_none()) {
                    if let Some(input) = member.input {
                        self.dropped.insert(ByteKey(input));
                    }
                    continue;
                }
                // Drop no-op pass-through members when there is no wildcard sub-trie.
                if wild_is_none
                    && member.input.is_some()
                    && member.output == member.input
                    && member.default.is_none()
                    && member.node.is_identity()
                {
                    continue;
                }
                kept.push(member);
            }
            self.members = kept;
        }

        for member in &mut self.members {
            if let Some(output) = &member.output {
                let bytes = output.as_bytes();
                let mut buf = Vec::with_capacity(bytes.len().saturating_add(3));
                if bytes.iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\') {
                    buf.push(b'"');
                    buf.extend_from_slice(bytes);
                    buf.extend_from_slice(b"\":");
                } else {
                    let _ = serde_json::to_writer(&mut buf, output);
                    buf.push(b':');
                }
                member.output_json = buf;
                if let Some(default) = &member.default {
                    let mut entry = Vec::with_capacity(member.output_json.len().saturating_add(16));
                    entry.extend_from_slice(&member.output_json);
                    if serde_json::to_writer(&mut entry, default).is_ok() {
                        member.default_entry_json = entry;
                    }
                }
            }
        }
        self.has_defaults = self.members.iter().any(|m| m.default.is_some() && m.output.is_some());

        // Promote a pure leaf `MapValues` node to zero-parse `value_map`.
        if self.members.is_empty()
            && self.wild.is_none()
            && self.dropped.is_empty()
            && self.slow.len() == 1
            && matches!(self.slow.first(), Some(Op::MapValues { path, .. }) if path.is_empty())
            && let Some(Op::MapValues { entries, .. }) = self.slow.pop()
        {
            self.value_map = entries
                .into_iter()
                .filter_map(|(from, to)| {
                    let from_json = serde_json::to_vec(&from).ok()?;
                    let to_json = serde_json::to_vec(&to).ok()?;
                    Some(ValueMapEntry { from, to, from_json, to_json })
                })
                .collect();
        }

        // Clear compile-only structures and keep/refresh `by_input` only for wide nodes.
        self.by_output = HashMap::default();
        self.slow_sigs = Vec::new();
        self.input_filter = KeyPrefilter::default();
        if self.members.len() <= LINEAR_LOOKUP_MAX {
            self.by_input = HashMap::default();
        } else if self.members.len() != before {
            self.by_input.clear();
            for (index, member) in self.members.iter().enumerate() {
                if let Some(input) = &member.input {
                    self.input_filter.insert(input.as_bytes());
                    self.by_input.insert(ByteKey(input.clone()), index);
                }
            }
        } else {
            for member in &self.members {
                if let Some(input) = &member.input {
                    self.input_filter.insert(input.as_bytes());
                }
            }
        }

        self.dropped_filter = KeyPrefilter::default();
        for key in &self.dropped {
            self.dropped_filter.insert(key.0.as_bytes());
        }
    }

    /// Byte-slice lookup for input keys (no UTF-8 check required). Valid after `finish`.
    #[inline]
    pub(crate) fn lookup_bytes(&self, key: &[u8]) -> Option<usize> {
        if self.members.len() <= LINEAR_LOOKUP_MAX {
            self.members.iter().position(|m| m.input.as_deref().map(str::as_bytes) == Some(key))
        } else if self.input_filter.might_contain(key) {
            self.by_input.get(key).copied()
        } else {
            None
        }
    }

    /// Applies this node to a parsed value (used for materialized subtrees).
    pub(crate) fn apply_value(&self, value: &mut Value) {
        match value {
            Value::Object(map)
                if !self.members.is_empty() || self.wild.is_some() || !self.dropped.is_empty() =>
            {
                let old = std::mem::take(map);
                let mut seen = SeenMask::new(self.members.len());
                for (key, mut inner) in old {
                    let key_bytes = key.as_bytes();
                    match self.lookup_bytes(key_bytes) {
                        Some(index) => {
                            seen.set(index);
                            if let Some(member) = self.members.get(index)
                                && let Some(output) = &member.output
                            {
                                member.node.apply_value(&mut inner);
                                map.insert(output.clone(), inner);
                            }
                        }
                        None if self.drops_bytes(key_bytes) => {}
                        None => {
                            if let Some(wild) = &self.wild {
                                wild.apply_value(&mut inner);
                            }
                            map.insert(key, inner);
                        }
                    }
                }
                if self.has_defaults {
                    for (index, member) in self.members.iter().enumerate() {
                        if !seen.get(index)
                            && let (Some(output), Some(default)) = (&member.output, &member.default)
                        {
                            map.insert(output.clone(), default.clone());
                        }
                    }
                }
            }
            Value::Array(items) => {
                if let Some(wild) = &self.wild {
                    for item in items {
                        wild.apply_value(item);
                    }
                }
            }
            _ => {}
        }
        if !self.value_map.is_empty() {
            for entry in &self.value_map {
                if *value == entry.from {
                    *value = entry.to.clone();
                    break;
                }
            }
        }
        for op in &self.slow {
            apply_op(value, op);
        }
    }

    /// Number of trie nodes (for diagnostics and benches).
    pub(crate) fn size(&self) -> usize {
        1usize
            .saturating_add(self.wild.as_ref().map_or(0, |w| w.size()))
            .saturating_add(self.members.iter().map(|m| m.node.size()).sum::<usize>())
    }
}

const LINEAR_LOOKUP_MAX: usize = 8;

/// Compact seen-member bitset: inline `u64` for up to 64 members (zero heap allocation),
/// spilling to `Vec<u64>` only on wider trie nodes.
pub(crate) enum SeenMask {
    Small(u64),
    Large(Vec<u64>),
}

impl SeenMask {
    #[inline]
    pub(crate) fn new(len: usize) -> Self {
        if len <= 64 { Self::Small(0) } else { Self::Large(vec![0; len.div_ceil(64)]) }
    }

    #[inline]
    pub(crate) fn set(&mut self, index: usize) {
        match self {
            Self::Small(bits) => {
                if index < 64 {
                    *bits |= 1u64 << index;
                }
            }
            Self::Large(words) => {
                if let Some(word) = words.get_mut(index >> 6) {
                    *word |= 1u64 << (index & 63);
                }
            }
        }
    }

    #[inline]
    pub(crate) fn get(&self, index: usize) -> bool {
        match self {
            Self::Small(bits) => index < 64 && (*bits & (1u64 << index)) != 0,
            Self::Large(words) => {
                words.get(index >> 6).is_some_and(|w| (*w & (1u64 << (index & 63))) != 0)
            }
        }
    }
}

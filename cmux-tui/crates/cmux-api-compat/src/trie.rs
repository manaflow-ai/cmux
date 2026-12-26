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
//! - `slow`: operations the trie cannot express in streaming form (type
//!   changes, moves across parents). A node with slow operations is
//!   materialized: its subtree is parsed, edited, and re-serialized. Every
//!   other byte of the message is copied as-is.

use std::collections::{HashMap, HashSet};

use serde_json::Value;

use crate::change::{Head, Op, apply_op};
use crate::pointer::WILDCARD;

#[derive(Clone, Debug, Default)]
pub(crate) struct Node {
    pub(crate) members: Vec<Member>,
    by_input: HashMap<String, usize>,
    by_output: HashMap<String, usize>,
    pub(crate) wild: Option<Box<Node>>,
    pub(crate) slow: Vec<Op>,
    /// Input keys that are dropped and match no member (rename targets and
    /// deletions of untouched keys). A set, not members, so a long rename
    /// chain stays one member.
    pub(crate) dropped: HashSet<String>,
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
    pub(crate) fn is_identity(&self) -> bool {
        self.members.is_empty()
            && self.wild.is_none()
            && self.slow.is_empty()
            && self.dropped.is_empty()
    }

    /// True when input key `key` has an entry already (a member or a drop).
    fn touched(&self, key: &str) -> bool {
        self.by_input.contains_key(key) || self.dropped.contains(key)
    }

    /// True when untouched input key `key` is dropped. Valid after `finish`.
    #[inline]
    pub(crate) fn drops(&self, key: &str) -> bool {
        !self.dropped.is_empty() && self.dropped.contains(key)
    }

    /// Adds one operation (in chain order) to the trie.
    pub(crate) fn apply(&mut self, op: Op) {
        // Once a node is materialized, a later rule that touches what a
        // materializing rule touched runs on the value, in order. One that
        // commutes with all of them stays in the trie (which runs first).
        if self.slow.iter().any(|slow| !slow.commutes_with(&op)) {
            self.slow.push(op);
            return;
        }
        match op.head() {
            Head::Local => self.apply_local(op),
            Head::Descend { token, rest } => {
                if token == WILDCARD {
                    self.wild.get_or_insert_default().apply(rest.clone());
                    for member in self.members.iter_mut().filter(|m| m.output.is_some()) {
                        member.node.apply(rest.clone());
                        if let Some(default) = &mut member.default {
                            apply_op(default, &rest);
                        }
                    }
                } else {
                    let token = token.to_owned();
                    if let Some(index) = self.live_member(&token) {
                        let member = &mut self.members[index];
                        if let Some(default) = &mut member.default {
                            apply_op(default, &rest);
                        }
                        member.node.apply(rest);
                    }
                }
            }
        }
    }

    /// The member that currently produces output key `key`, created as a
    /// pass-through when the input key has not been touched yet. `None` when
    /// `key` cannot appear in the output (renamed away or deleted).
    fn live_member(&mut self, key: &str) -> Option<usize> {
        if let Some(&index) = self.by_output.get(key) {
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
            self.by_input.insert(input.clone(), index);
        }
        if let Some(output) = &member.output {
            self.by_output.insert(output.clone(), index);
        }
        self.members.push(member);
        index
    }

    fn apply_local(&mut self, op: Op) {
        match op {
            Op::Rename { from, to, .. } => {
                if from == to {
                    return;
                }
                let source = if let Some(index) = self.by_output.remove(&from) {
                    Some(index)
                } else if !self.touched(&from) {
                    Some(self.push_member(Member::new(Some(from), None, self.wild_clone())))
                } else {
                    None
                };
                // The rename replaces its target: what produced `to` so far is dropped.
                self.drop_output(to.clone());
                if let Some(index) = source {
                    self.members[index].output = Some(to.clone());
                    self.by_output.insert(to, index);
                }
            }
            Op::Delete { key, .. } => self.drop_output(key),
            Op::Insert { key, value, .. } => {
                if let Some(&index) = self.by_output.get(&key) {
                    let member = &mut self.members[index];
                    // A pure insertion is always present already; otherwise fill the gap.
                    if member.input.is_some() && member.default.is_none() {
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
            Op::Convert { .. } | Op::Move { .. } => self.slow.push(op),
        }
    }

    /// Removes output key `key`: the member producing it is dropped, or an
    /// untouched input key of that name is deleted.
    fn drop_output(&mut self, key: String) {
        if let Some(index) = self.by_output.remove(&key) {
            if let Some(member) = self.members.get_mut(index) {
                member.output = None;
                member.default = None;
                member.node = Node::default();
            }
        } else if !self.touched(&key) {
            self.dropped.insert(key);
        }
    }

    /// Drops no-op entries and precomputes output bytes. Run once after the
    /// whole chain is applied.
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
        self.members.retain(|m| {
            !(wild_is_none
                && m.input.is_some()
                && m.output == m.input
                && m.default.is_none()
                && m.node.is_identity())
        });
        if self.members.len() != before {
            self.by_input.clear();
            self.by_output.clear();
            for (index, member) in self.members.iter().enumerate() {
                if let Some(input) = &member.input {
                    self.by_input.insert(input.clone(), index);
                }
                if let Some(output) = &member.output {
                    self.by_output.insert(output.clone(), index);
                }
            }
        }
        for member in &mut self.members {
            if let Some(output) = &member.output {
                let mut buf = Vec::with_capacity(output.len() + 3);
                let _ = serde_json::to_writer(&mut buf, output);
                buf.push(b':');
                member.output_json = buf;
                if let Some(default) = &member.default {
                    let mut entry = Vec::with_capacity(member.output_json.len() + 16);
                    entry.extend_from_slice(&member.output_json);
                    if serde_json::to_writer(&mut entry, default).is_ok() {
                        member.default_entry_json = entry;
                    }
                }
            }
        }
        self.has_defaults = self.members.iter().any(|m| m.default.is_some() && m.output.is_some());
        // Lookups on small nodes scan `members`; only big nodes keep the map.
        if self.members.len() <= LINEAR_LOOKUP_MAX {
            self.by_input = HashMap::new();
        }
        self.by_output = HashMap::new();
    }

    /// The member for input key `key`, if any. Valid after `finish`.
    #[inline]
    pub(crate) fn lookup(&self, key: &str) -> Option<usize> {
        if self.members.len() <= LINEAR_LOOKUP_MAX {
            self.members.iter().position(|m| m.input.as_deref() == Some(key))
        } else {
            self.by_input.get(key).copied()
        }
    }

    /// Byte-slice lookup for ASCII unescaped keys on small nodes without `str::from_utf8`.
    #[inline]
    pub(crate) fn lookup_bytes(&self, key: &[u8]) -> Option<usize> {
        if self.members.len() <= LINEAR_LOOKUP_MAX {
            self.members.iter().position(|m| m.input.as_deref().map(str::as_bytes) == Some(key))
        } else {
            std::str::from_utf8(key).ok().and_then(|s| self.by_input.get(s).copied())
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
                    match self.lookup(&key) {
                        Some(index) => {
                            seen.set(index);
                            if let Some(member) = self.members.get(index)
                                && let Some(output) = &member.output
                            {
                                member.node.apply_value(&mut inner);
                                map.insert(output.clone(), inner);
                            }
                        }
                        None if self.drops(&key) => {}
                        None => {
                            if let Some(wild) = &self.wild {
                                wild.apply_value(&mut inner);
                            }
                            map.insert(key, inner);
                        }
                    }
                }
                for (index, member) in self.members.iter().enumerate() {
                    if !seen.get(index)
                        && let (Some(output), Some(default)) = (&member.output, &member.default)
                    {
                        map.insert(output.clone(), default.clone());
                    }
                }
            }
            Value::Array(items) => {
                if let Some(wild) = &self.wild {
                    items.iter_mut().for_each(|item| wild.apply_value(item));
                }
            }
            _ => {}
        }
        for op in &self.slow {
            apply_op(value, op);
        }
    }

    /// Number of trie nodes (for diagnostics and benches).
    pub(crate) fn size(&self) -> usize {
        1 + self.wild.as_ref().map_or(0, |w| w.size())
            + self.members.iter().map(|m| m.node.size()).sum::<usize>()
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
                if let Some(word) = words.get_mut(index / 64) {
                    *word |= 1u64 << (index % 64);
                }
            }
        }
    }

    #[inline]
    pub(crate) fn get(&self, index: usize) -> bool {
        match self {
            Self::Small(bits) => index < 64 && (*bits & (1u64 << index)) != 0,
            Self::Large(words) => {
                words.get(index / 64).is_some_and(|w| (*w & (1u64 << (index % 64))) != 0)
            }
        }
    }
}

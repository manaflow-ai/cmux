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
//! - `slow`: operations the trie cannot express as pure rename/add/delete
//!   (type changes, value maps, moves across parents). Consecutive leaf
//!   conversions and oscillating moves are algebraically fused at compile time.
//!   Pure leaf conversions stream directly without building a `Value` DOM, and
//!   object-local slow ops touching specific keys only materialize those keys
//!   while streaming every other member untouched.

use std::collections::hash_map::RandomState;
use std::collections::{HashMap, HashSet};
use std::hash::BuildHasher;

use serde_json::Value;

use crate::change::{
    LeafConv, Op, TopKeys, apply_op, apply_op_at, encode_json_key_colon, fuse_leaf_conv,
};
use crate::pointer::WILDCARD;

/// One operation stored in `Node::slow`, preserving exact execution order.
#[derive(Clone, Debug)]
pub(crate) enum SlowOp {
    Op(Op),
    LeafConv(Vec<LeafConv>),
}

impl SlowOp {
    fn commutes_with_at(&self, other: &Op, other_depth: usize) -> bool {
        match self {
            Self::Op(op) => op.commutes_with_at(other, other_depth),
            // A local conversion acts on path `[]`, which overlaps every path.
            Self::LeafConv(_) => false,
        }
    }

    pub(crate) fn apply(&self, value: &mut Value) {
        match self {
            Self::Op(op) => apply_op(value, op),
            Self::LeafConv(convs) => {
                for conv in convs {
                    conv.apply(value);
                }
            }
        }
    }
}

/// Classification of an input object key against a finished [`Node`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum KeyAction {
    Member(usize),
    Drop,
    Pass,
}

const SLOT_EMPTY: u32 = u32::MAX;
const SLOT_DROP: u32 = u32::MAX - 1;
const LINEAR_LOOKUP_MAX: usize = 8;

#[derive(Clone, Debug)]
pub(crate) struct KeyEntry {
    action: u32,
    key: Box<[u8]>,
}

/// Unified, zero-SipHash key dispatch table built in [`Node::finish`].
///
/// Large tables store a dense Structure-of-Arrays `u16` fingerprint vector
/// (`tags`, 2 bytes per slot; `0` = empty, `1..=65535` = non-zero hash tag)
/// separate from `entries` so misses resolve within a single 64-byte cache line
/// without touching `Box<[u8]>` payloads.
#[derive(Clone, Debug, Default)]
pub(crate) enum KeyLookup {
    #[default]
    Empty,
    Single {
        key: Box<[u8]>,
        action: KeyAction,
    },
    Small(Vec<(Box<[u8]>, u32)>),
    Table {
        seed: u64,
        mask: usize,
        tags: Vec<u16>,
        entries: Vec<KeyEntry>,
    },
}

#[inline]
fn fast_hash(seed: u64, bytes: &[u8]) -> u64 {
    let mut h = seed ^ (bytes.len() as u64);
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let w = u64::from_le_bytes(arr);
            h = (h.rotate_left(5) ^ w).wrapping_mul(0x517c_c1b7_2722_0a95);
        }
    }
    let rem = chunks.remainder();
    if !rem.is_empty() {
        let mut w = 0u64;
        for (shift, &b) in rem.iter().enumerate() {
            w |= u64::from(b) << (shift * 8);
        }
        h = (h.rotate_left(5) ^ w).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
    h ^ (h >> 33)
}

impl KeyLookup {
    #[inline]
    pub(crate) fn is_empty(&self) -> bool {
        matches!(self, Self::Empty)
    }

    fn build(entries: Vec<(Box<[u8]>, u32)>) -> Self {
        match entries.len() {
            0 => Self::Empty,
            1 => {
                let mut iter = entries.into_iter();
                if let Some((key, raw)) = iter.next() {
                    let action = if raw == SLOT_DROP {
                        KeyAction::Drop
                    } else {
                        KeyAction::Member(raw as usize)
                    };
                    Self::Single { key, action }
                } else {
                    Self::Empty
                }
            }
            n if n <= LINEAR_LOOKUP_MAX => Self::Small(entries),
            n => {
                let cap = (n * 2).next_power_of_two().max(16);
                let mask = cap - 1;
                let seed = RandomState::new().hash_one(0x9e37_79b9_7f4a_7c15u64);
                let mut tags = vec![0u16; cap];
                let mut slots = vec![KeyEntry { action: SLOT_EMPTY, key: Box::new([]) }; cap];
                for (key, action) in entries {
                    let hash = fast_hash(seed, &key);
                    let tag = ((hash >> 48) as u16) | 1;
                    let mut idx = (hash as usize) & mask;
                    loop {
                        if let Some(t) = tags.get_mut(idx)
                            && *t == 0
                        {
                            *t = tag;
                            if let Some(slot) = slots.get_mut(idx) {
                                slot.action = action;
                                slot.key = key;
                            }
                            break;
                        }
                        idx = (idx + 1) & mask;
                    }
                }
                Self::Table { seed, mask, tags, entries: slots }
            }
        }
    }

    #[inline]
    pub(crate) fn classify(&self, key: &[u8]) -> KeyAction {
        match self {
            Self::Empty => KeyAction::Pass,
            Self::Single { key: expected, action } => {
                if expected.as_ref() == key {
                    *action
                } else {
                    KeyAction::Pass
                }
            }
            Self::Small(entries) => {
                for (k, raw) in entries {
                    if k.as_ref() == key {
                        return if *raw == SLOT_DROP {
                            KeyAction::Drop
                        } else {
                            KeyAction::Member(*raw as usize)
                        };
                    }
                }
                KeyAction::Pass
            }
            Self::Table { seed, mask, tags, entries } => {
                let hash = fast_hash(*seed, key);
                let tag = ((hash >> 48) as u16) | 1;
                let mut idx = (hash as usize) & *mask;
                loop {
                    let Some(&slot_tag) = tags.get(idx) else {
                        return KeyAction::Pass;
                    };
                    if slot_tag == 0 {
                        return KeyAction::Pass;
                    }
                    if slot_tag == tag
                        && let Some(entry) = entries.get(idx)
                        && entry.key.as_ref() == key
                    {
                        return if entry.action == SLOT_DROP {
                            KeyAction::Drop
                        } else {
                            KeyAction::Member(entry.action as usize)
                        };
                    }
                    idx = (idx + 1) & *mask;
                }
            }
        }
    }
}

/// Top-level keys touched by `Node::slow` when every slow op only touches
/// specific non-wildcard keys of an object.
#[derive(Clone, Debug)]
pub(crate) struct PartialSlow {
    keys: KeyLookup,
}

impl PartialSlow {
    #[inline]
    pub(crate) fn contains(&self, key: &[u8]) -> bool {
        !matches!(self.keys.classify(key), KeyAction::Pass)
    }
}

/// Execution strategy selected by [`Node::finish`].
#[derive(Clone, Debug, Default)]
pub(crate) enum ExecMode {
    /// No slow ops: pure forward streaming.
    #[default]
    Stream,
    /// Pure leaf conversion(s) with no object/array child rules.
    LeafConv,
    /// Object-local slow ops touching only specific top-level keys: untouched
    /// members stream verbatim while only `slow_keys` are parsed into a small map.
    PartialObject(PartialSlow),
    /// General fallback: parse the whole subtree into `serde_json::Value`.
    FullMaterialize,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Node {
    pub(crate) members: Vec<Member>,
    by_input: HashMap<String, usize>,
    by_output: HashMap<String, usize>,
    pub(crate) wild: Option<Box<Node>>,
    pub(crate) slow: Vec<SlowOp>,
    /// Input keys that are dropped and match no member (rename targets and
    /// deletions of untouched keys). A set, not members, so a long rename
    /// chain stays one member.
    dropped: HashSet<String>,
    /// Set by `finish`: unified lookup over `members` + `dropped`.
    pub(crate) lookup: KeyLookup,
    /// Set by `finish`: number of members at `0..default_count` carrying a default.
    pub(crate) default_count: usize,
    /// Set by `finish`: execution strategy for `stream.rs`.
    pub(crate) exec_mode: ExecMode,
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
    /// Set by `finish`: `"output":<default_json>` when `default` is `Some`.
    pub(crate) default_entry_json: Vec<u8>,
    /// Set by `finish`: true when `output` is touched by parent's `PartialSlow`.
    pub(crate) output_in_slow: bool,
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
            output_in_slow: false,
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
            && self.dropped.is_empty()
            && self.lookup.is_empty()
    }

    /// True when input key `key` has an entry already (a member or a drop).
    fn touched(&self, key: &str) -> bool {
        self.by_input.contains_key(key) || self.dropped.contains(key)
    }

    /// Adds one operation (in chain order) to the trie without cloning on descent.
    pub(crate) fn apply_at(&mut self, op: &Op, depth: usize) {
        // Once a node is materialized, a later rule that touches what a
        // materializing rule touched runs on the value, in order. One that
        // commutes with all of them stays in the trie (which runs first).
        if self.slow.iter().any(|slow| !slow.commutes_with_at(op, depth)) {
            self.push_slow(op, depth);
            return;
        }
        match op.head_at(depth) {
            None => self.apply_local(op, depth),
            Some(token) => {
                let next_depth = depth + 1;
                if token == WILDCARD {
                    self.wild.get_or_insert_default().apply_at(op, next_depth);
                    for member in self.members.iter_mut().filter(|m| m.output.is_some()) {
                        member.node.apply_at(op, next_depth);
                        if let Some(default) = &mut member.default {
                            apply_op_at(default, op, next_depth);
                        }
                    }
                } else if let Some(index) = self.live_member(token)
                    && let Some(member) = self.members.get_mut(index)
                {
                    if let Some(default) = &mut member.default {
                        apply_op_at(default, op, next_depth);
                    }
                    member.node.apply_at(op, next_depth);
                }
            }
        }
    }

    /// Pushes a slow op, applying algebraic reductions for adjacent leaf
    /// conversions and oscillating local moves.
    fn push_slow(&mut self, op: &Op, depth: usize) {
        if op.head_at(depth).is_none() {
            match op {
                Op::Convert { conv, .. } => {
                    if let Some(SlowOp::LeafConv(convs)) = self.slow.last_mut() {
                        fuse_leaf_conv(convs, conv.clone());
                        if convs.is_empty() {
                            self.slow.pop();
                        }
                    } else {
                        let mut convs = Vec::with_capacity(1);
                        fuse_leaf_conv(&mut convs, conv.clone());
                        if !convs.is_empty() {
                            self.slow.push(SlowOp::LeafConv(convs));
                        }
                    }
                    return;
                }
                Op::Move { from, to, .. } => {
                    // Rule 1: `Move(A->B); Move(A->B)` is idempotent.
                    if let Some(SlowOp::Op(Op::Move { lca, from: f, to: t })) = self.slow.last()
                        && lca.is_empty()
                        && f == from
                        && t == to
                    {
                        return;
                    }
                    // Rule 2: 3-step oscillation when `A.len() == 1`:
                    // `[Move(A->B), Move(B->A)] + Move(A->B) == [Move(A->B)]`
                    // because `parent(A)` is the root object itself (already exists).
                    if from.len() == 1
                        && self.slow.len() >= 2
                        && let Some(
                            [
                                SlowOp::Op(Op::Move { lca: l1, from: f1, to: t1 }),
                                SlowOp::Op(Op::Move { lca: l2, from: f2, to: t2 }),
                            ],
                        ) = self.slow.get(self.slow.len() - 2..)
                        && l1.is_empty()
                        && l2.is_empty()
                        && f1 == from
                        && t1 == to
                        && f2 == to
                        && t2 == from
                    {
                        self.slow.pop();
                        return;
                    }
                    // Rule 3: 4-step oscillation for any non-prefix `A, B`:
                    // `[Move(A->B), Move(B->A), Move(A->B)] + Move(B->A) == [Move(A->B), Move(B->A)]`
                    // because both `parent(A)` and `parent(B)` are already built after 2 steps.
                    if self.slow.len() >= 3
                        && let Some(
                            [
                                SlowOp::Op(Op::Move { lca: l1, from: f1, to: t1 }),
                                SlowOp::Op(Op::Move { lca: l2, from: f2, to: t2 }),
                                SlowOp::Op(Op::Move { lca: l3, from: f3, to: t3 }),
                            ],
                        ) = self.slow.get(self.slow.len() - 3..)
                        && l1.is_empty()
                        && l2.is_empty()
                        && l3.is_empty()
                        && f1 == to
                        && t1 == from
                        && f2 == from
                        && t2 == to
                        && f3 == to
                        && t3 == from
                    {
                        self.slow.pop();
                        return;
                    }
                }
                _ => {}
            }
        }
        self.slow.push(SlowOp::Op(op.sliced(depth)));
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

    fn apply_local(&mut self, op: &Op, depth: usize) {
        match op {
            Op::Rename { from, to, .. } => {
                if from == to {
                    return;
                }
                let source = if let Some(index) = self.by_output.remove(from) {
                    Some(index)
                } else if !self.touched(from) {
                    Some(self.push_member(Member::new(Some(from.clone()), None, self.wild_clone())))
                } else {
                    None
                };
                // The rename replaces its target: what produced `to` so far is dropped.
                self.drop_output(to);
                if let Some(index) = source
                    && let Some(member) = self.members.get_mut(index)
                {
                    member.output = Some(to.clone());
                    self.by_output.insert(to.clone(), index);
                }
            }
            Op::Delete { key, .. } => self.drop_output(key),
            Op::Insert { key, value, .. } => {
                if let Some(&index) = self.by_output.get(key) {
                    if let Some(member) = self.members.get_mut(index)
                        // A pure insertion is always present already; otherwise fill the gap.
                        && member.input.is_some()
                        && member.default.is_none()
                    {
                        member.default = Some(value.clone());
                    }
                } else if self.touched(key) {
                    let mut member = Member::new(None, Some(key.clone()), Node::default());
                    member.default = Some(value.clone());
                    self.push_member(member);
                } else {
                    let mut member =
                        Member::new(Some(key.clone()), Some(key.clone()), self.wild_clone());
                    member.default = Some(value.clone());
                    self.push_member(member);
                }
            }
            Op::Convert { .. } | Op::Move { .. } => self.push_slow(op, depth),
        }
    }

    /// Removes output key `key`: the member producing it is dropped, or an
    /// untouched input key of that name is deleted.
    fn drop_output(&mut self, key: &str) {
        if let Some(index) = self.by_output.remove(key) {
            if let Some(member) = self.members.get_mut(index) {
                member.output = None;
                member.default = None;
                member.node = Node::default();
            }
        } else if !self.touched(key) {
            self.dropped.insert(key.to_owned());
        }
    }

    /// Drops no-op entries, precomputes output/default bytes, and builds the
    /// fast key lookup table. Run once after the whole chain is applied.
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
        self.members.retain(|m| {
            !(wild_is_none
                && m.input.is_some()
                && m.output == m.input
                && m.default.is_none()
                && m.node.is_identity())
        });

        // Partition members so those with active defaults sit at `0..default_count`.
        let mut default_count = 0usize;
        for i in 0..self.members.len() {
            let has_default =
                self.members.get(i).is_some_and(|m| m.default.is_some() && m.output.is_some());
            if has_default {
                self.members.swap(default_count, i);
                default_count += 1;
            }
        }
        self.default_count = default_count;

        for slow_op in &mut self.slow {
            if let SlowOp::LeafConv(convs) = slow_op {
                for conv in convs {
                    conv.finish();
                }
            }
        }

        // Precompute output key bytes and combined `"key":<default>` bytes.
        for member in &mut self.members {
            if let Some(output) = &member.output {
                member.output_json = encode_json_key_colon(output);
                if let Some(default) = &member.default {
                    let mut entry = member.output_json.clone();
                    if serde_json::to_writer(&mut entry, default).is_ok() {
                        member.default_entry_json = entry;
                    }
                }
            }
        }

        // Build unified lookup over named input members + dropped keys.
        let mut entries: Vec<(Box<[u8]>, u32)> =
            Vec::with_capacity(self.members.len() + self.dropped.len());
        for (index, member) in self.members.iter().enumerate() {
            if let Some(input) = &member.input
                && let Ok(idx) = u32::try_from(index)
                && idx < SLOT_DROP
            {
                entries.push((input.as_bytes().into(), idx));
            }
        }
        for dropped in &self.dropped {
            entries.push((dropped.as_bytes().into(), SLOT_DROP));
        }
        self.lookup = KeyLookup::build(entries);

        // Release build-time HashMaps/HashSets.
        self.by_input = HashMap::new();
        self.by_output = HashMap::new();
        self.dropped = HashSet::new();

        // Pick execution mode for `stream.rs`.
        self.exec_mode = if self.slow.is_empty() {
            ExecMode::Stream
        } else if self.members.is_empty()
            && self.wild.is_none()
            && self.lookup.is_empty()
            && self.slow.iter().all(|s| matches!(s, SlowOp::LeafConv(_)))
        {
            ExecMode::LeafConv
        } else if let Some(partial) = self.build_partial_slow() {
            for member in &mut self.members {
                member.output_in_slow =
                    member.output.as_deref().is_some_and(|o| partial.contains(o.as_bytes()));
            }
            ExecMode::PartialObject(partial)
        } else {
            ExecMode::FullMaterialize
        };
    }

    fn build_partial_slow(&self) -> Option<PartialSlow> {
        let mut key_set: HashSet<&str> = HashSet::new();
        for slow_op in &self.slow {
            let SlowOp::Op(op) = slow_op else { return None };
            match op.top_level_keys()? {
                TopKeys::One(k) => {
                    key_set.insert(k);
                }
                TopKeys::Two(a, b) => {
                    key_set.insert(a);
                    key_set.insert(b);
                }
            }
        }
        let entries: Vec<(Box<[u8]>, u32)> =
            key_set.into_iter().map(|k| (k.as_bytes().into(), 0)).collect();
        Some(PartialSlow { keys: KeyLookup::build(entries) })
    }

    /// Classifies input key `key` against this finished node.
    #[inline]
    pub(crate) fn classify_key(&self, key: &[u8]) -> KeyAction {
        self.lookup.classify(key)
    }

    /// Applies this node to a parsed value (used for materialized subtrees).
    pub(crate) fn apply_value(&self, value: &mut Value) {
        match value {
            Value::Object(map)
                if !self.members.is_empty() || self.wild.is_some() || !self.lookup.is_empty() =>
            {
                let old = std::mem::take(map);
                let mut seen = vec![false; self.default_count];
                for (key, mut inner) in old {
                    match self.classify_key(key.as_bytes()) {
                        KeyAction::Member(index) => {
                            if let Some(flag) = seen.get_mut(index) {
                                *flag = true;
                            }
                            if let Some(member) = self.members.get(index)
                                && let Some(output) = &member.output
                            {
                                member.node.apply_value(&mut inner);
                                map.insert(output.clone(), inner);
                            }
                        }
                        KeyAction::Drop => {}
                        KeyAction::Pass => {
                            if let Some(wild) = &self.wild {
                                wild.apply_value(&mut inner);
                            }
                            map.insert(key, inner);
                        }
                    }
                }
                for (member, was_seen) in self.members.iter().take(self.default_count).zip(seen) {
                    if !was_seen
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
            op.apply(value);
        }
    }

    /// Number of trie nodes (for diagnostics and benches).
    pub(crate) fn size(&self) -> usize {
        1 + self.wild.as_ref().map_or(0, |w| w.size())
            + self.members.iter().map(|m| m.node.size()).sum::<usize>()
    }
}

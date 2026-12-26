//! Change rules (the schema author's view) and their compiled operations.
//!
//! Every [`Change`] describes one step from revision `r - 1` to revision `r`
//! ("upgrade"). Each change also has an exact inverse ("downgrade"), so one
//! rule list serves both an old peer talking to a new one and a new peer
//! talking to an old one.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::CompatError;
use crate::pointer::{self, WILDCARD};

/// One API change on a JSON pointer, written in upgrade direction.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    /// The member at `path` is now called `to` (same parent object). It
    /// replaces any member already called `to`.
    Rename { path: String, to: String },
    /// The value at `from` now lives at `path`. Missing parents of `path` are created.
    Move { from: String, path: String },
    /// A new member. Upgrading inserts `default` when the member is missing;
    /// downgrading removes it.
    Add { path: String, default: Value },
    /// A removed member. Upgrading deletes it; downgrading inserts `default`
    /// for old peers that still need it.
    Remove { path: String, default: Value },
    /// The value at `path` changed type.
    Retype { path: String, up: Conversion, down: Conversion },
    /// An enum value (or any literal) changed: `from` is now written `to`.
    RenameValue { path: String, from: Value, to: Value },
    /// A member's presence changed: when it is missing, insert `default`, but
    /// only in `direction`. `up` = the member became required (old writers
    /// omit it); `down` = it became optional (old readers still need it).
    Fill { path: String, default: Value, direction: Direction },
}

/// Which translation direction a [`Change::Fill`] acts in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Direction {
    /// Old to new only.
    Up,
    /// New to old only.
    Down,
    /// Both ways.
    Both,
}

/// A value conversion used by [`Change::Retype`].
///
/// A conversion whose input has the wrong type leaves the value unchanged.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Conversion {
    /// `12` -> `"12"`.
    NumberToString,
    /// `"12"` -> `12` (strings that are not JSON numbers stay strings).
    StringToNumber,
    /// `true` -> `1`.
    BoolToNumber,
    /// `0` -> `false`, any other number -> `true`.
    NumberToBool,
    /// `x` -> `[x]`.
    Wrap,
    /// `[x, ...]` -> `x`; `[]` -> `null`.
    Unwrap,
    /// `x` -> `{key: x}`.
    Nest { key: String },
    /// `{key: x, ...}` -> `x`.
    Unnest { key: String },
    /// `from` -> `to`; any other value is unchanged.
    MapValue { from: Value, to: Value },
}

impl Conversion {
    pub(crate) fn apply(&self, value: &mut Value) {
        match self {
            Self::NumberToString => {
                if let Value::Number(n) = value {
                    *value = Value::String(n.to_string());
                }
            }
            Self::StringToNumber => {
                if let Value::String(s) = value
                    && let Ok(n) = serde_json::from_str::<serde_json::Number>(s)
                {
                    *value = Value::Number(n);
                }
            }
            Self::BoolToNumber => {
                if let Value::Bool(b) = value {
                    *value = Value::from(u8::from(*b));
                }
            }
            Self::NumberToBool => {
                if let Value::Number(n) = value {
                    *value = Value::Bool(n.as_f64().is_some_and(|f| f != 0.0));
                }
            }
            Self::Wrap => *value = Value::Array(vec![value.take()]),
            Self::Unwrap => {
                if let Value::Array(items) = value {
                    *value = if items.is_empty() { Value::Null } else { items.swap_remove(0) };
                }
            }
            Self::Nest { key } => {
                let mut map = Map::new();
                map.insert(key.clone(), value.take());
                *value = Value::Object(map);
            }
            Self::Unnest { key } => {
                if let Value::Object(map) = value
                    && let Some(inner) = map.remove(key)
                {
                    *value = inner;
                }
            }
            Self::MapValue { from, to } => {
                if value == from {
                    *value = to.clone();
                }
            }
        }
    }
}

/// One entry of a folded piecewise literal value substitution (`MapValue` chain).
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ValueMapEntry {
    pub(crate) from: Value,
    pub(crate) to: Value,
    /// Pre-serialized JSON bytes of `from`, filled during `finish`.
    pub(crate) from_json: Vec<u8>,
    /// Pre-serialized JSON bytes of `to`, filled during `finish`.
    pub(crate) to_json: Vec<u8>,
}

/// A compiled, algebraically fused leaf value conversion.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum LeafConv {
    NumberToString,
    StringToNumber,
    BoolToNumber,
    NumberToBool,
    Wrap,
    Unwrap,
    Nest {
        key: String,
        prefix_json: Vec<u8>,
    },
    Unnest {
        key: String,
    },
    /// Piecewise literal substitution: at most one entry per distinct `from`,
    /// never containing fixed points (`from == to`).
    ValueMap(Vec<ValueMapEntry>),
}

impl LeafConv {
    pub(crate) fn apply(&self, value: &mut Value) {
        match self {
            Self::NumberToString => Conversion::NumberToString.apply(value),
            Self::StringToNumber => Conversion::StringToNumber.apply(value),
            Self::BoolToNumber => Conversion::BoolToNumber.apply(value),
            Self::NumberToBool => Conversion::NumberToBool.apply(value),
            Self::Wrap => Conversion::Wrap.apply(value),
            Self::Unwrap => Conversion::Unwrap.apply(value),
            Self::Nest { key, .. } => {
                let mut map = Map::new();
                map.insert(key.clone(), value.take());
                *value = Value::Object(map);
            }
            Self::Unnest { key } => {
                if let Value::Object(map) = value
                    && let Some(inner) = map.remove(key)
                {
                    *value = inner;
                }
            }
            Self::ValueMap(entries) => {
                for entry in entries {
                    if *value == entry.from {
                        *value = entry.to.clone();
                        return;
                    }
                }
            }
        }
    }

    pub(crate) fn finish(&mut self) {
        match self {
            Self::Nest { key, prefix_json } => {
                *prefix_json = encode_json_key_colon(key);
            }
            Self::ValueMap(entries) => {
                for entry in entries {
                    entry.from_json = serde_json::to_vec(&entry.from).unwrap_or_default();
                    entry.to_json = serde_json::to_vec(&entry.to).unwrap_or_default();
                }
            }
            _ => {}
        }
    }
}

/// Encodes `"key":` as JSON bytes, skipping `serde_json` for plain keys.
pub(crate) fn encode_json_key_colon(key: &str) -> Vec<u8> {
    let bytes = key.as_bytes();
    if bytes.iter().all(|&b| b >= 0x20 && b != b'"' && b != b'\\') {
        let mut out = Vec::with_capacity(bytes.len() + 3);
        out.push(b'"');
        out.extend_from_slice(bytes);
        out.extend_from_slice(b"\":");
        out
    } else {
        let mut out = serde_json::to_vec(key).unwrap_or_default();
        out.push(b':');
        out
    }
}

/// Fuses a `Conversion` onto the tail of a `LeafConv` pipeline.
///
/// Every reduction preserves exact semantics for all `serde_json::Value`s:
/// - `MapValue` chains collapse into one `ValueMap` with fixed points pruned.
/// - `NumberToString`, `StringToNumber`, `BoolToNumber`, `NumberToBool` are idempotent.
/// - `[NumberToString, StringToNumber] == [StringToNumber]` (all `serde_json::Number`
///   values round-trip cleanly through `to_string` -> `from_str::<Number>`).
/// - `[BoolToNumber, NumberToBool] == [NumberToBool]`.
/// - `[Wrap, Unwrap]` and `[Nest(k), Unnest(k)]` cancel to identity.
pub(crate) fn fuse_leaf_conv(stack: &mut Vec<LeafConv>, conv: Conversion) {
    match conv {
        Conversion::MapValue { from, to } => {
            if from == to {
                return;
            }
            if let Some(LeafConv::ValueMap(entries)) = stack.last_mut() {
                let mut from_is_key = false;
                for entry in entries.iter_mut() {
                    if entry.from == from {
                        from_is_key = true;
                    }
                    if entry.to == from {
                        entry.to = to.clone();
                    }
                }
                if !from_is_key {
                    entries.push(ValueMapEntry {
                        from,
                        to,
                        from_json: Vec::new(),
                        to_json: Vec::new(),
                    });
                }
                entries.retain(|e| e.from != e.to);
                if entries.is_empty() {
                    stack.pop();
                }
            } else {
                stack.push(LeafConv::ValueMap(vec![ValueMapEntry {
                    from,
                    to,
                    from_json: Vec::new(),
                    to_json: Vec::new(),
                }]));
            }
        }
        Conversion::NumberToString => {
            if !matches!(stack.last(), Some(LeafConv::NumberToString)) {
                stack.push(LeafConv::NumberToString);
            }
        }
        Conversion::StringToNumber => match stack.last() {
            Some(LeafConv::StringToNumber) => {}
            Some(LeafConv::NumberToString) => {
                stack.pop();
                if !matches!(stack.last(), Some(LeafConv::StringToNumber)) {
                    stack.push(LeafConv::StringToNumber);
                }
            }
            _ => stack.push(LeafConv::StringToNumber),
        },
        Conversion::BoolToNumber => {
            if !matches!(stack.last(), Some(LeafConv::BoolToNumber)) {
                stack.push(LeafConv::BoolToNumber);
            }
        }
        Conversion::NumberToBool => match stack.last() {
            Some(LeafConv::NumberToBool) => {}
            Some(LeafConv::BoolToNumber) => {
                stack.pop();
                if !matches!(stack.last(), Some(LeafConv::NumberToBool)) {
                    stack.push(LeafConv::NumberToBool);
                }
            }
            _ => stack.push(LeafConv::NumberToBool),
        },
        Conversion::Wrap => stack.push(LeafConv::Wrap),
        Conversion::Unwrap => {
            if matches!(stack.last(), Some(LeafConv::Wrap)) {
                stack.pop();
            } else {
                stack.push(LeafConv::Unwrap);
            }
        }
        Conversion::Nest { key } => stack.push(LeafConv::Nest { key, prefix_json: Vec::new() }),
        Conversion::Unnest { key } => {
            if matches!(stack.last(), Some(LeafConv::Nest { key: k, .. }) if *k == key) {
                stack.pop();
            } else {
                stack.push(LeafConv::Unnest { key });
            }
        }
    }
}

/// A compiled directional operation, ready to fold into the trie.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Op {
    Rename {
        parent: Vec<String>,
        from: String,
        to: String,
    },
    Delete {
        parent: Vec<String>,
        key: String,
    },
    Insert {
        parent: Vec<String>,
        key: String,
        value: Value,
    },
    Convert {
        path: Vec<String>,
        conv: Conversion,
    },
    /// A move whose ends do not share a parent; `lca` is their common prefix.
    Move {
        lca: Vec<String>,
        from: Vec<String>,
        to: Vec<String>,
    },
}

/// Borrowed token path for zero-allocation commutativity checks.
#[derive(Clone, Copy)]
enum PathRef<'a> {
    Slice(&'a [String]),
    Pair(&'a [String], &'a str),
    Concat(&'a [String], &'a [String]),
}

impl<'a> PathRef<'a> {
    #[inline]
    fn len(self) -> usize {
        match self {
            Self::Slice(a) => a.len(),
            Self::Pair(a, _) => a.len() + 1,
            Self::Concat(a, b) => a.len() + b.len(),
        }
    }

    #[inline]
    fn get(self, idx: usize) -> Option<&'a str> {
        match self {
            Self::Slice(a) => a.get(idx).map(String::as_str),
            Self::Pair(a, last) => {
                if idx < a.len() {
                    a.get(idx).map(String::as_str)
                } else if idx == a.len() {
                    Some(last)
                } else {
                    None
                }
            }
            Self::Concat(a, b) => {
                if idx < a.len() {
                    a.get(idx).map(String::as_str)
                } else {
                    b.get(idx - a.len()).map(String::as_str)
                }
            }
        }
    }
}

#[inline]
fn paths_overlap(a: PathRef<'_>, b: PathRef<'_>) -> bool {
    let n = a.len().min(b.len());
    for i in 0..n {
        let Some(x) = a.get(i) else { return false };
        let Some(y) = b.get(i) else { return false };
        if x != y && x != WILDCARD && y != WILDCARD {
            return false;
        }
    }
    true
}

/// The 1 or 2 specific top-level object keys an `Op` touches (never `*`, never root).
#[derive(Clone, Copy, Debug)]
pub(crate) enum TopKeys<'a> {
    One(&'a str),
    Two(&'a str, &'a str),
}

impl Op {
    /// Returns the next path token when descending at `depth`, or `None` if
    /// the op acts locally at `depth`.
    #[inline]
    pub(crate) fn head_at(&self, depth: usize) -> Option<&str> {
        match self {
            Self::Rename { parent, .. }
            | Self::Delete { parent, .. }
            | Self::Insert { parent, .. } => parent.get(depth).map(String::as_str),
            Self::Convert { path, .. } => path.get(depth).map(String::as_str),
            Self::Move { lca, .. } => lca.get(depth).map(String::as_str),
        }
    }

    /// Materializes a copy of this op relative to `depth`.
    pub(crate) fn sliced(&self, depth: usize) -> Self {
        match self {
            Self::Rename { parent, from, to } => Self::Rename {
                parent: parent.get(depth..).unwrap_or_default().to_vec(),
                from: from.clone(),
                to: to.clone(),
            },
            Self::Delete { parent, key } => Self::Delete {
                parent: parent.get(depth..).unwrap_or_default().to_vec(),
                key: key.clone(),
            },
            Self::Insert { parent, key, value } => Self::Insert {
                parent: parent.get(depth..).unwrap_or_default().to_vec(),
                key: key.clone(),
                value: value.clone(),
            },
            Self::Convert { path, conv } => Self::Convert {
                path: path.get(depth..).unwrap_or_default().to_vec(),
                conv: conv.clone(),
            },
            Self::Move { lca, from, to } => Self::Move {
                lca: lca.get(depth..).unwrap_or_default().to_vec(),
                from: from.clone(),
                to: to.clone(),
            },
        }
    }

    /// Top-level object keys this op can read or write, or `None` if it
    /// touches the node's own root value (`[]`) or a wildcard (`*`).
    pub(crate) fn top_level_keys(&self) -> Option<TopKeys<'_>> {
        match self {
            Self::Rename { parent, from, to } => match parent.first().map(String::as_str) {
                None => Some(TopKeys::Two(from.as_str(), to.as_str())),
                Some(WILDCARD) => None,
                Some(k) => Some(TopKeys::One(k)),
            },
            Self::Delete { parent, key } | Self::Insert { parent, key, .. } => {
                match parent.first().map(String::as_str) {
                    None => Some(TopKeys::One(key.as_str())),
                    Some(WILDCARD) => None,
                    Some(k) => Some(TopKeys::One(k)),
                }
            }
            Self::Convert { path, .. } => match path.first().map(String::as_str) {
                None | Some(WILDCARD) => None,
                Some(k) => Some(TopKeys::One(k)),
            },
            Self::Move { lca, from, to } => match lca.first().map(String::as_str) {
                None => {
                    let f = from.first().map(String::as_str)?;
                    let t = to.first().map(String::as_str)?;
                    if f == WILDCARD || t == WILDCARD { None } else { Some(TopKeys::Two(f, t)) }
                }
                Some(WILDCARD) => None,
                Some(k) => Some(TopKeys::One(k)),
            },
        }
    }

    /// Borrowed paths (relative to `depth`) this op reads or writes.
    #[inline]
    fn touched_at(&self, depth: usize) -> [PathRef<'_>; 2] {
        match self {
            Self::Rename { parent, from, to } => {
                let p = parent.get(depth..).unwrap_or_default();
                [PathRef::Pair(p, from.as_str()), PathRef::Pair(p, to.as_str())]
            }
            Self::Delete { parent, key } | Self::Insert { parent, key, .. } => {
                let p = PathRef::Pair(parent.get(depth..).unwrap_or_default(), key.as_str());
                [p, p]
            }
            Self::Convert { path, .. } => {
                let p = PathRef::Slice(path.get(depth..).unwrap_or_default());
                [p, p]
            }
            Self::Move { lca, from, to } => {
                let p = lca.get(depth..).unwrap_or_default();
                [PathRef::Concat(p, from.as_slice()), PathRef::Concat(p, to.as_slice())]
            }
        }
    }

    /// The parent path a move creates when it is missing (relative to `depth`),
    /// paired with the relative LCA length (the LCA itself must already exist
    /// for the move to run, so only strictly deeper parents are ever created).
    #[inline]
    fn created_parent_at(&self, depth: usize) -> Option<(usize, PathRef<'_>)> {
        match self {
            Self::Move { lca, to, .. } => {
                let lca_rel = lca.get(depth..).unwrap_or_default();
                let parents = to.len().checked_sub(1).and_then(|n| to.get(..n)).unwrap_or_default();
                Some((lca_rel.len(), PathRef::Concat(lca_rel, parents)))
            }
            _ => None,
        }
    }

    /// The path that must exist for this op to act (relative to `depth`).
    #[inline]
    fn needs_existing_at(&self, depth: usize) -> Option<PathRef<'_>> {
        match self {
            Self::Insert { parent, .. } => {
                Some(PathRef::Slice(parent.get(depth..).unwrap_or_default()))
            }
            Self::Convert { path, .. } => {
                Some(PathRef::Slice(path.get(depth..).unwrap_or_default()))
            }
            _ => None,
        }
    }

    /// True when applying `self` (at depth 0) and `other` (relative to `other_depth`)
    /// in either order gives the same result. Zero heap allocations.
    #[inline]
    pub(crate) fn commutes_with_at(&self, other: &Op, other_depth: usize) -> bool {
        let creates_for = |a: &Op, a_depth: usize, b: &Op, b_depth: usize| match (
            a.created_parent_at(a_depth),
            b.needs_existing_at(b_depth),
        ) {
            (Some((lca_len, created)), Some(needed)) => {
                needed.len() > lca_len
                    && needed.len() <= created.len()
                    && paths_overlap(needed, created)
            }
            _ => false,
        };
        if creates_for(self, 0, other, other_depth) || creates_for(other, other_depth, self, 0) {
            return false;
        }
        let ours = self.touched_at(0);
        let theirs = other.touched_at(other_depth);
        !ours.iter().any(|&p| theirs.iter().any(|&q| paths_overlap(p, q)))
    }
}

fn split_last(path: &str) -> Result<(Vec<String>, String), CompatError> {
    let mut tokens = pointer::parse(path)?;
    let Some(last) = tokens.pop() else {
        return Err(CompatError::InvalidChange(format!(
            "`{path}` must name a member, not the root"
        )));
    };
    if last == WILDCARD {
        return Err(CompatError::InvalidChange(format!(
            "`{path}` must end in a member name, not `*`"
        )));
    }
    Ok((tokens, last))
}

fn make_move(from: &str, to: &str) -> Result<Op, CompatError> {
    let from_tokens = pointer::parse(from)?;
    let to_tokens = pointer::parse(to)?;
    for (tokens, path) in [(&from_tokens, from), (&to_tokens, to)] {
        match tokens.last() {
            None => {
                return Err(CompatError::InvalidChange(format!("move end `{path}` is the root")));
            }
            Some(last) if last == WILDCARD => {
                return Err(CompatError::InvalidChange(format!("move end `{path}` ends in `*`")));
            }
            Some(_) => {}
        }
    }
    let common = from_tokens.iter().zip(&to_tokens).take_while(|(a, b)| a == b).count();
    if common == from_tokens.len() || common == to_tokens.len() {
        return Err(CompatError::InvalidChange(format!(
            "move `{from}` -> `{to}` nests one end in the other"
        )));
    }
    let lca = from_tokens.get(..common).unwrap_or_default().to_vec();
    let from_rel = from_tokens.get(common..).unwrap_or_default().to_vec();
    let to_rel = to_tokens.get(common..).unwrap_or_default().to_vec();
    if from_rel.iter().chain(&to_rel).any(|t| t == WILDCARD) {
        return Err(CompatError::InvalidChange(format!(
            "move `{from}` -> `{to}` has `*` below the shared prefix"
        )));
    }
    if let ([f], [t]) = (from_rel.as_slice(), to_rel.as_slice()) {
        return Ok(Op::Rename { parent: lca, from: f.clone(), to: t.clone() });
    }
    Ok(Op::Move { lca, from: from_rel, to: to_rel })
}

impl Change {
    /// The pointer this change is about (used by the coverage check).
    pub fn path(&self) -> &str {
        match self {
            Self::Rename { path, .. }
            | Self::Move { path, .. }
            | Self::Add { path, .. }
            | Self::Remove { path, .. }
            | Self::Retype { path, .. }
            | Self::RenameValue { path, .. }
            | Self::Fill { path, .. } => path,
        }
    }

    /// Compiles this change in upgrade (`up == true`) or downgrade direction.
    /// `None` when the change does nothing in that direction.
    pub(crate) fn to_op(&self, up: bool) -> Result<Option<Op>, CompatError> {
        if let Self::Fill { path, default, direction } = self {
            let (parent, key) = split_last(path)?;
            let acts = match direction {
                Direction::Up => up,
                Direction::Down => !up,
                Direction::Both => true,
            };
            return Ok(acts.then(|| Op::Insert { parent, key, value: default.clone() }));
        }
        self.to_op_both(up).map(Some)
    }

    fn to_op_both(&self, up: bool) -> Result<Op, CompatError> {
        match self {
            Self::Rename { path, to } => {
                let (parent, from) = split_last(path)?;
                if to == &from {
                    return Err(CompatError::InvalidChange(format!(
                        "rename of `{path}` to itself"
                    )));
                }
                if to == WILDCARD {
                    return Err(CompatError::InvalidChange(format!("rename of `{path}` to `*`")));
                }
                Ok(if up {
                    Op::Rename { parent, from, to: to.clone() }
                } else {
                    Op::Rename { parent, from: to.clone(), to: from }
                })
            }
            Self::Move { from, path } => {
                if up {
                    make_move(from, path)
                } else {
                    make_move(path, from)
                }
            }
            Self::Add { path, default } | Self::Remove { path, default } => {
                let (parent, key) = split_last(path)?;
                let inserts = matches!(self, Self::Add { .. }) == up;
                Ok(if inserts {
                    Op::Insert { parent, key, value: default.clone() }
                } else {
                    Op::Delete { parent, key }
                })
            }
            Self::Retype { path, up: u, down } => Ok(Op::Convert {
                path: pointer::parse(path)?,
                conv: if up { u.clone() } else { down.clone() },
            }),
            Self::RenameValue { path, from, to } => {
                let (from, to) = if up { (from, to) } else { (to, from) };
                Ok(Op::Convert {
                    path: pointer::parse(path)?,
                    conv: Conversion::MapValue { from: from.clone(), to: to.clone() },
                })
            }
            Self::Fill { .. } => {
                Err(CompatError::InvalidChange("a fill compiles in to_op, not here".to_string()))
            }
        }
    }
}

/// Reference semantics: applies one operation to a whole document. The
/// streaming rewriter must produce exactly this result; tests check it.
pub(crate) fn apply_op(value: &mut Value, op: &Op) {
    apply_op_at(value, op, 0);
}

/// Applies `op` relative to `depth` without cloning the op.
pub(crate) fn apply_op_at(value: &mut Value, op: &Op, depth: usize) {
    match op {
        // A rename replaces its target, even when the source is missing, so
        // the streaming trie never has to look ahead for the source.
        Op::Rename { parent, from, to } => {
            for_each_mut(value, parent.get(depth..).unwrap_or_default(), &mut |v| {
                if let Value::Object(map) = v
                    && from != to
                {
                    let moved = map.remove(from);
                    map.remove(to);
                    if let Some(inner) = moved {
                        map.insert(to.clone(), inner);
                    }
                }
            });
        }
        Op::Delete { parent, key } => {
            for_each_mut(value, parent.get(depth..).unwrap_or_default(), &mut |v| {
                if let Value::Object(map) = v {
                    map.remove(key);
                }
            });
        }
        Op::Insert { parent, key, value: default } => {
            for_each_mut(value, parent.get(depth..).unwrap_or_default(), &mut |v| {
                if let Value::Object(map) = v
                    && !map.contains_key(key)
                {
                    map.insert(key.clone(), default.clone());
                }
            });
        }
        Op::Convert { path, conv } => {
            for_each_mut(value, path.get(depth..).unwrap_or_default(), &mut |v| conv.apply(v));
        }
        Op::Move { lca, from, to } => {
            for_each_mut(value, lca.get(depth..).unwrap_or_default(), &mut |v| {
                move_within(v, from, to);
            });
        }
    }
}

fn for_each_mut(value: &mut Value, tokens: &[String], f: &mut dyn FnMut(&mut Value)) {
    let Some((token, rest)) = tokens.split_first() else {
        f(value);
        return;
    };
    if token == WILDCARD {
        match value {
            Value::Array(items) => items.iter_mut().for_each(|v| for_each_mut(v, rest, f)),
            Value::Object(map) => map.values_mut().for_each(|v| for_each_mut(v, rest, f)),
            _ => {}
        }
    } else if let Value::Object(map) = value
        && let Some(child) = map.get_mut(token)
    {
        for_each_mut(child, rest, f);
    }
}

fn move_within(value: &mut Value, from: &[String], to: &[String]) {
    let Some((dest_last, dest_parents)) = to.split_last() else { return };
    // Refuse before touching the source when the destination cannot be built.
    if !destination_buildable(value, dest_parents) {
        return;
    }
    let Some(taken) = take_at(value, from) else { return };
    let mut cursor = value;
    for token in dest_parents {
        let Value::Object(map) = cursor else { return };
        cursor = map.entry(token.clone()).or_insert_with(|| Value::Object(Map::new()));
    }
    if let Value::Object(map) = cursor {
        map.insert(dest_last.clone(), taken);
    }
}

/// True when every existing parent on the way is an object (missing ones get created).
fn destination_buildable(value: &Value, parents: &[String]) -> bool {
    let mut cursor = value;
    for token in parents {
        let Value::Object(map) = cursor else { return false };
        match map.get(token) {
            Some(next) => cursor = next,
            None => return true,
        }
    }
    cursor.is_object()
}

fn take_at(value: &mut Value, path: &[String]) -> Option<Value> {
    let (last, parents) = path.split_last()?;
    let mut cursor = value;
    for token in parents {
        cursor = cursor.as_object_mut()?.get_mut(token)?;
    }
    cursor.as_object_mut()?.remove(last)
}

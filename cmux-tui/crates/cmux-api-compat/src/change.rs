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

/// Fast path for non-negative decimal integer strings (`"0"` or `[1-9][0-9]{0,18}`).
/// Guaranteed identical to `serde_json::from_str::<serde_json::Number>`.
#[inline]
fn parse_fast_u64(s: &str) -> Option<u64> {
    let bytes = s.as_bytes();
    let &first = bytes.first()?;
    if bytes.len() == 1 {
        let d = first.wrapping_sub(b'0');
        return (d <= 9).then_some(u64::from(d));
    }
    if !(b'1'..=b'9').contains(&first) || bytes.len() > 19 {
        return None;
    }
    let mut acc = u64::from(first.wrapping_sub(b'0'));
    for &b in bytes.get(1..)? {
        let d = b.wrapping_sub(b'0');
        if d > 9 {
            return None;
        }
        acc = acc.wrapping_mul(10).wrapping_add(u64::from(d));
    }
    Some(acc)
}

#[inline]
fn format_fast_u64(mut n: u64) -> String {
    if n < 10
        && let Ok(d) = u8::try_from(n)
    {
        let mut s = String::with_capacity(1);
        s.push(char::from(b'0'.wrapping_add(d)));
        return s;
    }
    let mut buf = [0u8; 20];
    let mut idx = buf.len();
    while n > 0 {
        idx = idx.saturating_sub(1);
        if let Some(slot) = buf.get_mut(idx)
            && let Ok(d) = u8::try_from(n % 10)
        {
            *slot = b'0'.wrapping_add(d);
        }
        n /= 10;
    }
    match buf.get(idx..).and_then(|slice| std::str::from_utf8(slice).ok()) {
        Some(s) => s.to_owned(),
        None => String::new(),
    }
}

impl Conversion {
    pub(crate) fn apply(&self, value: &mut Value) {
        match self {
            Self::NumberToString => {
                if let Value::Number(n) = value {
                    let s =
                        if let Some(u) = n.as_u64() { format_fast_u64(u) } else { n.to_string() };
                    *value = Value::String(s);
                }
            }
            Self::StringToNumber => {
                if let Value::String(s) = value {
                    if let Some(u) = parse_fast_u64(s) {
                        *value = Value::Number(serde_json::Number::from(u));
                    } else if let Ok(n) = serde_json::from_str::<serde_json::Number>(s) {
                        *value = Value::Number(n);
                    }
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

/// Composes `from -> to` onto an existing simultaneous value-mapping table.
pub(crate) fn compose_map_value(entries: &mut Vec<(Value, Value)>, from: Value, to: Value) {
    if from == to {
        return;
    }
    let mut from_already_key = false;
    for (k, v) in entries.iter_mut() {
        if *k == from {
            from_already_key = true;
        }
        if *v == from {
            *v = to.clone();
        }
    }
    if !from_already_key {
        entries.push((from, to));
    }
    entries.retain(|(k, v)| k != v);
}

/// A compiled operation with parsed pointers.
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
    /// Composed simultaneous literal mappings at `path` (from adjacent `MapValue` ops).
    MapValues {
        path: Vec<String>,
        entries: Vec<(Value, Value)>,
    },
    /// A move whose ends do not share a parent; `lca` is their common prefix.
    Move {
        lca: Vec<String>,
        from: Vec<String>,
        to: Vec<String>,
    },
}

/// A borrowed path represented as `prefix` followed by `suffix` (zero allocation).
#[derive(Clone, Copy)]
struct PathRef<'a> {
    prefix: &'a [String],
    suffix: &'a [String],
}

impl<'a> PathRef<'a> {
    #[inline]
    fn len(self) -> usize {
        self.prefix.len().wrapping_add(self.suffix.len())
    }

    #[inline]
    fn iter(self) -> std::iter::Chain<std::slice::Iter<'a, String>, std::slice::Iter<'a, String>> {
        self.prefix.iter().chain(self.suffix.iter())
    }

    #[inline]
    fn overlaps(self, other: PathRef<'_>) -> bool {
        self.iter().zip(other.iter()).all(|(x, y)| x == y || x == WILDCARD || y == WILDCARD)
    }

    #[inline]
    fn eq_path(self, other: PathRef<'_>) -> bool {
        self.len() == other.len() && self.iter().zip(other.iter()).all(|(x, y)| x == y)
    }
}

/// The 1 or 2 specific top-level object keys an `Op` touches (never `*`, never root).
#[derive(Clone, Copy, Debug)]
pub(crate) enum TopKeys<'a> {
    One(&'a str),
    Two(&'a str, &'a str),
}

impl Op {
    /// Returns the next path token at `depth`, or `None` when the op acts locally.
    #[inline]
    pub(crate) fn token_at(&self, depth: usize) -> Option<&str> {
        let slice = match self {
            Self::Rename { parent, .. }
            | Self::Delete { parent, .. }
            | Self::Insert { parent, .. } => parent.as_slice(),
            Self::Convert { path, .. } | Self::MapValues { path, .. } => path.as_slice(),
            Self::Move { lca, .. } => lca.as_slice(),
        };
        slice.get(depth).map(String::as_str)
    }

    /// Strips the first `depth` path tokens so the op is relative to that trie node.
    pub(crate) fn strip_prefix(self, depth: usize) -> Self {
        if depth == 0 {
            return self;
        }
        match self {
            Self::Rename { parent, from, to } => {
                Self::Rename { parent: parent.get(depth..).unwrap_or_default().to_vec(), from, to }
            }
            Self::Delete { parent, key } => {
                Self::Delete { parent: parent.get(depth..).unwrap_or_default().to_vec(), key }
            }
            Self::Insert { parent, key, value } => Self::Insert {
                parent: parent.get(depth..).unwrap_or_default().to_vec(),
                key,
                value,
            },
            Self::Convert { path, conv } => {
                Self::Convert { path: path.get(depth..).unwrap_or_default().to_vec(), conv }
            }
            Self::MapValues { path, entries } => {
                Self::MapValues { path: path.get(depth..).unwrap_or_default().to_vec(), entries }
            }
            Self::Move { lca, from, to } => {
                Self::Move { lca: lca.get(depth..).unwrap_or_default().to_vec(), from, to }
            }
        }
    }

    /// The two paths (relative to `depth`) this op reads or writes, borrowed without allocation.
    #[inline]
    fn touched_at(&self, depth: usize) -> [PathRef<'_>; 2] {
        match self {
            Self::Rename { parent, from, to } => {
                let prefix = parent.get(depth..).unwrap_or_default();
                [
                    PathRef { prefix, suffix: std::slice::from_ref(from) },
                    PathRef { prefix, suffix: std::slice::from_ref(to) },
                ]
            }
            Self::Delete { parent, key } | Self::Insert { parent, key, .. } => {
                let prefix = parent.get(depth..).unwrap_or_default();
                let p = PathRef { prefix, suffix: std::slice::from_ref(key) };
                [p, p]
            }
            Self::Convert { path, .. } | Self::MapValues { path, .. } => {
                let p = PathRef { prefix: path.get(depth..).unwrap_or_default(), suffix: &[] };
                [p, p]
            }
            Self::Move { lca, from, to } => {
                let prefix = lca.get(depth..).unwrap_or_default();
                [
                    PathRef { prefix, suffix: from.as_slice() },
                    PathRef { prefix, suffix: to.as_slice() },
                ]
            }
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
            Self::Convert { path, .. } | Self::MapValues { path, .. } => {
                match path.first().map(String::as_str) {
                    None | Some(WILDCARD) => None,
                    Some(k) => Some(TopKeys::One(k)),
                }
            }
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

    /// The parent path a move creates when it is missing, relative to `depth`.
    #[inline]
    fn created_parent_at(&self, depth: usize) -> Option<PathRef<'_>> {
        match self {
            Self::Move { lca, to, .. } => {
                let (_, parents) = to.split_last()?;
                Some(PathRef { prefix: lca.get(depth..).unwrap_or_default(), suffix: parents })
            }
            _ => None,
        }
    }

    /// The path that must exist for this op to act, relative to `depth`.
    #[inline]
    fn needs_existing_at(&self, depth: usize) -> Option<PathRef<'_>> {
        match self {
            Self::Insert { parent, .. } => {
                Some(PathRef { prefix: parent.get(depth..).unwrap_or_default(), suffix: &[] })
            }
            Self::Convert { path, .. } | Self::MapValues { path, .. } => {
                Some(PathRef { prefix: path.get(depth..).unwrap_or_default(), suffix: &[] })
            }
            _ => None,
        }
    }

    /// True when applying `self` (relative to depth 0) and `other` (relative to `other_depth`)
    /// in either order gives the same result. Zero heap allocations.
    #[inline]
    pub(crate) fn commutes_with_at(&self, other: &Op, other_depth: usize) -> bool {
        let creates_for =
            |created: Option<PathRef<'_>>, needed: Option<PathRef<'_>>| match (created, needed) {
                (Some(c), Some(n)) => {
                    n.len() > c.prefix.len() && n.len() <= c.len() && n.overlaps(c)
                }
                _ => false,
            };
        if creates_for(self.created_parent_at(0), other.needs_existing_at(other_depth))
            || creates_for(other.created_parent_at(other_depth), self.needs_existing_at(0))
        {
            return false;
        }
        let ours = self.touched_at(0);
        let theirs = other.touched_at(other_depth);
        !(ours[0].overlaps(theirs[0])
            || ours[0].overlaps(theirs[1])
            || ours[1].overlaps(theirs[0])
            || ours[1].overlaps(theirs[1]))
    }

    /// True when two depth-0 slow ops have identical path commutation signatures.
    #[inline]
    pub(crate) fn same_commutation_sig(&self, other: &Op) -> bool {
        let a = self.touched_at(0);
        let b = other.touched_at(0);
        let opt_eq = |x: Option<PathRef<'_>>, y: Option<PathRef<'_>>| match (x, y) {
            (None, None) => true,
            (Some(px), Some(py)) => px.eq_path(py),
            _ => false,
        };
        a[0].eq_path(b[0])
            && a[1].eq_path(b[1])
            && opt_eq(self.created_parent_at(0), other.created_parent_at(0))
            && opt_eq(self.needs_existing_at(0), other.needs_existing_at(0))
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

/// Applies `op` assuming its outer `depth` path tokens have already been traversed.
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
        Op::MapValues { path, entries } => {
            for_each_mut(value, path.get(depth..).unwrap_or_default(), &mut |v| {
                for (from, to) in entries {
                    if v == from {
                        *v = to.clone();
                        break;
                    }
                }
            });
        }
        Op::Move { lca, from, to } => {
            for_each_mut(value, lca.get(depth..).unwrap_or_default(), &mut |v| {
                move_within(v, from, to);
            });
        }
    }
}

fn for_each_mut<F: FnMut(&mut Value)>(value: &mut Value, tokens: &[String], f: &mut F) {
    let Some((token, rest)) = tokens.split_first() else {
        f(value);
        return;
    };
    if token == WILDCARD {
        match value {
            Value::Array(items) => {
                for v in items {
                    for_each_mut(v, rest, f);
                }
            }
            Value::Object(map) => {
                for v in map.values_mut() {
                    for_each_mut(v, rest, f);
                }
            }
            _ => {}
        }
    } else if let Value::Object(map) = value
        && let Some(child) = map.get_mut(token)
    {
        for_each_mut(child, rest, f);
    }
}

fn move_within(value: &mut Value, from: &[String], to: &[String]) {
    let Some((last, parents)) = to.split_last() else { return };
    // Refuse before touching the source when the destination cannot be built.
    if !destination_buildable(value, parents) {
        return;
    }
    let Some(taken) = take_at(value, from) else { return };
    let mut cursor = value;
    for token in parents {
        let Value::Object(map) = cursor else { return };
        if !map.contains_key(token) {
            map.insert(token.clone(), Value::Object(Map::new()));
        }
        let Some(next) = map.get_mut(token) else { return };
        cursor = next;
    }
    if let Value::Object(map) = cursor {
        if let Some(slot) = map.get_mut(last) {
            *slot = taken;
        } else {
            map.insert(last.clone(), taken);
        }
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

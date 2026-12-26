//! The runtime: lazy per-(message, from, to) compilation, chain interning,
//! and broadcast translation.

use std::borrow::Cow;
use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};
use std::sync::{Arc, PoisonError, RwLock};

use serde_json::Value;

use crate::CompatError;
use crate::change::{Op, apply_op};
use crate::schema::Schema;
use crate::stream;
use crate::trie::Node;

/// Fast non-cryptographic hasher for internal schema/revision caches.
#[derive(Default)]
struct FxHasher(u64);

impl Hasher for FxHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = self.0;
        let mut chunks = bytes.chunks_exact(8);
        for chunk in &mut chunks {
            if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
                h = (h.rotate_left(5) ^ u64::from_le_bytes(arr))
                    .wrapping_mul(0x517c_c1b7_2722_0a95);
            }
        }
        for &b in chunks.remainder() {
            h = (h.rotate_left(5) ^ u64::from(b)).wrapping_mul(0x517c_c1b7_2722_0a95);
        }
        self.0 = h;
    }

    #[inline]
    fn write_u32(&mut self, i: u32) {
        self.0 = (self.0.rotate_left(5) ^ u64::from(i)).wrapping_mul(0x517c_c1b7_2722_0a95);
    }

    #[inline]
    fn write_usize(&mut self, i: usize) {
        self.0 = (self.0.rotate_left(5) ^ (i as u64)).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
}

type FxHashMap<K, V> = HashMap<K, V, BuildHasherDefault<FxHasher>>;

/// One step of a chain: a change (by global index) in one direction.
type Step = (u32, bool);

/// A compiled change chain for one message kind and one revision pair.
///
/// Built lazily the first time a message of that kind crosses that pair, then
/// cached. Equal chains share one `Program` (see [`Compat::program`]).
#[derive(Debug)]
pub struct Program {
    root: Node,
    ops: Vec<Op>,
}

impl Program {
    fn compile(ops: Vec<Op>) -> Self {
        let mut root = Node::default();
        for op in &ops {
            root.apply_at(op, 0);
        }
        root.finish();
        Self { root, ops }
    }

    /// True when the program never changes a message.
    #[inline]
    pub fn is_identity(&self) -> bool {
        self.root.is_identity()
    }

    /// Number of trie nodes the chain compiled into.
    pub fn trie_size(&self) -> usize {
        self.root.size()
    }

    /// Number of operations in the chain.
    pub fn chain_len(&self) -> usize {
        self.ops.len()
    }

    /// Rewrites one message. Borrows the input when nothing changes.
    pub fn rewrite<'a>(&self, input: &'a [u8]) -> Result<Cow<'a, [u8]>, CompatError> {
        if self.is_identity() {
            return Ok(Cow::Borrowed(input));
        }
        let mut out = Vec::with_capacity(input.len() + 64);
        stream::rewrite(&self.root, input, &mut out)?;
        Ok(Cow::Owned(out))
    }

    /// Rewrites one message into `out` (appending).
    pub fn rewrite_into(&self, input: &[u8], out: &mut Vec<u8>) -> Result<(), CompatError> {
        if self.is_identity() {
            out.extend_from_slice(input);
            return Ok(());
        }
        stream::rewrite(&self.root, input, out)
    }

    /// Reference result: applies the chain rule by rule to a parsed value.
    /// Slow; tests compare [`Program::rewrite`] against it.
    pub fn apply_reference(&self, value: &mut Value) {
        for op in &self.ops {
            apply_op(value, op);
        }
    }
}

struct Kind {
    /// `(rev, global change index)`, ascending by revision then order.
    changes: Vec<(u32, u32)>,
    cache: RwLock<FxHashMap<(u32, u32), Arc<Program>>>,
}

/// Translates messages between any two revisions of one protocol.
///
/// Thread-safe; share one `Compat` per process (inject it, no global).
pub struct Compat {
    schema: Schema,
    kinds: FxHashMap<String, Kind>,
    /// Global change list, indexed by `Step.0`.
    changes: Vec<crate::change::Change>,
    interned: RwLock<HashMap<Vec<Step>, Arc<Program>>>,
    identity: Arc<Program>,
}

impl Compat {
    /// Builds the runtime for a validated schema. Nothing is compiled yet.
    pub fn new(schema: Schema) -> Result<Self, CompatError> {
        schema.validate()?;
        let mut kinds: FxHashMap<String, Kind> = FxHashMap::default();
        let mut changes = Vec::new();
        for revision in &schema.revisions {
            for message_change in &revision.changes {
                let index = u32::try_from(changes.len()).map_err(|_| {
                    CompatError::InvalidSchema("more than 2^32 changes".to_string())
                })?;
                changes.push(message_change.change.clone());
                kinds
                    .entry(message_change.message.clone())
                    .or_insert_with(|| Kind { changes: Vec::new(), cache: RwLock::default() })
                    .changes
                    .push((revision.rev, index));
            }
        }
        Ok(Self {
            schema,
            kinds,
            changes,
            interned: RwLock::default(),
            identity: Arc::new(Program::compile(Vec::new())),
        })
    }

    /// The schema this runtime was built from.
    pub fn schema(&self) -> &Schema {
        &self.schema
    }

    /// The newest revision (what this build speaks natively).
    pub fn current(&self) -> u32 {
        self.schema.current()
    }

    /// True when this build can talk to a peer at `rev` (it knows every
    /// revision between them).
    #[inline]
    pub fn supports(&self, rev: u32) -> bool {
        (self.schema.base..=self.current()).contains(&rev)
    }

    /// The program that turns a `kind` message written at revision `from`
    /// into one a reader at revision `to` understands.
    ///
    /// Compiled on first use and cached per `(kind, from, to)`; programs for
    /// equal chains are interned, so two revision pairs with the same changes
    /// for `kind` return the same `Arc` (compare with `Arc::ptr_eq`).
    pub fn program(&self, kind: &str, from: u32, to: u32) -> Result<Arc<Program>, CompatError> {
        if !self.supports(from) {
            return Err(CompatError::UnsupportedRevision {
                rev: from,
                base: self.schema.base,
                current: self.current(),
            });
        }
        if from == to {
            return Ok(self.identity.clone());
        }
        if !self.supports(to) {
            return Err(CompatError::UnsupportedRevision {
                rev: to,
                base: self.schema.base,
                current: self.current(),
            });
        }
        let Some(entry) = self.kinds.get(kind) else {
            return Ok(self.identity.clone());
        };
        self.program_for_entry(entry, from, to)
    }

    fn program_for_entry(
        &self,
        entry: &Kind,
        from: u32,
        to: u32,
    ) -> Result<Arc<Program>, CompatError> {
        if let Some(program) =
            entry.cache.read().unwrap_or_else(PoisonError::into_inner).get(&(from, to))
        {
            return Ok(program.clone());
        }
        let steps = chain(&entry.changes, from, to);
        let program = if steps.is_empty() { self.identity.clone() } else { self.intern(steps)? };
        entry
            .cache
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .insert((from, to), program.clone());
        Ok(program)
    }

    fn intern(&self, steps: Vec<Step>) -> Result<Arc<Program>, CompatError> {
        if let Some(program) =
            self.interned.read().unwrap_or_else(PoisonError::into_inner).get(&steps)
        {
            return Ok(program.clone());
        }
        let mut ops = Vec::with_capacity(steps.len());
        for &(index, up) in &steps {
            if let Some(change) = self.changes.get(index as usize)
                && let Some(op) = change.to_op(up)?
            {
                ops.push(op);
            }
        }
        let program = Arc::new(Program::compile(ops));
        Ok(self
            .interned
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(steps)
            .or_insert(program)
            .clone())
    }

    /// Translates one message. Borrows the input when nothing changes.
    pub fn translate<'a>(
        &self,
        kind: &str,
        from: u32,
        to: u32,
        input: &'a [u8],
    ) -> Result<Cow<'a, [u8]>, CompatError> {
        if from == to {
            return Ok(Cow::Borrowed(input));
        }
        self.program(kind, from, to)?.rewrite(input)
    }

    /// Starts a broadcast of one message written at `from`: each distinct
    /// chain is translated once, however many peers share it.
    pub fn broadcast<'c, 'a>(
        &'c self,
        kind: &'c str,
        from: u32,
        input: &'a [u8],
    ) -> Broadcast<'c, 'a> {
        Broadcast {
            compat: self,
            entry: self.kinds.get(kind),
            from,
            input,
            by_rev: Vec::new(),
            done: Vec::new(),
            translations: 0,
        }
    }
}

/// The steps for `kind` between two revisions, in application order.
fn chain(changes: &[(u32, u32)], from: u32, to: u32) -> Vec<Step> {
    if from < to {
        let lo = changes.partition_point(|&(rev, _)| rev <= from);
        let hi = changes.partition_point(|&(rev, _)| rev <= to);
        changes.get(lo..hi).unwrap_or_default().iter().map(|&(_, index)| (index, true)).collect()
    } else {
        let lo = changes.partition_point(|&(rev, _)| rev <= to);
        let hi = changes.partition_point(|&(rev, _)| rev <= from);
        changes
            .get(lo..hi)
            .unwrap_or_default()
            .iter()
            .rev()
            .map(|&(_, index)| (index, false))
            .collect()
    }
}

/// One message on its way to many peers. See [`Compat::broadcast`].
pub struct Broadcast<'c, 'a> {
    compat: &'c Compat,
    entry: Option<&'c Kind>,
    from: u32,
    input: &'a [u8],
    by_rev: Vec<(u32, Arc<[u8]>)>,
    done: Vec<(Arc<Program>, Arc<[u8]>)>,
    translations: usize,
}

impl Broadcast<'_, '_> {
    /// The bytes for a peer at revision `to`.
    pub fn for_peer(&mut self, to: u32) -> Result<Arc<[u8]>, CompatError> {
        if let Some((_, bytes)) = self.by_rev.iter().find(|&&(rev, _)| rev == to) {
            return Ok(bytes.clone());
        }
        let program = if !self.compat.supports(self.from) {
            return Err(CompatError::UnsupportedRevision {
                rev: self.from,
                base: self.compat.schema.base,
                current: self.compat.current(),
            });
        } else if self.from == to {
            self.compat.identity.clone()
        } else if !self.compat.supports(to) {
            return Err(CompatError::UnsupportedRevision {
                rev: to,
                base: self.compat.schema.base,
                current: self.compat.current(),
            });
        } else if let Some(entry) = self.entry {
            self.compat.program_for_entry(entry, self.from, to)?
        } else {
            self.compat.identity.clone()
        };
        if let Some((_, bytes)) = self.done.iter().find(|(p, _)| Arc::ptr_eq(p, &program)) {
            self.by_rev.push((to, bytes.clone()));
            return Ok(bytes.clone());
        }
        let bytes: Arc<[u8]> = Arc::from(program.rewrite(self.input)?.as_ref());
        if !program.is_identity() {
            self.translations += 1;
        }
        self.done.push((program, bytes.clone()));
        self.by_rev.push((to, bytes.clone()));
        Ok(bytes)
    }

    /// How many rewrites ran so far (one per distinct non-identity chain).
    pub fn translations(&self) -> usize {
        self.translations
    }
}

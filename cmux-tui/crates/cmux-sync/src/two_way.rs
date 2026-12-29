//! Two-way folder sync between a Mac and a VM (or a laptop and a personal box) on the three-tree
//! rule ([`crate::three_tree`]), for herefs (cmuxterm-hq RFD 0007) and RFD 0140 section 5.
//!
//! One [`round`] takes three trees, each a map from path to content hash: **local** (the Mac's
//! folder now), **remote** (the VM's folder now) and **synced** (the revision both last agreed
//! on). It returns what to do on each side and the next synced tree. Applying the ops to both
//! sides leaves both folders equal to that tree, whichever order the edits came in:
//!
//! - one side changed: the change goes to the other side (a delete included);
//! - both reached the same content: only synced moves;
//! - both changed a text file differently: merged three-way against synced, written to both;
//! - the merge overlaps, or the file is not text: the remote's version stays at the path on both
//!   sides and the local's is kept beside it as `NAME.cmux-sync-conflict` (RFD 0007's name), on
//!   both sides, so nobody's edit is lost;
//! - one side deleted and the other edited: the edit is restored on the side that deleted it.
//!   A delete never wins over an edit.
//!
//! **The synced tree is a revision in the store, not a record on one machine.** RFD 0007 lists the
//! gap: a synced base kept only in one daemon's memory or state folder is gone after a restart or
//! on the other machine, and then every file looks changed on both sides. Here a [`Revision`] is
//! content-addressed (its id is the SHA-256 of its canonical bytes) and kept in a [`Store`] that
//! both sides read, with a head per folder pair. [`commit`] writes the revision before it moves
//! the head, so a crash between the two leaves the old head, and the next round from the old head
//! converges: whatever ops already landed read as "both sides the same" and only move synced.
//!
//! Pure: the caller hashes files, moves bytes, does the line merge ([`Content`]) and persists the
//! store's bytes.

use std::collections::BTreeMap;

use sha2::{Digest as _, Sha256};

use crate::three_tree::{self, Conflict, Decision, Resolution};

/// The suffix of a conflict's kept-aside copy (RFD 0007).
pub const CONFLICT_SUFFIX: &str = ".cmux-sync-conflict";

/// A folder as path to content hash.
pub type Tree = BTreeMap<String, String>;

/// One change to make on one side.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Op {
    /// Put the content with this hash at the path.
    Write { path: String, hash: String },
    /// Remove the path.
    Delete { path: String },
}

/// What the caller knows about content: which files are text, and the line merge.
pub trait Content {
    /// Whether the content with this hash is text (merged by line).
    fn is_text(&self, hash: &str) -> bool;
    /// Merges `local` and `remote` against `base` (`None` when both created the file). Returns the
    /// merged content's hash, stored so the caller can write it, or `None` when edits overlap.
    fn merge(&mut self, base: Option<&str>, local: &str, remote: &str) -> Option<String>;
}

/// One round's outcome.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Round {
    /// Ops for the local side (the Mac).
    pub local_ops: Vec<Op>,
    /// Ops for the remote side (the VM).
    pub remote_ops: Vec<Op>,
    /// The tree both sides hold after the ops: the next synced revision.
    pub synced: Tree,
    /// Paths both sides changed that merged cleanly by line.
    pub merged: Vec<String>,
    /// Paths that were a conflict: a conflict file was written beside them, or an edit was kept
    /// over a delete.
    pub conflicts: Vec<String>,
}

/// The name of `path`'s conflict copy that no tree uses yet: `NAME.cmux-sync-conflict`, then
/// `NAME.cmux-sync-conflict-2` and on.
fn conflict_name(path: &str, taken: impl Fn(&str) -> bool) -> String {
    let first = format!("{path}{CONFLICT_SUFFIX}");
    if !taken(&first) {
        return first;
    }
    let mut n: u64 = 2;
    loop {
        let name = format!("{first}-{n}");
        if !taken(&name) {
            return name;
        }
        n += 1;
    }
}

/// One sync round over the three trees.
pub fn round(synced: &Tree, local: &Tree, remote: &Tree, content: &mut impl Content) -> Round {
    let mut out = Round { synced: synced.clone(), ..Round::default() };
    // Writes to one path on both sides: only the side that does not already hold it gets an op.
    fn put(out: &mut Round, local: &Tree, remote: &Tree, path: &str, hash: &str) {
        if local.get(path).map(String::as_str) != Some(hash) {
            out.local_ops.push(Op::Write { path: path.to_owned(), hash: hash.to_owned() });
        }
        if remote.get(path).map(String::as_str) != Some(hash) {
            out.remote_ops.push(Op::Write { path: path.to_owned(), hash: hash.to_owned() });
        }
        out.synced.insert(path.to_owned(), hash.to_owned());
    }
    let decisions = three_tree::decide_tree(synced, local, remote);
    if !decisions.values().any(|d| matches!(d, Decision::Conflict(_))) {
        for (path, decision) in decisions {
            match decision {
                Decision::Nothing | Decision::Conflict(_) => {}
                Decision::Push(Some(hash)) => {
                    out.remote_ops.push(Op::Write { path: path.clone(), hash: hash.clone() });
                    out.synced.insert(path, hash);
                }
                Decision::Push(None) => {
                    out.synced.remove(&path);
                    out.remote_ops.push(Op::Delete { path });
                }
                Decision::Apply(Some(hash)) => {
                    out.local_ops.push(Op::Write { path: path.clone(), hash: hash.clone() });
                    out.synced.insert(path, hash);
                }
                Decision::Apply(None) => {
                    out.synced.remove(&path);
                    out.local_ops.push(Op::Delete { path });
                }
                Decision::RecordSynced(Some(hash)) => {
                    out.synced.insert(path, hash);
                }
                Decision::RecordSynced(None) => {
                    out.synced.remove(&path);
                }
            }
        }
        return out;
    }
    for (path, decision) in &decisions {
        match decision {
            Decision::Nothing => {}
            Decision::Push(Some(hash)) => {
                out.remote_ops.push(Op::Write { path: path.clone(), hash: hash.clone() });
                out.synced.insert(path.clone(), hash.clone());
            }
            Decision::Push(None) => {
                out.remote_ops.push(Op::Delete { path: path.clone() });
                out.synced.remove(path);
            }
            Decision::Apply(Some(hash)) => {
                out.local_ops.push(Op::Write { path: path.clone(), hash: hash.clone() });
                out.synced.insert(path.clone(), hash.clone());
            }
            Decision::Apply(None) => {
                out.local_ops.push(Op::Delete { path: path.clone() });
                out.synced.remove(path);
            }
            Decision::RecordSynced(Some(hash)) => {
                out.synced.insert(path.clone(), hash.clone());
            }
            Decision::RecordSynced(None) => {
                out.synced.remove(path);
            }
            Decision::Conflict(conflict) => {
                let text = match conflict {
                    Conflict::Content { local, remote } => {
                        content.is_text(local)
                            && content.is_text(remote)
                            && synced.get(path).is_none_or(|base| content.is_text(base))
                    }
                    _ => false,
                };
                // A conflict file: `keep` at the path, `aside` under the first unused conflict name.
                let conflict_file = |out: &mut Round, keep: &str, aside: &str| {
                    put(out, local, remote, path, keep);
                    let name = conflict_name(path, |name| {
                        local.contains_key(name)
                            || remote.contains_key(name)
                            || out.synced.contains_key(name)
                            || decisions.contains_key(name)
                    });
                    put(out, local, remote, &name, aside);
                };
                match three_tree::resolve(synced.get(path), conflict, text) {
                    Resolution::ThreeWay { base, local: l, remote: r } => {
                        match content.merge(base.as_deref(), &l, &r) {
                            Some(merged) => {
                                put(&mut out, local, remote, path, &merged);
                                out.merged.push(path.clone());
                                continue;
                            }
                            None => conflict_file(&mut out, &r, &l),
                        }
                    }
                    Resolution::ConflictFile { keep, aside } => {
                        conflict_file(&mut out, &keep, &aside);
                    }
                    Resolution::KeepEdit(hash) => put(&mut out, local, remote, path, &hash),
                }
                out.conflicts.push(path.clone());
            }
        }
    }
    out
}

/// Applies ops to a tree (a test or a dry run of one side).
pub fn apply(tree: &mut Tree, ops: &[Op]) {
    for op in ops {
        match op {
            Op::Write { path, hash } => {
                tree.insert(path.clone(), hash.clone());
            }
            Op::Delete { path } => {
                tree.remove(path);
            }
        }
    }
}

/// A synced tree as content-addressed bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Revision {
    pub tree: Tree,
}

const REVISION_MAGIC: &str = "cmux-sync-revision-v1\n";

/// Bytes that do not decode as a revision, or whose id is not their hash.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BadRevision(pub &'static str);

impl std::fmt::Display for BadRevision {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "bad sync revision: {}", self.0)
    }
}

impl std::error::Error for BadRevision {}

#[inline]
fn usize_decimal_len(mut n: usize) -> usize {
    let mut digits = 1usize;
    while n >= 10 {
        n /= 10;
        digits += 1;
    }
    digits
}

#[inline]
fn format_usize_buf(mut n: usize, buf: &mut [u8; 20]) -> &[u8] {
    let mut pos = buf.len();
    loop {
        pos -= 1;
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    buf.get(pos..).unwrap_or_default()
}

fn encode_tree(tree: &Tree) -> Vec<u8> {
    let mut cap = REVISION_MAGIC.len();
    for (path, hash) in tree {
        cap += usize_decimal_len(path.len()) + 1 + path.len();
        cap += usize_decimal_len(hash.len()) + 1 + hash.len();
    }
    let mut bytes = Vec::with_capacity(cap);
    bytes.extend_from_slice(REVISION_MAGIC.as_bytes());
    let mut num_buf = [0u8; 20];
    for (path, hash) in tree {
        for field in [path.as_str(), hash.as_str()] {
            bytes.extend_from_slice(format_usize_buf(field.len(), &mut num_buf));
            bytes.push(b':');
            bytes.extend_from_slice(field.as_bytes());
        }
    }
    bytes
}

#[inline]
fn parse_decimal_len(bytes: &[u8]) -> Option<(usize, bool)> {
    let (digits, has_plus) = match bytes.strip_prefix(b"+") {
        Some(rest) if !rest.is_empty() => (rest, true),
        _ => (bytes, false),
    };
    let &first = digits.first()?;
    if !first.is_ascii_digit() {
        return None;
    }
    let canonical = !has_plus && (digits.len() == 1 || first != b'0');
    let mut val = usize::from(first.wrapping_sub(b'0'));
    for &b in digits.get(1..).unwrap_or_default() {
        if !b.is_ascii_digit() {
            return None;
        }
        val = val.checked_mul(10)?.checked_add(usize::from(b.wrapping_sub(b'0')))?;
    }
    Some((val, canonical))
}

fn decode_tree_with_canonical(bytes: &[u8]) -> Result<(Tree, bool), BadRevision> {
    let mut rest = bytes.strip_prefix(REVISION_MAGIC.as_bytes()).ok_or(BadRevision("magic"))?;
    let mut canonical = true;
    let mut next_field = |canonical: &mut bool| -> Result<Option<&str>, BadRevision> {
        if rest.is_empty() {
            return Ok(None);
        }
        let colon = rest.iter().position(|&b| b == b':').ok_or(BadRevision("length"))?;
        let len_bytes = rest.get(..colon).ok_or(BadRevision("length"))?;
        let (len, is_canonical) = parse_decimal_len(len_bytes).ok_or(BadRevision("length"))?;
        if !is_canonical {
            *canonical = false;
        }
        let start = colon + 1;
        let end = start.checked_add(len).ok_or(BadRevision("truncated"))?;
        let body = rest.get(start..end).ok_or(BadRevision("truncated"))?;
        let text = std::str::from_utf8(body).map_err(|_| BadRevision("utf-8"))?;
        rest = rest.get(end..).ok_or(BadRevision("truncated"))?;
        Ok(Some(text))
    };
    let mut tree = Tree::new();
    let mut last: Option<&str> = None;
    while let Some(path) = next_field(&mut canonical)? {
        let hash = next_field(&mut canonical)?.ok_or(BadRevision("path without hash"))?;
        if last.is_some_and(|prev| prev >= path) {
            return Err(BadRevision("paths out of order"));
        }
        last = Some(path);
        tree.insert(path.to_owned(), hash.to_owned());
    }
    Ok((tree, canonical))
}

impl Revision {
    /// Canonical bytes: the magic line, then each path and hash length-prefixed, in path order, so
    /// any path (newlines included) round-trips and equal trees have equal bytes.
    pub fn encode(&self) -> Vec<u8> {
        encode_tree(&self.tree)
    }

    /// Reads canonical bytes back.
    pub fn decode(bytes: &[u8]) -> Result<Self, BadRevision> {
        let (tree, _) = decode_tree_with_canonical(bytes)?;
        Ok(Self { tree })
    }

    /// The revision's id: the SHA-256 of its canonical bytes, hex.
    pub fn id(&self) -> String {
        let mut hasher = Sha256::new();
        let mut buf = [0u8; 1024];
        let mut filled = 0usize;
        let flush = |hasher: &mut Sha256, buf: &[u8; 1024], filled: &mut usize| {
            if *filled > 0 {
                if let Some(slice) = buf.get(..*filled) {
                    hasher.update(slice);
                }
                *filled = 0;
            }
        };
        let write = |hasher: &mut Sha256, buf: &mut [u8; 1024], filled: &mut usize, data: &[u8]| {
            if data.len() > buf.len().saturating_sub(*filled) {
                flush(hasher, buf, filled);
                if data.len() >= buf.len() {
                    hasher.update(data);
                    return;
                }
            }
            let end = filled.saturating_add(data.len());
            if let Some(dst) = buf.get_mut(*filled..end) {
                dst.copy_from_slice(data);
                *filled = end;
            } else {
                hasher.update(data);
            }
        };
        write(&mut hasher, &mut buf, &mut filled, REVISION_MAGIC.as_bytes());
        let mut num_buf = [0u8; 20];
        for (path, hash) in &self.tree {
            for field in [path.as_str(), hash.as_str()] {
                write(
                    &mut hasher,
                    &mut buf,
                    &mut filled,
                    format_usize_buf(field.len(), &mut num_buf),
                );
                write(&mut hasher, &mut buf, &mut filled, b":");
                write(&mut hasher, &mut buf, &mut filled, field.as_bytes());
            }
        }
        flush(&mut hasher, &buf, &mut filled);
        hex(&hasher.finalize())
    }
}

#[inline]
const fn nibble_hex(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

fn hex(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(nibble_hex(b >> 4));
        out.push(nibble_hex(b & 0x0f));
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Where synced revisions live: content-addressed blobs plus one head per folder pair. Both sides
/// read the same store (the herefs store), so neither machine's restart loses the base.
pub trait Store {
    fn put(&mut self, id: &str, bytes: Vec<u8>);
    fn get(&self, id: &str) -> Option<Vec<u8>>;
    fn head(&self, pair: &str) -> Option<String>;
    fn set_head(&mut self, pair: &str, id: &str);
}

/// The synced tree for a folder pair: empty before the first sync. A head whose revision is
/// missing or does not hash to its id is an error, never an empty tree: an empty base would make
/// every file read as created on both sides.
pub fn load(store: &impl Store, pair: &str) -> Result<Tree, BadRevision> {
    let Some(id) = store.head(pair) else { return Ok(Tree::new()) };
    let bytes = store.get(&id).ok_or(BadRevision("head names a missing revision"))?;
    let (tree, canonical) = decode_tree_with_canonical(&bytes)?;
    let actual_id =
        if canonical { hex(&Sha256::digest(&bytes)) } else { Revision { tree: tree.clone() }.id() };
    if actual_id != id {
        return Err(BadRevision("revision does not hash to its id"));
    }
    Ok(tree)
}

/// Records `tree` as the pair's synced revision: the revision first, then the head, so a crash in
/// between leaves the old head pointing at a whole revision. Returns the id.
pub fn commit(store: &mut impl Store, pair: &str, tree: &Tree) -> String {
    let bytes = encode_tree(tree);
    let id = hex(&Sha256::digest(&bytes));
    store.put(&id, bytes);
    store.set_head(pair, &id);
    id
}

/// A store in memory (tests, and a host that persists the map itself).
#[derive(Clone, Debug, Default)]
pub struct MemStore {
    pub blobs: BTreeMap<String, Vec<u8>>,
    pub heads: BTreeMap<String, String>,
}

impl Store for MemStore {
    fn put(&mut self, id: &str, bytes: Vec<u8>) {
        self.blobs.insert(id.to_owned(), bytes);
    }
    fn get(&self, id: &str) -> Option<Vec<u8>> {
        self.blobs.get(id).cloned()
    }
    fn head(&self, pair: &str) -> Option<String> {
        self.heads.get(pair).cloned()
    }
    fn set_head(&mut self, pair: &str, id: &str) {
        self.heads.insert(pair.to_owned(), id.to_owned());
    }
}

#[cfg(test)]
mod decimal_len_tests {
    use super::*;

    #[test]
    fn parse_decimal_len_matches_usize_from_str_and_canonical_flag() {
        for raw in [
            b"".as_slice(),
            b"+",
            b"0",
            b"00",
            b"05",
            b"+5",
            b"42",
            b"123456",
            b"-1",
            b"12a",
            b"999999999999999999999999999999",
        ] {
            let expected = std::str::from_utf8(raw).ok().and_then(|s| s.parse::<usize>().ok());
            let expected_canon =
                raw == b"0" || raw.first().is_some_and(|b| (b'1'..=b'9').contains(b));
            let got = parse_decimal_len(raw);
            assert_eq!(got.map(|(v, _)| v), expected, "value mismatch for {raw:?}");
            if let Some((_, canon)) = got {
                assert_eq!(canon, expected_canon, "canonical mismatch for {raw:?}");
            }
        }
    }

    #[test]
    fn revision_id_matches_sha256_of_encode_across_buffer_boundaries() {
        let check = |label: &str, tree: Tree| {
            let rev = Revision { tree };
            let encoded = rev.encode();
            let digest = Sha256::digest(&encoded);
            let mut expected = String::with_capacity(64);
            for byte in digest {
                use std::fmt::Write as _;
                let _ = write!(&mut expected, "{byte:02x}");
            }
            assert_eq!(
                rev.id(),
                expected,
                "Revision::id() mismatch for {label} (encoded len {})",
                encoded.len()
            );
        };

        // 1. Empty tree
        check("empty", BTreeMap::new());

        // 2. Exact 1024-byte buffer fill (and +/- 1 byte boundaries)
        for target_len in [1023usize, 1024, 1025] {
            let mut hash_len = None;
            for digits in [3usize, 4] {
                let candidate = target_len
                    .saturating_sub(REVISION_MAGIC.len())
                    .saturating_sub(3) // "1:a"
                    .saturating_sub(digits + 1); // "<digits>:"
                if usize_decimal_len(candidate) == digits {
                    hash_len = Some(candidate);
                    break;
                }
            }
            let hlen = hash_len.expect("solvable target encoded length");
            let mut tree = BTreeMap::new();
            tree.insert("a".to_owned(), "z".repeat(hlen));
            let rev = Revision { tree: tree.clone() };
            assert_eq!(rev.encode().len(), target_len);
            check(&format!("exact_{target_len}"), tree);
        }

        // 3. Multiple buffer flushes across many entries
        let mut multi = BTreeMap::new();
        for i in 0..64 {
            multi.insert(
                format!("dir/sub/file_{i:03}.txt"),
                format!("hash-{i:03}-{}", "a".repeat(48)),
            );
        }
        check("multi_flush", multi);

        // 4. Single fields larger than 1024 bytes (both path and hash)
        let mut large_hash = BTreeMap::new();
        large_hash.insert("big.bin".to_owned(), "h".repeat(2500));
        check("large_hash", large_hash);

        let mut large_path = BTreeMap::new();
        large_path.insert("p".repeat(1500), "short".to_owned());
        check("large_path", large_path);

        let mut large_both = BTreeMap::new();
        large_both.insert("a".repeat(20), "prefix".to_owned());
        large_both.insert("q".repeat(1400), "x".repeat(2300));
        large_both.insert("z".repeat(10), "suffix".to_owned());
        check("large_both", large_both);
    }
}

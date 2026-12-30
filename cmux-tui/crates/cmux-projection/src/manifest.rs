//! The manifest of a projected folder: every path the Mac shares, with its kind, permission bits,
//! size, modification time and link text, and no bytes. Nothing is read or hashed to make one.
//!
//! The entries are laid out breadth-first from the folder itself (entry 0), so the children of a
//! folder are contiguous and sorted by name: a lookup is a binary search, a listing a slice. The
//! machine answers every `stat`, `readdir` and `readlink` from it without asking the Mac.
//!
//! What goes in is decided by the Mac (the copy's own rules, `sync_cli/local.rs`): a path that is
//! not in the manifest can never be asked for. A file git tracks but those rules keep on the Mac
//! (a committed test key below a folder of repositories) is listed with its real stat and no
//! bytes, [`Manifest::keep_home`] naming why: the machine refuses to open it (`EACCES`), so
//! `git status` there sees it unchanged, not deleted, and no byte of it ever leaves the Mac (RFD
//! 0007, "Tracked files the skip rules keep home").

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::io::Read as _;

use serde::{Deserialize, Serialize};

/// The index of the folder itself.
pub const ROOT: u32 = 0;

/// The most entries a manifest holds (a decode refuses more).
pub const MAX_ENTRIES: usize = 20_000_000;
/// The most serialized bytes a manifest decodes to (a decode refuses more).
///
/// This is deliberately far below the 512 MiB wire limit: deserializing the bincode value also
/// allocates its vectors and strings, so allowing multi-gigabyte expansion would let a compressed
/// manifest exhaust the daemon before the entry limit is checked.
pub const MAX_DECODED_BYTES: u64 = 256 * 1024 * 1024;
/// The longest name the manifest takes (Linux's own limit).
const MAX_NAME_BYTES: usize = 255;
/// The longest reason a file kept on the Mac carries.
pub const MAX_REASON_BYTES: usize = 512;

/// What an entry is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Kind {
    File,
    Dir,
    Link,
}

/// Whether names that differ only in case occupy one source filesystem name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Case {
    /// Mac filesystems used for shared folders fold case.
    Insensitive,
    /// Git checkouts on Linux preserve case.
    Sensitive,
}

/// One path of the folder.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    /// The last component (empty for the folder itself).
    pub name: String,
    /// The folder holding it ([`ROOT`] for the folder itself).
    pub parent: u32,
    pub kind: Kind,
    /// Permission bits (`0o7777` at most).
    pub mode: u32,
    /// Bytes of a file; 0 for a folder; the link text's length for a link.
    pub size: u64,
    /// Modification time, nanoseconds since the epoch.
    pub mtime_ns: i64,
    /// The first child of a folder (an index), and how many it has.
    pub first_child: u32,
    pub children: u32,
    /// A link's text.
    pub link: Option<String>,
}

/// One path as the Mac lists it, for [`Manifest::build`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    /// Relative to the folder, `/`-separated, with no `.`, `..` or empty component.
    pub path: String,
    pub kind: Kind,
    pub mode: u32,
    pub size: u64,
    pub mtime_ns: i64,
    pub link: Option<String>,
}

/// A folder's manifest.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    entries: Vec<Entry>,
    /// Files listed with their stat but kept on the Mac, by entry, with why. Last on the wire:
    /// a machine from before it reads the entries and leaves the rest, and the Mac refuses their
    /// bytes either way.
    kept: BTreeMap<u32, String>,
    /// SHA-256 of a file's bytes, by entry, for the files the Mac has hashed (RFD 0065, piece 6;
    /// a Mac hashes lazily, so not every file has one). Last on the wire, after `kept`: a machine
    /// from before it reads the entries and `kept` and leaves the rest.
    hashes: BTreeMap<u32, [u8; 32]>,
}

#[derive(Default)]
struct Node {
    kind: Option<Kind>,
    mode: u32,
    size: u64,
    mtime_ns: i64,
    link: Option<String>,
    children: HashMap<String, usize>,
}

impl Manifest {
    /// The manifest of `items`. A folder above an item that is not itself listed is added (mode
    /// 0755, the folder's own `root_mtime_ns`). Refuses a bad path, a path listed twice, and an
    /// item below a file or a link.
    pub fn build(root_mtime_ns: i64, items: Vec<Item>) -> anyhow::Result<Self> {
        Self::build_with(root_mtime_ns, items, Case::Insensitive)
    }

    /// Builds a manifest with the source filesystem's case policy.
    pub fn build_with(root_mtime_ns: i64, items: Vec<Item>, case: Case) -> anyhow::Result<Self> {
        let mut nodes = Vec::with_capacity(items.len().saturating_add(1).min(MAX_ENTRIES));
        nodes.push(Node {
            kind: Some(Kind::Dir),
            mode: 0o755,
            mtime_ns: root_mtime_ns,
            ..Node::default()
        });
        for item in items {
            let (above, last) = match item.path.rsplit_once('/') {
                Some((above, last)) => (Some(above), last),
                None => (None, item.path.as_str()),
            };
            check_name(last).map_err(|error| anyhow::anyhow!("{}: {error}", item.path))?;
            let mut at_idx = 0usize;
            if let Some(above) = above {
                for name in above.split('/') {
                    check_name(name).map_err(|error| anyhow::anyhow!("{}: {error}", item.path))?;
                    let existing = {
                        let at = nodes
                            .get(at_idx)
                            .ok_or_else(|| anyhow::anyhow!("missing folder node"))?;
                        anyhow::ensure!(
                            matches!(at.kind, None | Some(Kind::Dir)),
                            "{} is below a file",
                            item.path
                        );
                        at.children.get(name).copied()
                    };
                    at_idx = if let Some(child_idx) = existing {
                        child_idx
                    } else {
                        let child_idx = nodes.len();
                        nodes.push(Node {
                            mode: 0o755,
                            mtime_ns: root_mtime_ns,
                            ..Node::default()
                        });
                        if let Some(parent) = nodes.get_mut(at_idx) {
                            parent.children.insert(name.to_owned(), child_idx);
                        }
                        child_idx
                    };
                }
            }
            let existing = {
                let at = nodes.get(at_idx).ok_or_else(|| anyhow::anyhow!("missing folder node"))?;
                anyhow::ensure!(
                    matches!(at.kind, None | Some(Kind::Dir)),
                    "{} is below a file",
                    item.path
                );
                at.children.get(last).copied()
            };
            let node_idx = if let Some(child_idx) = existing {
                child_idx
            } else {
                let child_idx = nodes.len();
                nodes.push(Node::default());
                if let Some(parent) = nodes.get_mut(at_idx) {
                    parent.children.insert(last.to_owned(), child_idx);
                }
                child_idx
            };
            let node = nodes.get_mut(node_idx).ok_or_else(|| anyhow::anyhow!("missing node"))?;
            anyhow::ensure!(
                node.kind.is_none() || (node.kind == Some(Kind::Dir) && item.kind == Kind::Dir),
                "{} is listed twice",
                item.path
            );
            anyhow::ensure!(
                item.kind == Kind::Dir || node.children.is_empty(),
                "{} has paths below it but is not a folder",
                item.path
            );
            node.kind = Some(item.kind);
            node.mode = item.mode & 0o7777;
            node.size = match item.kind {
                Kind::File => item.size,
                Kind::Dir => 0,
                Kind::Link => item.link.as_ref().map_or(0, |text| text.len() as u64),
            };
            node.mtime_ns = item.mtime_ns;
            node.link = if item.kind == Kind::Link { item.link } else { None };
        }
        anyhow::ensure!(nodes.len() <= MAX_ENTRIES, "more than {MAX_ENTRIES} paths");
        let mut entries = Vec::with_capacity(nodes.len());
        let mut queue: VecDeque<(u32, usize)> = VecDeque::new();
        let mut child_buf: Vec<(String, usize)> = Vec::new();
        if let Some(root) = nodes.get_mut(0) {
            entries.push(entry(String::new(), ROOT, root));
        }
        queue.push_back((ROOT, 0));
        while let Some((index, node_idx)) = queue.pop_front() {
            let children_map = nodes
                .get_mut(node_idx)
                .map(|node| std::mem::take(&mut node.children))
                .unwrap_or_default();
            child_buf.clear();
            child_buf.extend(children_map);
            child_buf.sort_unstable_by(|a, b| a.0.cmp(&b.0));
            if case == Case::Insensitive
                && child_buf.len() > 1
                && child_buf.iter().any(|(name, _)| has_upper_or_non_ascii(name))
            {
                let mut folded: HashSet<Cow<'_, str>> = HashSet::with_capacity(child_buf.len());
                for (name, _) in &child_buf {
                    anyhow::ensure!(
                        folded.insert(fold_cow(name)),
                        "{name} collides by case with another path"
                    );
                }
            }
            let first = u32::try_from(entries.len())?;
            let count = u32::try_from(child_buf.len())?;
            if let Some(folder) = entries.get_mut(index as usize) {
                folder.first_child = first;
                folder.children = count;
            }
            for (name, child_node_idx) in child_buf.drain(..) {
                let at = u32::try_from(entries.len())?;
                let Some(node) = nodes.get_mut(child_node_idx) else { continue };
                let dir = node.kind.unwrap_or(Kind::Dir) == Kind::Dir;
                entries.push(entry(name, index, node));
                if dir {
                    queue.push_back((at, child_node_idx));
                }
            }
        }
        Ok(Self { entries, ..Self::default() })
    }

    /// Marks file `index` as kept on the Mac for `reason`: listed with its stat, its bytes never
    /// asked for, an open of it refused (`EACCES`) with `reason` named.
    pub fn keep_home(&mut self, index: u32, reason: &str) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.entry(index).is_some_and(|entry| entry.kind == Kind::File),
            "entry {index} is not a file"
        );
        anyhow::ensure!(!reason.is_empty(), "a file kept on the Mac needs a reason");
        anyhow::ensure!(
            reason.len() <= MAX_REASON_BYTES,
            "a reason is longer than {MAX_REASON_BYTES} bytes"
        );
        self.kept.insert(index, reason.to_owned());
        Ok(())
    }

    /// Why file `index` is kept on the Mac, when it is.
    #[must_use]
    pub fn kept(&self, index: u32) -> Option<&str> {
        self.kept.get(&index).map(String::as_str)
    }

    /// Records the SHA-256 of file `index`'s bytes.
    pub fn set_hash(&mut self, index: u32, hash: [u8; 32]) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.entry(index).is_some_and(|entry| entry.kind == Kind::File),
            "entry {index} is not a file"
        );
        self.hashes.insert(index, hash);
        Ok(())
    }

    /// The SHA-256 of file `index`'s bytes, when the Mac listed one.
    #[must_use]
    pub fn hash(&self, index: u32) -> Option<&[u8; 32]> {
        self.hashes.get(&index)
    }

    /// How many files carry a hash.
    #[must_use]
    pub fn hashed_count(&self) -> usize {
        self.hashes.len()
    }

    /// How many files are kept on the Mac.
    #[must_use]
    pub fn kept_count(&self) -> usize {
        self.kept.len()
    }

    /// How many entries, the folder itself included.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether it holds nothing at all (never true of a built or decoded manifest).
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// The entry at `index`.
    #[must_use]
    pub fn entry(&self, index: u32) -> Option<&Entry> {
        self.entries.get(index as usize)
    }

    /// The children of the folder at `index` (none for anything else), in name order, with the
    /// index of the first.
    #[must_use]
    pub fn children(&self, index: u32) -> (u32, &[Entry]) {
        let Some(folder) = self.entry(index).filter(|entry| entry.kind == Kind::Dir) else {
            return (0, &[]);
        };
        let start = folder.first_child as usize;
        let end = start.saturating_add(folder.children as usize);
        (folder.first_child, self.entries.get(start..end).unwrap_or(&[]))
    }

    /// The child of folder `parent` named `name`.
    #[must_use]
    pub fn lookup(&self, parent: u32, name: &str) -> Option<u32> {
        let (first, children) = self.children(parent);
        let at = children.binary_search_by(|entry| entry.name.as_str().cmp(name)).ok()?;
        first.checked_add(u32::try_from(at).ok()?)
    }

    /// The entry at `path` (relative, `/`-separated; empty for the folder itself).
    #[must_use]
    pub fn resolve(&self, path: &str) -> Option<u32> {
        let mut at = ROOT;
        for name in path.split('/').filter(|name| !name.is_empty() && *name != ".") {
            at = self.lookup(at, name)?;
        }
        Some(at)
    }

    /// The relative path of `index` (empty for the folder itself).
    #[must_use]
    pub fn path_of(&self, index: u32) -> String {
        let mut names = Vec::new();
        let mut at = index;
        while at != ROOT {
            let Some(entry) = self.entry(at) else { break };
            names.push(entry.name.as_str());
            at = entry.parent;
        }
        names.reverse();
        names.join("/")
    }

    /// Files and their total bytes.
    #[must_use]
    pub fn totals(&self) -> (u64, u64) {
        self.entries
            .iter()
            .filter(|entry| entry.kind == Kind::File)
            .fold((0u64, 0u64), |(files, bytes), entry| {
                (files.saturating_add(1), bytes.saturating_add(entry.size))
            })
    }

    /// Bytes of the manifest before compression: what a machine's decode holds to
    /// [`MAX_DECODED_BYTES`].
    pub fn raw_len(&self) -> anyhow::Result<u64> {
        Ok(bincode::serialized_size(self)?)
    }

    /// The manifest as the wire carries it (bincode, then zstd).
    pub fn encode(&self) -> anyhow::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        self.encode_to(&mut bytes)?;
        Ok(bytes)
    }

    /// Writes the compressed wire manifest without allocating its uncompressed representation.
    pub fn encode_to(&self, output: impl std::io::Write) -> anyhow::Result<()> {
        let mut compressed = zstd::stream::write::Encoder::new(output, 3)?;
        {
            use std::io::Write as _;
            let mut raw = std::io::BufWriter::with_capacity(64 * 1024, &mut compressed);
            bincode::serialize_into(&mut raw, self)?;
            raw.flush()?;
        }
        compressed.finish()?;
        Ok(())
    }

    /// A manifest from [`Manifest::encode`]'s bytes, checked: every parent and child range is in
    /// bounds and agrees, every name is one component, and a folder's children are sorted.
    pub fn decode(bytes: &[u8]) -> anyhow::Result<Self> {
        Self::decode_with_limit(bytes, MAX_DECODED_BYTES)
    }

    fn decode_with_limit(bytes: &[u8], max_decoded_bytes: u64) -> anyhow::Result<Self> {
        let mut raw = Vec::new();
        zstd::Decoder::new(bytes)?
            .take(max_decoded_bytes.saturating_add(1))
            .read_to_end(&mut raw)?;
        anyhow::ensure!(raw.len() as u64 <= max_decoded_bytes, "the manifest is too large");
        // A Mac from before [`Manifest::keep_home`] sends the entries alone.
        // A Mac from before [`Manifest::set_hash`] sends the entries and the kept files.
        let manifest: Self = match bincode::deserialize(&raw) {
            Ok(manifest) => manifest,
            Err(error) => match bincode::deserialize::<(Vec<Entry>, BTreeMap<u32, String>)>(&raw) {
                Ok((entries, kept)) => Self { entries, kept, hashes: BTreeMap::new() },
                Err(_) => bincode::deserialize::<Vec<Entry>>(&raw)
                    .map(|entries| Self { entries, ..Self::default() })
                    .map_err(|_| error)?,
            },
        };
        manifest.check()?;
        Ok(manifest)
    }

    /// Every entry, in layout order.
    pub(crate) fn entries(&self) -> &[Entry] {
        &self.entries
    }

    pub(crate) fn hashes_map(&self) -> &BTreeMap<u32, [u8; 32]> {
        &self.hashes
    }

    pub(crate) fn kept_map(&self) -> &BTreeMap<u32, String> {
        &self.kept
    }

    pub(crate) fn entry_mut(&mut self, index: u32) -> Option<&mut Entry> {
        self.entries.get_mut(index as usize)
    }

    pub(crate) fn remove_hash(&mut self, index: u32) {
        self.hashes.remove(&index);
    }

    pub(crate) fn remove_kept(&mut self, index: u32) {
        self.kept.remove(&index);
    }

    /// A manifest from already-validated entries, kept map, and hashes map.
    pub(crate) fn from_parts(
        entries: Vec<Entry>,
        kept: BTreeMap<u32, String>,
        hashes: BTreeMap<u32, [u8; 32]>,
    ) -> Self {
        Self { entries, kept, hashes }
    }

    /// A manifest of `entries` already laid out as [`Manifest::build`] lays them, checked as a
    /// decode checks them.
    pub(crate) fn from_entries(entries: Vec<Entry>) -> anyhow::Result<Self> {
        let manifest = Self { entries, ..Self::default() };
        manifest.check()?;
        Ok(manifest)
    }

    fn check(&self) -> anyhow::Result<()> {
        anyhow::ensure!(!self.entries.is_empty(), "the manifest has no folder");
        anyhow::ensure!(self.entries.len() <= MAX_ENTRIES, "more than {MAX_ENTRIES} paths");
        let root =
            self.entries.first().ok_or_else(|| anyhow::anyhow!("the manifest has no folder"))?;
        anyhow::ensure!(
            root.kind == Kind::Dir && root.name.is_empty(),
            "entry 0 is not the folder"
        );
        let mut seen = vec![false; self.entries.len()];
        if let Some(first) = seen.first_mut() {
            *first = true;
        }
        let mut folded_names: HashSet<Cow<'_, str>> = HashSet::new();
        for (index, entry) in self.entries.iter().enumerate() {
            if index != 0 {
                anyhow::ensure!(seen.get(index) == Some(&true), "entry {index} has no folder");
                check_name(&entry.name)?;
            }
            if entry.kind != Kind::Dir {
                anyhow::ensure!(entry.children == 0, "entry {index} is not a folder");
                continue;
            }
            let start = entry.first_child as usize;
            let end = start
                .checked_add(entry.children as usize)
                .filter(|end| *end <= self.entries.len())
                .ok_or_else(|| anyhow::anyhow!("entry {index}'s children are out of range"))?;
            anyhow::ensure!(entry.children == 0 || start > index, "entry {index} loops");
            let (Some(seen_slice), Some(children_slice)) =
                (seen.get_mut(start..end), self.entries.get(start..end))
            else {
                anyhow::bail!("entry {index}'s children are out of range");
            };
            let mut before: Option<&str> = None;
            let mut needs_fold = false;
            for (offset, (child_seen, node)) in
                seen_slice.iter_mut().zip(children_slice.iter()).enumerate()
            {
                let child = start.saturating_add(offset);
                anyhow::ensure!(!*child_seen, "entry {child} has two folders");
                *child_seen = true;
                anyhow::ensure!(node.parent as usize == index, "entry {child}'s folder disagrees");
                if let Some(prev) = before {
                    anyhow::ensure!(
                        prev < node.name.as_str(),
                        "entry {index}'s children are not sorted"
                    );
                }
                if !needs_fold && has_upper_or_non_ascii(&node.name) {
                    needs_fold = true;
                }
                before = Some(node.name.as_str());
            }
            if entry.children > 1 && needs_fold {
                folded_names.clear();
                for node in children_slice {
                    anyhow::ensure!(
                        folded_names.insert(fold_cow(&node.name)),
                        "entry {index} has case-insensitive sibling collisions"
                    );
                }
            }
        }
        for (index, reason) in &self.kept {
            anyhow::ensure!(
                self.entry(*index).is_some_and(|entry| entry.kind == Kind::File),
                "kept entry {index} is not a file"
            );
            anyhow::ensure!(
                !reason.is_empty() && reason.len() <= MAX_REASON_BYTES,
                "kept entry {index}'s reason is empty or too long"
            );
        }
        for index in self.hashes.keys() {
            anyhow::ensure!(
                self.entry(*index).is_some_and(|entry| entry.kind == Kind::File),
                "hashed entry {index} is not a file"
            );
        }
        Ok(())
    }
}

fn entry(name: String, parent: u32, node: &mut Node) -> Entry {
    Entry {
        name,
        parent,
        kind: node.kind.unwrap_or(Kind::Dir),
        mode: node.mode,
        size: node.size,
        mtime_ns: node.mtime_ns,
        first_child: 0,
        children: 0,
        link: node.link.take(),
    }
}

#[inline]
pub(crate) fn has_upper_or_non_ascii(name: &str) -> bool {
    name.as_bytes().iter().any(|&byte| byte.is_ascii_uppercase() || byte >= 0x80)
}

#[inline]
pub(crate) fn fold_cow(name: &str) -> Cow<'_, str> {
    if !has_upper_or_non_ascii(name) {
        Cow::Borrowed(name)
    } else if name.is_ascii() {
        Cow::Owned(name.to_ascii_lowercase())
    } else {
        Cow::Owned(name.to_lowercase())
    }
}

pub(crate) fn check_name(name: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        !name.is_empty()
            && name != "."
            && name != ".."
            && !name.as_bytes().iter().any(|&byte| byte == b'/' || byte == 0),
        "bad name {name:?}"
    );
    anyhow::ensure!(name.len() <= MAX_NAME_BYTES, "name longer than {MAX_NAME_BYTES} bytes");
    Ok(())
}

/// Counts bytes written through an inner writer.
struct CountingWriter<W> {
    inner: W,
    bytes: u64,
}

impl<W: std::io::Write> std::io::Write for CountingWriter<W> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let n = self.inner.write(buf)?;
        self.bytes = self.bytes.saturating_add(n as u64);
        Ok(n)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}

/// Streams a wire [`Manifest`] directly to `bincode -> zstd` without materializing `Vec<Entry>`.
///
/// Produces bytes wire-compatible with [`Manifest::encode`] and [`Manifest::decode`], tracking the
/// exact uncompressed bincode byte length so callers can enforce [`MAX_DECODED_BYTES`] before dial.
pub struct ManifestStreamWriter<W: std::io::Write> {
    writer: CountingWriter<std::io::BufWriter<zstd::stream::write::Encoder<'static, W>>>,
    entries_expected: u64,
    entries_written: u64,
}

impl<W: std::io::Write> ManifestStreamWriter<W> {
    /// Starts a streamed manifest holding `entry_count` entries (the root folder included).
    pub fn new(output: W, entry_count: u64) -> anyhow::Result<Self> {
        anyhow::ensure!(entry_count > 0, "the manifest has no folder");
        anyhow::ensure!(entry_count <= MAX_ENTRIES as u64, "more than {MAX_ENTRIES} paths");
        let encoder = zstd::stream::write::Encoder::new(output, 3)?;
        let mut writer = CountingWriter {
            inner: std::io::BufWriter::with_capacity(64 * 1024, encoder),
            bytes: 0,
        };
        bincode::serialize_into(&mut writer, &entry_count)?;
        Ok(Self { writer, entries_expected: entry_count, entries_written: 0 })
    }

    /// Appends the next [`Entry`] in breadth-first layout order.
    pub fn write_entry(&mut self, entry: &Entry) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.entries_written < self.entries_expected,
            "manifest stream wrote more entries than declared"
        );
        if self.entries_written == 0 {
            anyhow::ensure!(
                entry.kind == Kind::Dir && entry.name.is_empty(),
                "entry 0 is not the folder"
            );
        } else {
            check_name(&entry.name)?;
        }
        bincode::serialize_into(&mut self.writer, entry)?;
        self.entries_written = self.entries_written.saturating_add(1);
        Ok(())
    }

    /// Finalizes the stream with `kept` (strictly ascending entry indices) and `hashes` (strictly
    /// ascending entry indices), returning the underlying writer and exact raw bincode byte count.
    pub fn finish(
        mut self,
        kept: &[(u32, &str)],
        hashes: &[(u32, [u8; 32])],
    ) -> anyhow::Result<(W, u64)> {
        use std::io::Write as _;
        anyhow::ensure!(
            self.entries_written == self.entries_expected,
            "manifest stream wrote {} of {} entries",
            self.entries_written,
            self.entries_expected
        );
        let kept_len = u64::try_from(kept.len())?;
        bincode::serialize_into(&mut self.writer, &kept_len)?;
        let mut prev_kept: Option<u32> = None;
        for &(index, reason) in kept {
            anyhow::ensure!(
                prev_kept.is_none_or(|prev| index > prev),
                "kept entries must be strictly ascending"
            );
            anyhow::ensure!(
                !reason.is_empty() && reason.len() <= MAX_REASON_BYTES,
                "kept entry {index}'s reason is empty or too long"
            );
            bincode::serialize_into(&mut self.writer, &(index, reason))?;
            prev_kept = Some(index);
        }
        let hashes_len = u64::try_from(hashes.len())?;
        bincode::serialize_into(&mut self.writer, &hashes_len)?;
        let mut prev_hash: Option<u32> = None;
        for &(index, hash) in hashes {
            anyhow::ensure!(
                prev_hash.is_none_or(|prev| index > prev),
                "hash entries must be strictly ascending"
            );
            bincode::serialize_into(&mut self.writer, &(index, hash))?;
            prev_hash = Some(index);
        }
        self.writer.flush()?;
        let raw_bytes = self.writer.bytes;
        let encoder = self.writer.inner.into_inner().map_err(|err| err.into_error())?;
        let output = encoder.finish()?;
        Ok((output, raw_bytes))
    }
}

#[cfg(test)]
#[path = "manifest_tests.rs"]
mod tests;

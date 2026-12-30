//! A manifest: what one artifact (a web bundle tree, a binary, a seed) holds, file by file and
//! chunk by chunk. Its id is the BLAKE3 of its own JSON bytes, so a pointer naming the id names
//! every byte of the tree.

use crate::id::IdHashSet;
use crate::{Id, Result, cdc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::Read as _;
use std::path::Path;

/// The manifest schema this crate writes and reads.
pub const SCHEMA: u64 = 1;

/// One chunk of a file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Chunk {
    /// `BLAKE3(bytes)`.
    pub id: Id,
    /// Its length before compression.
    pub len: u32,
}

/// One file of the tree.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct File {
    /// Its path under the tree's root, `/`-separated, never absolute and never `..`.
    pub path: String,
    /// Whether it is executable (mode 0755, else 0644).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub exec: bool,
    /// Its length.
    pub size: u64,
    /// `BLAKE3` of the whole file, checked after assembly.
    pub hash: Id,
    /// Its chunks, in order.
    pub chunks: Vec<Chunk>,
}

/// A tree of files.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    /// [`SCHEMA`].
    pub schema: u64,
    /// The files, sorted by path.
    pub files: Vec<File>,
}

impl Manifest {
    /// The manifest of in-memory files (`path -> (bytes, exec)`), and each new chunk's bytes,
    /// handed to `chunk` once per distinct id.
    pub fn build(
        files: &BTreeMap<String, (Vec<u8>, bool)>,
        mut chunk: impl FnMut(Id, &[u8]) -> Result<()>,
    ) -> Result<Self> {
        let mut seen = IdHashSet::default();
        let mut out = Vec::with_capacity(files.len());
        for (path, (bytes, exec)) in files {
            check_path(path)?;
            let (hash, chunks) = if bytes.is_empty() {
                (Id::of(bytes), Vec::new())
            } else if bytes.len() <= cdc::MIN {
                let id = Id::of(bytes);
                if seen.insert(id) {
                    chunk(id, bytes)?;
                }
                (id, vec![Chunk { id, len: u32::try_from(bytes.len())? }])
            } else {
                let mut chunks = Vec::with_capacity(
                    (bytes.len() >> cdc::AVG.trailing_zeros()).saturating_add(1),
                );
                let mut rest = bytes.as_slice();
                while !rest.is_empty() {
                    let len = cdc::cut(rest);
                    let (piece, tail) = rest.split_at_checked(len).ok_or("chunk outside file")?;
                    let id = Id::of(piece);
                    if seen.insert(id) {
                        chunk(id, piece)?;
                    }
                    chunks.push(Chunk { id, len: u32::try_from(len)? });
                    rest = tail;
                }
                let hash = if chunks.len() == 1 {
                    chunks.first().map_or_else(|| Id::of(bytes), |c| c.id)
                } else {
                    Id::of(bytes)
                };
                (hash, chunks)
            };
            out.push(File {
                path: path.clone(),
                exec: *exec,
                size: bytes.len() as u64,
                hash,
                chunks,
            });
        }
        Ok(Self { schema: SCHEMA, files: out })
    }

    /// The manifest of every regular file under `root` (symlinks and empty directories are not
    /// carried; a web bundle and a binary have neither).
    pub fn of_dir(root: &Path, chunk: impl FnMut(Id, &[u8]) -> Result<()>) -> Result<Self> {
        Self::build(&read_tree(root)?, chunk)
    }

    /// Its JSON bytes, the ones its id hashes.
    pub fn to_bytes(&self) -> Result<Vec<u8>> {
        Ok(serde_json::to_vec(self)?)
    }

    /// The manifest `bytes` hold, refused unless they are what `id` names.
    pub fn from_bytes(bytes: &[u8], id: &Id) -> Result<Self> {
        if Id::of(bytes) != *id {
            return Err(format!("manifest bytes are not {id}").into());
        }
        let m: Self = serde_json::from_slice(bytes)?;
        if m.schema != SCHEMA {
            return Err(format!("unknown manifest schema {}", m.schema).into());
        }
        for f in &m.files {
            check_path(&f.path)?;
            let sum: u64 = f.chunks.iter().map(|c| u64::from(c.len)).sum();
            if sum != f.size {
                return Err(
                    format!("{}: chunks hold {sum} bytes, the file {}", f.path, f.size).into()
                );
            }
        }
        Ok(m)
    }

    /// Its id.
    pub fn id(&self) -> Result<Id> {
        Ok(Id::of(&self.to_bytes()?))
    }

    /// Every distinct chunk, first appearance order, with its length.
    pub fn distinct_chunks(&self) -> Vec<Chunk> {
        let mut seen = IdHashSet::default();
        self.files.iter().flat_map(|f| &f.chunks).filter(|c| seen.insert(c.id)).copied().collect()
    }

    /// The tree's length.
    pub fn size(&self) -> u64 {
        self.files.iter().map(|f| f.size).sum()
    }
}

/// Refuse a path that could leave the tree.
pub(crate) fn check_path(path: &str) -> Result<()> {
    let bad = path.is_empty()
        || path.starts_with('/')
        || path.contains('\\')
        || path.contains('\0')
        || path.split('/').any(|p| p.is_empty() || p == "." || p == "..");
    if bad {
        return Err(format!("path {path:?} is not a relative path inside the tree").into());
    }
    Ok(())
}

/// Every regular file under `root`: `path -> (bytes, exec)`, as [`Manifest::of_dir`] reads it.
pub fn read_tree(root: &Path) -> Result<BTreeMap<String, (Vec<u8>, bool)>> {
    let mut files = BTreeMap::new();
    walk(root, "", &mut files)?;
    Ok(files)
}

fn walk(dir: &Path, prefix: &str, out: &mut BTreeMap<String, (Vec<u8>, bool)>) -> Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        if !kind.is_dir() && !kind.is_file() {
            continue;
        }
        let name = entry.file_name().into_string().map_err(|_| "a path is not UTF-8")?;
        let rel = if prefix.is_empty() {
            name
        } else {
            let mut s =
                String::with_capacity(prefix.len().saturating_add(1).saturating_add(name.len()));
            s.push_str(prefix);
            s.push('/');
            s.push_str(&name);
            s
        };
        let path = entry.path();
        if kind.is_dir() {
            walk(&path, &rel, out)?;
        } else {
            let mut file = std::fs::File::open(&path)?;
            let meta = file.metadata()?;
            #[cfg(unix)]
            let exec = {
                use std::os::unix::fs::PermissionsExt as _;
                meta.permissions().mode() & 0o111 != 0
            };
            #[cfg(not(unix))]
            let exec = false;
            let hint = usize::try_from(meta.len()).unwrap_or(0);
            let mut bytes = vec![0u8; hint.saturating_add(1)];
            let mut len = 0usize;
            loop {
                if len == bytes.len() {
                    let grow = bytes.len().max(4096);
                    bytes.resize(len.saturating_add(grow), 0);
                }
                let Some(tail) = bytes.get_mut(len..) else { break };
                match file.read(tail) {
                    Ok(0) => break,
                    Ok(n) => len = len.saturating_add(n),
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(e) => return Err(e.into()),
                }
            }
            bytes.truncate(len);
            out.insert(rel, (bytes, exec));
        }
    }
    Ok(())
}

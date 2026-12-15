//! Zero-dependency binary `.git/index` v2/v3/v4 reader.
//!
//! Reads Git's on-disk `DIRC` index directly from bytes so callers can inspect
//! tracked prefixes, `assume-unchanged` / `skip-worktree` flags, and `0o160000`
//! gitlink entries in sub-millisecond time without spawning `git ls-files`.
//!
//! Fails closed (`IndexError::Unsupported`) on unknown index versions, split
//! indexes (`link`), sparse indexes (`sdir`), any unknown mandatory lowercase
//! extension, environment overrides (`GIT_INDEX_FILE` / `GIT_DIR`), or symlinks
//! so callers can fall back to `git ls-files` with zero behavioral drift.

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

const MAGIC: &[u8; 4] = b"DIRC";
const HEADER_LEN: usize = 12;
const STAT_LEN: usize = 40;
const MODE_OFFSET: usize = 24;
const FLAG_ASSUME_VALID: u16 = 0x8000;
const FLAG_EXTENDED: u16 = 0x4000;
const FLAG_STAGE_MASK: u16 = 0x3000;
const FLAG_NAME_MASK: u16 = 0x0fff;
const EXT_FLAG_SKIP_WORKTREE: u16 = 0x4000;
const EXT_FLAG_INTENT_TO_ADD: u16 = 0x2000;
/// Gitlink (submodule) mode stored in index entries (`0o160000`).
pub const GITLINK_MODE: u32 = 0o160_000;
/// SHA-1 object id length in bytes.
pub const SHA1_LEN: usize = 20;
/// SHA-256 object id length in bytes.
pub const SHA256_LEN: usize = 32;

/// Why a direct binary `.git/index` read could not answer the query.
#[derive(Debug)]
pub enum IndexError {
    Io(io::Error),
    Unsupported(&'static str),
}

impl From<io::Error> for IndexError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

/// Which hidden-tracking flag marks a worktree entry invisible to `git status`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HiddenFlag {
    AssumeUnchanged,
    SkipWorktree,
}

/// An entry in `.git/index` marked `assume-unchanged` or `skip-worktree`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HiddenEntry {
    pub path: String,
    pub flag: HiddenFlag,
}

/// Summary extracted from one streaming pass over `.git/index`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct IndexScan {
    pub hidden: Vec<HiddenEntry>,
    pub gitlinks: Vec<String>,
}

/// Borrowed view of a single `.git/index` entry yielded during streaming parse.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EntryRef<'a> {
    pub path: &'a [u8],
    pub mode: u32,
    pub assume_unchanged: bool,
    pub skip_worktree: bool,
    pub intent_to_add: bool,
    pub stage: u8,
}

/// Resolved `.git/index` file path and object hash length for `root`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResolvedIndex {
    pub path: PathBuf,
    pub hash_len: usize,
}

/// Resolve the `.git/index` file and object hash length for worktree `root`.
///
/// Fails closed if `GIT_INDEX_FILE` or `GIT_DIR` is set in the environment,
/// if `.git` or `index` is a symlink, or if the repository config enables an
/// unrecognized object format or split/sparse index mode.
pub fn resolve_index_path(root: &Path) -> Result<ResolvedIndex, IndexError> {
    if std::env::var_os("GIT_INDEX_FILE").is_some() || std::env::var_os("GIT_DIR").is_some() {
        return Err(IndexError::Unsupported("git environment override"));
    }
    let dot_git = root.join(".git");
    let dot_meta = fs::symlink_metadata(&dot_git)?;
    if dot_meta.file_type().is_symlink() {
        return Err(IndexError::Unsupported("symlink .git"));
    }
    let git_dir = if dot_meta.is_dir() {
        dot_git
    } else if dot_meta.is_file() {
        let text = fs::read_to_string(&dot_git)?;
        let Some(raw) = text.lines().next().and_then(|line| line.strip_prefix("gitdir:")) else {
            return Err(IndexError::Unsupported("unrecognized .git file"));
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(IndexError::Unsupported("empty gitdir"));
        }
        let target = PathBuf::from(trimmed);
        if target.is_absolute() { target } else { root.join(target) }
    } else {
        return Err(IndexError::Unsupported("unexpected .git file type"));
    };

    let common_dir = match fs::read_to_string(git_dir.join("commondir")) {
        Ok(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                git_dir.clone()
            } else {
                let p = PathBuf::from(trimmed);
                if p.is_absolute() { p } else { git_dir.join(p) }
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => git_dir.clone(),
        Err(error) => return Err(IndexError::Io(error)),
    };

    let hash_len = config_hash_len(&common_dir.join("config"))?;
    let index_path = git_dir.join("index");
    let index_meta = fs::symlink_metadata(&index_path)?;
    if !index_meta.is_file() || index_meta.file_type().is_symlink() {
        return Err(IndexError::Unsupported("non-regular index file"));
    }
    Ok(ResolvedIndex { path: index_path, hash_len })
}

fn config_hash_len(config_path: &Path) -> Result<usize, IndexError> {
    let text = match fs::read_to_string(config_path) {
        Ok(text) => text,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(SHA1_LEN),
        Err(error) => return Err(IndexError::Io(error)),
    };
    let mut section = String::new();
    let mut hash_len = SHA1_LEN;
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if let Some(rest) = line.strip_prefix('[')
            && let Some(end) = rest.find(']')
        {
            section = rest.get(..end).unwrap_or_default().trim().to_ascii_lowercase();
            continue;
        }
        let Some((key, val)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim().to_ascii_lowercase();
        let val = val
            .split(['#', ';'])
            .next()
            .unwrap_or_default()
            .trim()
            .trim_matches('"')
            .to_ascii_lowercase();
        if section == "extensions" && key == "objectformat" {
            match val.as_str() {
                "sha1" => hash_len = SHA1_LEN,
                "sha256" => hash_len = SHA256_LEN,
                _ => return Err(IndexError::Unsupported("unknown objectFormat")),
            }
        }
        if (section == "core" && key == "splitindex" && val == "true")
            || (section == "index" && key == "sparse" && val == "true")
        {
            return Err(IndexError::Unsupported("split or sparse index configured"));
        }
    }
    Ok(hash_len)
}

#[inline]
fn read_be_u16(data: &[u8], at: usize) -> Result<u16, IndexError> {
    let slice = data.get(at..at + 2).ok_or(IndexError::Unsupported("truncated u16"))?;
    let bytes: [u8; 2] = slice.try_into().map_err(|_| IndexError::Unsupported("truncated u16"))?;
    Ok(u16::from_be_bytes(bytes))
}

#[inline]
fn read_be_u32(data: &[u8], at: usize) -> Result<u32, IndexError> {
    let slice = data.get(at..at + 4).ok_or(IndexError::Unsupported("truncated u32"))?;
    let bytes: [u8; 4] = slice.try_into().map_err(|_| IndexError::Unsupported("truncated u32"))?;
    Ok(u32::from_be_bytes(bytes))
}

/// Decode Git's bijective base-128 offset varint used by index v4 path prefix compression.
#[inline]
fn decode_git_varint(data: &[u8], pos: &mut usize) -> Result<usize, IndexError> {
    let mut byte = *data.get(*pos).ok_or(IndexError::Unsupported("truncated v4 varint"))?;
    *pos += 1;
    let mut value = usize::from(byte & 0x7f);
    while (byte & 0x80) != 0 {
        value = value.checked_add(1).ok_or(IndexError::Unsupported("v4 varint overflow"))?;
        byte = *data.get(*pos).ok_or(IndexError::Unsupported("truncated v4 varint"))?;
        *pos += 1;
        value = value
            .checked_shl(7)
            .and_then(|v| v.checked_add(usize::from(byte & 0x7f)))
            .ok_or(IndexError::Unsupported("v4 varint overflow"))?;
    }
    Ok(value)
}

/// Stream every entry of a binary `.git/index` buffer (`DIRC` v2, v3, or v4).
///
/// Validates all trailing extensions up to the final checksum trailer before
/// returning `Ok(())`. If any mandatory extension (starting with ASCII lowercase,
/// including `link` split-index and `sdir` sparse-index) is present, returns
/// `Err(IndexError::Unsupported(_))` so callers discard partial results and fall
/// back to `git ls-files`.
pub fn parse_bytes(
    data: &[u8],
    hash_len: usize,
    mut on_entry: impl FnMut(EntryRef<'_>),
) -> Result<(), IndexError> {
    if hash_len != SHA1_LEN && hash_len != SHA256_LEN {
        return Err(IndexError::Unsupported("invalid hash length"));
    }
    if data.len() < HEADER_LEN + hash_len {
        return Err(IndexError::Unsupported("index shorter than header + trailer"));
    }
    if data.get(..4) != Some(MAGIC.as_slice()) {
        return Err(IndexError::Unsupported("bad index magic"));
    }
    let version = read_be_u32(data, 4)?;
    if !matches!(version, 2..=4) {
        return Err(IndexError::Unsupported("unsupported index version"));
    }
    let entry_count = read_be_u32(data, 8)? as usize;
    let body_end = data.len() - hash_len;
    let fixed_len = STAT_LEN + hash_len + 2;

    let mut pos = HEADER_LEN;
    let mut v4_path: Vec<u8> = Vec::new();

    for _ in 0..entry_count {
        let entry_start = pos;
        let base_end = entry_start
            .checked_add(fixed_len)
            .ok_or(IndexError::Unsupported("entry offset overflow"))?;
        if base_end > body_end {
            return Err(IndexError::Unsupported("truncated entry header"));
        }
        let mode = read_be_u32(data, entry_start + MODE_OFFSET)?;
        let flags = read_be_u16(data, entry_start + STAT_LEN + hash_len)?;
        let assume_unchanged = (flags & FLAG_ASSUME_VALID) != 0;
        let extended = (flags & FLAG_EXTENDED) != 0;
        let stage = ((flags & FLAG_STAGE_MASK) >> 12) as u8;
        let name_len = usize::from(flags & FLAG_NAME_MASK);

        let mut cursor = base_end;
        let (skip_worktree, intent_to_add) = if extended {
            if version < 3 {
                return Err(IndexError::Unsupported("extended flag in v2 index"));
            }
            let ext_flags = read_be_u16(data, cursor)?;
            cursor += 2;
            ((ext_flags & EXT_FLAG_SKIP_WORKTREE) != 0, (ext_flags & EXT_FLAG_INTENT_TO_ADD) != 0)
        } else {
            (false, false)
        };

        let path: &[u8] = if version == 4 {
            let strip = decode_git_varint(data, &mut cursor)?;
            let keep = v4_path
                .len()
                .checked_sub(strip)
                .ok_or(IndexError::Unsupported("v4 prefix strip exceeds previous path"))?;
            v4_path.truncate(keep);
            let rest = data
                .get(cursor..body_end)
                .ok_or(IndexError::Unsupported("truncated v4 entry path"))?;
            let nul = rest
                .iter()
                .position(|&b| b == 0)
                .ok_or(IndexError::Unsupported("unterminated v4 entry path"))?;
            v4_path.extend_from_slice(rest.get(..nul).unwrap_or_default());
            pos = cursor + nul + 1;
            &v4_path
        } else {
            let actual_len = if name_len < usize::from(FLAG_NAME_MASK) {
                let nul_at = cursor
                    .checked_add(name_len)
                    .ok_or(IndexError::Unsupported("entry path overflow"))?;
                if nul_at >= body_end || data.get(nul_at) != Some(&0) {
                    return Err(IndexError::Unsupported("missing NUL after entry path"));
                }
                name_len
            } else {
                let rest = data
                    .get(cursor..body_end)
                    .ok_or(IndexError::Unsupported("truncated long entry path"))?;
                rest.iter()
                    .position(|&b| b == 0)
                    .ok_or(IndexError::Unsupported("unterminated long entry path"))?
            };
            let path_slice = data
                .get(cursor..cursor + actual_len)
                .ok_or(IndexError::Unsupported("entry path out of bounds"))?;
            let raw_len = (cursor - entry_start) + actual_len;
            let padded_len = (raw_len + 8) & !7;
            pos = entry_start
                .checked_add(padded_len)
                .ok_or(IndexError::Unsupported("padded entry overflow"))?;
            if pos > body_end {
                return Err(IndexError::Unsupported("padded entry past body"));
            }
            path_slice
        };

        on_entry(EntryRef { path, mode, assume_unchanged, skip_worktree, intent_to_add, stage });
    }

    // Walk every extension up to the final checksum trailer. Per gitformat-index(5),
    // any extension whose signature begins with an ASCII lowercase byte (such as
    // `link` for split-index or `sdir` for sparse-index) is mandatory.
    while pos < body_end {
        let sig = data
            .get(pos..pos + 4)
            .ok_or(IndexError::Unsupported("truncated extension signature"))?;
        let first = *sig.first().ok_or(IndexError::Unsupported("empty extension signature"))?;
        if first.is_ascii_lowercase() {
            return Err(IndexError::Unsupported("mandatory index extension"));
        }
        if !first.is_ascii_uppercase() {
            return Err(IndexError::Unsupported("invalid extension signature"));
        }
        let ext_len = read_be_u32(data, pos + 4)? as usize;
        pos = pos
            .checked_add(8)
            .and_then(|p| p.checked_add(ext_len))
            .ok_or(IndexError::Unsupported("extension length overflow"))?;
        if pos > body_end {
            return Err(IndexError::Unsupported("truncated extension payload"));
        }
    }

    if pos != body_end {
        return Err(IndexError::Unsupported("index body length mismatch"));
    }
    Ok(())
}

/// Scan `root`'s `.git/index` in one pass for hidden (`assume-unchanged` /
/// `skip-worktree`) entries and `0o160000` gitlink entries.
pub fn scan_worktree_index(root: &Path) -> Result<IndexScan, IndexError> {
    let resolved = resolve_index_path(root)?;
    let data = fs::read(&resolved.path)?;
    let mut scan = IndexScan::default();
    parse_bytes(&data, resolved.hash_len, |entry| {
        if entry.assume_unchanged {
            scan.hidden.push(HiddenEntry {
                path: String::from_utf8_lossy(entry.path).into_owned(),
                flag: HiddenFlag::AssumeUnchanged,
            });
        } else if entry.skip_worktree {
            scan.hidden.push(HiddenEntry {
                path: String::from_utf8_lossy(entry.path).into_owned(),
                flag: HiddenFlag::SkipWorktree,
            });
        }
        if entry.mode == GITLINK_MODE {
            scan.gitlinks.push(String::from_utf8_lossy(entry.path).into_owned());
        }
    })?;
    Ok(scan)
}

/// Return the subset of `prefixes` (relative path names without trailing `/`)
/// that match at least one tracked entry in `root`'s `.git/index` (exact match
/// `path == prefix` or descendant `path.starts_with("{prefix}/")`).
pub fn tracked_prefixes(root: &Path, prefixes: &[String]) -> Result<BTreeSet<String>, IndexError> {
    if prefixes.is_empty() {
        return Ok(BTreeSet::new());
    }
    let resolved = resolve_index_path(root)?;
    let data = fs::read(&resolved.path)?;
    let normalized: Vec<&[u8]> =
        prefixes.iter().map(|p| p.trim_end_matches('/').as_bytes()).collect();
    let mut matched = vec![false; normalized.len()];
    let mut first_bytes = [false; 256];
    let mut remaining = 0usize;
    for prefix in &normalized {
        if let Some(&b) = prefix.first() {
            if let Some(slot) = first_bytes.get_mut(usize::from(b)) {
                *slot = true;
            }
            remaining += 1;
        }
    }
    parse_bytes(&data, resolved.hash_len, |entry| {
        if remaining == 0 {
            return;
        }
        let Some(&b0) = entry.path.first() else {
            return;
        };
        if !first_bytes.get(usize::from(b0)).copied().unwrap_or(false) {
            return;
        }
        for (idx, prefix) in normalized.iter().enumerate() {
            if matched.get(idx).copied().unwrap_or(true) || prefix.is_empty() {
                continue;
            }
            let hits = entry.path == *prefix
                || (entry.path.len() > prefix.len()
                    && entry.path.starts_with(prefix)
                    && entry.path.get(prefix.len()) == Some(&b'/'));
            if hits && let Some(slot) = matched.get_mut(idx) {
                *slot = true;
                remaining = remaining.saturating_sub(1);
            }
        }
    })?;
    let mut out = BTreeSet::new();
    for (prefix, is_hit) in prefixes.iter().zip(matched) {
        if is_hit {
            out.insert(prefix.clone());
        }
    }
    Ok(out)
}

#[cfg(test)]
#[path = "index_tests.rs"]
mod tests;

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

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConfigSection {
    Other,
    Extensions,
    Core,
    Index,
}

fn config_hash_len(config_path: &Path) -> Result<usize, IndexError> {
    let text = match fs::read_to_string(config_path) {
        Ok(text) => text,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(SHA1_LEN),
        Err(error) => return Err(IndexError::Io(error)),
    };
    let mut section = ConfigSection::Other;
    let mut hash_len = SHA1_LEN;
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if let Some(rest) = line.strip_prefix('[')
            && let Some(end) = rest.find(']')
        {
            let name = rest.get(..end).unwrap_or_default().trim();
            section = if name.eq_ignore_ascii_case("extensions") {
                ConfigSection::Extensions
            } else if name.eq_ignore_ascii_case("core") {
                ConfigSection::Core
            } else if name.eq_ignore_ascii_case("index") {
                ConfigSection::Index
            } else {
                ConfigSection::Other
            };
            continue;
        }
        if section == ConfigSection::Other {
            continue;
        }
        let Some((key, val)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let val = val.split(['#', ';']).next().unwrap_or_default().trim().trim_matches('"');
        match section {
            ConfigSection::Extensions if key.eq_ignore_ascii_case("objectformat") => {
                if val.eq_ignore_ascii_case("sha1") {
                    hash_len = SHA1_LEN;
                } else if val.eq_ignore_ascii_case("sha256") {
                    hash_len = SHA256_LEN;
                } else {
                    return Err(IndexError::Unsupported("unknown objectFormat"));
                }
            }
            ConfigSection::Core
                if key.eq_ignore_ascii_case("splitindex") && val.eq_ignore_ascii_case("true") =>
            {
                return Err(IndexError::Unsupported("split or sparse index configured"));
            }
            ConfigSection::Index
                if key.eq_ignore_ascii_case("sparse") && val.eq_ignore_ascii_case("true") =>
            {
                return Err(IndexError::Unsupported("split or sparse index configured"));
            }
            _ => {}
        }
    }
    Ok(hash_len)
}

#[inline]
fn read_be_u32(data: &[u8], at: usize) -> Result<u32, IndexError> {
    let end = at.checked_add(4).ok_or(IndexError::Unsupported("truncated u32"))?;
    let slice = data.get(at..end).ok_or(IndexError::Unsupported("truncated u32"))?;
    let bytes: [u8; 4] = slice.try_into().map_err(|_| IndexError::Unsupported("truncated u32"))?;
    Ok(u32::from_be_bytes(bytes))
}

/// Decode Git's bijective base-128 offset varint used by index v4 path prefix compression.
/// Decode Git's bijective base-128 offset varint used by index v4 path prefix compression.
#[inline(always)]
fn decode_git_varint(data: &[u8]) -> Result<(usize, &[u8]), IndexError> {
    let Some((&first, mut rest)) = data.split_first() else {
        return Err(IndexError::Unsupported("truncated v4 varint"));
    };
    let mut byte = first;
    let mut value = usize::from(byte & 0x7f);
    while (byte & 0x80) != 0 {
        value = value.checked_add(1).ok_or(IndexError::Unsupported("v4 varint overflow"))?;
        let Some((&next, tail)) = rest.split_first() else {
            return Err(IndexError::Unsupported("truncated v4 varint"));
        };
        byte = next;
        rest = tail;
        value = value
            .checked_shl(7)
            .and_then(|v| v.checked_add(usize::from(byte & 0x7f)))
            .ok_or(IndexError::Unsupported("v4 varint overflow"))?;
    }
    Ok((value, rest))
}

#[inline(always)]
fn header_mode_and_flags(header: &[u8]) -> Result<(u32, u16), IndexError> {
    const MODE_END: usize = MODE_OFFSET + 4;
    let Some(mode_bytes) = header.get(MODE_OFFSET..MODE_END).and_then(|s| s.first_chunk::<4>())
    else {
        return Err(IndexError::Unsupported("truncated entry header"));
    };
    let Some(flag_bytes) = header.last_chunk::<2>() else {
        return Err(IndexError::Unsupported("truncated entry header"));
    };
    Ok((u32::from_be_bytes(*mode_bytes), u16::from_be_bytes(*flag_bytes)))
}

/// Stream every entry of a binary `.git/index` buffer (`DIRC` v2, v3, or v4).
///
/// Validates all trailing extensions up to the final checksum trailer before
/// returning `Ok(())`. If any mandatory extension (starting with ASCII lowercase,
/// including `link` split-index and `sdir` sparse-index) is present, returns
/// `Err(IndexError::Unsupported(_))` so callers discard partial results and fall
/// back to `git ls-files`.
#[inline]
pub fn parse_bytes(
    data: &[u8],
    hash_len: usize,
    mut on_entry: impl FnMut(EntryRef<'_>),
) -> Result<(), IndexError> {
    if hash_len != SHA1_LEN && hash_len != SHA256_LEN {
        return Err(IndexError::Unsupported("invalid hash length"));
    }
    let body_end = data
        .len()
        .checked_sub(hash_len)
        .filter(|&end| end >= HEADER_LEN)
        .ok_or(IndexError::Unsupported("index shorter than header + trailer"))?;
    let body = data
        .get(..body_end)
        .ok_or(IndexError::Unsupported("index shorter than header + trailer"))?;
    if body.get(..4) != Some(MAGIC.as_slice()) {
        return Err(IndexError::Unsupported("bad index magic"));
    }
    let version = read_be_u32(body, 4)?;
    if !matches!(version, 2..=4) {
        return Err(IndexError::Unsupported("unsupported index version"));
    }
    let entry_count = read_be_u32(body, 8)? as usize;
    // STAT_LEN (40) + hash_len (20 | 32) + 2 = 62 | 74.
    let fixed_len = STAT_LEN.wrapping_add(hash_len).wrapping_add(2);
    let mut tail = body
        .get(HEADER_LEN..)
        .ok_or(IndexError::Unsupported("index shorter than header + trailer"))?;

    if version == 4 {
        let mut v4_path: Vec<u8> = Vec::with_capacity(256);
        for _ in 0..entry_count {
            let Some((header, after_hdr)) = tail.split_at_checked(fixed_len) else {
                return Err(IndexError::Unsupported("truncated entry header"));
            };
            let (mode, flags) = header_mode_and_flags(header)?;
            let assume_unchanged = (flags & FLAG_ASSUME_VALID) != 0;
            let extended = (flags & FLAG_EXTENDED) != 0;
            let stage = ((flags & FLAG_STAGE_MASK) >> 12) as u8;

            let (skip_worktree, intent_to_add, after_flags) = if extended {
                let Some((ext_slice, rest)) = after_hdr.split_at_checked(2) else {
                    return Err(IndexError::Unsupported("truncated u16"));
                };
                let Some(ext_bytes) = ext_slice.first_chunk::<2>() else {
                    return Err(IndexError::Unsupported("truncated u16"));
                };
                let ext_flags = u16::from_be_bytes(*ext_bytes);
                (
                    (ext_flags & EXT_FLAG_SKIP_WORKTREE) != 0,
                    (ext_flags & EXT_FLAG_INTENT_TO_ADD) != 0,
                    rest,
                )
            } else {
                (false, false, after_hdr)
            };

            let (strip, rest) = decode_git_varint(after_flags)?;
            let keep = v4_path
                .len()
                .checked_sub(strip)
                .ok_or(IndexError::Unsupported("v4 prefix strip exceeds previous path"))?;
            v4_path.truncate(keep);
            let nul = crate::parse::find_byte(rest, 0)
                .ok_or(IndexError::Unsupported("unterminated v4 entry path"))?;
            if let Some((suffix, after_suffix)) = rest.split_at_checked(nul) {
                v4_path.extend_from_slice(suffix);
                tail = after_suffix.get(1..).unwrap_or_default();
            } else {
                return Err(IndexError::Unsupported("unterminated v4 entry path"));
            }
            on_entry(EntryRef {
                path: &v4_path,
                mode,
                assume_unchanged,
                skip_worktree,
                intent_to_add,
                stage,
            });
        }
    } else {
        for _ in 0..entry_count {
            let Some((header, after_hdr)) = tail.split_at_checked(fixed_len) else {
                return Err(IndexError::Unsupported("truncated entry header"));
            };
            let (mode, flags) = header_mode_and_flags(header)?;
            let assume_unchanged = (flags & FLAG_ASSUME_VALID) != 0;
            let extended = (flags & FLAG_EXTENDED) != 0;
            let stage = ((flags & FLAG_STAGE_MASK) >> 12) as u8;
            let name_len = usize::from(flags & FLAG_NAME_MASK);

            let (skip_worktree, intent_to_add, rest, hdr_len) = if extended {
                if version < 3 {
                    return Err(IndexError::Unsupported("extended flag in v2 index"));
                }
                let Some((ext_slice, rest)) = after_hdr.split_at_checked(2) else {
                    return Err(IndexError::Unsupported("truncated u16"));
                };
                let Some(ext_bytes) = ext_slice.first_chunk::<2>() else {
                    return Err(IndexError::Unsupported("truncated u16"));
                };
                let ext_flags = u16::from_be_bytes(*ext_bytes);
                (
                    (ext_flags & EXT_FLAG_SKIP_WORKTREE) != 0,
                    (ext_flags & EXT_FLAG_INTENT_TO_ADD) != 0,
                    rest,
                    fixed_len.wrapping_add(2),
                )
            } else {
                (false, false, after_hdr, fixed_len)
            };

            let actual_len = if name_len < usize::from(FLAG_NAME_MASK) {
                if rest.get(name_len) != Some(&0) {
                    return Err(IndexError::Unsupported("missing NUL after entry path"));
                }
                name_len
            } else {
                crate::parse::find_byte(rest, 0)
                    .ok_or(IndexError::Unsupported("unterminated long entry path"))?
            };
            let Some(path) = rest.get(..actual_len) else {
                return Err(IndexError::Unsupported("entry path out of bounds"));
            };
            // hdr_len <= 76 and actual_len < rest.len() <= isize::MAX - hash_len (hash_len >= 20),
            // so raw_len + 8 cannot overflow usize.
            let raw_len = hdr_len.wrapping_add(actual_len);
            let padded_len = raw_len.wrapping_add(8) & !7;
            tail =
                tail.get(padded_len..).ok_or(IndexError::Unsupported("padded entry past body"))?;
            on_entry(EntryRef {
                path,
                mode,
                assume_unchanged,
                skip_worktree,
                intent_to_add,
                stage,
            });
        }
    }

    // Walk every extension up to the final checksum trailer. Per gitformat-index(5),
    // any extension whose signature begins with an ASCII lowercase byte (such as
    // `link` for split-index or `sdir` for sparse-index) is mandatory.
    while !tail.is_empty() {
        let Some((ext_hdr, after_hdr)) = tail.split_at_checked(8) else {
            return Err(IndexError::Unsupported("truncated extension signature"));
        };
        let first = *ext_hdr.first().ok_or(IndexError::Unsupported("empty extension signature"))?;
        if first.is_ascii_lowercase() {
            return Err(IndexError::Unsupported("mandatory index extension"));
        }
        if !first.is_ascii_uppercase() {
            return Err(IndexError::Unsupported("invalid extension signature"));
        }
        let Some(len_bytes) = ext_hdr.last_chunk::<4>() else {
            return Err(IndexError::Unsupported("truncated u32"));
        };
        let ext_len = u32::from_be_bytes(*len_bytes) as usize;
        tail = after_hdr
            .get(ext_len..)
            .ok_or(IndexError::Unsupported("truncated extension payload"))?;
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
    let mut pending: Vec<(usize, &[u8])> = Vec::with_capacity(prefixes.len());
    let mut first_bits = [0_u64; 4];
    for (idx, p) in prefixes.iter().enumerate() {
        let norm = p.trim_end_matches('/').as_bytes();
        if let Some(&b) = norm.first() {
            if let Some(word) = first_bits.get_mut(usize::from(b >> 6)) {
                *word |= 1_u64 << (b & 63);
            }
            pending.push((idx, norm));
        }
    }
    if pending.is_empty() {
        return Ok(BTreeSet::new());
    }
    let mut matched_indices: Vec<usize> = Vec::with_capacity(pending.len());
    parse_bytes(&data, resolved.hash_len, |entry| {
        if pending.is_empty() {
            return;
        }
        let Some(&b0) = entry.path.first() else {
            return;
        };
        let word = first_bits.get(usize::from(b0 >> 6)).copied().unwrap_or(0);
        if (word & (1_u64 << (b0 & 63))) == 0 {
            return;
        }
        let mut i = 0usize;
        while let Some(&(idx, prefix)) = pending.get(i) {
            let hits = entry.path == prefix
                || (entry.path.len() > prefix.len()
                    && entry.path.starts_with(prefix)
                    && entry.path.get(prefix.len()) == Some(&b'/'));
            if hits {
                matched_indices.push(idx);
                pending.swap_remove(i);
            } else {
                i = i.wrapping_add(1);
            }
        }
    })?;
    let mut out = BTreeSet::new();
    for idx in matched_indices {
        if let Some(prefix) = prefixes.get(idx) {
            out.insert(prefix.clone());
        }
    }
    Ok(out)
}

#[cfg(test)]
#[path = "index_tests.rs"]
mod tests;

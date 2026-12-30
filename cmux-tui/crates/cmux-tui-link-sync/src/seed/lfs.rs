//! Git LFS files in a seed (RFD 0066 piece 13): which tracked files are LFS pointers, and for
//! each, whether the Mac holds the real content (`.git/lfs/objects/aa/bb/<oid>`) or only the
//! pointer because the object was never fetched.
//!
//! The work commit stores what git's clean filter produced: a pointer file of a few lines. The
//! bundle carries pointers, never content, and the machine can pull content only for objects
//! GitHub has. So content only this Mac has is named ([`skipped`]) and can be staged for
//! upload ([`stage_objects`], which checks every object's SHA-256 first). Off unless
//! `CMUX_SEED_LFS` is `1`: [`enabled`].

use cmux_process::Stdio;
use cmux_tui_util::sort::SliceSortErased as _;
use std::io::{Read as _, Seek as _, Write as _};
use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use super::git;
use super::plan::Skipped;

/// A pointer file is a few short lines; git-lfs itself stops reading at this size.
const POINTER_MAX: usize = 1024;
const VERSION: &str = "version https://git-lfs.github.com/spec/v1";

/// What a pointer file names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pointer {
    /// Lowercase hex SHA-256 of the content.
    pub oid: String,
    pub size: u64,
}

/// One LFS-tracked file of the work commit.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LfsFile {
    pub path: String,
    pub oid: String,
    pub size: u64,
    /// The Mac holds the whole content in its LFS store.
    pub present: bool,
}

/// Whether the seed looks at LFS files at all (`CMUX_SEED_LFS=1`).
pub fn enabled() -> bool {
    std::env::var("CMUX_SEED_LFS").is_ok_and(|value| value == "1")
}

/// The pointer a file's bytes spell, or None when they are anything else (real content that
/// was committed without the filter, a text file, a look-alike).
pub fn parse_pointer(bytes: &[u8]) -> Option<Pointer> {
    if bytes.len() > POINTER_MAX || !bytes.starts_with(VERSION.as_bytes()) {
        return None;
    }
    let text = std::str::from_utf8(bytes).ok()?;
    let mut lines = text.lines();
    if lines.next()? != VERSION {
        return None;
    }
    let (mut oid, mut size): (Option<&str>, Option<u64>) = (None, None);
    for line in lines {
        if let Some(rest) = line.strip_prefix("oid sha256:") {
            let valid =
                rest.len() == 64 && rest.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
            if !valid || oid.replace(rest).is_some() {
                return None;
            }
        } else if let Some(rest) = line.strip_prefix("size ")
            && size.replace(rest.parse::<u64>().ok()?).is_some()
        {
            return None;
        }
    }
    Some(Pointer { oid: oid?.to_owned(), size: size? })
}

/// Where the LFS store keeps an object under `lfs_dir` (`.git/lfs`).
pub fn object_path(lfs_dir: &Path, oid: &str) -> PathBuf {
    let (Some(first), Some(second)) = (oid.get(0..2), oid.get(2..4)) else {
        return lfs_dir.join("objects").join(oid);
    };
    if oid.as_bytes().contains(&b'/') {
        return lfs_dir.join("objects").join(first).join(second).join(oid);
    }
    let base = lfs_dir.as_os_str();
    let sep = usize::from(!base.is_empty() && !base.as_encoded_bytes().ends_with(b"/"));
    let mut out = std::ffi::OsString::with_capacity(base.len() + sep + 14 + oid.len());
    out.push(base);
    if sep == 1 {
        out.push("/");
    }
    out.push("objects/");
    out.push(first);
    out.push("/");
    out.push(second);
    out.push("/");
    out.push(oid);
    PathBuf::from(out)
}

fn holds(lfs_dir: &Path, pointer: &Pointer) -> bool {
    std::fs::metadata(object_path(lfs_dir, &pointer.oid))
        .is_ok_and(|meta| meta.is_file() && meta.len() == pointer.size)
}

/// Every LFS pointer in `commit`'s tree, sorted by path, with whether its content is in
/// `lfs_dir`. Empty when git cannot say.
pub(super) fn scan(top: &Path, lfs_dir: &Path, commit: &str) -> Vec<LfsFile> {
    scan_inner(top, lfs_dir, commit).unwrap_or_default()
}

#[inline]
fn parse_ascii_usize(bytes: &[u8]) -> Option<usize> {
    let bytes = bytes.strip_prefix(b"+").unwrap_or(bytes);
    if bytes.is_empty() {
        return None;
    }
    let mut out = 0usize;
    for &b in bytes {
        if !b.is_ascii_digit() {
            return None;
        }
        out = out.checked_mul(10)?.checked_add(usize::from(b - b'0'))?;
    }
    Some(out)
}

#[inline]
fn next_ascii_token<'a>(s: &mut &'a [u8]) -> Option<&'a [u8]> {
    let start = s.iter().position(|b| !b.is_ascii_whitespace())?;
    let rest = s.get(start..)?;
    let end = rest.iter().position(|b| b.is_ascii_whitespace()).unwrap_or(rest.len());
    let (tok, tail) = rest.split_at_checked(end)?;
    *s = tail;
    Some(tok)
}

/// Small non-symlink blob `(oid, path)` pairs from `git ls-tree -r -l -z` output.
pub(crate) fn ls_tree_candidates(listing: &[u8]) -> Vec<(String, String)> {
    // `<mode> blob <oid> <size>\t<path>` per NUL-terminated entry.
    let mut candidates: Vec<(String, String)> = Vec::new();
    for entry in listing.split(|&b| b == 0).filter(|entry| !entry.is_empty()) {
        // Fast path for standard ASCII git ls-tree header: `<mode> blob <oid> <size>\t<path>`
        let mut cur = entry;
        let Some(tab) = cur.iter().position(|&b| b == b'\t') else { continue };
        let (Some(head), Some(name)) = (cur.get(..tab), cur.get(tab + 1..)) else { continue };
        cur = head;
        // Standard git ls-tree headers are pure ASCII; check tokens in one pass and only
        // fall back to Unicode split_whitespace if a non-ASCII byte appears in `head`.
        let mut saw_non_ascii = false;
        let mode = next_ascii_token(&mut cur);
        let kind = next_ascii_token(&mut cur);
        let oid = next_ascii_token(&mut cur);
        let size = next_ascii_token(&mut cur);
        let extra = next_ascii_token(&mut cur);
        if let (Some(mode), Some(kind), Some(oid), Some(size), None) =
            (mode, kind, oid, size, extra)
        {
            if kind == b"blob" && mode != b"120000" {
                if parse_ascii_usize(size).is_some_and(|sz| sz <= POINTER_MAX) {
                    if oid.is_ascii() {
                        if let Ok(oid_str) = std::str::from_utf8(oid) {
                            candidates.push((
                                oid_str.to_owned(),
                                String::from_utf8_lossy(name).into_owned(),
                            ));
                        }
                    } else {
                        saw_non_ascii = true;
                    }
                }
            } else if !head.is_ascii() {
                saw_non_ascii = true;
            }
        } else if !head.is_ascii() {
            saw_non_ascii = true;
        }
        if saw_non_ascii {
            let meta = String::from_utf8_lossy(head);
            let mut fields = meta.split_whitespace();
            let (Some(mode), Some(kind), Some(oid), Some(size), None) =
                (fields.next(), fields.next(), fields.next(), fields.next(), fields.next())
            else {
                continue;
            };
            if kind != "blob" || mode == "120000" {
                continue;
            }
            if size.parse::<usize>().is_ok_and(|sz| sz <= POINTER_MAX) {
                candidates.push((oid.to_owned(), String::from_utf8_lossy(name).into_owned()));
            }
        }
    }
    candidates
}

/// Parses `git cat-file --batch` stdout corresponding to `candidates` without per-entry header
/// allocations, returning `(path, pointer)` pairs in input order.
pub(crate) fn parse_cat_file_batch(
    out: &[u8],
    candidates: Vec<(String, String)>,
) -> Result<Vec<(String, Pointer)>, String> {
    let mut pointers = Vec::new();
    let mut at = 0usize;
    for (_, path) in candidates {
        let Some(rest) = out.get(at..) else { break };
        let Some(nl) = rest.iter().position(|&b| b == b'\n') else { break };
        let header = rest.get(..nl).unwrap_or_default();
        at += nl + 1;
        let Some(len) = header.split(|&b| b == b' ').nth(2).and_then(parse_ascii_usize) else {
            continue; // `<oid> missing`: no body follows
        };
        let end = at.checked_add(len).ok_or("short cat-file answer")?;
        let body = out.get(at..end).ok_or("short cat-file answer")?;
        at = end.saturating_add(1);
        if let Some(pointer) = parse_pointer(body) {
            pointers.push((path, pointer));
        }
    }
    Ok(pointers)
}

fn scan_inner(top: &Path, lfs_dir: &Path, commit: &str) -> Result<Vec<LfsFile>, String> {
    let listing = git::output(git::at(top).args(["ls-tree", "-r", "-l", "-z", commit]))?;
    let candidates = ls_tree_candidates(&listing);
    if candidates.is_empty() {
        return Ok(Vec::new());
    }
    // The oids go in through a file, so a full pipe cannot stall git.
    let mut input = tempfile::tempfile().map_err(|error| error.to_string())?;
    let mut oid_buf = Vec::with_capacity(candidates.len().saturating_mul(41));
    for (oid, _) in &candidates {
        oid_buf.extend_from_slice(oid.as_bytes());
        oid_buf.push(b'\n');
    }
    input.write_all(&oid_buf).map_err(|error| error.to_string())?;
    input.rewind().map_err(|error| error.to_string())?;
    let mut command = git::at(top);
    command.args(["cat-file", "--batch"]).stdin(Stdio::from(input)).stdout(Stdio::piped());
    let mut child = command.spawn().map_err(|error| format!("cannot run git: {error}"))?;
    let mut out = Vec::new();
    child.stdout.take().ok_or("no stdout")?.read_to_end(&mut out).map_err(|e| e.to_string())?;
    let status = child.wait().map_err(|error| error.to_string())?;
    if !status.success() {
        return Err(format!("git cat-file exited with {status}"));
    }
    let mut files: Vec<LfsFile> = parse_cat_file_batch(&out, candidates)?
        .into_iter()
        .map(|(path, pointer)| {
            let present = holds(lfs_dir, &pointer);
            LfsFile { path, oid: pointer.oid, size: pointer.size, present }
        })
        .collect();
    files.sort_by_erased(|a, b| a.path.cmp(&b.path));
    Ok(files)
}

/// The files whose pointer the bundle carries but whose content the Mac does not hold, named
/// the way the plan names what it left out.
pub fn skipped(files: &[LfsFile]) -> Vec<Skipped> {
    files
        .iter()
        .filter(|file| !file.present)
        .map(|file| Skipped {
            path: file.path.clone(),
            why: format!(
                "LFS file not fetched on this Mac ({} bytes); only its pointer goes",
                file.size
            ),
            raw: file.path.as_bytes().to_vec(),
        })
        .collect()
}

/// Copies the content of every present file into `dest/objects/aa/bb/<oid>` (the layout of
/// `.git/lfs`), once per object, after checking its SHA-256 against the pointer. Returns the
/// bytes staged. A mismatch is an error naming the file: nothing corrupt is sent.
fn decode_hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        _ => None,
    }
}

/// Decodes a 64-character lowercase hex SHA-256 string into raw bytes without allocating.
fn decode_hex_32(hex: &str) -> Option<[u8; 32]> {
    let bytes = hex.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (dst, pair) in out.iter_mut().zip(bytes.chunks_exact(2)) {
        let &[hi_b, lo_b] = pair else { return None };
        let hi = decode_hex_nibble(hi_b)?;
        let lo = decode_hex_nibble(lo_b)?;
        *dst = (hi << 4) | lo;
    }
    Some(out)
}

pub fn stage_objects(files: &[LfsFile], lfs_dir: &Path, dest: &Path) -> Result<u64, String> {
    const STREAM_BUF_BYTES: usize = 512 * 1024;
    let mut total = 0;
    let mut seen = std::collections::HashSet::new();
    let mut buf = Vec::new();
    for file in files.iter().filter(|file| file.present) {
        if !seen.insert(file.oid.as_str()) {
            continue;
        }
        let from = object_path(lfs_dir, &file.oid);
        let mut reader =
            std::fs::File::open(&from).map_err(|error| format!("{}: {error}", file.path))?;
        let to = object_path(dest, &file.oid);
        let parent = to.parent().ok_or("no parent")?;
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        let mut tmp = tempfile::NamedTempFile::new_in(parent)
            .map_err(|error| format!("{}: {error}", file.path))?;
        if buf.is_empty() {
            buf.resize(STREAM_BUF_BYTES, 0);
        }
        let mut hasher = Sha256::new();
        loop {
            let n = match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(format!("{}: {error}", file.path)),
            };
            let Some(chunk) = buf.get(..n) else { break };
            hasher.update(chunk);
            tmp.write_all(chunk).map_err(|error| format!("{}: {error}", file.path))?;
        }
        let digest: [u8; 32] = hasher.finalize().into();
        if decode_hex_32(&file.oid).is_none_or(|expected| expected != digest) {
            return Err(format!("{}: LFS object does not match its pointer", file.path));
        }
        tmp.persist(&to).map_err(|error| format!("{}: {}", file.path, error.error))?;
        total += file.size;
    }
    Ok(total)
}

//! The smaller files of a channel binary (RFD 0166, "Cloud machine and acpmux
//! binary updates"), which an update reads before the binary itself:
//!
//! - `<url>.from-<sha256 of the installed binary>.zst`: `zstd --patch-from`
//!   against the build this machine runs, a few percent of the binary one
//!   build behind;
//! - `<url>.zst`: the whole binary compressed, about a third of it.
//!
//! CI writes both beside the binary (scripts/cas/machine_update_files.py) and
//! neither is signed: [`stage`] keeps a rebuilt file only when it has the
//! signed size and sha256 of the channel's binary, and
//! [`store::add_entry`](super::store::add_entry) checks the sha256 again. A
//! file that is missing, cut short, wrong or too large for this machine's
//! free memory costs one request and the caller downloads the binary itself,
//! so these files can make an update smaller and never stop one.

use std::fs;
use std::io::{self, Read as _};
use std::path::{Path, PathBuf};

use super::channel::{Binary, CMUX_TUI};
use super::store::{self, STORE_DIR};
use super::{Plan, role};
use crate::config::Paths;

/// The largest window a published file may use (`zstd --long=31`).
const WINDOW_LOG_MAX: u32 = 31;
/// Memory a decode needs beyond the old binary (read whole) and the window
/// (at most the new binary): the decoder's own buffers and room to spare.
/// Measured with the zstd command line on the 233 MB x86_64 build
/// (2026-12-01): 459 MB at peak for a patch, 134 MB for the `.zst`, each
/// decoded in about half a second.
const MEMORY_SLACK: u64 = 128 << 20;

/// Which smaller file rebuilt the binary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Kind {
    /// `<url>.from-<old sha256>.zst`.
    Patch,
    /// `<url>.zst`.
    Packed,
}

impl Kind {
    pub(super) fn word(self) -> &'static str {
        match self {
            Kind::Patch => "a patch from the installed build",
            Kind::Packed => "the compressed binary",
        }
    }
}

/// The installed build of the binary an update replaces: its sha256 and its
/// file in the store.
pub(super) struct Old<'a> {
    pub sha256: &'a str,
    pub file: &'a Path,
}

/// One binary of `plan` into `file`: from a patch against the installed
/// build or from the compressed binary when one of them gives it
/// ([`stage`]), else the binary itself. `get` is the caller's download.
pub(super) fn download(
    paths: &Paths,
    plan: &Plan,
    bin: &Binary,
    name: &str,
    file: &Path,
    get: &mut dyn FnMut(&Binary, &Path) -> Result<(), String>,
) -> Result<(), String> {
    let old_sha = if name == CMUX_TUI { &plan.old_cmux_tui } else { &plan.old_cmux_tui_hook };
    let old_file = paths.at(STORE_DIR).join(old_sha).join(name);
    let old = Old { sha256: old_sha, file: &old_file };
    match stage(bin, Some(&old), file, memory_available(), get) {
        Some(kind) => {
            let short = bin.sha256.get(..12).unwrap_or(&bin.sha256);
            role::log(&format!("{name} {short} rebuilt from {}", kind.word()));
            Ok(())
        }
        None => get(bin, file).map_err(|e| format!("downloading {}: {e}", bin.url)),
    }
}

/// The files to try, smallest first, each with the memory its decode needs.
/// No patch from the same build, nor from a build whose file is not there.
pub(super) fn tries(bin: &Binary, old: Option<&Old<'_>>) -> Vec<(Kind, String, u64)> {
    let mut out = Vec::new();
    let old_size = old
        .filter(|old| old.sha256 != bin.sha256)
        .and_then(|old| fs::metadata(old.file).ok().map(|meta| (old.sha256, meta.len())));
    if let Some((sha, size)) = old_size {
        out.push((
            Kind::Patch,
            format!("{}.from-{sha}.zst", bin.url),
            // The old binary in memory, and a window as large as the new one.
            size.saturating_add(bin.size).saturating_add(MEMORY_SLACK),
        ));
    }
    out.push((Kind::Packed, format!("{}.zst", bin.url), bin.size.saturating_add(MEMORY_SLACK)));
    out
}

/// `file` rebuilt from the smallest file that gives the channel's binary:
/// `get` downloads a URL into a path (at most `size` bytes), as the caller's
/// own download of the binary does. None when no file did, and then `file`
/// is not there. `memory` is the memory this machine can give a decode
/// ([`memory_available`]); a file that needs more is not asked for.
pub(super) fn stage(
    bin: &Binary,
    old: Option<&Old<'_>>,
    file: &Path,
    memory: Option<u64>,
    get: &mut dyn FnMut(&Binary, &Path) -> Result<(), String>,
) -> Option<Kind> {
    let packed = packed_path(file);
    for (kind, url, needs) in tries(bin, old) {
        if memory.is_some_and(|free| free < needs) {
            continue;
        }
        let _ = fs::remove_file(&packed);
        // Never larger than the binary: a patch or a `.zst` that is, is not worth reading.
        let ask = Binary { url, sha256: bin.sha256.clone(), size: bin.size };
        let rebuilt = get(&ask, &packed).is_ok()
            && match (kind, old) {
                (Kind::Patch, Some(old)) => {
                    fs::read(old.file).and_then(|old| unpack(&packed, &old, file, bin.size)).is_ok()
                }
                _ => unpack(&packed, &[], file, bin.size).is_ok(),
            }
            && store::sha256_file(file).is_ok_and(|got| got == bin.sha256);
        let _ = fs::remove_file(&packed);
        if rebuilt {
            return Some(kind);
        }
        let _ = fs::remove_file(file);
    }
    None
}

fn packed_path(file: &Path) -> PathBuf {
    let mut name = file.as_os_str().to_owned();
    name.push(".zst");
    PathBuf::from(name)
}

/// `packed` decoded into `to`, against `old` when it is not empty (the
/// prefix `zstd --patch-from` encoded against). An error unless the result
/// is exactly `size` bytes; never more than `size + 1` bytes are written.
fn unpack(packed: &Path, old: &[u8], to: &Path, size: u64) -> io::Result<()> {
    let input = io::BufReader::new(fs::File::open(packed)?);
    let mut decoder = if old.is_empty() {
        zstd::stream::read::Decoder::with_buffer(input)?
    } else {
        zstd::stream::read::Decoder::with_ref_prefix(input, old)?
    };
    decoder.window_log_max(WINDOW_LOG_MAX)?;
    let mut out = fs::File::create(to)?;
    let written = io::copy(&mut decoder.take(size.saturating_add(1)), &mut out)?;
    out.sync_all()?;
    if written != size {
        return Err(io::Error::other(format!("{written} bytes, not {size}")));
    }
    Ok(())
}

/// `MemAvailable` of /proc/meminfo, in bytes. None where there is no such
/// file (not Linux) or no such line: the caller then tries every file.
pub(super) fn memory_available() -> Option<u64> {
    parse_memory_available(&fs::read_to_string("/proc/meminfo").ok()?)
}

pub(super) fn parse_memory_available(meminfo: &str) -> Option<u64> {
    let line = meminfo.lines().find_map(|line| line.strip_prefix("MemAvailable:"))?;
    let kib: u64 = line.trim().strip_suffix("kB")?.trim().parse().ok()?;
    Some(kib.saturating_mul(1024))
}

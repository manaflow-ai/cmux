//! Projected folders (RFD 0007, `docs/rfd/0007-projected-folders.md` in the HQ repo): a folder on
//! the person's Mac reaches a Cloud machine as a stat-only [`manifest::Manifest`], so the agent's
//! first turn starts in seconds however big the folder is. The machine mounts it ([`mount`],
//! Linux): every `stat`, listing and link is answered from the manifest, a file's bytes are fetched
//! from the Mac on first read ([`Fetch`], over [`link::Link`]) and kept in a cache on the
//! machine's disk, and everything the agent writes lands in an upper folder on the machine
//! ([`overlay`]), never on the Mac.
//!
//! The same overlay projects a git commit on a lane VM ([`git`]): the manifest comes from the
//! commit's tree and the bytes from the host's own git object store, so a checkout costs one tree
//! listing and writes no files.

pub mod away;
pub mod cdc;
pub mod chat_ns;
pub mod git;
#[cfg(unix)]
pub mod git_swap;
#[cfg(unix)]
pub mod hold;
pub mod layer;
pub mod link;
pub mod listing_patch;
pub mod lower;
pub mod manifest;
#[cfg(all(unix, feature = "nfs"))]
pub mod nfs;
#[cfg(unix)]
pub mod overlay;
pub mod peers;
#[cfg(unix)]
pub mod reap;
#[cfg(unix)]
pub mod repo_archive;
pub mod revision;
pub mod s3;
#[cfg(unix)]
pub mod share;
#[cfg(any(target_os = "linux", target_os = "macos", test))]
pub mod sparse;
#[cfg(unix)]
pub mod state;
pub mod store_fetch;
pub mod sync_status;
pub mod tune;
pub mod upload;
#[cfg(unix)]
pub mod upper;
pub mod way_back;
pub mod whiteouts;
pub mod wire;

#[cfg(target_os = "linux")]
pub mod mount;

#[cfg(test)]
mod test_mac;

/// The git settings a repository read through a projection needs: the Mac's `.git/index` holds
/// the Mac's inode, owner and ctime for each file, which the mount cannot serve (it serves its
/// own), so git's default stat check finds every entry changed and reads every tracked file to
/// hash it, fetching the whole tree from the Mac (the start matrix's Big Mac folder row: minutes
/// before a first turn on microsoft/vscode). `minimal` compares size, mode and the mtime's
/// seconds, which the manifest carries from the Mac; `trustctime` off drops ctime. The swapped
/// repository sets them in its config (`git_swap`); a `.git` that stays projected gets them from
/// whoever starts git there (acpmux `projected_git_env`).
pub const GIT_STAT_CONFIG: [(&str, &str); 2] =
    [("core.checkStat", "minimal"), ("core.trustctime", "false")];

/// Why a fetch of a file's bytes from the Mac failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FetchError {
    /// The file changed on the Mac since the manifest.
    Changed,
    /// The Mac could not read it.
    Failed,
    /// The Mac never shares it.
    Refused,
    /// No stream to the Mac (it is asleep or offline) within the wait.
    Away,
}

impl FetchError {
    /// The `errno` a read that failed this way answers with.
    #[must_use]
    pub fn errno(self) -> i32 {
        match self {
            Self::Changed => libc::ESTALE,
            Self::Failed => libc::EIO,
            Self::Refused => libc::EACCES,
            Self::Away => libc::EHOSTDOWN,
        }
    }
}

/// What a fetch answered: the bytes of the file the manifest listed, or the file re-listed after
/// it changed (RFD 0007, hard case 7): its stat now and bytes of it as it is now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fetched {
    Same(Vec<u8>),
    Restated(wire::Restat, Vec<u8>),
}

/// Where a projection's file bytes come from.
pub trait Fetch: Send + Sync {
    /// `len` bytes of file `entry` at `offset` (fewer at its end).
    fn read(&self, entry: u32, offset: u64, len: u32) -> Result<Vec<u8>, FetchError>;
    /// The whole of each file in `entries`, in that order.
    fn batch(&self, entries: &[u32]) -> Vec<Result<Vec<u8>, FetchError>>;
    /// [`Fetch::read`], also answering a file that changed since the manifest with its new stat
    /// and bytes. A source whose files never change answers [`Fetched::Same`].
    fn read_fresh(&self, entry: u32, offset: u64, len: u32) -> Result<Fetched, FetchError> {
        self.read(entry, offset, len).map(Fetched::Same)
    }
    /// [`Fetch::batch`], with [`Fetch::read_fresh`]'s answers.
    fn batch_fresh(&self, entries: &[u32]) -> Vec<Result<Fetched, FetchError>> {
        self.batch(entries).into_iter().map(|answer| answer.map(Fetched::Same)).collect()
    }
    /// Whether the overlay keeps what this source answers in its cache folder, and reads a
    /// folder's other small files ahead. A source already on the machine's disk, such as a git
    /// object store, says no: a second copy would only cost disk.
    fn cache(&self) -> bool {
        true
    }
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Encodes `bytes` as lowercase ASCII hex in a single allocation without `format!`.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = Vec::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        let hi = HEX_LOWER.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
        let lo = HEX_LOWER.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        out.push(hi);
        out.push(lo);
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Encodes a 32-byte digest as lowercase ASCII hex into a stack buffer (zero heap allocation).
pub(crate) fn hex_32_buf(bytes: &[u8; 32]) -> [u8; 64] {
    let mut out = [b'0'; 64];
    for (idx, &byte) in bytes.iter().enumerate() {
        let off = idx.saturating_mul(2);
        if let Some(dst) = out.get_mut(off..off.saturating_add(2))
            && let (Some(&hi), Some(&lo)) =
                (HEX_LOWER.get(usize::from(byte >> 4)), HEX_LOWER.get(usize::from(byte & 0x0f)))
        {
            dst.copy_from_slice(&[hi, lo]);
        }
    }
    out
}

#[inline]
fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte.saturating_sub(b'0')),
        b'a'..=b'f' => Some(byte.saturating_sub(b'a').saturating_add(10)),
        b'A'..=b'F' => Some(byte.saturating_sub(b'A').saturating_add(10)),
        _ => None,
    }
}

/// Returns the low 32 bits of `v` without a truncating `as` cast (for 32-bit git index fields).
#[inline]
pub(crate) fn low32_u64(v: u64) -> u32 {
    let [b0, b1, b2, b3, ..] = v.to_le_bytes();
    u32::from_le_bytes([b0, b1, b2, b3])
}

/// Decodes a 64-byte ASCII hex digest into `[u8; 32]`.
pub(crate) fn unhex_32(text: &str) -> Option<[u8; 32]> {
    let bytes = text.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (dst, &[hi_b, lo_b]) in out.iter_mut().zip(bytes.as_chunks::<2>().0) {
        let hi = hex_nibble(hi_b)?;
        let lo = hex_nibble(lo_b)?;
        *dst = (hi << 4) | lo;
    }
    Some(out)
}

#[cfg(test)]
mod hex_tests {
    use super::*;

    #[test]
    fn hex_helpers_round_trip_and_reject_invalid() {
        let sample: [u8; 32] =
            std::array::from_fn(|i| u8::try_from(i.wrapping_mul(9)).unwrap_or(0));
        let lower = hex_lower(&sample);
        let buf = hex_32_buf(&sample);
        assert_eq!(std::str::from_utf8(&buf).ok(), Some(lower.as_str()));
        assert_eq!(unhex_32(&lower), Some(sample));
        assert_eq!(unhex_32(&lower.to_ascii_uppercase()), Some(sample));
        assert_eq!(unhex_32("short"), None);
        assert_eq!(unhex_32(&format!("zz{}", lower.get(2..).unwrap_or_default())), None);
    }
}

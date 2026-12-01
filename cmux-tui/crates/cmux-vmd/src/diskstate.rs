//! What cmux-vmd keeps on disk between a machine's runs: the diff merge behind a second pause to
//! disk, finishing a write-out a daemon restart interrupted, and which snapshots a full or aged
//! store collects. Plain file work, no Firecracker, so the host calls it from `spawn_blocking`.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::unix::fs::{FileExt, MetadataExt};
use std::os::unix::io::AsRawFd;
use std::path::Path;

/// In a write-out directory: Firecracker's `snapshot/create` returned, so its files are whole.
pub const COMPLETE: &str = "complete";
/// In a write-out directory: a diff memory file (dirty pages at their offsets, holes elsewhere)
/// that goes onto the previous write-out's `mem`, instead of a full `mem`.
pub const MEM_DIFF: &str = "mem.diff";

/// Copy every data range of the sparse `diff` onto `base` at the same offsets, then sync `base`.
/// A Firecracker diff snapshot writes exactly the guest pages dirtied since it last loaded or
/// snapshotted, so `base` (the memory file it was loaded from) plus those ranges is the machine's
/// memory now. Copying again gives the same bytes, so an interrupted merge is simply redone.
/// A filesystem without SEEK_DATA reports one data range: everything is copied, still correct.
/// Returns the bytes copied.
pub fn merge_diff(diff: &Path, base: &Path) -> io::Result<u64> {
    let d = File::open(diff)?;
    let b = OpenOptions::new().write(true).open(base)?;
    let len = d.metadata()?.len();
    let base_len = b.metadata()?.len();
    if base_len != len {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("diff is {len} bytes but its base is {base_len}: not this machine's memory"),
        ));
    }
    let fd = d.as_raw_fd();
    let mut buf = vec![0u8; 1 << 20];
    let mut off: u64 = 0;
    let mut copied = 0;
    while off < len {
        let Some((start, end)) = next_data(fd, off, len)? else { break };
        let mut p = start;
        while p < end {
            let n = usize::try_from(end - p).unwrap_or(usize::MAX).min(buf.len());
            let chunk = buf
                .get_mut(..n)
                .ok_or_else(|| io::Error::other(format!("chunk of {n} bytes over its buffer")))?;
            d.read_exact_at(chunk, p)?;
            b.write_all_at(chunk, p)?;
            p += n as u64;
        }
        copied += end - start;
        off = end;
    }
    b.sync_data()?;
    Ok(copied)
}

/// The next data range at or after `off`, clipped to `len`; None past the last one.
fn next_data(fd: i32, off: u64, len: u64) -> io::Result<Option<(u64, u64)>> {
    let off = i64::try_from(off).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // SAFETY: lseek on a descriptor this function's caller holds open; no memory is passed.
    let start = unsafe { libc::lseek(fd, off, libc::SEEK_DATA) };
    if start < 0 {
        let e = io::Error::last_os_error();
        return if e.raw_os_error() == Some(libc::ENXIO) { Ok(None) } else { Err(e) };
    }
    // SAFETY: as above.
    let end = unsafe { libc::lseek(fd, start, libc::SEEK_HOLE) };
    if end < 0 {
        return Err(io::Error::last_os_error());
    }
    let (start, end) = (start as u64, (end as u64).min(len));
    Ok((start < end).then_some((start, end)))
}

/// Bytes a file or directory tree takes on disk (allocated blocks, so holes are free).
pub fn allocated_bytes(path: &Path) -> u64 {
    let Ok(meta) = std::fs::symlink_metadata(path) else { return 0 };
    if !meta.is_dir() {
        return meta.blocks() * 512;
    }
    std::fs::read_dir(path)
        .map(|it| it.flatten().map(|e| allocated_bytes(&e.path())).sum())
        .unwrap_or(0)
}

/// Make a finished write-out in `next` the machine's pause in `pause`: merge a diff onto the
/// previous `pause/mem` and take the new vmstate, or swap a full one in whole. Run after the
/// machine's Firecracker is gone (a diff merged under a live MAP_PRIVATE mapping could show it
/// pages from the future), and safe to run again after a crash part way.
pub fn finish_write_out(next: &Path, pause: &Path) -> io::Result<u64> {
    if !next.join(COMPLETE).is_file() {
        return Err(io::Error::new(io::ErrorKind::NotFound, "write-out never completed"));
    }
    if next.join(MEM_DIFF).is_file() {
        let copied = merge_diff(&next.join(MEM_DIFF), &pause.join("mem"))?;
        std::fs::rename(next.join("vmstate"), pause.join("vmstate"))?;
        std::fs::remove_dir_all(next)?;
        return Ok(copied);
    }
    let bytes = std::fs::metadata(next.join("mem"))?.len();
    let _ = std::fs::remove_dir_all(pause);
    std::fs::rename(next, pause)?;
    let _ = std::fs::remove_file(pause.join(COMPLETE));
    Ok(bytes)
}

/// A snapshot as the collector sees it.
#[derive(Debug, Clone)]
pub struct SnapUse {
    pub id: String,
    /// When a fork last read it (or it was taken), ms since the Unix epoch.
    pub last_used_ms: u64,
    pub bytes: u64,
    /// A template names it, a machine still maps its memory, or a fork is reading it now.
    pub held: bool,
}

/// Which snapshots to delete: every unheld one unused for longer than `ttl_ms`, then, while the
/// store (snapshots plus `other_bytes`, the machines' own files) is over `budget_bytes`, unheld
/// ones least recently used first. A held snapshot is never chosen, so a store over budget on held
/// data alone stays over it. `None`/0 turns each bound off.
pub fn plan_gc(
    snaps: &[SnapUse],
    now_ms: u64,
    ttl_ms: Option<u64>,
    budget_bytes: u64,
    other_bytes: u64,
) -> Vec<String> {
    let mut free: Vec<&SnapUse> = snaps.iter().filter(|s| !s.held).collect();
    free.sort_by_key(|s| (s.last_used_ms, s.id.clone()));
    let mut total: u64 = other_bytes + snaps.iter().map(|s| s.bytes).sum::<u64>();
    let mut out = Vec::new();
    for s in free {
        let expired = ttl_ms.is_some_and(|ttl| now_ms.saturating_sub(s.last_used_ms) > ttl);
        let over = budget_bytes > 0 && total > budget_bytes;
        if expired || over {
            total = total.saturating_sub(s.bytes);
            out.push(s.id.clone());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("cmux-vmd-ds-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_diff_lands_on_its_base_at_its_offsets_and_twice_is_once() {
        let d = tmp("merge");
        let page = 4096u64;
        let len = 64 * page;
        let base = d.join("mem");
        std::fs::write(&base, vec![b'a'; len as usize]).unwrap();
        let diff = d.join(MEM_DIFF);
        let f = File::create(&diff).unwrap();
        f.set_len(len).unwrap();
        f.write_all_at(&vec![b'b'; page as usize], 3 * page).unwrap();
        f.write_all_at(&vec![b'c'; 2 * page as usize], 40 * page).unwrap();
        drop(f);
        let copied = merge_diff(&diff, &base).unwrap();
        let got = std::fs::read(&base).unwrap();
        let mut want = vec![b'a'; len as usize];
        want[3 * page as usize..4 * page as usize].fill(b'b');
        want[40 * page as usize..42 * page as usize].fill(b'c');
        assert_eq!(got, want);
        assert!(copied >= 3 * page, "copied {copied}");
        merge_diff(&diff, &base).unwrap();
        assert_eq!(std::fs::read(&base).unwrap(), want, "a redone merge changes nothing");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_diff_of_another_size_is_refused() {
        let d = tmp("size");
        std::fs::write(d.join("mem"), vec![0u8; 8192]).unwrap();
        std::fs::write(d.join(MEM_DIFF), vec![0u8; 4096]).unwrap();
        assert!(merge_diff(&d.join(MEM_DIFF), &d.join("mem")).is_err());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn finishing_a_write_out_takes_a_diff_or_a_full_and_needs_complete() {
        let d = tmp("finish");
        let (pause, next) = (d.join("pause"), d.join("pause.next"));
        std::fs::create_dir_all(&pause).unwrap();
        std::fs::write(pause.join("mem"), b"aaaa").unwrap();
        std::fs::write(pause.join("vmstate"), b"old").unwrap();
        std::fs::create_dir_all(&next).unwrap();
        std::fs::write(next.join("vmstate"), b"new").unwrap();
        std::fs::write(next.join(MEM_DIFF), b"aXaa").unwrap();
        assert!(finish_write_out(&next, &pause).is_err(), "no complete marker: not finished");
        std::fs::write(next.join(COMPLETE), b"").unwrap();
        finish_write_out(&next, &pause).unwrap();
        assert_eq!(std::fs::read(pause.join("mem")).unwrap(), b"aXaa");
        assert_eq!(std::fs::read(pause.join("vmstate")).unwrap(), b"new");
        assert!(!next.exists());
        std::fs::create_dir_all(&next).unwrap();
        std::fs::write(next.join("vmstate"), b"full").unwrap();
        std::fs::write(next.join("mem"), b"zzzz").unwrap();
        std::fs::write(next.join(COMPLETE), b"").unwrap();
        finish_write_out(&next, &pause).unwrap();
        assert_eq!(std::fs::read(pause.join("mem")).unwrap(), b"zzzz");
        assert!(!pause.join(COMPLETE).exists() && !next.exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    fn s(id: &str, used: u64, bytes: u64, held: bool) -> SnapUse {
        SnapUse { id: id.into(), last_used_ms: used, bytes, held }
    }

    #[test]
    fn gc_takes_expired_then_lru_until_under_budget_and_never_a_held_one() {
        let snaps = [
            s("old", 10, 5, false),
            s("held-old", 1, 5, true),
            s("mid", 50, 5, false),
            s("new", 90, 5, false),
        ];
        assert_eq!(plan_gc(&snaps, 100, Some(60), 0, 0), vec!["old"]);
        assert!(plan_gc(&snaps, 100, None, 0, 1 << 40).is_empty(), "no bound set: nothing goes");
        assert_eq!(plan_gc(&snaps, 100, None, 12, 0), vec!["old", "mid"], "20 bytes down to 10");
        assert_eq!(
            plan_gc(&snaps, 100, None, 1, 100),
            vec!["old", "mid", "new"],
            "over on machines' bytes alone: every unheld one goes, the held one stays"
        );
    }
}

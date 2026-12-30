//! macOS `getattrlistbulk(2)` directory scanner for zero-`lstat` sizing and
//! activity walks.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::Instant;

use super::{DirResult, WalkCtx};

pub const BULK_BUF_SIZE: usize = 256 * 1024;

const ATTR_BIT_MAP_COUNT: u16 = 5;
const ATTR_CMN_NAME: u32 = 0x0000_0001;
const ATTR_CMN_DEVID: u32 = 0x0000_0002;
const ATTR_CMN_OBJTYPE: u32 = 0x0000_0008;
const ATTR_CMN_MODTIME: u32 = 0x0000_0400;
const ATTR_CMN_ERROR: u32 = 0x2000_0000;
const ATTR_CMN_RETURNED_ATTRS: u32 = 0x8000_0000;
const ATTR_FILE_ALLOCSIZE: u32 = 0x0000_0004;

const CMN_SIZE_STD_OK: u32 =
    ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE;

const VREG: u32 = 1;
const VDIR: u32 = 2;
const VBLK: u32 = 3;
const VCHR: u32 = 4;
const VLNK: u32 = 5;
const VSOCK: u32 = 6;
const VFIFO: u32 = 7;

#[repr(C)]
#[derive(Clone, Copy)]
struct AttrList {
    bitmapcount: u16,
    reserved: u16,
    commonattr: u32,
    volattr: u32,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct AttributeSet {
    commonattr: u32,
    volattr: u32,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct AttrReference {
    dataoffset: i32,
    length: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Timespec64 {
    tv_sec: i64,
    tv_nsec: i64,
}

unsafe extern "C" {
    fn getattrlistbulk(
        dirfd: libc::c_int,
        attr_list: *mut AttrList,
        attr_buf: *mut libc::c_void,
        buf_size: libc::size_t,
        options: u64,
    ) -> libc::c_int;
}

#[inline]
fn read_unaligned<T: Copy>(buf: &[u8], off: usize) -> Option<T> {
    let size = std::mem::size_of::<T>();
    if off.checked_add(size)? > buf.len() {
        return None;
    }
    // SAFETY: bounds checked above; `T: Copy` has no invariants and
    // `read_unaligned` handles arbitrary alignment.
    Some(unsafe { std::ptr::read_unaligned(buf.as_ptr().add(off).cast::<T>()) })
}

fn open_dir(path: &Path) -> Result<libc::c_int, i32> {
    let raw = path.as_os_str().as_bytes();
    let mut cpath = Vec::with_capacity(raw.len() + 1);
    cpath.extend_from_slice(raw);
    cpath.push(0);
    // SAFETY: `cpath` is NUL-terminated and outlives the open(2) call.
    let fd = unsafe {
        libc::open(
            cpath.as_ptr().cast(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(libc::EIO))
    } else {
        Ok(fd)
    }
}

fn is_fallback_errno(err: i32) -> bool {
    matches!(err, libc::ENOTSUP | libc::EOPNOTSUPP | libc::ENOSYS | libc::EINVAL)
}

/// Scans one directory via `getattrlistbulk(2)`. Returns `None` if the
/// filesystem does not support `getattrlistbulk` (caller falls back to
/// `read_dir` + `symlink_metadata`).
pub fn scan_dir_sizes(
    dir: &Path,
    owner: Option<usize>,
    depth: usize,
    ctx: &WalkCtx<'_>,
    part_totals: &mut [u64],
    buf: &mut [u8],
) -> Option<DirResult> {
    let fd = match open_dir(dir) {
        Ok(fd) => fd,
        Err(_) => {
            return Some(DirResult { total: 0, stats: 0, dirs: 0, subdirs: Vec::new() });
        }
    };

    let mut alist = AttrList {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: ATTR_CMN_RETURNED_ATTRS
            | ATTR_CMN_NAME
            | ATTR_CMN_DEVID
            | ATTR_CMN_OBJTYPE
            | ATTR_CMN_ERROR,
        volattr: 0,
        dirattr: 0,
        fileattr: ATTR_FILE_ALLOCSIZE,
        forkattr: 0,
    };

    let mut total = 0u64;
    let mut stats = 0u64;
    let mut subdirs = Vec::new();
    let check_wanted = owner.is_none() && !ctx.wanted.is_empty() && depth < ctx.max_wanted_depth;
    let mut fallback = false;

    loop {
        if ctx.timed_out.load(Ordering::Relaxed) || Instant::now() >= ctx.deadline {
            ctx.timed_out.store(true, Ordering::Relaxed);
            break;
        }
        // SAFETY: `fd` is an open directory descriptor, `alist` is valid,
        // and `buf` has length `buf.len()`.
        let count =
            unsafe { getattrlistbulk(fd, &mut alist, buf.as_mut_ptr().cast(), buf.len(), 0) };
        if count == 0 {
            break;
        }
        if count < 0 {
            let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if is_fallback_errno(err) {
                fallback = true;
            }
            break;
        }

        let mut pos = 0usize;
        for _ in 0..count {
            let Some(rec_len) = read_unaligned::<u32>(buf, pos) else { break };
            let rec_len = rec_len as usize;
            let Some(rec_end) = pos.checked_add(rec_len) else { break };
            if rec_len < 4 + size_of::<AttributeSet>() {
                break;
            }
            let Some(rec) = buf.get(pos..rec_end) else { break };
            pos = rec_end;
            stats += 1;

            let Some(ret) = read_unaligned::<AttributeSet>(rec, 4) else { continue };

            // Fast path for normal error-free regular files when we do not
            // need the entry name to match a `parts` prefix.
            if !check_wanted
                && ret.commonattr == CMN_SIZE_STD_OK
                && ret.fileattr == ATTR_FILE_ALLOCSIZE
                && read_unaligned::<u32>(rec, 36) == Some(VREG)
            {
                if let Some(alloc) = read_unaligned::<i64>(rec, 40) {
                    let bytes = alloc.max(0) as u64;
                    total += bytes;
                    if let Some(idx) = owner
                        && let Some(slot) = part_totals.get_mut(idx)
                    {
                        *slot += bytes;
                    }
                }
                continue;
            }

            let mut off = 4 + std::mem::size_of::<AttributeSet>();
            if ret.commonattr & ATTR_CMN_ERROR != 0 {
                let Some(err) = read_unaligned::<u32>(rec, off) else { continue };
                off += 4;
                if err != 0 {
                    continue;
                }
            }

            let mut name_slice: Option<&[u8]> = None;
            if ret.commonattr & ATTR_CMN_NAME != 0 {
                let Some(nr) = read_unaligned::<AttrReference>(rec, off) else { continue };
                if nr.dataoffset >= 0 && nr.length > 0 {
                    let nstart = off + nr.dataoffset as usize;
                    let nlen = (nr.length as usize).saturating_sub(1);
                    name_slice = nstart.checked_add(nlen).and_then(|end| rec.get(nstart..end));
                }
                off += std::mem::size_of::<AttrReference>();
            }

            let mut dev = None;
            if ret.commonattr & ATTR_CMN_DEVID != 0 {
                if let Some(d) = read_unaligned::<libc::dev_t>(rec, off) {
                    dev = Some(d as u64);
                }
                off += std::mem::size_of::<libc::dev_t>();
            }

            let mut objtype = 0u32;
            if ret.commonattr & ATTR_CMN_OBJTYPE != 0 {
                if let Some(t) = read_unaligned::<u32>(rec, off) {
                    objtype = t;
                }
                off += 4;
            }

            let bytes = if ret.fileattr & ATTR_FILE_ALLOCSIZE != 0 {
                read_unaligned::<i64>(rec, off).map(|v| v.max(0) as u64).unwrap_or(0)
            } else if objtype == VLNK {
                // Symlinks rarely occupy blocks on APFS; fstatat only them for exact parity.
                if let Some(nb) = name_slice {
                    let mut cname = Vec::with_capacity(nb.len() + 1);
                    cname.extend_from_slice(nb);
                    cname.push(0);
                    let mut st = std::mem::MaybeUninit::<libc::stat>::zeroed();
                    // SAFETY: `fd` is open, `cname` is NUL-terminated, `st` is valid.
                    if unsafe {
                        libc::fstatat(
                            fd,
                            cname.as_ptr().cast(),
                            st.as_mut_ptr(),
                            libc::AT_SYMLINK_NOFOLLOW,
                        )
                    } == 0
                    {
                        // SAFETY: fstatat returned 0.
                        let st = unsafe { st.assume_init() };
                        (st.st_blocks.max(0) as u64).saturating_mul(512)
                    } else {
                        0
                    }
                } else {
                    0
                }
            } else {
                0
            };

            let child_path = if check_wanted || objtype == VDIR {
                name_slice.map(|nb| dir.join(OsStr::from_bytes(nb)))
            } else {
                None
            };

            let entry_owner = match owner {
                Some(idx) => Some(idx),
                None if check_wanted => {
                    child_path.as_ref().and_then(|p| ctx.wanted.get(p).copied())
                }
                None => None,
            };

            total += bytes;
            if let Some(idx) = entry_owner
                && let Some(slot) = part_totals.get_mut(idx)
            {
                *slot += bytes;
            }

            if objtype == VDIR
                && ctx.device.is_none_or(|d| dev.is_none_or(|ed| ed == d))
                && let Some(path) = child_path
            {
                subdirs.push((path, entry_owner, depth + 1));
            }
        }
    }

    // SAFETY: `fd` was opened by `open_dir` above and is closed once.
    unsafe { libc::close(fd) };

    if fallback {
        return None;
    }
    Some(DirResult { total, stats, dirs: 1, subdirs })
}

#[inline]
fn timespec_to_ms(ts: Timespec64) -> Option<u64> {
    if ts.tv_sec < 0 {
        return None;
    }
    let secs = ts.tv_sec as u64;
    let nsec = ts.tv_nsec.max(0) as u64;
    Some(secs.saturating_mul(1000).saturating_add(nsec / 1_000_000))
}

/// Walks `folder` down to `max_depth` (up to `limit` entries) using
/// `getattrlistbulk(2)`, returning `(Some(newest_mtime_ms), seen)` or
/// `(None, seen)` if unreadable, over `limit`, or (when `reject_special`)
/// a socket/FIFO/device is encountered.
pub fn activity_walk(
    folder: &Path,
    max_depth: usize,
    limit: usize,
    reject_special: bool,
) -> (Option<u64>, u64) {
    let mut seen = 0u64;
    let Ok(top_meta) = std::fs::symlink_metadata(folder) else {
        return (None, 0);
    };
    let Some(mut newest) = super::modified_ms(&top_meta) else {
        return (None, 0);
    };

    let mut alist = AttrList {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: ATTR_CMN_RETURNED_ATTRS
            | ATTR_CMN_NAME
            | ATTR_CMN_OBJTYPE
            | ATTR_CMN_MODTIME
            | ATTR_CMN_ERROR,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut buf = vec![0u8; 64 * 1024];
    let mut stack = vec![(folder.to_path_buf(), 0usize)];

    while let Some((dir, depth)) = stack.pop() {
        let Ok(fd) = open_dir(&dir) else {
            return (None, seen);
        };
        let mut fallback = false;
        let mut aborted = false;

        loop {
            // SAFETY: `fd` is open, `alist` and `buf` are valid.
            let count =
                unsafe { getattrlistbulk(fd, &mut alist, buf.as_mut_ptr().cast(), buf.len(), 0) };
            if count == 0 {
                break;
            }
            if count < 0 {
                let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
                if is_fallback_errno(err) {
                    fallback = true;
                } else {
                    aborted = true;
                }
                break;
            }

            let mut pos = 0usize;
            for _ in 0..count {
                let Some(rec_len) = read_unaligned::<u32>(&buf, pos) else {
                    aborted = true;
                    break;
                };
                let rec_len = rec_len as usize;
                let Some(rec_end) = pos.checked_add(rec_len) else {
                    aborted = true;
                    break;
                };
                if rec_len < 4 + size_of::<AttributeSet>() {
                    aborted = true;
                    break;
                }
                let Some(rec) = buf.get(pos..rec_end) else {
                    aborted = true;
                    break;
                };
                pos = rec_end;

                seen += 1;
                if seen > limit as u64 {
                    aborted = true;
                    break;
                }

                let Some(ret) = read_unaligned::<AttributeSet>(rec, 4) else {
                    aborted = true;
                    break;
                };
                let mut off = 4 + std::mem::size_of::<AttributeSet>();
                if ret.commonattr & ATTR_CMN_ERROR != 0 {
                    let Some(err) = read_unaligned::<u32>(rec, off) else {
                        aborted = true;
                        break;
                    };
                    off += 4;
                    if err != 0 {
                        aborted = true;
                        break;
                    }
                }

                let mut name_slice: Option<&[u8]> = None;
                if ret.commonattr & ATTR_CMN_NAME != 0 {
                    let Some(nr) = read_unaligned::<AttrReference>(rec, off) else {
                        aborted = true;
                        break;
                    };
                    if nr.dataoffset >= 0 && nr.length > 0 {
                        let nstart = off + nr.dataoffset as usize;
                        let nlen = (nr.length as usize).saturating_sub(1);
                        name_slice = nstart.checked_add(nlen).and_then(|end| rec.get(nstart..end));
                    }
                    off += std::mem::size_of::<AttrReference>();
                }

                let mut objtype = 0u32;
                if ret.commonattr & ATTR_CMN_OBJTYPE != 0 {
                    if let Some(t) = read_unaligned::<u32>(rec, off) {
                        objtype = t;
                    }
                    off += 4;
                }

                if reject_special && matches!(objtype, VSOCK | VFIFO | VBLK | VCHR) {
                    aborted = true;
                    break;
                }

                if ret.commonattr & ATTR_CMN_MODTIME != 0
                    && let Some(ts) = read_unaligned::<Timespec64>(rec, off)
                    && let Some(ms) = timespec_to_ms(ts)
                {
                    newest = newest.max(ms);
                }

                if objtype == VDIR
                    && depth + 1 < max_depth
                    && let Some(nb) = name_slice
                {
                    stack.push((dir.join(OsStr::from_bytes(nb)), depth + 1));
                }
            }

            if aborted {
                break;
            }
        }

        // SAFETY: `fd` was opened above and is closed once.
        unsafe { libc::close(fd) };

        if aborted {
            return (None, seen);
        }
        if fallback {
            let Ok(entries) = std::fs::read_dir(&dir) else {
                return (None, seen);
            };
            for entry in entries {
                let Ok(entry) = entry else { return (None, seen) };
                seen += 1;
                if seen > limit as u64 {
                    return (None, seen);
                }
                let path = entry.path();
                let Ok(meta) = std::fs::symlink_metadata(&path) else {
                    return (None, seen);
                };
                if reject_special && super::is_special(&meta) {
                    return (None, seen);
                }
                if let Some(ms) = super::modified_ms(&meta) {
                    newest = newest.max(ms);
                }
                if meta.is_dir() && depth + 1 < max_depth {
                    stack.push((path, depth + 1));
                }
            }
        }
    }
    (Some(newest), seen)
}

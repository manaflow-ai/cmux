//! A terminal's output ring with absolute byte offsets, in memory the
//! holder can hand to another process.
//!
//! Wire version 4: the ring lives in a shared memory segment (`memfd` on
//! Linux, an unlinked POSIX `shm_open` object elsewhere). The holder passes
//! its descriptor to the daemon with the PTY master, and the daemon keeps a
//! custody dup of both. When the holder dies, the bytes it read from the PTY
//! but never sent are still in the segment: the daemon hands the segment to
//! a new holder, which continues the same ring, and the daemon re-attaches
//! from the last offset it parsed. Only the bytes of a `read` whose end the
//! holder had not published yet are lost (a holder killed inside the `read`
//! or between its return and the store of the new end): the kernel took
//! them from the PTY, and nobody knows how many there were. Such a loss is
//! never silent: before each `read` the holder publishes `reading` (the
//! offset the read starts at, plus one) and clears it after it published
//! the new end. A segment whose `reading` names its own `end` belonged to a
//! holder that died inside a read ([`interrupted_read`]): the daemon then
//! marks a discontinuity at that offset (its parser gets CAN there, and
//! the loss is logged) instead of splicing the bytes before and after.
//!
//! Layout 2 (little endian, [`HEADER`] bytes, then `capacity` data bytes):
//! `magic "CMHR" | layout u32 | capacity u64 | base u64 | end u64 |
//! oldest u64 | reading u64`. `reading` is 0 when no read is in flight (a
//! segment of a holder that never wrote it reads 0 too: its header bytes
//! past `oldest` are the zeros `ftruncate` made). `base` is the offset of
//! the first byte the ring ever held;
//! the byte at offset `o` is at data position `o % capacity`; the ring keeps
//! `oldest .. end`, where `oldest` is at least `max(base, end - capacity)`.
//! A write that reuses the room of kept bytes first publishes the new
//! `oldest` past every byte it will overwrite, then stores the data, then
//! publishes the new `end`. So a reader of a dead writer's segment, which
//! trusts only `oldest .. end`, sees only whole writes and no byte a later
//! write overwrote, wherever the writer died. (Layout 1 had no `oldest`: a
//! writer killed inside a write over the oldest kept bytes left newer bytes
//! at old offsets. A layout 1 segment is still adopted, as it was.) Layout
//! 2 is wire version 5 (`crate::wire::RING_VERSION`): a holder passes
//! segments only on a link of that version and a daemon hands them only to
//! such a holder, so a holder that knows only layout 1 never gets one. A
//! layout 1 segment a holder continues for an older daemon keeps its layout
//! 1 header (its writer still publishes `oldest`), so that daemon can hand
//! it to a holder of its own build. One process at a time writes a ring:
//! the holder that owns the terminal (the daemon gives a segment to a new
//! holder only after the old one's link ended).

use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

/// Header bytes before the data.
pub const HEADER: usize = 64;
/// Segment magic.
const MAGIC: [u8; 4] = *b"CMHR";
/// Layout version of the header this build writes.
const LAYOUT: u32 = 2;
/// The layout before the published `oldest`: adopted, and kept for an older
/// daemon ([`Ring::upgrade_layout`]), never made.
const LAYOUT_NO_OLDEST: u32 = 1;
/// The largest ring a segment may describe (a corrupt header must not make
/// the holder map gigabytes).
const MAX_CAPACITY: u64 = 64 << 20;
const OFF_CAPACITY: usize = 8;
const OFF_BASE: usize = 16;
const OFF_END: usize = 24;
const OFF_OLDEST: usize = 32;
/// `reading`: 1 + the offset a `read` in flight started at, 0 for none.
const OFF_READING: usize = 40;

/// The last `capacity` bytes a terminal printed. Offsets count from the
/// terminal's first byte (or from the base an adoption continues from), so a
/// reader names a position that stays valid while older bytes drop out.
pub struct Ring {
    /// The mapping: header, then data.
    map: *mut u8,
    map_len: usize,
    capacity: usize,
    /// `capacity - 1` when `capacity` is a power of two (enables bitmask indexing), else 0.
    cap_mask: usize,
    base: u64,
    /// The header's layout: [`LAYOUT`], or [`LAYOUT_NO_OLDEST`] for an
    /// adopted layout 1 segment not upgraded ([`Self::upgrade_layout`]).
    layout: u32,
    /// The offset of the oldest byte kept; mirrors the header's `oldest`.
    oldest: u64,
    /// The offset after the newest byte; mirrors the header's `end`.
    end: u64,
    /// The shared segment, `None` for a private ring (no shared memory).
    /// Shared with each frame that passes it ([`Self::segment`]).
    segment: Option<Arc<OwnedFd>>,
}

// SAFETY: the mapping is owned by this value and only reached through
// `&self`/`&mut self`; another process writes it only after this one's link
// ended (module docs), so moving the value between threads is sound.
unsafe impl Send for Ring {}

impl Ring {
    /// An empty ring whose next byte has offset `base`, in a shared segment
    /// when one can be made, else in private memory.
    pub fn new(base: u64, capacity: usize) -> Self {
        if let Ok(ring) = Self::create_shared(base, capacity) {
            return ring;
        }
        Self::private(base, capacity)
    }

    fn create_shared(base: u64, capacity: usize) -> io::Result<Self> {
        if capacity == 0 || capacity as u64 > MAX_CAPACITY {
            return Err(invalid("bad terminal ring capacity"));
        }
        let segment = new_segment()?;
        #[cfg(not(target_os = "linux"))]
        crate::pty::set_cloexec(segment.as_raw_fd());
        let map_len =
            HEADER.checked_add(capacity).ok_or_else(|| invalid("bad terminal ring capacity"))?;
        let off_len =
            libc::off_t::try_from(map_len).map_err(|_| invalid("bad terminal ring capacity"))?;
        // SAFETY: sizes a descriptor this function owns.
        if unsafe { libc::ftruncate(segment.as_raw_fd(), off_len) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let map = map_shared(segment.as_raw_fd(), map_len)?;
        let mut ring = Self {
            map,
            map_len,
            capacity,
            cap_mask: power_of_two_mask(capacity),
            base,
            layout: LAYOUT,
            oldest: base,
            end: base,
            segment: Some(Arc::new(segment)),
        };
        ring.write_header();
        Ok(ring)
    }

    /// A ring in private memory (no descriptor to pass).
    pub fn private(base: u64, capacity: usize) -> Self {
        let map_len = HEADER.saturating_add(capacity);
        // SAFETY: an anonymous private mapping of `map_len` bytes.
        let map = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                map_len,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_PRIVATE | libc::MAP_ANON,
                -1,
                0,
            )
        };
        assert!(map != libc::MAP_FAILED, "map a terminal ring: {}", io::Error::last_os_error());
        let mut ring = Self {
            map: map.cast(),
            map_len,
            capacity,
            cap_mask: power_of_two_mask(capacity),
            base,
            layout: LAYOUT,
            oldest: base,
            end: base,
            segment: None,
        };
        ring.write_header();
        ring
    }

    /// Continue the ring in `segment` (a dead holder's, passed back by the
    /// daemon): its offsets and kept bytes are this ring's. The header keeps
    /// its layout until [`Self::upgrade_layout`].
    pub fn adopt(segment: OwnedFd) -> io::Result<Self> {
        // SAFETY: zeroed stat is a valid out-buffer for fstat.
        let mut stat: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: fstat of a live descriptor into a live local.
        if unsafe { libc::fstat(segment.as_raw_fd(), &mut stat) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let size = u64::try_from(stat.st_size).unwrap_or(0);
        if size < HEADER as u64 {
            return Err(invalid("ring segment smaller than its header"));
        }
        // Map the full segment in one shot when its size is within the ring
        // ceiling; for normal segments `size == HEADER + capacity`, avoiding a
        // separate header probe mmap + munmap pair.
        let max_segment = (HEADER as u64).saturating_add(MAX_CAPACITY);
        let initial_len =
            if size <= max_segment { usize::try_from(size).unwrap_or(HEADER) } else { HEADER };
        let initial_map = map_shared(segment.as_raw_fd(), initial_len)?;
        // SAFETY: `initial_map` covers at least HEADER bytes; reads are in bounds.
        let (magic, layout, capacity, base, end, published_oldest) = unsafe {
            let bytes = std::slice::from_raw_parts(initial_map, HEADER);
            let magic: [u8; 4] = chunk_at(bytes, 0).unwrap_or_default();
            let layout = chunk_at(bytes, 4).map_or(0, u32::from_le_bytes);
            let capacity = chunk_at(bytes, 8).map_or(0, u64::from_le_bytes);
            let base = chunk_at(bytes, 16).map_or(0, u64::from_le_bytes);
            let end = (*initial_map.add(OFF_END).cast::<AtomicU64>()).load(Ordering::Acquire);
            let oldest = (*initial_map.add(OFF_OLDEST).cast::<AtomicU64>()).load(Ordering::Acquire);
            (magic, layout, capacity, base, end, oldest)
        };
        let needed_size = (HEADER as u64).saturating_add(capacity);
        let valid = magic == MAGIC
            && (layout == LAYOUT || layout == LAYOUT_NO_OLDEST)
            && capacity > 0
            && capacity <= MAX_CAPACITY
            && needed_size <= size
            && end >= base;
        if !valid {
            // SAFETY: unmaps the mapping just created on error.
            unsafe { libc::munmap(initial_map.cast(), initial_len) };
            if magic != MAGIC || (layout != LAYOUT && layout != LAYOUT_NO_OLDEST) {
                return Err(invalid("not a terminal ring segment"));
            }
            if capacity == 0 || capacity > MAX_CAPACITY || needed_size > size {
                return Err(invalid("bad terminal ring capacity"));
            }
            return Err(invalid("terminal ring ends before its base"));
        }
        let kept_by_size = base.max(end.saturating_sub(capacity));
        // A writer that died inside a write published an `oldest` past the
        // bytes it was overwriting, possibly past the `end` it never got to
        // publish: nothing is kept then. Layout 1 published no `oldest`.
        let oldest =
            if layout == LAYOUT { published_oldest.clamp(kept_by_size, end) } else { kept_by_size };
        let capacity =
            usize::try_from(capacity).map_err(|_| invalid("bad terminal ring capacity"))?;
        let map_len = HEADER.saturating_add(capacity);
        let map = if initial_len == map_len {
            initial_map
        } else {
            // SAFETY: unmaps the oversized/header-only initial mapping before remapping.
            unsafe { libc::munmap(initial_map.cast(), initial_len) };
            map_shared(segment.as_raw_fd(), map_len)?
        };
        let mut ring = Self {
            map,
            map_len,
            capacity,
            cap_mask: power_of_two_mask(capacity),
            base,
            layout,
            oldest,
            end,
            segment: Some(Arc::new(segment)),
        };
        // This build publishes `oldest` from here on, whatever the layout
        // says (a layout 1 segment's `oldest` word read 0 until then).
        ring.write_header();
        Ok(ring)
    }

    /// Mark the segment layout 2 from now on: its readers may trust the
    /// published `oldest`. Only for a segment no holder older than wire
    /// version 5 will continue (the daemon on the link speaks
    /// `crate::wire::RING_VERSION`).
    pub fn upgrade_layout(&mut self) {
        if self.layout != LAYOUT {
            self.layout = LAYOUT;
            self.write_header();
        }
    }

    /// The header's layout version (1 or 2).
    pub fn layout(&self) -> u32 {
        self.layout
    }

    /// The shared segment, to pass to the daemon; `None` for a private ring.
    /// A frame that passes it holds a clone of this handle, not a dup of the
    /// descriptor, so passing it costs the holder no descriptor, and the
    /// segment stays open until the frame is written even if the ring is
    /// gone by then.
    pub fn segment(&self) -> Option<&Arc<OwnedFd>> {
        self.segment.as_ref()
    }

    /// Append output; the oldest bytes drop out past the capacity. The
    /// writer is never blocked.
    #[inline]
    fn offset_index(&self, offset: u64) -> usize {
        if self.cap_mask != 0 {
            usize::try_from(offset & (self.cap_mask as u64)).unwrap_or(0)
        } else {
            usize::try_from(offset.checked_rem(self.capacity as u64).unwrap_or(0)).unwrap_or(0)
        }
    }

    pub fn push(&mut self, mut data: &[u8]) {
        if data.is_empty() {
            return;
        }
        // Only the last `capacity` bytes of an oversized push can stay: the
        // stream jumps past the rest. The jump is in `oldest` only (nothing
        // is kept until the first chunk's `end` is published), so a reader of
        // a dead writer's segment never sees the skipped offsets as bytes.
        if data.len() > self.capacity {
            let skip = data.len().saturating_sub(self.capacity);
            let start = self.end.saturating_add(skip as u64);
            self.publish_oldest(start);
            self.end = start;
            data = data.get(skip..).unwrap_or_default();
        }
        while !data.is_empty() {
            let start = self.offset_index(self.end);
            let room_len = self.capacity.saturating_sub(start);
            let n = room_len.min(data.len());
            self.forfeit(n);
            let (now, rest) = data.split_at_checked(n).unwrap_or((data, &[]));
            // SAFETY: `start + now.len() <= capacity`, staying inside the data area.
            unsafe {
                std::ptr::copy_nonoverlapping(
                    now.as_ptr(),
                    self.map.add(HEADER.saturating_add(start)),
                    now.len(),
                );
            }
            self.publish(self.end.saturating_add(n as u64));
            data = rest;
        }
    }

    /// Read at most `max` bytes straight into the ring with `read` (given
    /// the room up to the end of the data area, never empty) and publish
    /// what it returned. Returns `read`'s result: the bytes are in the ring
    /// as soon as it returns, so a crash right after loses at most one
    /// unpublished read, and the segment says so: `reading` names the
    /// offset the read started at from before `read` runs until after its
    /// end is published ([`interrupted_read`]).
    pub fn read_with(&mut self, max: usize, read: impl FnOnce(&mut [u8]) -> isize) -> isize {
        let start = self.offset_index(self.end);
        let len = self.capacity.saturating_sub(start).min(max.max(1));
        let before = self.oldest;
        self.forfeit(len);
        self.publish_reading(Some(self.end));
        // SAFETY: `start + len <= capacity`, so the mutable slice stays inside the data area.
        let room = unsafe {
            std::slice::from_raw_parts_mut(self.map.add(HEADER.saturating_add(start)), len)
        };
        let n = read(room);
        if n > 0 {
            let added = u64::try_from(n).unwrap_or(0);
            self.publish(self.end.saturating_add(added));
        }
        // A short read overwrote less than the room it was offered: the
        // bytes past it are still whole and kept again.
        let restored = before.max(self.end.saturating_sub(self.capacity as u64));
        if restored != self.oldest {
            self.publish_oldest(restored);
        }
        // After the new end: a holder killed between the two stores left a
        // `reading` behind its `end`, which names no loss.
        self.publish_reading(None);
        n
    }

    /// Offset of the oldest byte kept.
    #[inline]
    pub fn oldest(&self) -> u64 {
        self.oldest
    }

    /// Offset after the newest byte.
    #[inline]
    pub fn end(&self) -> u64 {
        self.end
    }

    /// Up to `max` bytes from `from` (clamped to the oldest kept byte), with
    /// the offset they start at.
    pub fn read(&self, from: u64, max: usize) -> (u64, Vec<u8>) {
        let (from, head, tail) = self.slices(from, max);
        let mut out = Vec::with_capacity(head.len().saturating_add(tail.len()));
        out.extend_from_slice(head);
        out.extend_from_slice(tail);
        (from, out)
    }

    /// [`Self::read`] without a copy: the offset and the bytes as at most
    /// two slices of the ring's buffer, in order.
    #[inline]
    pub fn slices(&self, from: u64, max: usize) -> (u64, &[u8], &[u8]) {
        let from = from.clamp(self.oldest(), self.end);
        let avail = usize::try_from(self.end.saturating_sub(from)).unwrap_or(usize::MAX);
        let take = max.min(avail);
        if take == 0 {
            return (from, &[], &[]);
        }
        let start = self.offset_index(from);
        let first = take.min(self.capacity.saturating_sub(start));
        let second = take.saturating_sub(first);
        // SAFETY: `start + first <= capacity` and `second <= capacity`, staying inside data area.
        unsafe {
            let base = self.map.add(HEADER);
            (
                from,
                std::slice::from_raw_parts(base.add(start), first),
                std::slice::from_raw_parts(base, second),
            )
        }
    }

    /// Make every byte before `end` part of the ring: after the data, so a
    /// reader of a dead holder's segment never sees an unwritten byte.
    #[inline]
    fn publish(&mut self, end: u64) {
        self.end = end;
        // SAFETY: OFF_END is an 8-byte aligned u64 inside the page-aligned header.
        unsafe { (*self.map.add(OFF_END).cast::<AtomicU64>()).store(end, Ordering::Release) };
    }

    /// Before a write of up to `len` bytes at `end`: drop out of the ring
    /// every kept byte whose room the write reuses, so a reader of a dead
    /// holder's segment never trusts a byte the write overwrote.
    #[inline]
    fn forfeit(&mut self, len: usize) {
        let reused = self.end.saturating_add(len as u64).saturating_sub(self.capacity as u64);
        if reused > self.oldest {
            self.publish_oldest(reused);
            // The new `oldest` must be in the segment before the first data
            // byte is stored over the bytes it dropped.
            std::sync::atomic::fence(Ordering::SeqCst);
        }
    }

    /// Store `reading` (the offset a PTY read in flight starts at), and make
    /// it part of the segment before the kernel takes the first byte from
    /// the PTY: a holder SIGKILLed inside the read leaves it behind.
    #[inline]
    fn publish_reading(&mut self, at: Option<u64>) {
        let word = at.map_or(0, |at| at.saturating_add(1));
        // SAFETY: OFF_READING is an 8-byte aligned u64 inside the page-aligned header.
        unsafe { (*self.map.add(OFF_READING).cast::<AtomicU64>()).store(word, Ordering::Release) };
        if at.is_some() {
            std::sync::atomic::fence(Ordering::SeqCst);
        }
    }

    /// Store `oldest`: before a write that drops bytes, after one that
    /// kept more than it was offered.
    fn publish_oldest(&mut self, oldest: u64) {
        self.oldest = oldest;
        // SAFETY: OFF_OLDEST is an 8-byte aligned u64 inside the page-aligned header.
        unsafe { (*self.map.add(OFF_OLDEST).cast::<AtomicU64>()).store(oldest, Ordering::Release) };
    }

    fn write_header(&mut self) {
        // SAFETY: the header is HEADER bytes at the start of the mapping.
        unsafe {
            let header = std::slice::from_raw_parts_mut(self.map, HEADER);
            put_at(header, 0, &MAGIC);
            put_at(header, 4, &self.layout.to_le_bytes());
            put_at(header, OFF_CAPACITY, &(self.capacity as u64).to_le_bytes());
            put_at(header, OFF_BASE, &self.base.to_le_bytes());
        }
        self.publish_oldest(self.oldest);
        self.publish(self.end);
    }
}

impl Drop for Ring {
    fn drop(&mut self) {
        // SAFETY: unmaps the mapping this value made.
        unsafe { libc::munmap(self.map.cast(), self.map_len) };
    }
}

/// The `N` bytes of `bytes` at offset `at`, if it holds them.
fn chunk_at<const N: usize>(bytes: &[u8], at: usize) -> Option<[u8; N]> {
    bytes.get(at..)?.first_chunk::<N>().copied()
}

/// Copy `value` into `header` at offset `at` (a header field; the header
/// always holds every field, so nothing is skipped).
fn put_at(header: &mut [u8], at: usize, value: &[u8]) {
    if let Some(field) = header.get_mut(at..).and_then(|rest| rest.get_mut(..value.len())) {
        field.copy_from_slice(value);
    }
}

/// A new shared ring segment whose next byte has offset `base`: the
/// descriptor to pass, with the header written (layout 2). The daemon makes
/// one when it hands a terminal that had none (an older holder's) to a
/// holder of wire version 5 (`crate::wire::RING_VERSION`), so the next
/// holder crash loses no byte either.
#[inline]
fn power_of_two_mask(capacity: usize) -> usize {
    if capacity.is_power_of_two() { capacity.saturating_sub(1) } else { 0 }
}

#[cfg(target_os = "linux")]
fn pread_exact(fd: RawFd, buf: &mut [u8], offset: libc::off_t) -> io::Result<usize> {
    let mut got = 0usize;
    while got < buf.len() {
        let rest = buf.get_mut(got..).unwrap_or_default();
        let off = offset.saturating_add(libc::off_t::try_from(got).unwrap_or(0));
        // SAFETY: `rest` is a live mutable slice of `rest.len()` bytes.
        let n = unsafe { libc::pread(fd, rest.as_mut_ptr().cast(), rest.len(), off) };
        if n > 0 {
            got = got.saturating_add(usize::try_from(n).unwrap_or(0));
        } else if n == 0 {
            break;
        } else {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }
    Ok(got)
}

#[cfg(target_os = "linux")]
fn pwrite_all(fd: RawFd, buf: &[u8], offset: libc::off_t) -> io::Result<()> {
    let mut put = 0usize;
    while put < buf.len() {
        let rest = buf.get(put..).unwrap_or_default();
        let off = offset.saturating_add(libc::off_t::try_from(put).unwrap_or(0));
        // SAFETY: `rest` is a live slice of `rest.len()` bytes.
        let n = unsafe { libc::pwrite(fd, rest.as_ptr().cast(), rest.len(), off) };
        if n > 0 {
            put = put.saturating_add(usize::try_from(n).unwrap_or(0));
        } else if n == 0 {
            return Err(io::Error::new(io::ErrorKind::WriteZero, "short ring header write"));
        } else {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }
    Ok(())
}

pub fn create_segment(base: u64, capacity: usize) -> io::Result<OwnedFd> {
    let segment = new_segment()?;
    // Already close-on-exec on Linux (`MFD_CLOEXEC`); elsewhere close the window.
    #[cfg(not(target_os = "linux"))]
    crate::pty::set_cloexec(segment.as_raw_fd());
    let total_len =
        HEADER.checked_add(capacity).ok_or_else(|| invalid("bad terminal ring capacity"))?;
    let size =
        libc::off_t::try_from(total_len).map_err(|_| invalid("bad terminal ring capacity"))?;
    // SAFETY: sizes a descriptor this function owns.
    if unsafe { libc::ftruncate(segment.as_raw_fd(), size) } != 0 {
        return Err(io::Error::last_os_error());
    }
    #[cfg(target_os = "linux")]
    {
        let mut header = [0u8; HEADER];
        put_at(&mut header, 0, &MAGIC);
        put_at(&mut header, 4, &LAYOUT.to_le_bytes());
        put_at(&mut header, OFF_CAPACITY, &(capacity as u64).to_le_bytes());
        put_at(&mut header, OFF_BASE, &base.to_le_bytes());
        put_at(&mut header, OFF_END, &base.to_le_bytes());
        put_at(&mut header, OFF_OLDEST, &base.to_le_bytes());
        pwrite_all(segment.as_raw_fd(), &header, 0)?;
    }
    #[cfg(not(target_os = "linux"))]
    {
        let map = map_shared(segment.as_raw_fd(), HEADER)?;
        // SAFETY: the header mapping is HEADER bytes.
        unsafe {
            let header = std::slice::from_raw_parts_mut(map, HEADER);
            put_at(header, 0, &MAGIC);
            put_at(header, 4, &LAYOUT.to_le_bytes());
            put_at(header, OFF_CAPACITY, &(capacity as u64).to_le_bytes());
            put_at(header, OFF_BASE, &base.to_le_bytes());
            (*map.add(OFF_OLDEST).cast::<AtomicU64>()).store(base, Ordering::Release);
            (*map.add(OFF_END).cast::<AtomicU64>()).store(base, Ordering::Release);
            libc::munmap(map.cast(), HEADER);
        }
    }
    Ok(segment)
}

/// The end offset recorded in a ring segment (what its writer published).
pub fn segment_end(segment: &OwnedFd) -> io::Result<u64> {
    #[cfg(target_os = "linux")]
    {
        let mut buf = [0u8; 8];
        let off = libc::off_t::try_from(OFF_END).unwrap_or(24);
        let n = pread_exact(segment.as_raw_fd(), &mut buf, off)?;
        if n < buf.len() {
            return Err(invalid("ring segment smaller than its header"));
        }
        Ok(u64::from_le_bytes(buf))
    }
    #[cfg(not(target_os = "linux"))]
    {
        let map = map_shared(segment.as_raw_fd(), HEADER)?;
        // SAFETY: the header mapping is HEADER bytes; OFF_END is aligned.
        let end = unsafe {
            let end = (*map.add(OFF_END).cast::<AtomicU64>()).load(Ordering::Acquire);
            libc::munmap(map.cast(), HEADER);
            end
        };
        Ok(end)
    }
}

/// Where the writer of `segment` died inside a PTY read: `Some(end)` when
/// its `reading` names the segment's own `end` (the read started there and
/// its end was never published, so the bytes it took from the PTY are
/// lost, however many there were: none, when it died before the kernel took
/// any, but nobody can tell), else `None` (no read in flight, or one
/// whose end was published before the writer died). A live writer's
/// segment can read `Some` too, while a read is in flight: ask only about a
/// segment whose writer is gone (its link ended).
pub fn interrupted_read(segment: &OwnedFd) -> io::Result<Option<u64>> {
    #[cfg(target_os = "linux")]
    let (magic, end, reading) = {
        let mut header = [0u8; HEADER];
        let n = pread_exact(segment.as_raw_fd(), &mut header, 0)?;
        if n < HEADER {
            return Err(invalid("ring segment smaller than its header"));
        }
        let magic: [u8; 4] = chunk_at(&header, 0).unwrap_or_default();
        let end = chunk_at(&header, OFF_END).map_or(0, u64::from_le_bytes);
        let reading = chunk_at(&header, OFF_READING).map_or(0, u64::from_le_bytes);
        (magic, end, reading)
    };
    #[cfg(not(target_os = "linux"))]
    let (magic, end, reading) = {
        // SAFETY: zeroed stat is a valid out-buffer for fstat.
        let mut stat: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: fstat of a live descriptor into a live local.
        if unsafe { libc::fstat(segment.as_raw_fd(), &mut stat) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // A mapping past the end of the object would fault on the first read.
        if u64::try_from(stat.st_size).unwrap_or(0) < HEADER as u64 {
            return Err(invalid("ring segment smaller than its header"));
        }
        let map = map_shared(segment.as_raw_fd(), HEADER)?;
        // SAFETY: the header mapping is HEADER bytes; OFF_END and OFF_READING
        // are aligned.
        unsafe {
            let magic: [u8; 4] = std::slice::from_raw_parts(map, 4).try_into().unwrap_or_default();
            let end = (*map.add(OFF_END).cast::<AtomicU64>()).load(Ordering::Acquire);
            let reading = (*map.add(OFF_READING).cast::<AtomicU64>()).load(Ordering::Acquire);
            libc::munmap(map.cast(), HEADER);
            (magic, end, reading)
        }
    };
    if magic != MAGIC {
        return Err(invalid("not a terminal ring segment"));
    }
    // `reading` holds the read's start + 1 (0 = none), so `reading > end`
    // is a read that started at or past `end`. A start past `end` cannot be
    // written by a holder: a damaged header still names a loss at `end`,
    // never a silent splice.
    Ok((reading > end).then_some(end))
}

fn map_shared(fd: RawFd, len: usize) -> io::Result<*mut u8> {
    // SAFETY: maps `len` bytes of a live descriptor read-write and shared.
    let map = unsafe {
        libc::mmap(
            std::ptr::null_mut(),
            len,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_SHARED,
            fd,
            0,
        )
    };
    if map == libc::MAP_FAILED {
        return Err(io::Error::last_os_error());
    }
    Ok(map.cast())
}

#[cfg(target_os = "linux")]
fn new_segment() -> io::Result<OwnedFd> {
    // SAFETY: memfd_create returns a new descriptor or -1.
    let fd = unsafe { libc::memfd_create(c"cmux-holder-ring".as_ptr(), libc::MFD_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: a fresh descriptor this function owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// An unlinked POSIX shared memory object: only descriptors reach it.
///
/// It is opened close-on-exec (`O_CLOEXEC`), so a process another thread
/// of a multithreaded daemon spawns meanwhile does not inherit a writable
/// descriptor to a terminal's output. A system whose `shm_open` refuses the
/// flag (`EINVAL`) gets the object without it and [`create_segment`] sets
/// `FD_CLOEXEC` right after: there, a process spawned on another thread
/// between the two calls can inherit the descriptor, and with it keep the
/// segment alive and write to it.
#[cfg(not(target_os = "linux"))]
fn new_segment() -> io::Result<OwnedFd> {
    use std::sync::atomic::AtomicU32;
    static NEXT: AtomicU32 = AtomicU32::new(0);
    for _ in 0..16 {
        // At most 31 bytes on macOS (PSHMNAMLEN).
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.subsec_nanos());
        let name = format!(
            "/cmhr{:x}.{:x}.{:x}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed),
            nanos
        );
        let name = std::ffi::CString::new(name).map_err(|_| invalid("ring name"))?;
        let open = |flags: libc::c_int| {
            // SAFETY: shm_open with a NUL-terminated name; the mode is variadic.
            unsafe {
                libc::shm_open(
                    name.as_ptr(),
                    flags | libc::O_RDWR | libc::O_CREAT | libc::O_EXCL,
                    0o600 as libc::c_uint,
                )
            }
        };
        let mut fd = open(libc::O_CLOEXEC);
        if fd < 0 && io::Error::last_os_error().raw_os_error() == Some(libc::EINVAL) {
            // SAFETY: removes the name in case the refused open made it.
            unsafe { libc::shm_unlink(name.as_ptr()) };
            fd = open(0);
        }
        if fd < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::AlreadyExists {
                continue;
            }
            return Err(error);
        }
        // SAFETY: removes the name just made; the descriptor keeps the object.
        unsafe { libc::shm_unlink(name.as_ptr()) };
        // SAFETY: a fresh descriptor this function owns.
        return Ok(unsafe { OwnedFd::from_raw_fd(fd) });
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, "no free ring segment name"))
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.to_string())
}

#[cfg(test)]
#[path = "ring_tests.rs"]
mod tests;

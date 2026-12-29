//! Batched UDP for a [`crate::SocketPath`]: one syscall for many datagrams.
//!
//! Bulk through the tunnel cost 4.47 syscalls a datagram (one `sendto` or
//! `recvfrom` each, plus the wakeups around them) against kernel TCP's 0.06
//! (cmuxterm-hq `docs/design/wg-perf-layers.md`). A [`SendBatch`] holds what a
//! driver pass sends and leaves in one `sendmmsg` when the pass flushes, with
//! runs of equal-sized datagrams to one address joined into one UDP GSO
//! message (`UDP_SEGMENT`). A [`ReceiveBatch`] holds what one `recvmmsg`
//! read, each message possibly several datagrams the kernel joined (UDP GRO).
//! Other platforms, and sockets that are not the kernel's, keep one call a
//! datagram behind the same types.

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

/// How a datagram asks the networks it crosses to queue it (RFD 0142 T1).
/// The internet mostly bleaches the marking, but the first hop (a home Wi-Fi
/// access point's queue, the phone's own radio queue) is where a keystroke
/// and a download contend, and both honour it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Mark {
    /// The socket's default: best effort.
    #[default]
    Plain,
    /// Input and screen state: DSCP EF (46) on Linux; on macOS and iOS the
    /// voice service type, which puts it in Wi-Fi's voice queue (WMM AC_VO)
    /// and lets the system mark EF where its QoS policy allows.
    Voice,
}

/// DSCP EF (46) in the IPv4 TOS / IPv6 traffic class byte, ECN bits clear.
#[cfg(target_os = "linux")]
pub(crate) const EF_TOS: libc::c_int = 46 << 2;

/// The environment variable that turns marking off (`0`).
pub const MARK_ENV: &str = "CMUX_WG_DSCP";

/// Set once the kernel refused a marked send (EINVAL from a stack that
/// does not take the option per datagram): every later send goes unmarked.
static MARKS_OFF: AtomicBool = AtomicBool::new(false);

/// Whether sends carry their [`Mark`].
pub(crate) fn marking() -> bool {
    static ENV_ON: OnceLock<bool> = OnceLock::new();
    *ENV_ON.get_or_init(|| std::env::var(MARK_ENV).map_or(true, |value| value != "0"))
        && !MARKS_OFF.load(Ordering::Relaxed)
}

/// A marked send was refused as invalid: stop marking (the caller resends
/// unmarked). Returns whether it was the marking that was refused.
pub(crate) fn marks_refused(error: &std::io::Error, marked: bool) -> bool {
    #[cfg(unix)]
    let invalid = error.raw_os_error() == Some(libc::EINVAL);
    #[cfg(not(unix))]
    let invalid = error.kind() == std::io::ErrorKind::InvalidInput;
    if marked && invalid {
        if !MARKS_OFF.swap(true, Ordering::Relaxed) {
            eprintln!("wireguard UDP marking off: the kernel refused it ({error})");
        }
        return true;
    }
    false
}

/// Datagrams staged in one pass before they leave without waiting for its
/// flush: a bound on the copy kept, not a latency (the pass ends first).
pub(crate) const STAGE_LIMIT: usize = 64;

/// Datagrams waiting to leave, in order, their bytes back to back so a run to
/// one address is one GSO message without copying again. Index 0 is the
/// oldest not yet sent.
#[derive(Debug, Default)]
pub struct SendBatch {
    data: Vec<u8>,
    entries: Vec<(usize, usize, SocketAddr, Mark)>,
    /// Entries before this one have left.
    head: usize,
}

impl SendBatch {
    /// An unmarked datagram: only tests stage one without choosing its [`Mark`].
    #[cfg(test)]
    pub(crate) fn push(&mut self, datagram: &[u8], target: SocketAddr) {
        self.push_marked(datagram, target, Mark::Plain);
    }

    pub(crate) fn push_marked(&mut self, datagram: &[u8], target: SocketAddr, mark: Mark) {
        self.entries.push((self.data.len(), datagram.len(), target, mark));
        self.data.extend_from_slice(datagram);
    }

    pub fn len(&self) -> usize {
        self.entries.len().saturating_sub(self.head)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The `index`th datagram still waiting and where it goes.
    pub fn get(&self, index: usize) -> Option<(&[u8], SocketAddr)> {
        let (start, len, target, _) = *self.entries.get(self.head.checked_add(index)?)?;
        Some((self.data.get(start..start.checked_add(len)?)?, target))
    }

    /// The `index`th waiting datagram's [`Mark`] (`Plain` past the end).
    pub fn mark(&self, index: usize) -> Mark {
        self.head
            .checked_add(index)
            .and_then(|i| self.entries.get(i))
            .map_or(Mark::Plain, |entry| entry.3)
    }

    /// The oldest `count` datagrams left (or were dropped).
    pub(crate) fn consume(&mut self, count: usize) {
        self.head = self.head.saturating_add(count).min(self.entries.len());
        if self.head == self.entries.len() {
            self.clear();
        } else if self.head >= STAGE_LIMIT && self.head.saturating_mul(2) >= self.entries.len() {
            // A queue that never empties (a socket that stays full) keeps
            // only what still waits.
            let offset = self.entries.get(self.head).map_or(0, |entry| entry.0);
            self.entries.drain(..self.head);
            self.head = 0;
            self.data.drain(..offset);
            for entry in &mut self.entries {
                entry.0 = entry.0.saturating_sub(offset);
            }
        }
    }

    pub(crate) fn clear(&mut self) {
        self.data.clear();
        self.entries.clear();
        self.head = 0;
    }
}

/// Datagrams one batched read took, handed out one at a time.
#[derive(Debug, Default)]
pub struct ReceiveBatch {
    data: Vec<u8>,
    entries: VecDeque<(usize, usize, SocketAddr)>,
}

impl ReceiveBatch {
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Add one datagram a socket read one at a time (the default read).
    pub fn push(&mut self, datagram: &[u8], from: SocketAddr) {
        if self.entries.is_empty() {
            self.data.clear();
        }
        self.entries.push_back((self.data.len(), datagram.len(), from));
        self.data.extend_from_slice(datagram);
    }

    /// Copy the oldest datagram into `buffer`. One longer than `buffer` is
    /// dropped (as `recv_from` truncates; WireGuard then refuses it).
    pub fn pop_into(&mut self, buffer: &mut [u8]) -> Option<(usize, SocketAddr)> {
        let (start, len, from) = self.entries.pop_front()?;
        let datagram = self.data.get(start..start.checked_add(len)?)?;
        let slot = buffer.get_mut(..len)?;
        slot.copy_from_slice(datagram);
        Some((len, from))
    }
}

#[cfg(target_os = "linux")]
pub(crate) mod linux {
    //! `sendmmsg`/`recvmmsg` with UDP GSO and GRO (Linux 4.18 and 5.0).
    use std::cell::RefCell;
    use std::io;
    use std::mem::{size_of, zeroed};
    use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
    use std::os::fd::RawFd;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use super::{EF_TOS, Mark, ReceiveBatch, SendBatch};

    /// Reusable per-thread buffers for `sendmmsg` so steady-state batch sends do 0 heap allocs.
    #[derive(Default)]
    struct SendScratch {
        names: Vec<libc::sockaddr_storage>,
        name_lens: Vec<libc::socklen_t>,
        iovecs: Vec<libc::iovec>,
        controls: Vec<[u64; CONTROL_BYTES / 8]>,
        headers: Vec<libc::mmsghdr>,
    }

    thread_local! {
        static SEND_SCRATCH: RefCell<SendScratch> = RefCell::new(SendScratch::default());
    }

    /// Messages one `sendmmsg` or `recvmmsg` carries.
    const MESSAGES: usize = 64;
    /// Receive slots: each holds one datagram, or up to 64 KiB of them that
    /// GRO joined, so one read takes up to about 350 full-sized datagrams.
    const RECEIVE_SLOTS: usize = 8;
    const SLOT_BYTES: usize = 1 << 16;
    /// Segments one GSO message carries (the kernel's `UDP_MAX_SEGMENTS`
    /// before 6.x) and its byte bound (the UDP payload maximum, IPv6 headers
    /// left out).
    const GSO_SEGMENTS: usize = 64;
    const GSO_BYTES: usize = 65_000;
    /// Room for two `cmsghdr`s carrying a `c_int` each (the GSO segment
    /// size and the traffic class), aligned up generously.
    const CONTROL_BYTES: usize = 64;

    /// Set once a GSO send failed with what a device without checksum offload
    /// answers (EIO), so every later send goes one datagram a message.
    static GSO_OFF: AtomicBool = AtomicBool::new(false);

    /// The largest datagram sent as a GSO segment. The kernel fragments a
    /// datagram larger than the path MTU when it goes alone, but refuses a
    /// GSO message whose segments are (EMSGSIZE): such a refusal lowers this
    /// below the refused segment and the same datagrams go again, one a
    /// message. Process-wide, as [`GSO_OFF`]: a path that refused a size
    /// costs other paths only the batching of that size.
    static GSO_SEGMENT_MAX: AtomicUsize = AtomicUsize::new(usize::MAX);

    /// Ask the kernel to join arriving datagrams (GRO). A kernel that
    /// refuses keeps one datagram a message; both read the same way.
    pub(crate) fn enable_gro(fd: RawFd) {
        let on: libc::c_int = 1;
        // SAFETY: `fd` is open for the caller's borrow, and the value points
        // at a live `c_int` of the length passed.
        unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_UDP,
                libc::UDP_GRO,
                (&raw const on).cast(),
                libc::socklen_t::try_from(size_of::<libc::c_int>()).unwrap_or(0),
            );
        }
    }

    fn encode(addr: SocketAddr, storage: &mut libc::sockaddr_storage) -> libc::socklen_t {
        match addr {
            SocketAddr::V4(v4) => {
                // SAFETY: sockaddr_storage is larger than and aligned for sockaddr_in.
                let sin = unsafe { &mut *(&raw mut *storage).cast::<libc::sockaddr_in>() };
                sin.sin_family = libc::sa_family_t::try_from(libc::AF_INET).unwrap_or(0);
                sin.sin_port = v4.port().to_be();
                sin.sin_addr = libc::in_addr { s_addr: u32::from_ne_bytes(v4.ip().octets()) };
                libc::socklen_t::try_from(size_of::<libc::sockaddr_in>()).unwrap_or(0)
            }
            SocketAddr::V6(v6) => {
                // SAFETY: as above, for sockaddr_in6.
                let sin6 = unsafe { &mut *(&raw mut *storage).cast::<libc::sockaddr_in6>() };
                sin6.sin6_family = libc::sa_family_t::try_from(libc::AF_INET6).unwrap_or(0);
                sin6.sin6_port = v6.port().to_be();
                sin6.sin6_flowinfo = v6.flowinfo();
                sin6.sin6_addr = libc::in6_addr { s6_addr: v6.ip().octets() };
                sin6.sin6_scope_id = v6.scope_id();
                libc::socklen_t::try_from(size_of::<libc::sockaddr_in6>()).unwrap_or(0)
            }
        }
    }

    fn decode(storage: &libc::sockaddr_storage) -> Option<SocketAddr> {
        match libc::c_int::from(storage.ss_family) {
            libc::AF_INET => {
                // SAFETY: the kernel wrote a sockaddr_in for AF_INET.
                let sin = unsafe { &*(&raw const *storage).cast::<libc::sockaddr_in>() };
                let ip = Ipv4Addr::from(sin.sin_addr.s_addr.to_ne_bytes());
                Some(SocketAddr::V4(SocketAddrV4::new(ip, u16::from_be(sin.sin_port))))
            }
            libc::AF_INET6 => {
                // SAFETY: the kernel wrote a sockaddr_in6 for AF_INET6.
                let sin6 = unsafe { &*(&raw const *storage).cast::<libc::sockaddr_in6>() };
                Some(SocketAddr::V6(SocketAddrV6::new(
                    Ipv6Addr::from(sin6.sin6_addr.s6_addr),
                    u16::from_be(sin6.sin6_port),
                    sin6.sin6_flowinfo,
                    sin6.sin6_scope_id,
                )))
            }
            _ => None,
        }
    }

    /// One message: datagrams `first..first + count` of the batch, which sit
    /// back to back, as GSO segments of `segment` bytes when `count > 1`,
    /// all with one `mark`.
    #[derive(Clone, Copy)]
    struct Message {
        first: usize,
        count: usize,
        segment: usize,
        mark: Mark,
    }

    const EMPTY_MESSAGE: Message = Message { first: 0, count: 0, segment: 0, mark: Mark::Plain };

    /// Group datagrams from `from` on into `messages`: a run to one address of
    /// one size (the last may be shorter) and one mark is one GSO message.
    /// `marks`: whether marks are sent at all (a run ignores them when not).
    /// A datagram over `segment_max` bytes goes alone.
    fn plan_into(
        messages: &mut [Message; MESSAGES],
        batch: &SendBatch,
        from: usize,
        gso: bool,
        marks: bool,
        segment_max: usize,
    ) -> usize {
        let mark_of = |index| if marks { batch.mark(index) } else { Mark::Plain };
        let mut len = 0usize;
        let mut index = from;
        while index < batch.len() && len < MESSAGES {
            let Some((first, target)) = batch.get(index) else { break };
            let mark = mark_of(index);
            let segment = first.len();
            let mut count = 1;
            let mut bytes = segment;
            while gso && segment <= segment_max && count < GSO_SEGMENTS {
                let next_idx = index.saturating_add(count);
                let Some((next, next_target)) = batch.get(next_idx) else { break };
                if next_target != target
                    || mark_of(next_idx) != mark
                    || next.len() > segment
                    || bytes.saturating_add(next.len()) > GSO_BYTES
                {
                    break;
                }
                count = count.saturating_add(1);
                bytes = bytes.saturating_add(next.len());
                if next.len() < segment {
                    break; // A shorter segment ends the message.
                }
            }
            if let Some(slot) = messages.get_mut(len) {
                *slot = Message { first: index, count, segment, mark };
                len = len.saturating_add(1);
            }
            index = index.saturating_add(count);
        }
        len
    }

    #[cfg(test)]
    fn plan(
        batch: &SendBatch,
        from: usize,
        gso: bool,
        marks: bool,
        segment_max: usize,
    ) -> Vec<Message> {
        let mut messages = [EMPTY_MESSAGE; MESSAGES];
        let len = plan_into(&mut messages, batch, from, gso, marks, segment_max);
        messages.get(..len).unwrap_or_default().to_vec()
    }

    /// Send datagrams `from..` of `batch` with one `sendmmsg`. Returns how
    /// many datagrams left (at least one), or the error of the first message.
    pub(crate) fn send(fd: RawFd, batch: &SendBatch, from: usize) -> io::Result<usize> {
        send_with(batch, from, &GSO_SEGMENT_MAX, |messages| send_messages(fd, batch, messages))
    }

    /// As [`send`], through `sender` (one `sendmmsg` of the messages), with
    /// `segment_max` as the GSO segment bound it lowers.
    #[inline(never)]
    fn send_with(
        batch: &SendBatch,
        from: usize,
        segment_max: &AtomicUsize,
        mut sender: impl FnMut(&[Message]) -> io::Result<usize>,
    ) -> io::Result<usize> {
        let gso = !GSO_OFF.load(Ordering::Relaxed);
        let marks = super::marking();
        let mut buf = [EMPTY_MESSAGE; MESSAGES];
        loop {
            let len =
                plan_into(&mut buf, batch, from, gso, marks, segment_max.load(Ordering::Relaxed));
            let messages = buf.get(..len).unwrap_or_default();
            let marked = messages.iter().any(|message| message.mark != Mark::Plain);
            return match sender(messages) {
                Err(error) if gso && error.raw_os_error() == Some(libc::EIO) => {
                    // The device cannot checksum a GSO message: one a datagram.
                    GSO_OFF.store(true, Ordering::Relaxed);
                    let len = plan_into(&mut buf, batch, from, false, marks, 0);
                    sender(buf.get(..len).unwrap_or_default())
                }
                Err(error)
                    if error.raw_os_error() == Some(libc::EMSGSIZE)
                        && messages
                            .first()
                            .is_some_and(|first| first.count > 1 && first.segment > 0) =>
                {
                    // The path is smaller than the segment: never drop the
                    // run, lower the bound under it and send it again. Each
                    // pass lowers it, so this ends once the run goes alone.
                    let segment = messages.first().map_or(0, |first| first.segment);
                    let previous =
                        segment_max.fetch_min(segment.saturating_sub(1), Ordering::Relaxed);
                    if previous >= segment {
                        eprintln!(
                            "wireguard UDP: GSO segments of {segment} B refused ({error}); \
                             datagrams that size now go one a message"
                        );
                    }
                    continue;
                }
                Err(error) if super::marks_refused(&error, marked) => {
                    let len = plan_into(
                        &mut buf,
                        batch,
                        from,
                        gso,
                        false,
                        segment_max.load(Ordering::Relaxed),
                    );
                    sender(buf.get(..len).unwrap_or_default())
                }
                result => result,
            };
        }
    }

    /// The traffic class option for a datagram to `target`: `IP_TOS` for an
    /// IPv4 destination (a v4-mapped send on a v6 socket takes it too),
    /// `IPV6_TCLASS` for an IPv6 one.
    fn class_option(target: SocketAddr) -> (libc::c_int, libc::c_int) {
        match target {
            SocketAddr::V4(_) => (libc::IPPROTO_IP, libc::IP_TOS),
            SocketAddr::V6(_) => (libc::IPPROTO_IPV6, libc::IPV6_TCLASS),
        }
    }

    fn send_messages(fd: RawFd, batch: &SendBatch, messages: &[Message]) -> io::Result<usize> {
        SEND_SCRATCH.with(|cell| match cell.try_borrow_mut() {
            Ok(mut scratch) => send_messages_with(fd, batch, messages, &mut scratch),
            Err(_) => {
                let mut scratch = SendScratch::default();
                send_messages_with(fd, batch, messages, &mut scratch)
            }
        })
    }

    fn send_messages_with(
        fd: RawFd,
        batch: &SendBatch,
        messages: &[Message],
        scratch: &mut SendScratch,
    ) -> io::Result<usize> {
        let count = messages.len();
        scratch.names.clear();
        scratch.name_lens.clear();
        scratch.iovecs.clear();
        scratch.controls.clear();
        scratch.headers.clear();
        // SAFETY: all-zero is a valid value of these C structs.
        scratch.names.resize(count, unsafe { zeroed() });
        scratch.controls.resize(count, [0u64; CONTROL_BYTES / 8]);
        // SAFETY: as above.
        scratch.headers.resize(count, unsafe { zeroed() });
        for (message, name) in messages.iter().zip(&mut scratch.names) {
            let Some((first, target)) = batch.get(message.first) else {
                return Err(io::ErrorKind::InvalidInput.into());
            };
            let bytes: usize = (0..message.count)
                .filter_map(|i| batch.get(message.first.saturating_add(i)))
                .map(|(datagram, _)| datagram.len())
                .sum();
            scratch.name_lens.push(encode(target, name));
            scratch
                .iovecs
                .push(libc::iovec { iov_base: first.as_ptr().cast_mut().cast(), iov_len: bytes });
        }
        for (i, header) in scratch.headers.iter_mut().enumerate() {
            let (Some(message), Some(name), Some(&name_len), Some(iovec), Some(control)) = (
                messages.get(i),
                scratch.names.get_mut(i),
                scratch.name_lens.get(i),
                scratch.iovecs.get_mut(i),
                scratch.controls.get_mut(i),
            ) else {
                break;
            };
            let hdr = &mut header.msg_hdr;
            hdr.msg_name = (&raw mut *name).cast();
            hdr.msg_namelen = name_len;
            hdr.msg_iov = iovec;
            hdr.msg_iovlen = 1;
            let gso = message.count > 1;
            let class = (message.mark == Mark::Voice)
                .then(|| batch.get(message.first).map(|(_, target)| class_option(target)))
                .flatten();
            if !gso && class.is_none() {
                continue;
            }
            // SAFETY: CMSG_SPACE only computes a size.
            let u16_sz = u32::try_from(size_of::<u16>()).unwrap_or(2);
            let cint_sz = u32::try_from(size_of::<libc::c_int>()).unwrap_or(4);
            let space = unsafe {
                (if gso { libc::CMSG_SPACE(u16_sz) } else { 0 })
                    .saturating_add(if class.is_some() { libc::CMSG_SPACE(cint_sz) } else { 0 })
            };
            hdr.msg_control = control.as_mut_ptr().cast();
            hdr.msg_controllen = space as _;
            // SAFETY: the control buffer is CONTROL_BYTES, past the
            // CMSG_SPACE of both messages, 8-byte aligned, and
            // msg_controllen says how much is used, so FIRSTHDR and NXTHDR
            // stay within it.
            unsafe {
                let mut cmsg = libc::CMSG_FIRSTHDR(hdr);
                if gso {
                    (*cmsg).cmsg_level = libc::SOL_UDP;
                    (*cmsg).cmsg_type = libc::UDP_SEGMENT;
                    (*cmsg).cmsg_len = libc::CMSG_LEN(u32::try_from(size_of::<u16>()).unwrap_or(2))
                        .try_into()
                        .unwrap_or(0);
                    let segment = u16::try_from(message.segment).unwrap_or(u16::MAX);
                    std::ptr::write_unaligned(libc::CMSG_DATA(cmsg).cast::<u16>(), segment);
                    cmsg = libc::CMSG_NXTHDR(hdr, cmsg);
                }
                if let Some((level, kind)) = class
                    && !cmsg.is_null()
                {
                    (*cmsg).cmsg_level = level;
                    (*cmsg).cmsg_type = kind;
                    (*cmsg).cmsg_len =
                        libc::CMSG_LEN(u32::try_from(size_of::<libc::c_int>()).unwrap_or(4))
                            .try_into()
                            .unwrap_or(0);
                    std::ptr::write_unaligned(libc::CMSG_DATA(cmsg).cast::<libc::c_int>(), EF_TOS);
                }
            }
        }
        // SAFETY: every header points at a name, an iovec and a control
        // buffer that live until the call returns, and the iovecs at the
        // batch's bytes, borrowed for the call.
        let sent = unsafe {
            libc::sendmmsg(
                fd,
                scratch.headers.as_mut_ptr(),
                libc::c_uint::try_from(count).unwrap_or(0),
                0,
            )
        };
        if sent < 0 {
            return Err(io::Error::last_os_error());
        }
        let sent = usize::try_from(sent).unwrap_or(0);
        Ok(messages.iter().take(sent).map(|message| message.count).sum())
    }

    /// Read what waits on `fd` with one `recvmmsg` into `batch` (empty on
    /// entry), splitting each message GRO joined at its segment size.
    #[inline(never)]
    pub(crate) fn recv(fd: RawFd, batch: &mut ReceiveBatch) -> io::Result<()> {
        batch.entries.clear();
        batch.data.resize(RECEIVE_SLOTS * SLOT_BYTES, 0);
        // Fixed stack buffers (RECEIVE_SLOTS = 8 -> ~2.1 KiB) avoid 4 heap allocs per recvmmsg;
        // `#[inline(never)]` keeps this frame out of async caller state machines.
        // SAFETY: all-zero is a valid value of these C structs.
        let mut names: [libc::sockaddr_storage; RECEIVE_SLOTS] =
            [unsafe { zeroed() }; RECEIVE_SLOTS];
        let mut controls = [[0u64; CONTROL_BYTES / 8]; RECEIVE_SLOTS];
        // SAFETY: all-zero is a valid value of `libc::iovec`.
        let mut iovecs: [libc::iovec; RECEIVE_SLOTS] = [unsafe { zeroed() }; RECEIVE_SLOTS];
        for (iovec, slot) in iovecs.iter_mut().zip(batch.data.as_chunks_mut::<SLOT_BYTES>().0) {
            iovec.iov_base = slot.as_mut_ptr().cast();
            iovec.iov_len = SLOT_BYTES;
        }
        // SAFETY: as above.
        let mut headers: [libc::mmsghdr; RECEIVE_SLOTS] = [unsafe { zeroed() }; RECEIVE_SLOTS];
        for (((header, name), iovec), control) in
            headers.iter_mut().zip(&mut names).zip(&mut iovecs).zip(&mut controls)
        {
            let hdr = &mut header.msg_hdr;
            hdr.msg_name = (&raw mut *name).cast();
            hdr.msg_namelen =
                libc::socklen_t::try_from(size_of::<libc::sockaddr_storage>()).unwrap_or(0);
            hdr.msg_iov = iovec;
            hdr.msg_iovlen = 1;
            hdr.msg_control = control.as_mut_ptr().cast();
            hdr.msg_controllen = CONTROL_BYTES as _;
        }
        // SAFETY: every header points at buffers that live until the call
        // returns; a null timeout with MSG_DONTWAIT never blocks.
        let read = unsafe {
            libc::recvmmsg(
                fd,
                headers.as_mut_ptr(),
                libc::c_uint::try_from(RECEIVE_SLOTS).unwrap_or(0),
                // glibc types the flags c_int, musl c_uint.
                libc::MSG_DONTWAIT as _,
                std::ptr::null_mut(),
            )
        };
        if read < 0 {
            return Err(io::Error::last_os_error());
        }
        let read = usize::try_from(read).unwrap_or(0);
        for (slot, (header, name)) in headers.iter().zip(&names).take(read).enumerate() {
            let len = header.msg_len as usize;
            if header.msg_hdr.msg_flags & libc::MSG_TRUNC != 0 {
                continue;
            }
            let Some(from) = decode(name) else { continue };
            let segment = gro_segment(&header.msg_hdr).filter(|s| *s > 0).unwrap_or(len.max(1));
            let start = slot.saturating_mul(SLOT_BYTES);
            let mut offset = 0usize;
            while offset < len {
                let take = segment.min(len.saturating_sub(offset));
                batch.entries.push_back((start.saturating_add(offset), take, from));
                offset = offset.saturating_add(take);
            }
        }
        Ok(())
    }

    fn gro_segment(hdr: &libc::msghdr) -> Option<usize> {
        // SAFETY: the kernel filled msg_control up to msg_controllen, and
        // the CMSG macros walk only within it.
        unsafe {
            let mut cmsg = libc::CMSG_FIRSTHDR(hdr);
            while !cmsg.is_null() {
                if (*cmsg).cmsg_level == libc::SOL_UDP && (*cmsg).cmsg_type == libc::UDP_GRO {
                    let size =
                        std::ptr::read_unaligned(libc::CMSG_DATA(cmsg).cast::<libc::c_int>());
                    return usize::try_from(size).ok();
                }
                cmsg = libc::CMSG_NXTHDR(hdr, cmsg);
            }
        }
        None
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn addr(port: u16) -> SocketAddr {
            SocketAddr::from(([127, 0, 0, 1], port))
        }

        #[test]
        fn runs_to_one_address_of_one_size_are_one_message() {
            let mut batch = SendBatch::default();
            for _ in 0..3 {
                batch.push(&[1; 100], addr(1));
            }
            batch.push(&[2; 40], addr(1)); // the shorter tail joins
            batch.push(&[3; 100], addr(1)); // after a short one: new message
            batch.push(&[4; 100], addr(2)); // another address
            let plan = plan(&batch, 0, true, true, usize::MAX);
            let shape: Vec<_> = plan.iter().map(|m| (m.first, m.count, m.segment)).collect();
            assert_eq!(shape, vec![(0, 4, 100), (4, 1, 100), (5, 1, 100)]);
            assert_eq!(super::plan(&batch, 0, false, true, usize::MAX).len(), 6);
        }

        #[test]
        fn a_mark_change_starts_a_message_unless_marks_are_off() {
            let mut batch = SendBatch::default();
            batch.push(&[1; 100], addr(1));
            batch.push_marked(&[1; 100], addr(1), Mark::Voice);
            batch.push_marked(&[1; 100], addr(1), Mark::Voice);
            batch.push(&[1; 100], addr(1));
            let shape = |marks| {
                plan(&batch, 0, true, marks, usize::MAX)
                    .iter()
                    .map(|m| (m.first, m.count, m.mark))
                    .collect::<Vec<_>>()
            };
            assert_eq!(
                shape(true),
                vec![(0, 1, Mark::Plain), (1, 2, Mark::Voice), (3, 1, Mark::Plain)]
            );
            assert_eq!(shape(false), vec![(0, 4, Mark::Plain)]);
        }

        /// The traffic class byte of the next datagram on `socket`, which
        /// asked to see it (`IP_RECVTOS` / `IPV6_RECVTCLASS`).
        fn received_class(socket: &std::net::UdpSocket) -> u8 {
            use std::os::fd::AsRawFd;
            let mut buffer = [0u8; 2048];
            let mut iovec =
                libc::iovec { iov_base: buffer.as_mut_ptr().cast(), iov_len: buffer.len() };
            let mut control = [0u64; CONTROL_BYTES / 8];
            // SAFETY: all-zero is a valid msghdr; every pointer set below
            // outlives the call, and the CMSG walk stays in msg_controllen.
            unsafe {
                let mut hdr: libc::msghdr = zeroed();
                hdr.msg_iov = &raw mut iovec;
                hdr.msg_iovlen = 1;
                hdr.msg_control = control.as_mut_ptr().cast();
                hdr.msg_controllen = CONTROL_BYTES as _;
                assert!(libc::recvmsg(socket.as_raw_fd(), &raw mut hdr, 0) > 0);
                let mut cmsg = libc::CMSG_FIRSTHDR(&raw const hdr);
                while !cmsg.is_null() {
                    let (level, kind) = ((*cmsg).cmsg_level, (*cmsg).cmsg_type);
                    if level == libc::IPPROTO_IP && kind == libc::IP_TOS {
                        return *libc::CMSG_DATA(cmsg);
                    }
                    if level == libc::IPPROTO_IPV6 && kind == libc::IPV6_TCLASS {
                        return std::ptr::read_unaligned(libc::CMSG_DATA(cmsg).cast::<libc::c_int>())
                            as u8;
                    }
                    cmsg = libc::CMSG_NXTHDR(&raw const hdr, cmsg);
                }
            }
            panic!("no traffic class on the received datagram");
        }

        fn receiver(v6: bool) -> Option<std::net::UdpSocket> {
            use std::os::fd::AsRawFd;
            let socket =
                std::net::UdpSocket::bind(if v6 { "[::1]:0" } else { "127.0.0.1:0" }).ok()?;
            let on: libc::c_int = 1;
            let (level, option) = if v6 {
                (libc::IPPROTO_IPV6, libc::IPV6_RECVTCLASS)
            } else {
                (libc::IPPROTO_IP, libc::IP_RECVTOS)
            };
            // SAFETY: the descriptor is open and the value a live c_int.
            let set = unsafe {
                libc::setsockopt(
                    socket.as_raw_fd(),
                    level,
                    option,
                    (&raw const on).cast(),
                    libc::socklen_t::try_from(size_of::<libc::c_int>()).unwrap_or(0),
                )
            };
            assert_eq!(set, 0);
            Some(socket)
        }

        #[test]
        fn voice_datagrams_leave_marked_ef_and_plain_ones_unmarked() {
            use std::os::fd::AsRawFd;
            for v6 in [false, true] {
                // A host without IPv6 loopback skips that half.
                let Some(to) = receiver(v6) else { continue };
                let from =
                    std::net::UdpSocket::bind(if v6 { "[::1]:0" } else { "127.0.0.1:0" }).unwrap();
                let target = to.local_addr().unwrap();
                let mut batch = SendBatch::default();
                batch.push_marked(&[1; 100], target, Mark::Voice);
                batch.push(&[2; 100], target);
                batch.push_marked(&[3; 40], target, Mark::Voice);
                let mut sent = 0;
                while sent < batch.len() {
                    sent += send(from.as_raw_fd(), &batch, sent).unwrap();
                }
                let classes: Vec<u8> = (0..3).map(|_| received_class(&to)).collect();
                let ef = EF_TOS as u8;
                assert_eq!(classes, vec![ef, 0, ef], "v6: {v6}");
            }
        }

        #[test]
        fn a_larger_datagram_starts_a_message() {
            let mut batch = SendBatch::default();
            batch.push(&[1; 50], addr(1));
            batch.push(&[1; 60], addr(1));
            assert_eq!(plan(&batch, 0, true, true, usize::MAX).len(), 2);
        }

        #[test]
        fn datagrams_over_the_segment_bound_go_alone() {
            let mut batch = SendBatch::default();
            for _ in 0..3 {
                batch.push(&[1; 1452], addr(1));
            }
            for _ in 0..3 {
                batch.push(&[2; 1000], addr(1));
            }
            let shape: Vec<_> =
                plan(&batch, 0, true, true, 1451).iter().map(|m| (m.first, m.count)).collect();
            assert_eq!(shape, vec![(0, 1), (1, 1), (2, 1), (3, 3)]);
        }

        /// A sender that refuses a GSO message of segments over `path`
        /// bytes as the kernel does (EMSGSIZE) and takes everything else,
        /// recording what left.
        fn path_of(
            path: usize,
            left: &mut Vec<usize>,
        ) -> impl FnMut(&[Message]) -> io::Result<usize> + '_ {
            move |messages: &[Message]| {
                if let Some(first) = messages.first()
                    && first.count > 1
                    && first.segment > path
                {
                    return Err(io::Error::from_raw_os_error(libc::EMSGSIZE));
                }
                left.extend(messages.iter().map(|message| message.count));
                Ok(messages.iter().map(|message| message.count).sum())
            }
        }

        /// Full WireGuard datagrams of a 1420 inner MTU (1452 B) on a GCP
        /// path (1460 less 28 B of IPv4 and UDP headers: 1432 B). The kernel
        /// refuses them as GSO segments; every one must still leave, and the
        /// next batch must not be refused again. The old send returned the
        /// refusal and the underlay dropped the datagram.
        #[test]
        fn a_gso_message_refused_as_too_large_goes_again_one_a_message() {
            let bound = AtomicUsize::new(usize::MAX);
            let mut batch = SendBatch::default();
            for _ in 0..4 {
                batch.push(&[7; 1452], addr(1));
            }
            let mut left = Vec::new();
            let sent = send_with(&batch, 0, &bound, path_of(1432, &mut left)).unwrap();
            assert_eq!(sent, 4, "every datagram left");
            assert_eq!(left, vec![1, 1, 1, 1]);
            assert_eq!(bound.load(Ordering::Relaxed), 1451);

            let mut again = Vec::new();
            let mut refused = 0;
            let sent = send_with(&batch, 0, &bound, |messages: &[Message]| {
                let result = path_of(1432, &mut again)(messages);
                refused += usize::from(result.is_err());
                result
            })
            .unwrap();
            assert_eq!((sent, refused), (4, 0), "the lowered bound holds");

            // Smaller datagrams still join into one GSO message.
            let mut small = SendBatch::default();
            for _ in 0..4 {
                small.push(&[8; 1412], addr(1));
            }
            let mut left = Vec::new();
            assert_eq!(send_with(&small, 0, &bound, path_of(1432, &mut left)).unwrap(), 4);
            assert_eq!(left, vec![4]);
        }

        /// A single datagram the path refuses is the caller's error, not a
        /// loop: only a GSO run is split and sent again.
        #[test]
        fn a_lone_datagram_refused_as_too_large_is_returned() {
            let bound = AtomicUsize::new(usize::MAX);
            let mut batch = SendBatch::default();
            batch.push(&[7; 1452], addr(1));
            let mut calls = 0;
            let result = send_with(&batch, 0, &bound, |_: &[Message]| {
                calls += 1;
                Err(io::Error::from_raw_os_error(libc::EMSGSIZE))
            });
            assert_eq!(result.unwrap_err().raw_os_error(), Some(libc::EMSGSIZE));
            assert_eq!((calls, bound.load(Ordering::Relaxed)), (1, usize::MAX));
        }

        #[test]
        fn gso_runs_stop_at_the_segment_and_byte_bounds() {
            let mut batch = SendBatch::default();
            for _ in 0..100 {
                batch.push(&[0; 1452], addr(1));
            }
            let plan = plan(&batch, 0, true, true, usize::MAX);
            assert!(plan.iter().all(|m| m.count * 1452 <= GSO_BYTES && m.count <= GSO_SEGMENTS));
            assert_eq!(plan.iter().map(|m| m.count).sum::<usize>(), 100);
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
pub(crate) mod apple {
    //! One marked datagram with `sendmsg`: the voice service type rides as
    //! an ancillary `SO_NET_SERVICE_TYPE` (xnu reads it per send, as it reads
    //! `SO_TRAFFIC_CLASS`), so one socket, and so one NAT mapping, carries
    //! every class.
    use std::io;
    use std::mem::{size_of, zeroed};
    use std::net::SocketAddr;
    use std::os::fd::RawFd;

    /// `<sys/socket.h>`: not in the libc crate.
    const SO_NET_SERVICE_TYPE: libc::c_int = 0x1116;
    /// `NET_SERVICE_TYPE_VO`: interactive voice, Wi-Fi's voice queue, DSCP EF
    /// where the system's QoS marking policy allows.
    const NET_SERVICE_TYPE_VO: libc::c_int = 4;
    const CONTROL_BYTES: usize = 32;

    fn encode(addr: SocketAddr, storage: &mut libc::sockaddr_storage) -> libc::socklen_t {
        match addr {
            SocketAddr::V4(v4) => {
                // SAFETY: sockaddr_storage is larger than and aligned for sockaddr_in.
                let sin = unsafe { &mut *(&raw mut *storage).cast::<libc::sockaddr_in>() };
                sin.sin_len = size_of::<libc::sockaddr_in>() as u8;
                sin.sin_family = libc::sa_family_t::try_from(libc::AF_INET).unwrap_or(0);
                sin.sin_port = v4.port().to_be();
                sin.sin_addr = libc::in_addr { s_addr: u32::from_ne_bytes(v4.ip().octets()) };
                libc::socklen_t::try_from(size_of::<libc::sockaddr_in>()).unwrap_or(0)
            }
            SocketAddr::V6(v6) => {
                // SAFETY: as above, for sockaddr_in6.
                let sin6 = unsafe { &mut *(&raw mut *storage).cast::<libc::sockaddr_in6>() };
                sin6.sin6_len = size_of::<libc::sockaddr_in6>() as u8;
                sin6.sin6_family = libc::sa_family_t::try_from(libc::AF_INET6).unwrap_or(0);
                sin6.sin6_port = v6.port().to_be();
                sin6.sin6_flowinfo = v6.flowinfo();
                sin6.sin6_addr = libc::in6_addr { s6_addr: v6.ip().octets() };
                sin6.sin6_scope_id = v6.scope_id();
                libc::socklen_t::try_from(size_of::<libc::sockaddr_in6>()).unwrap_or(0)
            }
        }
    }

    /// Send `datagram` to `target` in the voice service type.
    pub(crate) fn send_voice(fd: RawFd, datagram: &[u8], target: SocketAddr) -> io::Result<usize> {
        // SAFETY: all-zero is a valid value of these C structs.
        let mut name: libc::sockaddr_storage = unsafe { zeroed() };
        let name_len = encode(target, &mut name);
        let mut iovec =
            libc::iovec { iov_base: datagram.as_ptr().cast_mut().cast(), iov_len: datagram.len() };
        let mut control = [0u64; CONTROL_BYTES / 8];
        // SAFETY: as above.
        let mut hdr: libc::msghdr = unsafe { zeroed() };
        hdr.msg_name = (&raw mut name).cast();
        hdr.msg_namelen = name_len;
        hdr.msg_iov = &raw mut iovec;
        hdr.msg_iovlen = 1;
        hdr.msg_control = control.as_mut_ptr().cast();
        // SAFETY: CMSG_SPACE only computes a size.
        hdr.msg_controllen = unsafe { libc::CMSG_SPACE(size_of::<libc::c_int>() as u32) } as _;
        // SAFETY: the control buffer is CONTROL_BYTES, past CMSG_SPACE(4),
        // 8-byte aligned, and msg_controllen says so; name, iovec and
        // control live until the call returns, the iovec at the borrowed
        // datagram.
        let sent = unsafe {
            let cmsg = libc::CMSG_FIRSTHDR(&raw const hdr);
            (*cmsg).cmsg_level = libc::SOL_SOCKET;
            (*cmsg).cmsg_type = SO_NET_SERVICE_TYPE;
            (*cmsg).cmsg_len = libc::CMSG_LEN(u32::try_from(size_of::<libc::c_int>()).unwrap_or(4))
                .try_into()
                .unwrap_or(0);
            std::ptr::write_unaligned(
                libc::CMSG_DATA(cmsg).cast::<libc::c_int>(),
                NET_SERVICE_TYPE_VO,
            );
            libc::sendmsg(fd, &raw const hdr, 0)
        };
        if sent < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(usize::try_from(sent).unwrap_or(0))
    }
}

#[cfg(test)]
mod send_batch_tests {
    use super::*;

    #[test]
    fn consumed_datagrams_leave_the_front_in_order() {
        let target = SocketAddr::from(([127, 0, 0, 1], 9));
        let mut batch = SendBatch::default();
        for n in 0..200u8 {
            batch.push(&[n; 3], target);
            if n % 2 == 1 {
                batch.consume(1);
            }
        }
        assert_eq!(batch.len(), 100);
        assert_eq!(batch.get(0), Some((&[100u8; 3][..], target)));
        assert!(batch.entries.len() < 200, "consumed entries were compacted away");
        batch.consume(100);
        assert!(batch.is_empty() && batch.data.is_empty());
    }
}

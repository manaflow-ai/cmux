//! Mach messages: a header, optional port descriptors, then an inline body. Just enough for the
//! four protocol messages and the dead-name notification.

use super::sys::*;
use std::ffi::c_void;

const HEADER: usize = 24;
const DESCRIPTOR: usize = 12;
/// Big enough for any protocol message plus the kernel's trailer.
const RECV_CAP: usize = 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MachError(pub kern_return_t);

impl std::fmt::Display for MachError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "mach error {:#x}", self.0)
    }
}
impl std::error::Error for MachError {}

pub fn check(kr: kern_return_t) -> Result<(), MachError> {
    if kr == KERN_SUCCESS { Ok(()) } else { Err(MachError(kr)) }
}

/// A receive right this process owns, with its queue limit raised so bursts of input or frames
/// never block the sender. Destroyed on drop.
pub struct ReceivePort(pub mach_port_t);

impl ReceivePort {
    pub fn new() -> Result<Self, MachError> {
        let mut name = MACH_PORT_NULL;
        // SAFETY: writes one port name.
        check(unsafe { mach_port_allocate(task_self(), MACH_PORT_RIGHT_RECEIVE, &mut name) })?;
        let port = Self(name);
        port.raise_qlimit();
        Ok(port)
    }

    /// Takes over a receive right obtained elsewhere (bootstrap_check_in).
    pub fn adopt(name: mach_port_t) -> Self {
        let port = Self(name);
        port.raise_qlimit();
        port
    }

    fn raise_qlimit(&self) {
        let limit = MACH_PORT_QLIMIT_LARGE;
        // SAFETY: one u32 of MACH_PORT_LIMITS_INFO. Best effort: the default limit still works.
        unsafe { mach_port_set_attributes(task_self(), self.0, MACH_PORT_LIMITS_INFO, &limit, 1) };
    }
}

impl Drop for ReceivePort {
    fn drop(&mut self) {
        // SAFETY: drops the one receive right this value owns.
        unsafe { mach_port_mod_refs(task_self(), self.0, MACH_PORT_RIGHT_RECEIVE, -1) };
    }
}

pub fn deallocate(name: mach_port_t) {
    if name != MACH_PORT_NULL {
        // SAFETY: drops one user reference of a right this process holds.
        unsafe { mach_port_deallocate(task_self(), name) };
    }
}

/// One outgoing message.
pub struct Outgoing<'a> {
    pub remote: mach_port_t,
    pub remote_disposition: u32,
    /// A reply port and how to send it (MAKE_SEND hands the receiver a send right), or 0.
    pub local: mach_port_t,
    pub local_disposition: u32,
    pub id: i32,
    /// Port rights carried as descriptors, each with its disposition.
    pub ports: &'a [(mach_port_t, u32)],
    pub body: &'a [u8],
}

pub fn send(msg: &Outgoing<'_>, timeout_ms: u32) -> Result<(), MachError> {
    let complex = !msg.ports.is_empty();
    let size = HEADER
        + if complex { 4 + DESCRIPTOR * msg.ports.len() } else { 0 }
        + msg.body.len().next_multiple_of(4);
    // u64 storage: mach_msg wants the buffer naturally aligned.
    let mut storage = vec![0u64; size.div_ceil(8)];
    // SAFETY: `storage` holds at least `size` bytes.
    let buf = unsafe { std::slice::from_raw_parts_mut(storage.as_mut_ptr().cast::<u8>(), size) };
    let mut bits = msg.remote_disposition | (msg.local_disposition << 8);
    if complex {
        bits |= MACH_MSGH_BITS_COMPLEX;
    }
    let mut at = 0usize;
    let mut put = |buf: &mut [u8], v: u32| {
        if let Some(dst) = buf.get_mut(at..at.saturating_add(4)) {
            dst.copy_from_slice(&v.to_ne_bytes());
        }
        at = at.saturating_add(4);
    };
    put(buf, bits);
    put(buf, size as u32);
    put(buf, msg.remote);
    put(buf, msg.local);
    put(buf, 0); // voucher
    put(buf, msg.id as u32);
    if complex {
        put(buf, msg.ports.len() as u32);
        for &(name, disposition) in msg.ports {
            put(buf, name);
            put(buf, 0); // pad1
            // pad2:16, disposition:8, type:8, little-endian bitfield order.
            put(buf, (disposition << 16) | (MACH_MSG_PORT_DESCRIPTOR << 24));
        }
    }
    if let Some(dst) = buf.get_mut(at..at.saturating_add(msg.body.len())) {
        dst.copy_from_slice(msg.body);
    }
    // SAFETY: a well-formed message of `size` bytes in a buffer we own.
    let kr = unsafe {
        mach_msg(
            storage.as_mut_ptr().cast::<c_void>(),
            MACH_SEND_MSG | MACH_SEND_TIMEOUT,
            size as u32,
            0,
            MACH_PORT_NULL,
            timeout_ms,
            MACH_PORT_NULL,
        )
    };
    check(kr)
}

/// One received message. Port rights in `ports` belong to the caller from here on.
#[derive(Debug, Default)]
pub struct Incoming {
    pub id: i32,
    /// After the kernel's swap: the sender's reply port (a send right), or 0.
    pub reply: mach_port_t,
    pub ports: Vec<mach_port_t>,
    pub body: Vec<u8>,
}

/// Waits up to `timeout_ms` (0: just look) for one message. `Ok(None)` on timeout.
pub fn receive(port: mach_port_t, timeout_ms: u32) -> Result<Option<Incoming>, MachError> {
    let mut storage = [0u64; RECV_CAP / 8];
    // SAFETY: the kernel writes at most RECV_CAP bytes into `storage`.
    let kr = unsafe {
        mach_msg(
            storage.as_mut_ptr().cast::<c_void>(),
            MACH_RCV_MSG | MACH_RCV_TIMEOUT,
            0,
            RECV_CAP as u32,
            port,
            timeout_ms,
            MACH_PORT_NULL,
        )
    };
    if kr == MACH_RCV_TIMED_OUT {
        return Ok(None);
    }
    check(kr)?;
    // SAFETY: the kernel filled a message of msgh_size bytes (<= RECV_CAP) into `storage`.
    let buf = unsafe { std::slice::from_raw_parts(storage.as_ptr().cast::<u8>(), RECV_CAP) };
    let word = |at: usize| {
        buf.get(at..at.saturating_add(4))
            .and_then(|b| b.try_into().ok())
            .map_or(0, u32::from_ne_bytes)
    };
    let bits = word(0);
    let size = (word(4) as usize).min(RECV_CAP);
    let mut msg =
        Incoming { id: word(20) as i32, reply: word(8), ports: Vec::new(), body: Vec::new() };
    let mut at = HEADER;
    if bits & MACH_MSGH_BITS_COMPLEX != 0 {
        let count = word(at) as usize;
        at += 4;
        for _ in 0..count {
            if at + DESCRIPTOR > size {
                break;
            }
            let kind = word(at + 8) >> 24;
            if kind == MACH_MSG_PORT_DESCRIPTOR {
                msg.ports.push(word(at));
            }
            at += DESCRIPTOR;
        }
    }
    msg.body = buf.get(at.min(size)..size).unwrap_or_default().to_vec();
    Ok(Some(msg))
}

impl Drop for Incoming {
    fn drop(&mut self) {
        // Rights nobody took are released, so a stray message never leaks a port.
        for &p in &self.ports {
            deallocate(p);
        }
        deallocate(self.reply);
    }
}

impl Incoming {
    pub fn take_ports(&mut self) -> Vec<mach_port_t> {
        std::mem::take(&mut self.ports)
    }
    pub fn take_reply(&mut self) -> mach_port_t {
        std::mem::replace(&mut self.reply, MACH_PORT_NULL)
    }
}

//! The TCP LISTEN sockets of macOS's `net.inet.tcp.pcblist64` sysctl
//! table, read without spawning a process. Shared by the browser host's
//! egress service check and acpmux's port inventory.
//!
//! The struct offsets are `offsetof` values from the SDK headers
//! (`netinet/tcp_var.h` `xtcpcb64`), measured equal on macOS 26.5 and
//! 27.0.1; a table of another layout is unreadable (`None`).

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

pub const XINPGEN_SIZE: usize = 24;
pub const XTCPCB64_SIZE: usize = 472;
pub const XT_LPORT: usize = 22;
pub const XT_FLAGS: usize = 88;
pub const XT_VFLAG: usize = 96;
pub const XT_LADDR: usize = 116;
pub const XT_UID: usize = 252;
pub const XT_STATE: usize = 292;
pub const TCPS_LISTEN: i32 = 1;
pub const INP_IPV4: u8 = 0x1;
pub const INP_IPV6: u8 = 0x2;
pub const IN6P_IPV6_V6ONLY: i32 = 0x8000;

/// One TCP socket in LISTEN.
#[derive(Clone, Debug, PartialEq)]
pub struct Listener {
    pub addr: IpAddr,
    pub port: u16,
    pub uid: u32,
    /// An IPv6 socket that accepts IPv4 too (dual stack).
    pub v4_too: bool,
}

/// A little-endian u32 at `at`.
#[inline]
pub fn u32_at(data: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(data.get(at..at.checked_add(4)?)?.try_into().ok()?))
}

#[inline]
fn record_u32(record: &[u8; XTCPCB64_SIZE], at: usize) -> Option<u32> {
    let chunk: [u8; 4] = record.get(at..at.checked_add(4)?)?.try_into().ok()?;
    Some(u32::from_le_bytes(chunk))
}

#[inline]
fn record_u16_be(record: &[u8; XTCPCB64_SIZE], at: usize) -> Option<u16> {
    let chunk: [u8; 2] = record.get(at..at.checked_add(2)?)?.try_into().ok()?;
    Some(u16::from_be_bytes(chunk))
}

#[inline]
fn local_addr_bytes(vflag: u8, bytes: [u8; 16]) -> Option<IpAddr> {
    if vflag & INP_IPV6 != 0 {
        let v6 = Ipv6Addr::from(bytes);
        return Some(v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4));
    }
    let [.., a, b, c, d] = bytes;
    (vflag & INP_IPV4 != 0).then(|| IpAddr::V4(Ipv4Addr::new(a, b, c, d)))
}

/// A socket's local address from its vflag and 16-byte address union
/// (IPv4 in the last 4 bytes); a v4-mapped IPv6 address is IPv4.
#[inline]
pub fn local_addr(vflag: u8, laddr: &[u8]) -> Option<IpAddr> {
    let bytes: [u8; 16] = laddr.try_into().ok()?;
    local_addr_bytes(vflag, bytes)
}

/// The LISTEN sockets in a `net.inet.tcp.pcblist64` answer: an `xinpgen`
/// header, `xtcpcb64` records, an `xinpgen` trailer. `None` when the layout
/// is not the measured one.
pub fn parse_pcblist64(data: &[u8]) -> Option<Vec<Listener>> {
    let trailer = data.len().checked_sub(XINPGEN_SIZE)?;
    if u32_at(data, 0)? as usize != XINPGEN_SIZE || u32_at(data, trailer)? as usize != XINPGEN_SIZE
    {
        return None;
    }
    if trailer < XINPGEN_SIZE {
        return Some(Vec::new());
    }
    let body = data.get(XINPGEN_SIZE..trailer)?;
    let (records, remainder) = body.as_chunks::<XTCPCB64_SIZE>();
    if !remainder.is_empty() {
        return None;
    }
    if records.is_empty() {
        return Some(Vec::new());
    }
    let mut out = Vec::with_capacity(records.len().min(64));
    for record in records {
        if record_u32(record, 0)? as usize != XTCPCB64_SIZE {
            return None;
        }
        if record_u32(record, XT_STATE)? as i32 != TCPS_LISTEN {
            continue;
        }
        let vflag = *record.get(XT_VFLAG)?;
        let laddr: [u8; 16] = record.get(XT_LADDR..XT_LADDR + 16)?.try_into().ok()?;
        let Some(addr) = local_addr_bytes(vflag, laddr) else { continue };
        let flags = record_u32(record, XT_FLAGS)? as i32;
        let dual =
            vflag & INP_IPV6 != 0 && (vflag & INP_IPV4 != 0 || flags & IN6P_IPV6_V6ONLY == 0);
        out.push(Listener {
            addr,
            port: record_u16_be(record, XT_LPORT)?,
            uid: record_u32(record, XT_UID)?,
            v4_too: dual && addr.is_unspecified(),
        });
    }
    Some(out)
}

/// The LISTEN sockets in `net.inet.tcp.pcblist64` (maybe filtered to the
/// caller's own); `None` when the table cannot be read.
#[cfg(target_os = "macos")]
pub fn system_listeners() -> Option<Vec<Listener>> {
    let name = c"net.inet.tcp.pcblist64";
    let mut buffer = Vec::new();
    for _ in 0..4 {
        let mut len: libc::size_t = 0;
        // SAFETY: a size query (null buffer) with a valid length pointer.
        let sized = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                std::ptr::null_mut(),
                &mut len,
                std::ptr::null_mut(),
                0,
            )
        };
        if sized != 0 {
            return None;
        }
        // Room for sockets opened between the two calls.
        let room = len.checked_div(4)?.checked_add(4096)?;
        let need = len.checked_add(room)?;
        if buffer.len() < need {
            buffer.resize(need, 0);
        }
        let mut filled = buffer.len();
        // SAFETY: the buffer is writable for `filled` bytes, which is passed.
        let read = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                buffer.as_mut_ptr().cast(),
                &mut filled,
                std::ptr::null_mut(),
                0,
            )
        };
        if read == 0 {
            return parse_pcblist64(buffer.get(..filled)?);
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::ENOMEM) {
            return None;
        }
    }
    None
}

/// The distinct port numbers of `listeners`, sorted.
pub fn ports(listeners: &[Listener]) -> Vec<u16> {
    if listeners.is_empty() {
        return Vec::new();
    }
    let mut out: Vec<u16> = Vec::with_capacity(listeners.len());
    for l in listeners {
        out.push(l.port);
    }
    out.sort_unstable();
    out.dedup();
    out
}

#[cfg(test)]
#[path = "lib_tests.rs"]
mod tests;

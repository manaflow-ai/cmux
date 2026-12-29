//! Bounded Unix descriptor transfer shared by private process channels.

use std::io::{self, Write as _};
use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;

const CONTROL_CAPACITY: usize = 64;
const CONTROL_CAPACITY_U32: u32 = 64;

/// An aligned control buffer for one descriptor.
#[repr(C, align(8))]
struct ControlBuffer([u8; CONTROL_CAPACITY]);

/// Send one descriptor with a bounded nonempty payload. The caller sets its socket deadline.
pub fn send(stream: &UnixStream, bytes: &[u8], descriptor: RawFd) -> io::Result<()> {
    if bytes.is_empty() || bytes.len() > 65_536 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid descriptor payload length",
        ));
    }
    let mut control = ControlBuffer([0; CONTROL_CAPACITY]);
    let mut iov =
        libc::iovec { iov_base: bytes.as_ptr() as *mut libc::c_void, iov_len: bytes.len() };
    let fd_len = u32::try_from(size_of::<libc::c_int>())
        .map_err(|_| io::Error::other("descriptor size overflow"))?;
    // SAFETY: CMSG_SPACE/CMSG_LEN are pure size computations for one c_int descriptor.
    let (space, length) = unsafe { (libc::CMSG_SPACE(fd_len), libc::CMSG_LEN(fd_len)) };
    if (space as usize) > control.0.len() {
        return Err(io::Error::other("descriptor control buffer too small"));
    }
    // SAFETY: zeroed msghdr is a valid empty message.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut iov;
    message.msg_iovlen = 1;
    message.msg_control = control.0.as_mut_ptr().cast();
    // `space` is a `u32` (<= CONTROL_CAPACITY), so widening to `socklen_t`/`usize` cannot truncate.
    message.msg_controllen = space as _;
    // SAFETY: the message owns a control buffer of `space` aligned bytes, so
    // the first header and its one-descriptor payload are in bounds.
    unsafe {
        let header = libc::CMSG_FIRSTHDR(&message);
        if header.is_null() {
            return Err(io::Error::other("no room for SCM_RIGHTS"));
        }
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = length as _;
        std::ptr::write_unaligned(libc::CMSG_DATA(header).cast::<libc::c_int>(), descriptor);
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let flags = libc::MSG_NOSIGNAL;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let flags = 0;
    let sent = loop {
        // SAFETY: a valid socket and a fully initialized message.
        let sent = unsafe { libc::sendmsg(stream.as_raw_fd(), &message, flags) };
        if sent >= 0 {
            break sent.unsigned_abs();
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    };
    if sent == 0 {
        return Err(io::Error::new(io::ErrorKind::WriteZero, "descriptor payload not sent"));
    }
    if sent >= bytes.len() {
        return Ok(());
    }
    // The descriptor travelled with the first byte; the rest is plain data.
    let mut writer = stream;
    writer.write_all(bytes.get(sent..).unwrap_or_default())
}

/// Receive the exact bounded payload and at most one owned, close-on-exec descriptor.
pub fn receive(stream: &UnixStream, length: usize) -> io::Result<(Vec<u8>, Option<OwnedFd>)> {
    if length == 0 || length > 65_536 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid descriptor payload length",
        ));
    }
    let mut bytes = vec![0u8; length];
    let mut received = 0_usize;
    let mut descriptor: Option<OwnedFd> = None;
    let mut control = ControlBuffer([0; CONTROL_CAPACITY]);
    while received < length {
        if received > 0 {
            control.0.fill(0);
        }
        let rest = bytes.get_mut(received..).ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "descriptor payload overran its buffer")
        })?;
        let mut iov = libc::iovec { iov_base: rest.as_mut_ptr().cast(), iov_len: rest.len() };
        // SAFETY: zeroed msghdr is a valid empty message.
        let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
        message.msg_iov = &mut iov;
        message.msg_iovlen = 1;
        message.msg_control = control.0.as_mut_ptr().cast();
        message.msg_controllen = CONTROL_CAPACITY_U32 as _;
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let flags = libc::MSG_CMSG_CLOEXEC;
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let flags = 0;
        // SAFETY: a valid socket, buffer and control buffer for the call.
        let count = unsafe { libc::recvmsg(stream.as_raw_fd(), &mut message, flags) };
        if count < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        take_single_descriptor(&message, &mut descriptor)?;
        if message.msg_flags & libc::MSG_CTRUNC != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "truncated descriptor control data",
            ));
        }
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "closed before descriptor payload",
            ));
        }
        received = received.saturating_add(count.unsigned_abs());
    }
    Ok((bytes, descriptor))
}

/// Extract at most one `SCM_RIGHTS` descriptor from `message` into `slot` without heap
/// allocation. Any extra descriptors are wrapped and closed immediately so none can leak.
fn take_single_descriptor(message: &libc::msghdr, slot: &mut Option<OwnedFd>) -> io::Result<()> {
    if message.msg_controllen == 0 {
        return Ok(());
    }
    let mut extra = false;
    let mut newly_received = false;
    let fd_size = size_of::<libc::c_int>();
    // SAFETY: the kernel filled the control buffer of `message`; the CMSG
    // macros walk only within msg_controllen.
    unsafe {
        let mut header = libc::CMSG_FIRSTHDR(message);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let data = libc::CMSG_DATA(header);
                let base = data.offset_from(header.cast::<u8>()).unsigned_abs();
                let payload = ((*header).cmsg_len as usize).saturating_sub(base);
                let count = payload.checked_div(fd_size).unwrap_or(0);
                for index in 0..count {
                    let Some(offset) = index.checked_mul(fd_size) else {
                        break;
                    };
                    let fd = std::ptr::read_unaligned(data.add(offset).cast::<libc::c_int>());
                    if fd >= 0 {
                        // Own immediately so extra fds are closed cleanly on drop.
                        let owned = OwnedFd::from_raw_fd(fd);
                        if slot.is_some() {
                            extra = true;
                            drop(owned);
                        } else {
                            *slot = Some(owned);
                            newly_received = true;
                        }
                    }
                }
            }
            header = libc::CMSG_NXTHDR(message, header);
        }
    }
    if extra {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "more than one descriptor"));
    }
    // Linux/Android already set FD_CLOEXEC atomically via MSG_CMSG_CLOEXEC.
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    if newly_received && let Some(fd) = slot.as_ref() {
        set_cloexec(fd)?;
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let _ = newly_received;
    Ok(())
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn set_cloexec(fd: &OwnedFd) -> io::Result<()> {
    // SAFETY: fcntl on a valid owned descriptor.
    let flags = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if flags & libc::FD_CLOEXEC != 0 {
        return Ok(());
    }
    // SAFETY: as above.
    if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read as _;

    #[test]
    fn send_and_receive_round_trip_payload_and_cloexec_descriptor() {
        let (a, b) = UnixStream::pair().unwrap();
        let file = std::fs::File::open("/dev/null").unwrap();
        let payload = b"hello-descriptor";
        send(&a, payload, file.as_raw_fd()).unwrap();
        let (got_bytes, got_fd) = receive(&b, payload.len()).unwrap();
        assert_eq!(got_bytes, payload);
        let fd = got_fd.expect("expected received descriptor");
        let flags = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
        assert!(flags >= 0 && flags & libc::FD_CLOEXEC != 0, "FD_CLOEXEC must be set");
    }

    #[test]
    fn receive_rejects_zero_and_oversized_lengths() {
        let (_a, b) = UnixStream::pair().unwrap();
        assert_eq!(receive(&b, 0).unwrap_err().kind(), io::ErrorKind::InvalidInput);
        assert_eq!(receive(&b, 65_537).unwrap_err().kind(), io::ErrorKind::InvalidInput);
    }

    #[test]
    fn receive_plain_data_without_descriptor_returns_none() {
        let (mut a, b) = UnixStream::pair().unwrap();
        a.write_all(b"plain-bytes").unwrap();
        let (got_bytes, got_fd) = receive(&b, 11).unwrap();
        assert_eq!(got_bytes, b"plain-bytes");
        assert!(got_fd.is_none());
    }

    #[test]
    fn send_rejects_empty_and_oversized_payload() {
        let (a, _b) = UnixStream::pair().unwrap();
        let file = std::fs::File::open("/dev/null").unwrap();
        assert_eq!(
            send(&a, &[], file.as_raw_fd()).unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
        let big = vec![0u8; 65_537];
        assert_eq!(
            send(&a, &big, file.as_raw_fd()).unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
        // Ensure file remained valid.
        let mut f = file;
        let mut buf = [0u8; 1];
        assert_eq!(f.read(&mut buf).unwrap(), 0);
    }

    #[test]
    fn receive_rejects_more_than_one_descriptor() {
        let (a, b) = UnixStream::pair().unwrap();
        let f1 = std::fs::File::open("/dev/null").unwrap();
        let f2 = std::fs::File::open("/dev/null").unwrap();
        let payload = b"two-fds";
        let fds = [f1.as_raw_fd(), f2.as_raw_fd()];
        let fds_bytes = u32::try_from(size_of_val(&fds)).unwrap();
        let mut control = ControlBuffer([0; CONTROL_CAPACITY]);
        let mut iov =
            libc::iovec { iov_base: payload.as_ptr() as *mut libc::c_void, iov_len: payload.len() };
        let (space, clen) = unsafe { (libc::CMSG_SPACE(fds_bytes), libc::CMSG_LEN(fds_bytes)) };
        let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
        message.msg_iov = &mut iov;
        message.msg_iovlen = 1;
        message.msg_control = control.0.as_mut_ptr().cast();
        message.msg_controllen = space as _;
        unsafe {
            let header = libc::CMSG_FIRSTHDR(&message);
            (*header).cmsg_level = libc::SOL_SOCKET;
            (*header).cmsg_type = libc::SCM_RIGHTS;
            (*header).cmsg_len = clen as _;
            std::ptr::copy_nonoverlapping(
                fds.as_ptr().cast::<u8>(),
                libc::CMSG_DATA(header),
                size_of_val(&fds),
            );
            assert!(libc::sendmsg(a.as_raw_fd(), &message, 0) > 0);
        }
        let err = receive(&b, payload.len()).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}

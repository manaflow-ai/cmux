//! The HID link's socket checks and log text for the classic Bluetooth backend
//! (`iphone_bluetooth.rs`): whether a channel's socket is still live before a report goes to it,
//! how a failed write reads, and a CoreBluetooth error as log text.

use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;

use crate::iphone_bluetooth::WriteError;

/// Whether a channel's socket (a local socket to bluetoothd) is still live, without blocking: no
/// hangup, error or invalid descriptor from a zero-timeout poll, and no pending socket error.
/// bluetoothd closes its end when the link drops, even when the drop never reaches this side's
/// callbacks.
pub(super) fn fd_alive(fd: i32) -> bool {
    if fd < 0 {
        return false;
    }
    let mut poll = libc::pollfd { fd, events: libc::POLLOUT, revents: 0 };
    // SAFETY: polls one descriptor with a zero timeout.
    let ready = unsafe { libc::poll(&raw mut poll, 1, 0) };
    if ready < 0 || poll.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
        return false;
    }
    let mut error: libc::c_int = 0;
    let mut size = libc::socklen_t::try_from(size_of::<libc::c_int>()).unwrap_or(4);
    // SAFETY: reads SO_ERROR (an int) into `error`; a descriptor that is not a socket answers -1.
    let read = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_ERROR,
            (&raw mut error).cast(),
            &raw mut size,
        )
    };
    read != 0 || error == 0
}

/// A report write that did not go through: a closed link (the socket's peer is gone) is not
/// connected, so the agent's call says so; anything else failed.
pub(super) fn write_failure(error: std::io::Error) -> WriteError {
    match error.raw_os_error() {
        Some(libc::EPIPE | libc::ECONNRESET | libc::ENOTCONN | libc::EBADF | libc::ESHUTDOWN) => {
            eprintln!("cmux iphone use: report refused: the interrupt channel closed ({error})");
            WriteError::NotConnected
        }
        _ => WriteError::Failed(error.to_string()),
    }
}

/// A callback's error argument as log text: an NSError's domain and code (never its description,
/// which may name the peer). A small value is a status code, not an object.
pub(super) fn describe_error(error: *mut AnyObject) -> String {
    if (error as usize) < 0x1_0000 {
        return format!("status {}", error as usize);
    }
    // SAFETY: a non-nil object argument of a CoreBluetooth callback, alive for the call.
    let error: &AnyObject = unsafe { &*error };
    let responds = |selector: objc2::runtime::Sel| -> bool {
        // SAFETY: -respondsToSelector: is NSObject's.
        unsafe { msg_send![error, respondsToSelector: selector] }
    };
    if !responds(objc2::sel!(code)) || !responds(objc2::sel!(domain)) {
        return "an error".into();
    }
    // SAFETY: NSError's -code is an NSInteger and -domain an NSString.
    let (code, domain): (isize, Option<Retained<AnyObject>>) =
        unsafe { (msg_send![error, code], msg_send![error, domain]) };
    let domain = domain
        .filter(|domain| {
            // SAFETY: -respondsToSelector: is NSObject's.
            unsafe { msg_send![&**domain, respondsToSelector: objc2::sel!(UTF8String)] }
        })
        .and_then(|domain| {
            // SAFETY: -[NSString UTF8String] answers a NUL-terminated buffer alive while the
            // string is.
            let text: *const std::ffi::c_char = unsafe { msg_send![&*domain, UTF8String] };
            // SAFETY: as above.
            (!text.is_null())
                .then(|| unsafe { std::ffi::CStr::from_ptr(text) }.to_string_lossy().into_owned())
        })
        .unwrap_or_else(|| "unknown domain".into());
    format!("{domain} code {code}")
}

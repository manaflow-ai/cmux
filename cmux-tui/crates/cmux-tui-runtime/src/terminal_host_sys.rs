//! Platform seams and OS primitives of the terminal-host runtime (Zig-free).

use std::time::Duration;

pub const HOST_CONNECT_RETRY_WINDOW: Duration = Duration::from_secs(1);
pub const HOST_CONNECT_RETRY_INTERVAL: Duration = Duration::from_millis(10);
pub const TERMINAL_HOST_PUBLICATION_LOCK_FILE: &str = ".publication.lock";

#[cfg(unix)]
pub type HostStream = std::os::unix::net::UnixStream;
#[cfg(windows)]
pub type HostStream = uds_windows::UnixStream;

#[derive(Clone, Copy, Debug)]
pub enum PrivateOpen {
    ExistingNoFollow,
    CreateNew,
    CreateNewNoFollow,
    TruncateNoFollow,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeaseProbe {
    Free,
    Held,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupSignal {
    Hangup,
    Terminate,
    Kill,
}

#[cfg(unix)]
pub mod unix;
#[cfg(windows)]
pub mod windows;

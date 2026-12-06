#![cfg(unix)]

use std::os::unix::process::CommandExt;
use std::process::Command;

/// Detach spawned daemon into its own POSIX session (`setsid`).
pub(crate) fn configure_detached(child: &mut Command) {
    unsafe {
        child.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
}

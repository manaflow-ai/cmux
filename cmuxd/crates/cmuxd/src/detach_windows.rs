#![cfg(windows)]

use std::os::windows::process::CommandExt;
use std::process::Command;

const DETACHED_PROCESS: u32 = 0x0000_0008;
const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;

/// Detach spawned daemon into its own Win32 console-less process group.
pub(crate) fn configure_detached(child: &mut Command) {
    child.creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP);
}

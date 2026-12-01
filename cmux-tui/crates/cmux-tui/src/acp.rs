//! Stubbed legacy `acp` module (acpmux replaced by the cmux agent server).

#![allow(dead_code)]

use std::ffi::OsString;
use std::path::{Path, PathBuf};

pub(crate) fn run(_args: Vec<OsString>) -> i32 {
    eprintln!("cmux: acpmux has been replaced by the cmux agent server");
    1
}

pub(crate) fn run_scope(_head: &str, _args: Vec<OsString>) -> i32 {
    eprintln!("cmux: acpmux has been replaced by the cmux agent server");
    1
}

pub(crate) fn run_as(_args: Vec<OsString>, _display_name: &str) -> i32 {
    eprintln!("cmux: acpmux has been replaced by the cmux agent server");
    1
}

pub(crate) fn configure_home() {}

pub(crate) fn daemon_socket_path() -> Option<PathBuf> {
    None
}

pub(crate) fn daemon_acpmux_home() -> Option<PathBuf> {
    None
}

pub(crate) fn key_lock_home() -> Option<PathBuf> {
    None
}

pub(crate) fn run_standalone(_args: Vec<OsString>) -> i32 {
    eprintln!("cmux: acpmux has been replaced by the cmux agent server");
    1
}

pub(crate) fn build_home(_home: &Path) -> Option<PathBuf> {
    None
}

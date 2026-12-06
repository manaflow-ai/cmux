//! The name this process was run as (`cmux` or `cmux-tui`), read from argv[0] once.

use std::ffi::OsStr;
use std::fmt;
use std::path::Path;
use std::sync::OnceLock;

/// Whether argv[0] names the `cmux` surface (`cmux` or `cmux.exe`) vs `cmux-tui`.
pub fn is_cmux_program(argv0: Option<&OsStr>) -> bool {
    let name = argv0.and_then(|value| Path::new(value).file_name());
    name.is_some_and(|name| name == "cmux" || name == "cmux.exe")
}

/// The name this process was run as (`"cmux"` or `"cmux-tui"`), cached once.
pub fn bin_str() -> &'static str {
    static NAME: OnceLock<&'static str> = OnceLock::new();
    NAME.get_or_init(|| {
        if is_cmux_program(std::env::args_os().next().as_deref()) { "cmux" } else { "cmux-tui" }
    })
}

/// Display marker formatting as [`bin_str`].
pub struct ProgramName;

pub const BIN: ProgramName = ProgramName;

impl fmt::Display for ProgramName {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(bin_str())
    }
}

//! Thin daemon wrapper around [`cmux_tui_git::git_ops::checkpoint::store`],
//! supplying `Mux::session_state_directory()`.

use std::io;

use crate::Mux;
use crate::resource::ResourceError;

pub(in crate::git_ops) use cmux_tui_git::git_ops::checkpoint::store::{
    Pending, Scratch, Store, hex, mint, private_directory, read_json, write_json,
};

pub(super) fn open(mux: &Mux, operation: &'static str) -> Result<Store, ResourceError> {
    Store::open_in_session_dir(mux.session_state_directory(), operation)
        .map_err(super::super::git_err)
}

pub(super) fn io_failed(operation: &'static str, error: &io::Error) -> ResourceError {
    super::super::git_err(cmux_tui_git::git_ops::checkpoint::store::io_failed(operation, error))
}

//! Thin daemon wrapper around [`cmux_tui_git::git_ops::checkpoint::store`],
//! supplying `Mux::session_state_directory()`.

use crate::Mux;
use crate::resource::ResourceError;

pub(super) use cmux_tui_git::git_ops::checkpoint::store::{
    Pending, Store, hex, io_failed, mint, private_directory, read_json, write_json,
};

pub(super) fn open(mux: &Mux, operation: &'static str) -> Result<Store, ResourceError> {
    Store::open_in_session_dir(mux.session_state_directory(), operation).map_err(ResourceError::from)
}

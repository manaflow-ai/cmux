//! Whether this daemon handed its listener to a new owner (a warm takeover),
//! which adopts the terminal hosts next. Windows has no warm takeover.

use crate::mux::Mux;

/// Whether this daemon handed its listener to a new owner (a warm takeover),
/// which adopts the terminal hosts next.
#[cfg(unix)]
pub(crate) fn listener_handed(mux: &Mux) -> bool {
    mux.bound_socket_path.get().is_some_and(|path| super::takeover::handed(path))
}

/// Windows has no warm takeover: the listener is never handed over.
#[cfg(not(unix))]
pub(crate) fn listener_handed(_mux: &Mux) -> bool {
    false
}

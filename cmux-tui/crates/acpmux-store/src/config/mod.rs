//! Storage-layer configuration: home path, lost-home fencing, private-state file checks,
//! atomic file writes, store config, and harness icon primitives.

pub mod env_path;
pub mod harness_icon;
mod home_dir;
mod priv_state;
#[cfg(any(test, feature = "test-support"))]
pub mod seams;
#[cfg(any(test, feature = "test-support"))]
pub mod startup_seams;
pub mod state_ancestor;
pub mod store_config;
#[cfg(any(test, feature = "test-support"))]
pub mod test_home;
mod atomic_write;

pub use env_path::env_path;
pub use home_dir::{
    default_home, default_home_in, held_home_dir, hold_home, home, home_lost, home_path_lost,
    mark_home_lost, mark_socket_lost, panic_log_path, refuse_lost_home, resolve_supervised_home,
    set_home_override, autostart_refusal,
};
pub use priv_state::{
    private_state_append, private_state_create_new, private_state_dir, private_state_file,
    private_state_rw,
};
#[cfg(unix)]
pub use priv_state::{
    validate_private_state_ancestors, validate_private_state_dir, validate_private_state_file,
};
pub use store_config::{StoreConfig, StoreMode};
#[cfg(any(test, feature = "test-support"))]
pub use test_home::test_home;
pub use atomic_write::{
    write_atomic, write_atomic_checked, write_atomic_later, write_atomic_now,
    write_atomic_unsynced,
};

//! The nightly App Store shelf assertions against a verified standalone daemon.
#![cfg(all(test, unix, cmux_shelf_daemon))]

use cmux_local_auth::frontend_proof;
use test_home::end_processes_of_home;

#[path = "../../cmux-tui/tests/cli/apps_store.rs"]
mod apps_store;
#[path = "../../cmux-tui/tests/cli/test_home.rs"]
mod test_home;

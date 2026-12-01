//! `--carrier-fault` drill was removed with the Cloud VM carrier crates.

use super::GlobalArgs;

/// The flag.
#[allow(dead_code)]
pub(super) const FLAG: &str = "--carrier-fault";

/// Carrier fault drill is no longer compiled in.
pub(super) fn run_if_requested(_global: &GlobalArgs, _rest: &[String]) -> Option<i32> {
    None
}

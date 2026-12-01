//! Stubbed `cmux vm usage` module (Cloud VM crates removed).

#![allow(dead_code)]

pub(super) const USAGE: &str = "usage: cmux vm usage [--since PERIOD] [--json]\n";

pub(super) fn run_if_requested(_args: &[String]) -> Option<i32> {
    None
}

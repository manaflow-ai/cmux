//! Stubbed `cmux repo read|ls|run|commit|tier` module (cmux-no-checkout removed).

#![allow(dead_code)]

pub(super) fn handles(verb: &str) -> bool {
    matches!(verb, "read" | "ls" | "run" | "commit" | "tier")
}

pub(super) fn run(_verb: &str, _args: &[String]) -> i32 {
    eprintln!("cmux: remote repo commands are not available in this build");
    1
}

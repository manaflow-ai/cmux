//! Runs one test of a test program in a process of its own, and requires that it ran.
//!
//! A test program started with `--exact NAME` ends without an error when no test has that name, so
//! its exit status alone cannot tell a passed test from none. That hid renamed and moved tests.

use std::process::{Command, Output, Stdio};

/// Runs `command`, which starts this test program (directly, or through a shell that sets a limit)
/// for one `--exact` test, and panics unless exactly one test ran and passed. The child's output is
/// printed as this test's own.
#[track_caller]
pub fn runs_one_test(command: &mut Command) -> Output {
    #[allow(
        clippy::panic,
        reason = "tests only: a test program that does not start fails the test"
    )]
    let output = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap_or_else(|error| panic!("{command:?} did not start: {error}"));
    let said = String::from_utf8_lossy(&output.stdout);
    print!("{said}");
    eprint!("{}", String::from_utf8_lossy(&output.stderr));
    assert!(
        output.status.success() && said.contains("test result: ok. 1 passed;"),
        "{command:?} did not run one test that passed: {}",
        output.status
    );
    output
}

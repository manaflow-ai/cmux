//! The bounded calls end at their bound, with the child's whole process group, and name the
//! program in the error.

#![cfg(unix)]

use cmux_process::{Command, OUTPUT_DRAIN};
use std::io::ErrorKind;
use std::time::{Duration, Instant};

#[test]
fn output_within_returns_what_a_quick_child_wrote() {
    let output = Command::new("/bin/sh")
        .args(["-c", "echo out; echo err >&2; exit 3"])
        .output_within(Duration::from_secs(30))
        .unwrap();
    assert_eq!(output.stdout, b"out\n");
    assert_eq!(output.stderr, b"err\n");
    assert_eq!(output.status.code(), Some(3));
}

#[test]
fn output_within_ends_a_hung_child_and_its_group() {
    let started = Instant::now();
    let error = Command::new("/bin/sh")
        .args(["-c", "sleep 60 & sleep 60"])
        .output_within(Duration::from_millis(300))
        .unwrap_err();
    assert_eq!(error.kind(), ErrorKind::TimedOut);
    assert!(error.to_string().contains("/bin/sh -c"), "{error}");
    assert!(started.elapsed() < Duration::from_secs(10), "{:?}", started.elapsed());
}

#[test]
fn output_within_bounds_a_leftover_holding_the_pipe() {
    let started = Instant::now();
    let error = Command::new("/bin/sh")
        .args(["-c", "sleep 60 & echo started"])
        .output_within(Duration::from_secs(30))
        .unwrap_err();
    assert_eq!(error.kind(), ErrorKind::TimedOut);
    assert!(error.to_string().contains("held its output open"), "{error}");
    assert!(started.elapsed() < OUTPUT_DRAIN + Duration::from_secs(8), "{:?}", started.elapsed());
}

#[test]
fn status_within_ends_a_hung_child() {
    let started = Instant::now();
    let error = Command::new("/bin/sh")
        .args(["-c", "sleep 60"])
        .status_within(Duration::from_millis(300))
        .unwrap_err();
    assert_eq!(error.kind(), ErrorKind::TimedOut);
    assert!(started.elapsed() < Duration::from_secs(10), "{:?}", started.elapsed());
    let ok = Command::new("/bin/sh")
        .args(["-c", "exit 4"])
        .status_within(Duration::from_secs(30))
        .unwrap();
    assert_eq!(ok.code(), Some(4));
}

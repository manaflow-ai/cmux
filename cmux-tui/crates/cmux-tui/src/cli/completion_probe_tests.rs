//! Owned local subprocess fixtures for the completion help reader.
use super::{Command, Stdio, read_help_output};
use std::time::Duration;

fn fixture(script: &str) -> Command {
    let mut command = Command::new("/bin/sh");
    command.args(["-c", script]).stdin(Stdio::null()).stderr(Stdio::null());
    command
}

#[test]
fn help_probe_accepts_only_successful_nonempty_output() {
    let limit = Duration::from_secs(2);
    assert_eq!(
        read_help_output(&mut fixture("printf 'usage: cmux demo\\n'"), limit).as_deref(),
        Some("usage: cmux demo\n")
    );
    assert_eq!(read_help_output(&mut fixture("printf 'usage'; exit 2"), limit), None);
    assert_eq!(read_help_output(&mut fixture("printf '  \\n'"), limit), None);
}

#[test]
fn stalled_help_probe_returns_no_candidates() {
    // Deliberately block the child long past the injected deadline. The
    // shared process helper terminates its group and reaps the child.
    let mut command = fixture("printf 'partial help'; exec sleep 10");
    assert_eq!(read_help_output(&mut command, Duration::from_millis(50)), None);
}

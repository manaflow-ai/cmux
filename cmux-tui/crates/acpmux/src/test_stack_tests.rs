/// A unit test's thread has the daemon's worker stack: a frame that needs more than std's
/// 2 MiB, but fits the daemon's 8 MiB, does not abort.
#[test]
fn a_unit_test_thread_has_the_daemons_worker_stack() {
    #[inline(never)]
    fn deep(depth: usize) -> u8 {
        let mut buf = [0u8; 64 * 1024];
        std::hint::black_box(&mut buf);
        let here = buf.get(depth).copied().unwrap_or_default();
        if depth == 0 { here } else { deep(depth - 1).wrapping_add(here) }
    }
    // 48 frames of 64 KiB: about 3 MiB, past 2 MiB and well within 8 MiB.
    assert_eq!(std::hint::black_box(deep(48)), 0);
}

/// A unit test's `tempfile::tempdir()` is owner-only: the private-store checks refuse a folder
/// group or others may write, and a lane VM's umask of 002 made every such folder fail them.
#[test]
fn a_unit_test_tempdir_is_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let mode = std::fs::metadata(dir.path()).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o700, "mode {mode:o}");
}

/// The mask holds whatever umask the caller has: the binary started under 002 still makes
/// owner-only folders.
#[test]
fn a_callers_group_writable_umask_does_not_reach_a_unit_test_tempdir() {
    let exe = std::env::current_exe().unwrap();
    let status = std::process::Command::new("/bin/sh")
        .args(["-c", r#"umask 002; exec "$0" "$@""#])
        .arg(&exe)
        .args(["--exact", "test_stack::tests::a_unit_test_tempdir_is_owner_only"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "a tempdir was not owner-only under umask 002: {status}");
}

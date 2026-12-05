use super::*;

#[test]
fn a_launchd_daemon_job_stands_by() {
    assert!(stands_by(Some("com.acpmux.daemon"), 1, false));
    assert!(stands_by(Some("com.cmux.acpmux.daemon.077f602dcb3c3936"), 1, false));
}

#[test]
fn every_other_start_keeps_the_prompt_refusal() {
    // A take-over start asks the holder instead.
    assert!(!stands_by(Some("com.acpmux.daemon"), 1, true));
    // Not launchd's direct child: a shell, the app, `daemon start`.
    assert!(!stands_by(Some("com.acpmux.daemon"), 4242, false));
    // Terminal sets XPC_SERVICE_NAME=0; an app's children inherit its own label.
    assert!(!stands_by(Some("0"), 1, false));
    assert!(!stands_by(Some("application.com.cmuxterm.app.nightly.123"), 1, false));
    assert!(!stands_by(None, 1, false));
}

#[cfg(unix)]
fn write_build(path: &std::path::Path, text: &str) {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// a fleet host, 2026-11-30: a standby started 11-26 stood by through ten updates, its bundle moved
/// to `nightly-update/backup/retired/`. An update that moves the bundle away and installs a new one
/// supersedes the standby's build; until a new build is there, it is not.
#[cfg(unix)]
#[test]
fn a_standby_whose_bundle_an_update_replaced_is_superseded() {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("cmux NIGHTLY.app");
    let exe = app.join("Contents/Resources/bin/cmux");
    write_build(&exe, "old");
    let build = Build::of(exe.clone()).expect("readable");
    assert_eq!(build.superseded(), None, "the build it started from");
    let retired = dir.path().join("retired");
    std::fs::create_dir_all(&retired).unwrap();
    std::fs::rename(&app, retired.join("cmux NIGHTLY.app.1")).unwrap();
    assert_eq!(build.superseded(), None, "nothing installed yet: no build to hand to");
    write_build(&exe, "new");
    assert!(build.superseded().is_some(), "a new build is installed");
}

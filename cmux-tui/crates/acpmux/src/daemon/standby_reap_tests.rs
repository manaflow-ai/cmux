use super::*;
use std::path::Path;

// `launchctl print gui/501/com.cmux.acpmux.daemon.93dddea71c4f4569` on a fleet host, 2026-11-30,
// cut to the lines read: the job's own fields one tab deep, a nested block two.
const PRINT: &str = "gui/501/com.cmux.acpmux.daemon.93dddea71c4f4569 = {
\tactive count = 1
\tpath = /Users/leoli/.acpmux/daemon-login-session.plist
\ttype = LaunchAgent
\tstate = running

\tprogram = /Users/leoli/.local/bin/acpmux
\targuments = {
\t\t/Users/leoli/.local/bin/acpmux
\t\tdaemon
\t\trun
\t}

\tpid = 60347
\tlast exit code = (never exited)
\tenvironment = {
\t\tpid = 1
\t}
}
";

#[test]
fn reads_the_jobs_own_fields_only() {
    assert_eq!(field(PRINT, "pid"), Some("60347"));
    assert_eq!(field(PRINT, "program"), Some("/Users/leoli/.local/bin/acpmux"));
    assert_eq!(field(PRINT, "state"), Some("running"));
    assert_eq!(field(PRINT, "missing"), None);
    let ended = PRINT.replace("\tpid = 60347\n", "");
    assert_eq!(field(&ended, "pid"), None, "a nested pid is not the job's");
}

#[test]
fn a_job_running_a_retired_bundle_is_superseded() {
    let retired = Path::new(
        "/Users/leoli/.local/state/nightly-update/backup/retired/cmux NIGHTLY.app.1795806452440271000/Contents/Resources/bin/cmux",
    );
    let installed = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux");
    let why = superseded(Some(retired), Some(installed)).expect("superseded");
    assert!(why.contains("retired") && why.contains("/Applications/cmux NIGHTLY.app"), "{why}");
}

#[test]
fn a_job_of_the_installed_build_or_unknown_is_kept() {
    let installed = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux");
    assert_eq!(superseded(Some(installed), Some(installed)), None);
    // Never reaped on a guess: the kernel did not say what it runs.
    assert_eq!(superseded(None, Some(installed)), None);
    assert_eq!(superseded(None, None), None);
}

#[test]
fn a_job_whose_program_is_gone_is_superseded() {
    let old = Path::new("/tmp/gone/acpmux");
    assert!(superseded(Some(old), None).is_some());
}

/// The look's next wake: the home's login plist, and each running job's program file once.
#[test]
fn the_plist_and_each_running_program_are_watched_in_their_folders() {
    let home = Path::new("/h/.acpmux");
    let app = PathBuf::from("/Applications/cmux.app/Contents/Resources/bin/acpmux");
    let (files, dirs) = watched(home, &[app.clone(), app.clone()]);
    assert_eq!(files, vec![home.join(PLIST), app.clone()]);
    assert_eq!(dirs, vec![home.to_path_buf(), app.parent().unwrap().to_path_buf()]);
    // No job seen running: only the plist, so an idle daemon alone in its home waits on one folder.
    assert_eq!(watched(home, &[]).1, vec![home.to_path_buf()]);
}

/// A stamp tells the watched file's own change from a sibling's.
#[test]
fn a_stamp_changes_with_the_file_not_its_siblings() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join(PLIST);
    assert_eq!(stamp(&file), None);
    std::fs::write(&file, "a").unwrap();
    let first = stamp(&file);
    assert!(first.is_some());
    std::fs::write(dir.path().join("other"), "b").unwrap();
    assert_eq!(stamp(&file), first);
    let next = dir.path().join("next");
    std::fs::write(&next, "ab").unwrap();
    std::fs::rename(&next, &file).unwrap();
    assert_ne!(stamp(&file), first);
}

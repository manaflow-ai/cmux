//! Small daemon pieces lower modules use without the daemon itself (`daemon.rs` re-exports
//! them): the host binary's `daemon run` prefix, the first-run
//! dashboard address, and the not-dumpable switch (`daemon/person_key.rs`).

static DAEMON_PREFIX: std::sync::OnceLock<Vec<std::ffi::OsString>> = std::sync::OnceLock::new();

/// Arguments placed before `daemon run` when a client starts the daemon, for
/// a host binary that runs acpmux under a subcommand (`cmux acp daemon run`).
/// Set once, before the first `connect`.
pub fn set_daemon_prefix(prefix: Vec<std::ffi::OsString>) {
    let _ = DAEMON_PREFIX.set(prefix);
}

/// The prefix set by [`set_daemon_prefix`]; agent hosts start with it too.
pub fn daemon_prefix() -> Vec<std::ffi::OsString> {
    DAEMON_PREFIX.get().cloned().unwrap_or_default()
}

/// Whether `home` is the shared daemon's home: `.acpmux` in the person's `HOME`, and that `HOME`
/// is not a folder inside the temporary folder `temp`. A test that sets `HOME` to a temporary
/// folder and runs `acpmux` started a daemon that took itself for the shared one: it claimed the
/// fixed dashboard port the app's daemon serves on, and it never took the unused exit
/// (`daemon/unused_exit.rs`), so it ran on after the test, holding that port. A `HOME` equal to
/// the temporary folder (a container's `HOME=/tmp`) stays the shared home.
pub(crate) fn is_shared_home_of(
    home: &std::path::Path,
    person_home: Option<&std::path::Path>,
    temp: &std::path::Path,
) -> bool {
    let Some(person_home) = person_home else { return false };
    if person_home.join(".acpmux") != home {
        return false;
    }
    !inside(person_home, temp)
        && !std::fs::canonicalize(person_home)
            .ok()
            .zip(std::fs::canonicalize(temp).ok())
            .is_some_and(|(h, t)| inside(&h, &t))
}

/// Whether `path` lies strictly inside `dir`.
fn inside(path: &std::path::Path, dir: &std::path::Path) -> bool {
    path != dir && path.starts_with(dir)
}

#[cfg(test)]
mod shared_home_tests {
    use super::is_shared_home_of;
    use std::path::Path;

    #[test]
    fn a_home_inside_the_temporary_folder_is_never_the_shared_one() {
        let temp = Path::new("/tmp/acpmux-501/t/session");
        let test_home = temp.join("tmpabc");
        let home = test_home.join(".acpmux");
        assert!(!is_shared_home_of(&home, Some(&test_home), temp));
        // So it never claims the fixed port, and it may take the unused exit.
        assert_eq!(super::first_run_listen(false, None), "127.0.0.1:0");
    }

    #[test]
    fn the_persons_home_stays_the_shared_one() {
        let temp = Path::new("/var/folders/xy/T");
        let person = Path::new("/Users/someone");
        assert!(is_shared_home_of(&person.join(".acpmux"), Some(person), temp));
        // Another home is never shared, and no HOME at all is none.
        assert!(!is_shared_home_of(Path::new("/Users/someone/.acpmux-dev"), Some(person), temp));
        assert!(!is_shared_home_of(&person.join(".acpmux"), None, temp));
        // A container whose HOME is the temporary folder itself keeps its shared daemon.
        let tmp = Path::new("/tmp");
        assert!(is_shared_home_of(&tmp.join(".acpmux"), Some(tmp), tmp));
    }

    #[cfg(unix)]
    #[test]
    fn a_temporary_folder_reached_by_a_link_is_seen_through() {
        let real = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let link = outside.path().join("tmp-link");
        std::os::unix::fs::symlink(real.path(), &link).unwrap();
        let test_home = link.join("home");
        std::fs::create_dir_all(&test_home).unwrap();
        // HOME names the link; the temporary folder is named by its real path.
        let canonical_real = std::fs::canonicalize(real.path()).unwrap();
        assert!(!is_shared_home_of(&test_home.join(".acpmux"), Some(&test_home), &canonical_real));
    }
}

/// The fixed dashboard port belongs to the shared daemon (`~/.acpmux`). Any other home (a
/// tagged dev build's, `ACPMUX_HOME`) listens on a free port and never saves the fixed one,
/// so it can never take the release daemon's port; a home that saved it before is moved off.
/// Returns the address to save: the saved one when it is fine, else the default.
pub(crate) fn first_run_listen(shared_home: bool, saved: Option<&str>) -> &str {
    const SHARED: &str = "127.0.0.1:47811";
    const ANY: &str = "127.0.0.1:0";
    match saved {
        Some(saved) if shared_home || !saved.ends_with(":47811") => saved,
        _ if shared_home => SHARED,
        _ => ANY,
    }
}

/// Makes this process not dumpable before it holds a person key (cx-0q7o):
/// on Linux, a same-uid process (an agent the daemon starts) can then not
/// ptrace it or read its memory through /proc, and the kernel owns its
/// /proc files. Also logs yama's ptrace_scope, the host's other ptrace rule.
#[cfg(target_os = "linux")]
pub(crate) fn not_dumpable() -> std::io::Result<()> {
    // SAFETY: PR_SET_DUMPABLE takes an integer and changes only this
    // process's dumpable flag.
    if unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: PR_GET_DUMPABLE reads this process's flag.
    if unsafe { libc::prctl(libc::PR_GET_DUMPABLE, 0, 0, 0, 0) } != 0 {
        return Err(std::io::Error::other("PR_GET_DUMPABLE is not 0 after PR_SET_DUMPABLE 0"));
    }
    match std::fs::read_to_string("/proc/sys/kernel/yama/ptrace_scope") {
        Ok(scope) => tracing::info!("person key: not dumpable; yama ptrace_scope {}", scope.trim()),
        Err(_) => tracing::info!("person key: not dumpable; yama is not active"),
    }
    Ok(())
}

/// macOS and other Unix: no dumpable flag. A DEV daemon is unsigned and
/// takes the key at spawn; a Release daemon is hardened-runtime signed,
/// which refuses a debugger without the get-task-allow entitlement, and
/// ignores the key descriptor (it enrolls the signed app instead).
#[cfg(all(unix, not(target_os = "linux")))]
pub(crate) fn not_dumpable() -> std::io::Result<()> {
    Ok(())
}

/// Whether `$HOME` is this account's own home folder (its passwd entry's). A daemon a script or
/// test starts with `HOME` pointed at a scratch folder and `ACPMUX_HOME=$HOME/.acpmux` passes
/// [`is_shared_home`], yet it is nobody's shared daemon: it runs no disk care over the machine
/// (`hub/worktree_care.rs`) and stops once unused like any daemon on a home of its own
/// (`unused_exit.rs`). Leo's Mac, 2026-12-06: such daemons, left by an agent's test script with
/// parent 1, ran for hours on scratch homes; none ever stopped, and each ran disk care over the
/// real `/tmp`, one `lsof` per entry. True when the account's home cannot be read (no passwd
/// entry, as in some containers), as before.
pub(crate) fn home_is_accounts() -> bool {
    let env = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(std::path::PathBuf::from);
    // Debug builds only: a test that stands in for the person's own home names it here.
    #[cfg(debug_assertions)]
    if let Some(account) = std::env::var_os(TEST_ACCOUNT_HOME_ENV).filter(|h| !h.is_empty()) {
        return same_home(env.as_deref(), Some(std::path::Path::new(&account)));
    }
    same_home(env.as_deref(), account_home().as_deref())
}

/// Debug builds only: the folder [`home_is_accounts`] takes for the account's home, so a test's
/// scratch `$HOME` can stand in for the person's own (`tests/daemon_unused_exit.rs`).
#[cfg(debug_assertions)]
pub(crate) const TEST_ACCOUNT_HOME_ENV: &str = "ACPMUX_TEST_ACCOUNT_HOME";

/// [`home_is_accounts`] for a `$HOME` and an account home, compared as resolved paths; either
/// unknown counts as the same.
fn same_home(env: Option<&std::path::Path>, account: Option<&std::path::Path>) -> bool {
    let (Some(env), Some(account)) = (env, account) else { return true };
    let canon =
        |path: &std::path::Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    env == account || canon(env) == canon(account)
}

/// The home a non-root process should run with when it was handed root's: its account's home folder.
/// A root launcher that starts the app or daemon as the user with `sudo -u USER` (no `-H`) keeps
/// `HOME=/var/root`, since macOS sudoers keeps HOME; the app's self-update restart and every daemon
/// it starts inherit it. a test host, 2026-12-11 05:17Z to 12-12: the NIGHTLY and its `acpmux daemon run`
/// ran with `HOME=/var/root`, so settings, Codex homes and watches read a folder the account cannot
/// (6293 "Permission denied" lines in ~/.acpmux/daemon.log). Only root's own homes are replaced: a
/// scratch `$HOME` a test or script chose is kept. None when nothing needs changing.
pub(crate) fn home_to_pin(
    uid: u32,
    env_home: Option<&std::path::Path>,
    account: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    if uid == 0 {
        return None;
    }
    let env_home = env_home?;
    let rootish = [std::path::Path::new("/var/root"), std::path::Path::new("/root")];
    if !rootish.contains(&env_home) {
        return None;
    }
    let account = account.filter(|a| !rootish.contains(a))?;
    Some(account.to_path_buf())
}

/// [`home_to_pin`] for this process, applied: sets `HOME` to the account's home folder.
///
/// # Safety
/// Mutates the environment: call it before any other thread exists.
#[cfg(unix)]
pub(crate) unsafe fn pin_account_home() {
    let env = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(std::path::PathBuf::from);
    // SAFETY: getuid has no preconditions and never fails.
    let uid = unsafe { libc::getuid() };
    if let Some(home) = home_to_pin(uid, env.as_deref(), account_home().as_deref()) {
        // SAFETY: the caller's contract: no other thread runs yet.
        unsafe { std::env::set_var("HOME", &home) };
    }
}

/// No account database to read here: `HOME` is kept.
///
/// # Safety
/// None; unsafe only to match the unix signature.
#[cfg(not(unix))]
pub(crate) unsafe fn pin_account_home() {}

/// This account's home folder from the account database (`getpwuid_r`), not from `$HOME`.
#[cfg(unix)]
pub(crate) fn account_home() -> Option<std::path::PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    let mut size = 4096;
    loop {
        let mut buf = vec![0 as libc::c_char; size];
        // SAFETY: an all-zero passwd is a valid out parameter.
        let mut entry = unsafe { std::mem::zeroed::<libc::passwd>() };
        let mut found: *mut libc::passwd = std::ptr::null_mut();
        // SAFETY: every pointer is valid for the call and `buf` is `size` long.
        let rc = unsafe {
            libc::getpwuid_r(libc::getuid(), &mut entry, buf.as_mut_ptr(), buf.len(), &mut found)
        };
        if rc == libc::ERANGE && size < (1 << 20) {
            size *= 4;
            continue;
        }
        if rc != 0 || found.is_null() || entry.pw_dir.is_null() {
            return None;
        }
        // SAFETY: getpwuid_r succeeded, so pw_dir points into `buf`, which is still alive.
        let dir = unsafe { std::ffi::CStr::from_ptr(entry.pw_dir) };
        let dir = std::ffi::OsStr::from_bytes(dir.to_bytes());
        return (!dir.is_empty()).then(|| std::path::PathBuf::from(dir));
    }
}

#[cfg(not(unix))]
pub(crate) fn account_home() -> Option<std::path::PathBuf> {
    None
}

#[cfg(all(test, acpmux_tests_rest))]
mod home_is_accounts_tests {
    use super::same_home;
    use std::path::Path;

    #[test]
    fn a_scratch_home_is_not_the_accounts() {
        let scratch = std::env::temp_dir().join(format!("acpmux-fake-home-{}", std::process::id()));
        std::fs::create_dir_all(&scratch).unwrap();
        let account = std::env::temp_dir();
        assert!(!same_home(Some(&scratch), Some(&account)));
        assert!(same_home(Some(&account), Some(&account)));
        // Unknown on either side keeps the old behavior: the shared home rules stand.
        assert!(same_home(None, Some(&account)));
        assert!(same_home(Some(&scratch), None));
        let _ = std::fs::remove_dir(&scratch);
    }

    #[test]
    fn the_same_home_through_a_link_is_the_accounts() {
        // `/tmp` is a link to `/private/tmp` on macOS; elsewhere both resolve to themselves.
        let real = std::fs::canonicalize(std::env::temp_dir()).unwrap();
        assert!(same_home(Some(&std::env::temp_dir()), Some(&real)));
        assert!(same_home(Some(Path::new("/nonexistent-a")), Some(Path::new("/nonexistent-a"))));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod home_to_pin_tests {
    use super::home_to_pin;
    use std::path::{Path, PathBuf};

    #[test]
    fn roots_home_handed_to_a_user_becomes_the_accounts() {
        let account = Some(Path::new("/Users/cmux"));
        assert_eq!(
            home_to_pin(501, Some(Path::new("/var/root")), account),
            Some(PathBuf::from("/Users/cmux"))
        );
        assert_eq!(
            home_to_pin(1000, Some(Path::new("/root")), Some(Path::new("/home/cmux"))),
            Some(PathBuf::from("/home/cmux"))
        );
    }

    #[test]
    fn root_itself_a_scratch_home_and_an_unknown_account_are_kept() {
        let account = Some(Path::new("/Users/cmux"));
        assert_eq!(home_to_pin(0, Some(Path::new("/var/root")), account), None);
        assert_eq!(home_to_pin(501, Some(Path::new("/tmp/scratch-home")), account), None);
        assert_eq!(home_to_pin(501, Some(Path::new("/Users/cmux")), account), None);
        assert_eq!(home_to_pin(501, Some(Path::new("/var/root")), None), None);
        assert_eq!(home_to_pin(501, None, account), None);
    }
}

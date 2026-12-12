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

/// Turns off the harness search's look in the account's own home ([`harness_search_account_home`]):
/// `ACPMUX_ACCOUNT_HOME_SEARCH=off` keeps a run with a scratch `HOME` (an integration test, a
/// hermetic from-zero run) to the CLIs under that `HOME`, `PATH` and the system install folders.
pub(crate) const ACCOUNT_HOME_SEARCH_ENV: &str = "ACPMUX_ACCOUNT_HOME_SEARCH";

/// The account's own home the harness search also looks in (`config/launchers.rs`
/// `native_install`), or None: when `$HOME` already is it (compared resolved, as
/// [`home_is_accounts`]), when [`ACCOUNT_HOME_SEARCH_ENV`] is `off` or `0`, or when the account's
/// home cannot be read. Debug builds take [`TEST_ACCOUNT_HOME_ENV`] as the account's home, so a
/// test that sets `HOME` and names it there never reaches the developer's real `~/.local/bin`.
pub(crate) fn harness_search_account_home() -> Option<std::path::PathBuf> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(std::path::PathBuf::from);
    #[cfg(debug_assertions)]
    let account = std::env::var_os(TEST_ACCOUNT_HOME_ENV)
        .filter(|h| !h.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(account_home);
    #[cfg(not(debug_assertions))]
    let account = account_home();
    search_account_home(
        std::env::var_os(ACCOUNT_HOME_SEARCH_ENV).as_deref(),
        home.as_deref(),
        account,
    )
}

/// [`harness_search_account_home`] with its switch, `$HOME` and account home given.
fn search_account_home(
    switch: Option<&std::ffi::OsStr>,
    home: Option<&std::path::Path>,
    account: Option<std::path::PathBuf>,
) -> Option<std::path::PathBuf> {
    if switch.is_some_and(|s| s == "off" || s == "0") {
        return None;
    }
    let account = account?;
    (home.is_none() || !same_home(home, Some(&account))).then_some(account)
}

/// [`home_is_accounts`] for a `$HOME` and an account home, compared as resolved paths; either
/// unknown counts as the same.
fn same_home(env: Option<&std::path::Path>, account: Option<&std::path::Path>) -> bool {
    let (Some(env), Some(account)) = (env, account) else { return true };
    let canon =
        |path: &std::path::Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    env == account || canon(env) == canon(account)
}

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
    use super::{same_home, search_account_home};

    /// The harness search looks in the account's home only when `$HOME` is another folder, never
    /// with the switch off, and not at all when the account's home is unknown.
    #[test]
    fn the_harness_search_takes_the_accounts_home_only_beside_another_home() {
        let scratch = tempfile::tempdir().unwrap();
        let account = std::fs::canonicalize(std::env::temp_dir()).unwrap();
        let other = || Some(account.clone());
        assert_eq!(search_account_home(None, Some(scratch.path()), other()), other());
        assert_eq!(search_account_home(None, None, other()), other());
        // `$HOME` is the account's, through a link or not: nothing more to look in.
        assert_eq!(search_account_home(None, Some(&std::env::temp_dir()), other()), None);
        assert_eq!(search_account_home(None, Some(scratch.path()), None), None);
        for off in ["off", "0"] {
            let off = std::ffi::OsStr::new(off);
            assert_eq!(search_account_home(Some(off), Some(scratch.path()), other()), None);
        }
        assert_eq!(
            search_account_home(Some(std::ffi::OsStr::new("on")), Some(scratch.path()), other()),
            other()
        );
    }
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

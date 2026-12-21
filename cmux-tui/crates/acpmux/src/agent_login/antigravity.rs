//! Where an Antigravity sign-in lives, read by its status and removed by its sign-out, and the
//! harness lifecycle journey test that walks every agent's sign-in end to end.

use super::{Agent, Cli, LoginError, end, lock_table, reason};
use std::path::{Path, PathBuf};

/// Both token formats belong to the directory passed to agy. For the native login this
/// is already ~/.gemini. An isolated store must never fall back to that login.
pub(super) fn antigravity_token_paths(store: &Path) -> [PathBuf; 2] {
    [
        store.join("antigravity-acp/acp_token.json"),
        store.join("antigravity-cli/antigravity-oauth-token"),
    ]
}

/// Disconnects Gemini CLI's Google OAuth login (`oauth_creds.json`), leaving any `GEMINI_API_KEY`
/// in `.env` and settings intact.
pub(super) fn sign_out_gemini(cli: &Cli, home: Option<&Path>) -> Result<(), LoginError> {
    let store = home.map(Path::to_owned).unwrap_or_else(|| cli.store(Agent::Gemini));
    let running = lock_table().get(&(Agent::Gemini, store.clone())).map(|e| e.id.clone());
    if let Some(id) = running {
        end(&id);
    }
    match crate::home_fs::remove_file(store.join("oauth_creds.json")) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
            Err(LoginError::new(reason::FAILED, "Could not disconnect Gemini CLI"))
        }
        _ => Ok(()),
    }
}

/// Disconnects only Antigravity's OAuth tokens so any shared `GEMINI_API_KEY` in `.env` stays
/// intact; in an isolated `home`, removes only that folder's tokens so `~/.gemini` is untouched.
pub(super) fn sign_out_in(cli: &Cli, home: Option<&Path>) -> Result<(), LoginError> {
    let store = home.map(Path::to_owned).unwrap_or_else(|| cli.store(Agent::Antigravity));
    let running = lock_table().get(&(Agent::Antigravity, store.clone())).map(|e| e.id.clone());
    if let Some(id) = running {
        end(&id);
    }
    if home.is_some() {
        super::antigravity_keychain::disconnect(&store)
            .map_err(|_| LoginError::new(reason::FAILED, "Could not disconnect Antigravity"))?;
    }
    for path in antigravity_token_paths(&store) {
        if let Err(e) = crate::home_fs::remove_file(path)
            && e.kind() != std::io::ErrorKind::NotFound
        {
            return Err(LoginError::new(reason::FAILED, "Could not disconnect Antigravity"));
        }
    }
    Ok(())
}

/// Arguments for `agy acp --login`, adding `--gemini-dir <store>` when isolated.
pub(super) fn login_args<'a>(cli: &Cli, home: Option<&Path>, store_arg: &'a str) -> Vec<&'a str> {
    if home.is_some() || cli.var("GEMINI_HOME").is_some() {
        vec!["acp", "--login", "--gemini-dir", store_arg]
    } else {
        vec!["acp", "--login"]
    }
}

/// Prepends a private `bin` dir with no-op `open`/`xdg-open` shims to `cmd`'s `PATH` so
/// `agy acp --login` (which ignores `BROWSER=true`/`NO_OPEN_BROWSER=1`) does not open a second
/// browser tab beside the one cmux opens from the printed OAuth URL.
pub(super) fn suppress_browser_open(
    folder: &Path,
    cmd: &mut tokio::process::Command,
) -> Result<(), LoginError> {
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let dir = folder.join("no-browser-bin");
        crate::home_fs::create_dir(&dir, 0o700).map_err(|e| {
            LoginError::new(reason::FAILED, format!("make the sign-in's browser shim: {e}"))
        })?;
        for name in ["open", "xdg-open"] {
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o700)
                .open(dir.join(name))
                .map_err(|e| {
                    LoginError::new(reason::FAILED, format!("make the sign-in's browser shim: {e}"))
                })?;
            file.write_all(b"#!/bin/sh\nexit 0\n").and_then(|()| file.sync_all()).map_err(|e| {
                LoginError::new(reason::FAILED, format!("make the sign-in's browser shim: {e}"))
            })?;
        }
        let existing = match cmd.as_std().get_envs().filter(|(k, _)| *k == "PATH").last() {
            Some((_, v)) => v.map(std::ffi::OsStr::to_os_string),
            None => std::env::var_os("PATH"),
        };
        let mut paths = vec![dir];
        if let Some(existing) = existing {
            paths.extend(std::env::split_paths(&existing));
        }
        if let Ok(joined) = std::env::join_paths(paths) {
            cmd.env("PATH", joined);
        }
    }
    #[cfg(not(unix))]
    let _ = (folder, cmd);
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lifecycle_journey_tests.rs"]
mod lifecycle_journey_tests;

#[cfg(all(test, acpmux_tests_rest, unix))]
mod browser_shim_tests {
    use super::super::{Agent, Cli, Machine, cancel, start_in};
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

    fn write_stub(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
        let path = dir.join(name);
        std::fs::write(&path, format!("#!/bin/sh\n{body}")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
        path
    }

    #[tokio::test]
    async fn antigravity_login_suppresses_path_browser_opener() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let fake_bin = root.path().join("fake-bin");
        let marker = root.path().join("opened.txt");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(&fake_bin).unwrap();
        for opener in ["open", "xdg-open"] {
            write_stub(&fake_bin, opener, &format!("echo \"$@\" >> '{}'\n", marker.display()));
        }
        let google = "https://accounts.google.com/o/oauth2/auth?client_id=test&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback";
        let program = write_stub(
            root.path(),
            "agy",
            &format!(
                "open '{google}'\nxdg-open '{google}'\necho 'Open this link: {google}'\nread code\n"
            ),
        );
        let m = Machine { root: root.path().to_path_buf(), home: home.clone() };
        let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
        cli.env.insert("HOME".into(), home.display().to_string());
        cli.env.insert("GEMINI_HOME".into(), home.join(".gemini").display().to_string());
        cli.env.insert("PATH".into(), format!("{}:/usr/bin:/bin", fake_bin.display()));

        let started = start_in(&m, &cli, Agent::Antigravity, None, None).await.expect("started");
        assert_eq!(started.url, google);
        assert!(!started.opens_itself);
        assert!(!marker.exists(), "CLI's PATH browser opener should be suppressed");
        assert!(cancel(&started.login_id));
    }
}

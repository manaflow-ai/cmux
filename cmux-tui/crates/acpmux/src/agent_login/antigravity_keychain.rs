//! agy 1.5.32 can save OAuth in the private login keychain without writing a token file.
//! Only query metadata for this account's keychain. Never request the password or search the
//! user's keychain list. The account label comes from agy's own status command.
use super::antigravity_home::private_home_of;
use cmux_process::{Command, Stdio};
use std::path::{Path, PathBuf};
use std::time::Duration;

fn location(store: &Path) -> Option<(PathBuf, PathBuf)> {
    let home = private_home_of(store);
    let library = home.join("Library");
    let dir = library.join("Keychains");
    let file = dir.join("login.keychain-db");
    if !std::fs::symlink_metadata(&file).ok()?.is_file()
        || std::fs::read_link(home.join(".gemini")).ok()? != store
        || [home.parent()?, &home, &library, &dir]
            .iter()
            .any(|p| !std::fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()))
    {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if std::fs::metadata(&file).ok()?.nlink() != 1 {
            return None;
        }
    }
    Some((home, file))
}

fn item(store: &Path, action: &str) -> std::io::Result<bool> {
    let Some((home, file)) = location(store) else {
        return Ok(false);
    };
    let status = Command::new("/usr/bin/security")
        .args([action, "-s", "gemini", "-a", "antigravity"])
        .arg(file)
        .env("HOME", home)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status_within(Duration::from_secs(2))?;
    match status.code() {
        Some(0) => Ok(true),
        Some(44) => Ok(false), // errSecItemNotFound
        _ => Err(std::io::Error::other(
            "private Antigravity keychain unavailable",
        )),
    }
}

pub(crate) fn present(store: &Path) -> bool {
    cfg!(target_os = "macos") && item(store, "find-generic-password").unwrap_or(false)
}

pub(super) fn disconnect(store: &Path) -> std::io::Result<()> {
    if cfg!(target_os = "macos") && item(store, "find-generic-password")? {
        item(store, "delete-generic-password")?;
    }
    Ok(())
}

/// Called on the blocking account reader, only when the scoped OAuth item exists.
pub(crate) fn email(store: &Path) -> Option<String> {
    let (home, _) = location(store)?;
    let out = Command::new(crate::config::user_program("agy"))
        .args(["login", "--status"])
        .env_clear()
        .env("HOME", &home)
        .env("GEMINI_HOME", store)
        .env("PATH", "/usr/bin:/bin")
        .current_dir(&home)
        .output_within(Duration::from_secs(3))
        .ok()?;
    if !out.status.success() {
        return None;
    }
    [&out.stdout, &out.stderr].into_iter().find_map(|bytes| {
        let text = std::str::from_utf8(bytes).ok()?;
        text.lines().find_map(|line| {
            let email = line
                .trim()
                .strip_prefix("Signed in as ")?
                .split_whitespace()
                .next()?;
            (email.contains('@') && email.len() <= 320).then(|| email.to_owned())
        })
    })
}

// Keep the shard-gated macOS test visible as a standalone test item.
#[cfg(all(test, target_os = "macos"))]
#[cfg(acpmux_tests_rest)]
#[test]
fn antigravity_private_keychain_only_login_and_disconnect() -> Result<(), String> {
    let root = tempfile::tempdir().map_err(|error| format!("create test directory: {error:?}"))?;
    let store = root.path().join("accounts/antigravity-2");
    let other = root.path().join("accounts/antigravity-3");
    let person = root.path().join("person");
    for path in [&store, &other] {
        let home = super::antigravity_home::prepare(path, &person, true)
            .map_err(|error| format!("prepare Antigravity home: {error:?}"))?;
        let (_, file) = location(path)
            .ok_or_else(|| format!("keychain location missing for {}", path.display()))?;
        assert!(!present(path));
        let status = Command::new("/usr/bin/security")
            .args([
                "add-generic-password",
                "-s",
                "gemini",
                "-a",
                "antigravity",
                "-w",
                "fixture",
            ])
            .arg(file)
            .env("HOME", home)
            .status_within(Duration::from_secs(3))
            .map_err(|error| format!("add Antigravity keychain item: {error:?}"))?;
        assert!(status.success());
        assert!(super::signed_in_at(super::Agent::Antigravity, path));
    }
    super::antigravity::sign_out_in(&super::Cli::default(), Some(&store))
        .map_err(|error| format!("sign out Antigravity: {error:?}"))?;
    assert!(!super::signed_in_at(super::Agent::Antigravity, &store));
    assert!(present(&other));
    assert!(!present(&person.join(".gemini")));
    Ok(())
}

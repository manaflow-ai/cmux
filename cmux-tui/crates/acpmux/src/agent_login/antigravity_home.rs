//! The private home an added Antigravity account's `agy` runs in.
//!
//! `agy` keeps its Google sign-in in one macOS keychain item (service `gemini`, account
//! `antigravity`) whatever `--gemini-dir` names, so every added account's sign-in replaced the
//! last one there and wrote nothing into the account's folder: acpmux then read the new account
//! as signed out and removed it (cmux-next 2026-12-15, "The sign-in didn't finish"). `agy` finds
//! that keychain through `$HOME/Library/Keychains`.
//!
//! Every `agy` of an added account also runs with [`FILE_TOKENS`]: `agy` then reads and writes
//! only `$HOME/.gemini/antigravity-cli/antigravity-oauth-token`, the file acpmux reads to know the
//! account signed in and as whom. An account signed in before that switch can still hold its
//! token only in the private keychain below (antigravity_keychain.rs reads that one).
//!
//! So an added account runs with `HOME` set to a folder of its own beside its store: `.gemini`
//! there is the account's store, `Library/Keychains` holds an unlocked keychain of its own
//! (no keychain at all makes macOS ask about a missing one), and every other entry of the
//! person's home is linked in, so git, ssh and the shell tools an agent runs still find their
//! files. The person's own keychain is never in it, so an added account never reads or replaces
//! the default login's.

use std::io;
use std::path::{Path, PathBuf};

/// Makes `agy` keep its token in the account's store file and never in a keychain: its own
/// switch, which `agy login --status` honours (a keychain item alone reads as signed out).
pub const FILE_TOKENS: (&str, &str) = ("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1");

/// What every `agy` of the account stored at `store` runs with: its [`private_home`] as `HOME`
/// and [`FILE_TOKENS`].
pub fn account_env(store: &Path) -> io::Result<[(&'static str, String); 2]> {
    let home = private_home(store)?.display().to_string();
    Ok([("HOME", home), (FILE_TOKENS.0, FILE_TOKENS.1.to_owned())])
}

/// The folder of the private homes, beside the account stores (`~/.cmux/accounts`).
const HOMES: &str = ".agy-homes";
/// Not linked from the person's home: the account's own store goes there.
const STORE: &str = ".gemini";
/// Linked entry by entry, all but [`KEYCHAINS`].
const LIBRARY: &str = "Library";
/// The person's keychains: never in a private home.
const KEYCHAINS: &str = "Keychains";
/// The private home's own keychain, the one `security` opens as the login keychain.
const KEYCHAIN: &str = "login.keychain-db";
/// How long one `security` call that makes the private keychain has.
// timeout: local `/usr/bin/security` call on a new passwordless keychain finishes in ms; 10s bounds a wedged securityd or unexpected prompt.
const SECURITY_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

/// Where the private home of the account stored at `store` is: `<accounts>/.agy-homes/<id>`.
pub fn private_home_of(store: &Path) -> PathBuf {
    let id = store.file_name().map(Path::new).unwrap_or(Path::new("account"));
    store.parent().unwrap_or(store).join(HOMES).join(id)
}

/// The private home `agy` runs in for the account stored at `store`, made or brought up to date
/// (module docs): its path, for `HOME`.
pub fn private_home(store: &Path) -> io::Result<PathBuf> {
    let person = dirs::home_dir()
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no home folder"))?;
    prepare(store, &person, cfg!(target_os = "macos"))
}

/// [`private_home`] for the person's home `person`; `keychain` makes the private keychain.
pub(crate) fn prepare(store: &Path, person: &Path, keychain: bool) -> io::Result<PathBuf> {
    let home = private_home_of(store);
    crate::home_fs::create_dirs(&home)?;
    restrict(&home)?;
    crate::home_fs::create_dirs(store)?;
    relink(&home.join(STORE), store)?;
    link_entries(person, &home, &[STORE, LIBRARY])?;
    if person.join(LIBRARY).is_dir() || keychain {
        let library = home.join(LIBRARY);
        crate::home_fs::create_dirs(&library)?;
        link_entries(&person.join(LIBRARY), &library, &[KEYCHAINS])?;
        let keychains = library.join(KEYCHAINS);
        crate::home_fs::create_dirs(&keychains)?;
        if keychain {
            make_keychain(&home, &keychains.join(KEYCHAIN))?;
        }
    }
    Ok(home)
}

/// Links every entry of `from` into `to` that `to` lacks, but those named in `skip`.
fn link_entries(from: &Path, to: &Path, skip: &[&str]) -> io::Result<()> {
    let Ok(entries) = std::fs::read_dir(from) else { return Ok(()) };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if skip.iter().any(|s| name == *s) {
            continue;
        }
        let link = to.join(&name);
        if std::fs::symlink_metadata(&link).is_ok() {
            continue;
        }
        symlink(&entry.path(), &link)?;
    }
    Ok(())
}

/// `link` names `target`, whatever it named before.
fn relink(link: &Path, target: &Path) -> io::Result<()> {
    if std::fs::read_link(link).is_ok_and(|t| t == target) {
        return Ok(());
    }
    match std::fs::symlink_metadata(link) {
        Ok(meta) if meta.is_dir() => std::fs::remove_dir_all(link)?,
        Ok(_) => std::fs::remove_file(link)?,
        Err(_) => {}
    }
    symlink(target, link)
}

#[cfg(unix)]
fn symlink(target: &Path, link: &Path) -> io::Result<()> {
    std::os::unix::fs::symlink(target, link)
}

#[cfg(not(unix))]
fn symlink(_target: &Path, _link: &Path) -> io::Result<()> {
    Err(io::Error::new(io::ErrorKind::Unsupported, "no private home off unix"))
}

#[cfg(unix)]
fn restrict(dir: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    crate::home_fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
}

#[cfg(not(unix))]
fn restrict(_dir: &Path) -> io::Result<()> {
    Ok(())
}

/// The private home's own empty keychain, made once, with no password and no auto-lock, so
/// `agy` can use it without a missing-keychain prompt. `security` runs with `HOME` set to the private home, so the
/// person's keychain search list never names it.
fn make_keychain(home: &Path, path: &Path) -> io::Result<()> {
    if path.is_file() {
        return Ok(());
    }
    let run = |args: &[&std::ffi::OsStr]| -> io::Result<()> {
        let out = cmux_process::Command::new("/usr/bin/security")
            .args(args)
            .env("HOME", home)
            .output_within(SECURITY_WAIT)?;
        if out.status.success() {
            Ok(())
        } else {
            Err(io::Error::other(format!(
                "security {}: {}",
                args.first().and_then(|a| a.to_str()).unwrap_or_default(),
                String::from_utf8_lossy(&out.stderr).trim()
            )))
        }
    };
    let path = path.as_os_str();
    run(&["create-keychain".as_ref(), "-p".as_ref(), "".as_ref(), path])?;
    run(&["set-keychain-settings".as_ref(), path])
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "antigravity_home_tests.rs"]
mod tests;

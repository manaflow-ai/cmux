//! Where a secret card's value goes when the agent named a file for it (`request_secret`'s
//! `saveTo`, `secrets.rs`): an env file in the home folder of the machine whose acpmux runs the
//! chat, so a token the person pastes on the card lands where the agent's tools read it (Leo,
//! 2026-12-12: "a secure transfer thing ... an unobtrusive optional ui where people can pass it in
//! to a special transport"). Before, the person copied the token, said "copied", and the agent read
//! the clipboard into the file itself, the value passing through its context.
//!
//! - The path is checked when the agent asks, so the card shows the exact file: inside `$HOME`,
//!   no `..`, not a symlink, a regular file when it exists.
//! - The file gets one `NAME=value` line (an older `NAME=` or `export NAME=` line is replaced,
//!   every other line kept), written to a new 0600 file beside it and renamed over it, so a reader
//!   never sees half a file and the file is never readable by others. A folder it creates is 0700.
//! - The value must be one line (an env file has no other kind); a value with spaces or quotes is
//!   single-quoted, as a shell `source` and dotenv readers take it.
//! - The agent gets the file and a fingerprint (the first 8 hex digits of its SHA-256), never the
//!   value: enough to tell two pastes apart, too short to confirm a guess against.

use sha2::{Digest, Sha256};
use std::io::Write as _;
use std::path::{Component, Path, PathBuf};
use zeroize::Zeroizing;

/// The longest `saveTo` path taken.
const MAX_PATH_CHARS: usize = 512;
/// The longest `hint` and `url` a card shows.
pub(super) const MAX_HINT_CHARS: usize = 300;
const MAX_URL_CHARS: usize = 2048;

/// The home folder `saveTo` must stay inside: this daemon's `$HOME`.
pub(super) fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from)
}

/// `raw` (`~/…` or absolute) as the file inside `home` a card's value is saved to, or why it is
/// refused.
pub(super) fn check_save_to(raw: &str, home: Option<&Path>) -> Result<PathBuf, String> {
    let home = home.ok_or("saveTo needs a home folder, and this daemon has none")?;
    if raw.chars().count() > MAX_PATH_CHARS || raw.chars().any(char::is_control) {
        return Err(format!("saveTo must be one line of at most {MAX_PATH_CHARS} characters"));
    }
    let path = match raw.strip_prefix("~/") {
        Some(rest) => home.join(rest),
        None => PathBuf::from(raw),
    };
    if !path.is_absolute() {
        return Err("saveTo must be absolute or start with ~/".into());
    }
    // The raw segments: `Path::components` drops a `.` inside a path, so it cannot see one.
    if raw.split('/').any(|seg| seg == "." || seg == "..")
        || path.components().any(|c| matches!(c, Component::ParentDir | Component::CurDir))
    {
        return Err("saveTo must not hold . or ..".into());
    }
    if !path.starts_with(home) || path == home {
        return Err(format!("saveTo must be a file inside {}", home.display()));
    }
    match std::fs::symlink_metadata(&path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            Err(format!("{} is a symlink: name the file itself", path.display()))
        }
        Ok(meta) if !meta.is_file() => Err(format!("{} is not a file", path.display())),
        _ => Ok(path),
    }
}

/// `raw` as the https page the card offers to open (where the person gets the value), or why not.
pub(super) fn check_url(raw: &str) -> Result<String, String> {
    let refuse = || Err("url must be an https:// page of at most 2048 characters".to_owned());
    let Some(rest) = raw.strip_prefix("https://") else { return refuse() };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    if raw.len() > MAX_URL_CHARS
        || authority.is_empty()
        || authority.contains('@')
        || raw.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return refuse();
    }
    Ok(raw.to_owned())
}

/// The card's one-line hint: control characters dropped, at most [`MAX_HINT_CHARS`].
pub(super) fn clean_hint(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_control())
        .take(MAX_HINT_CHARS)
        .collect::<String>()
        .trim()
        .to_owned()
}

/// What the agent gets instead of the value.
pub(super) fn fingerprint(value: &str) -> String {
    let digest = Sha256::digest(value.as_bytes());
    let hex: String = digest[..4].iter().map(|b| format!("{b:02x}")).collect();
    format!("sha256:{hex}")
}

/// `value` as an env file writes it: bare when it is plain, else single-quoted.
fn quoted(value: &str) -> Zeroizing<String> {
    let plain = |c: char| c.is_ascii_alphanumeric() || "_-.:/+@=,%".contains(c);
    if value.chars().all(plain) {
        return Zeroizing::new(value.to_owned());
    }
    Zeroizing::new(format!("'{}'", value.replace('\'', r"'\''")))
}

/// Whether `line` sets `name` (`NAME=` or `export NAME=`).
fn sets(line: &str, name: &str) -> bool {
    let line = line.trim_start();
    let line = line.strip_prefix("export ").map(str::trim_start).unwrap_or(line);
    line.strip_prefix(name).is_some_and(|rest| rest.starts_with('='))
}

/// Writes `name=value` into env file `path` inside `home` (checked by [`check_save_to`]) as the
/// module says. The error is what the person reads on the card; it never holds the value.
pub(super) fn save(path: &Path, home: &Path, name: &str, value: &str) -> Result<(), String> {
    if value.contains(['\n', '\r', '\0']) {
        return Err("an env file takes a one-line value".into());
    }
    // Checked again at write time: the file may have become a symlink since the ask.
    let path = check_save_to(&path.to_string_lossy(), Some(home))?;
    let dir = path.parent().ok_or("saveTo has no folder")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt as _;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|e| format!("could not make {}: {e}", dir.display()))?;
    }
    #[cfg(not(unix))]
    std::fs::create_dir_all(dir).map_err(|e| format!("could not make {}: {e}", dir.display()))?;
    let old = match std::fs::read(&path) {
        Ok(bytes) => Zeroizing::new(String::from_utf8_lossy(&bytes).into_owned()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Zeroizing::new(String::new()),
        Err(e) => return Err(format!("could not read {}: {e}", path.display())),
    };
    let mut text = Zeroizing::new(String::with_capacity(old.len() + value.len() + name.len() + 4));
    for line in old.lines().filter(|line| !sets(line, name)) {
        text.push_str(line);
        text.push('\n');
    }
    text.push_str(name);
    text.push('=');
    text.push_str(&quoted(value));
    text.push('\n');
    let file_name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let temp = dir.join(format!(".{file_name}.cmux-{}", &super::person::new_nonce()[..12]));
    let written = (|| {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let mut file = options.open(&temp)?;
        file.write_all(text.as_bytes())?;
        file.sync_all()?;
        std::fs::rename(&temp, &path)
    })();
    if let Err(e) = written {
        let _ = std::fs::remove_file(&temp);
        return Err(format!("could not write {}: {e}", path.display()));
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "secret_save_tests.rs"]
mod tests;

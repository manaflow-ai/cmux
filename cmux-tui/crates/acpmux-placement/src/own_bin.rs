//! Discovering or wrapping this daemon's own acpmux CLI binary (`ACPMUX_BIN`).

/// The name of the acpmux alias a cmux install puts beside its binary (`bin/acpmux`, a link to
/// `bin/cmux` in the app; `host setup`'s copy): cmux-tui runs acpmux's CLI when argv0 is
/// `acpmux` (`cmux-tui/src/main.rs`).
pub const CLI_ALIAS: &str = "acpmux";

/// This daemon's own acpmux CLI as one absolute path, for `ACPMUX_BIN` ([`bin_choice`] of this
/// process's executable and `daemon::daemon_prefix`): the executable, its `acpmux` alias, or the
/// wrapper script in the daemon's home ([`install_wrapper`]). `None` when none can be had.
pub fn own_bin() -> Option<std::path::PathBuf> {
    let exe = crate::self_command::undeleted(std::env::current_exe().ok()?);
    let same = |alias: &std::path::Path| same_file(&exe, alias);
    match bin_choice(&exe, &crate::daemon_parts::daemon_prefix(), same)? {
        BinChoice::Exe(path) | BinChoice::Alias(path) => Some(path),
        BinChoice::Wrapper(script) => {
            let path = wrapper_path(&crate::config::home());
            match install_wrapper(&path, &script) {
                Ok(()) => Some(path),
                Err(e) => {
                    tracing::warn!(path = %path.display(), "ACPMUX_BIN: the wrapper was not written: {e}");
                    None
                }
            }
        }
    }
}

/// Whether `a` and `b` both exist and are one file, links resolved.
fn same_file(a: &std::path::Path, b: &std::path::Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

/// What runs this daemon's acpmux CLI by one path, for `ACPMUX_BIN` ([`bin_choice`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinChoice {
    /// The daemon's executable itself: a standalone acpmux.
    Exe(std::path::PathBuf),
    /// The `acpmux` alias beside a host binary, the same file: run by that name, the host runs
    /// acpmux's CLI. The alias's own path, not the file it resolves to.
    Alias(std::path::PathBuf),
    /// A host binary with no such alias: the text of a script that runs it with its prefix
    /// (`exec '/…/cmux' 'acp' "$@"`). optchat-chief reads this exact shape to find the daemon's
    /// binary for its socket peer check (`Native/OptChat/optchat-chief/src/acpmux_wrapper.rs`):
    /// change both together.
    Wrapper(String),
}

/// How `ACPMUX_BIN` runs this daemon's acpmux CLI, from its executable `exe`, the words before an
/// acpmux subcommand in it (`daemon_prefix`, `acp` in cmux) and whether a path is the same file
/// as `exe`.
///
/// Standalone (no prefix) it is `exe`, without the ` (deleted)` Linux adds once an update
/// replaced the file. Under a prefix `exe` is a host binary whose own verbs are not acpmux's
/// (`cmux send` is cmux's): the `acpmux` alias beside it when that is the same file, else a
/// wrapper script. `None` for a relative path, or a word a script cannot hold (not UTF-8).
pub fn bin_choice(
    exe: &std::path::Path,
    prefix: &[std::ffi::OsString],
    same_file: impl Fn(&std::path::Path) -> bool,
) -> Option<BinChoice> {
    let exe = crate::self_command::undeleted(exe.to_path_buf());
    if !exe.is_absolute() {
        return None;
    }
    if prefix.is_empty() {
        return Some(BinChoice::Exe(exe));
    }
    let alias = exe.with_file_name(CLI_ALIAS);
    if same_file(&alias) {
        return Some(BinChoice::Alias(alias));
    }
    let mut words = vec![shell_word(exe.to_str()?)];
    for word in prefix {
        words.push(shell_word(word.to_str()?));
    }
    Some(BinChoice::Wrapper(format!("#!/bin/sh\nexec {} \"$@\"\n", words.join(" "))))
}

/// `word` as one POSIX shell word, in single quotes.
fn shell_word(word: &str) -> String {
    format!("'{}'", word.replace('\'', "'\\''"))
}

/// Where the daemon whose home is `home` keeps its [`BinChoice::Wrapper`] script: an absolute
/// path, since agents run it from their own working folders (F2 of #39020: a relative
/// `ACPMUX_HOME` is taken from this process's working folder).
pub fn wrapper_path(home: &std::path::Path) -> std::path::PathBuf {
    let path = home.join("bin").join(CLI_ALIAS);
    std::path::absolute(&path).unwrap_or(path)
}

/// Writes `script` at `path`, owner-only and executable (0700, its folder private state:
/// `config::private_state_dir`), unless the regular file there holds it already: a new file
/// renamed over the old one, so an agent that starts it meanwhile runs either the old text or
/// the new one, whole.
#[cfg(unix)]
pub fn install_wrapper(path: &std::path::Path, script: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let dir = path.parent().ok_or_else(|| std::io::Error::other("the wrapper has no folder"))?;
    // Private state, as every folder in the acpmux home: owner-only, and refused when another
    // user could write it or an ancestor (F1 of #39020): they could swap the script agents run.
    // Checked before the same-text return too: a folder an older build left open is refused.
    crate::config::private_state_dir(dir).map_err(|e| std::io::Error::other(format!("{e:#}")))?;
    if let Ok(meta) = std::fs::symlink_metadata(path)
        && meta.is_file()
        && meta.permissions().mode() & 0o777 == 0o700
        && std::fs::read_to_string(path).is_ok_and(|text| text == script)
    {
        return Ok(());
    }
    remove_dead_temporaries(dir);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = dir.join(format!(".{CLI_ALIAS}.{}.{n}.tmp", std::process::id()));
    let create =
        || crate::home_fs::OpenOptions::new().write(true).create_new(true).mode(0o700).open(&tmp);
    let written = (|| {
        // A file with this name is a dead writer's that had this pid (no live process but this
        // one has it, and this one takes each `n` once): removed, then created once more.
        let mut file = match create() {
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                crate::home_fs::remove_file(&tmp)?;
                create()?
            }
            opened => opened?,
        };
        file.write_all(script.as_bytes())?;
        file.sync_all()?;
        // The mode a umask may have narrowed: the script must run.
        crate::home_fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o700))?;
        crate::home_fs::rename(&tmp, path)
    })();
    if written.is_err() {
        let _ = crate::home_fs::remove_file(&tmp);
    }
    written
}

/// Removes the temporary wrappers (`.acpmux.<pid>.<n>.tmp`) in `dir` whose writer process is
/// gone: one that died between its create and its rename left it there (F5 of #39020). A live
/// writer's file stays: it is about to be renamed.
#[cfg(unix)]
fn remove_dead_temporaries(dir: &std::path::Path) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let prefix = format!(".{CLI_ALIAS}.");
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(pid) = name
            .to_str()
            .and_then(|n| n.strip_prefix(prefix.as_str()))
            .and_then(|n| n.strip_suffix(".tmp"))
            .and_then(|n| n.split_once('.'))
            .and_then(|(pid, n)| n.parse::<u64>().ok().and(pid.parse::<libc::pid_t>().ok()))
        else {
            continue;
        };
        if cmux_process::pid::gone(pid) {
            let _ = crate::home_fs::remove_file(entry.path());
        }
    }
}

/// [`install_wrapper`] where a shell script cannot run: refused, so `ACPMUX_BIN` is not set.
#[cfg(not(unix))]
pub fn install_wrapper(_path: &std::path::Path, _script: &str) -> std::io::Result<()> {
    Err(std::io::Error::new(std::io::ErrorKind::Unsupported, "no shell scripts here"))
}

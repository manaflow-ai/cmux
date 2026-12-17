//! `cmux-screen-sharing __protected-files probe PATH... | read PATH`: Safari's data for the cmux
//! app's browser import, read under the Screen Sharing helper's Full Disk Access instead of
//! cmux's. macOS ties a Full Disk Access grant to the process it was checked for: a running app
//! that was denied stays denied until it quits (System Settings offers "Quit & Reopen"). The app
//! starts this helper's verified copy with responsibility disclaimed (`SignedHelperLaunch`), a
//! fresh process for every call, so a grant made while cmux runs reaches the next call and only
//! this helper is ever named or restarted, never cmux (plans/cmux-next/screen-sharing-helper.md).
//!
//! - `probe PATH...` prints one JSON line, `{"files":[{"path":"..","access":"readable"|"denied"|
//!   "missing"}]}`, and exits 0.
//! - `read PATH` writes the file's bytes to stdout and exits 0; otherwise it writes nothing and
//!   exits [`EXIT_MISSING`], [`EXIT_DENIED`] or [`EXIT_TOO_LARGE`].
//!
//! SECURITY: this helper may hold Full Disk Access, so it lends it as narrowly as it can.
//! - Only Safari's own files ([`ALLOWED`]) under the user's home (the password database's home,
//!   never `$HOME`), named by an absolute path with no `.` or `..`; anything else exits
//!   [`EXIT_NOT_ALLOWED`] before a file is opened. The open does not follow a final link, the
//!   opened file must be a regular file, and the kernel's path of the open file must still be one
//!   of the allowed files, so a link inside the folder never widens the list.
//! - Only a cmux app drives it: when this helper is signed by a team, the process that started it
//!   (its parent) must run code that satisfies `anchor apple generic` with this helper's own Team
//!   ID and a `com.cmuxterm.app*` signing identifier (`webrtc_child`'s rule); otherwise it exits
//!   [`EXIT_REFUSED`]. An ad hoc (DEV) helper has no team to compare: its grants are keyed to its
//!   own code hash, so they are that dev build's alone.
//! - The bytes go only to stdout, the app's pipe; nothing is written to disk.

use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};

/// The hidden mode word (the app's `ProtectedFileReader`).
pub const MODE: &str = "__protected-files";
/// The parent is not a cmux app of this helper's team.
pub const EXIT_REFUSED: i32 = 3;
/// The path is not one of Safari's files under the home.
pub const EXIT_NOT_ALLOWED: i32 = 4;
/// No such file.
pub const EXIT_MISSING: i32 = 10;
/// macOS refused the open (no Full Disk Access for this helper) or the file is not readable.
pub const EXIT_DENIED: i32 = 11;
/// Larger than [`MAX_BYTES`].
pub const EXIT_TOO_LARGE: i32 = 12;
/// The most bytes one read returns: the daemon's own cap on one upload
/// (cmux-browser-import `upload::MAX_UPLOAD_BYTES`), so a larger file could not be imported anyway.
pub const MAX_BYTES: u64 = 256 << 20;

/// Safari's folders (and Safari Technology Preview's), home-relative.
const FOLDERS: &[&str] = &[
    "Library/Safari",
    "Library/SafariTechnologyPreview",
    "Library/Containers/com.apple.Safari/Data/Library/Safari",
    "Library/Containers/com.apple.SafariTechnologyPreview/Data/Library/Safari",
];
/// The files the importer reads in each of [`FOLDERS`].
const FOLDER_FILES: &[&str] = &["Bookmarks.plist", "History.db", "History.db-wal"];
/// Safari's cookie stores, home-relative.
const COOKIE_FILES: &[&str] = &[
    "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies",
    "Library/Containers/com.apple.SafariTechnologyPreview/Data/Library/Cookies/Cookies.binarycookies",
];

/// Every file this mode may open, home-relative.
pub fn allowed_files() -> Vec<String> {
    let in_folders = FOLDERS
        .iter()
        .flat_map(|folder| FOLDER_FILES.iter().map(move |file| format!("{folder}/{file}")));
    in_folders.chain(COOKIE_FILES.iter().map(|file| (*file).to_string())).collect()
}

/// Whether `path` is one of [`allowed_files`] under `home`: absolute, no `.` or `..`, compared
/// without case (the Mac's volume ignores it).
pub fn allowed(path: &Path, home: &Path) -> bool {
    if !path.is_absolute()
        || path.components().any(|c| matches!(c, Component::CurDir | Component::ParentDir))
    {
        return false;
    }
    let Ok(relative) = path.strip_prefix(home) else { return false };
    let relative = relative.to_string_lossy().to_lowercase();
    allowed_files().iter().any(|file| file.to_lowercase() == relative)
}

/// How an open of an allowed file went.
#[derive(Debug, PartialEq, Eq)]
pub enum Access {
    Readable,
    Missing,
    Denied,
}

impl Access {
    fn word(&self) -> &'static str {
        match self {
            Access::Readable => "readable",
            Access::Missing => "missing",
            Access::Denied => "denied",
        }
    }

    fn of(error: &std::io::Error) -> Access {
        match error.raw_os_error() {
            Some(libc::ENOENT) | Some(libc::ENOTDIR) => Access::Missing,
            _ => Access::Denied,
        }
    }
}

/// Opens an allowed `path` read-only without following a final link; the file must be regular
/// and the kernel's path of the open file must still be allowed under `home`.
pub fn open(path: &Path, home: &Path) -> Result<std::fs::File, Access> {
    use std::os::unix::fs::OpenOptionsExt;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)
        .map_err(|e| {
            if e.raw_os_error() == Some(libc::ELOOP) {
                Access::Denied
            } else {
                Access::of(&e)
            }
        })?;
    let regular = file.metadata().map(|m| m.file_type().is_file()).unwrap_or(false);
    let opened = opened_path(&file);
    // The home itself may sit behind a link (`/Users` vs `/System/Volumes/Data/Users`): compare
    // against its resolved form too.
    let real_home = std::fs::canonicalize(home).unwrap_or_else(|_| home.to_path_buf());
    let still_allowed =
        opened.as_deref().is_some_and(|p| allowed(p, home) || allowed(p, &real_home));
    if regular && still_allowed {
        Ok(file)
    } else {
        Err(Access::Denied)
    }
}

/// The kernel's path of the open `file` (`F_GETPATH` on macOS, `/proc/self/fd` on Linux).
fn opened_path(file: &std::fs::File) -> Option<PathBuf> {
    use std::os::fd::AsRawFd;
    #[cfg(target_os = "macos")]
    {
        let mut buffer = vec![0u8; libc::PATH_MAX as usize];
        // SAFETY: F_GETPATH writes at most PATH_MAX bytes into our buffer.
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } != 0 {
            return None;
        }
        let end = buffer.iter().position(|&b| b == 0)?;
        buffer.truncate(end);
        Some(PathBuf::from(std::ffi::OsString::from(String::from_utf8(buffer).ok()?)))
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd())).ok()
    }
}

/// `probe`: each path's access, as the one JSON line.
pub fn probe(paths: &[PathBuf], home: &Path) -> serde_json::Value {
    let files: Vec<_> = paths
        .iter()
        .map(|path| {
            let access = match open(path, home) {
                Ok(_) => Access::Readable,
                Err(access) => access,
            };
            serde_json::json!({ "path": path.to_string_lossy(), "access": access.word() })
        })
        .collect();
    serde_json::json!({ "files": files })
}

/// `read`: `path`'s bytes into `out`, at most [`MAX_BYTES`]; the exit code.
pub fn read(path: &Path, home: &Path, out: &mut impl Write) -> i32 {
    let file = match open(path, home) {
        Ok(file) => file,
        Err(Access::Missing) => return EXIT_MISSING,
        Err(_) => return EXIT_DENIED,
    };
    if file.metadata().map(|m| m.len() > MAX_BYTES).unwrap_or(false) {
        return EXIT_TOO_LARGE;
    }
    // A file still growing ends at the cap; one past it was too large after all.
    let mut limited = file.take(MAX_BYTES + 1);
    let mut buffer = vec![0u8; 1 << 20];
    let mut total: u64 = 0;
    loop {
        let count = match limited.read(&mut buffer) {
            Ok(0) => return if out.flush().is_ok() { 0 } else { 1 },
            Ok(count) => count,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return EXIT_DENIED,
        };
        total += count as u64;
        if total > MAX_BYTES {
            return EXIT_TOO_LARGE;
        }
        let Some(chunk) = buffer.get(..count) else { return 1 };
        if out.write_all(chunk).is_err() {
            return 1;
        }
    }
}

/// The user's home from the password database: the parent sets the environment, so `$HOME`
/// could point the allowed list anywhere.
fn user_home() -> Option<PathBuf> {
    // SAFETY: getpwuid returns null or a pointer to a static record we only read before the next call.
    let record = unsafe { libc::getpwuid(libc::getuid()) };
    if record.is_null() {
        return None;
    }
    // SAFETY: a non-null record's pw_dir is a NUL-terminated string.
    let dir = unsafe { std::ffi::CStr::from_ptr((*record).pw_dir) };
    Some(PathBuf::from(dir.to_str().ok()?))
}

/// Runs the mode; the exit code.
pub fn run(args: &[String]) -> i32 {
    const USAGE: &str = "usage: cmux-screen-sharing __protected-files probe PATH... | read PATH";
    let Some((verb, paths)) = args.split_first() else {
        eprintln!("{USAGE}");
        return 2;
    };
    if let Err(e) = check_parent() {
        eprintln!("cmux-screen-sharing {MODE}: refused: {e}");
        return EXIT_REFUSED;
    }
    let Some(home) = user_home() else {
        eprintln!("cmux-screen-sharing {MODE}: no home folder for this user");
        return 1;
    };
    let paths: Vec<PathBuf> = paths.iter().map(PathBuf::from).collect();
    if paths.is_empty() || paths.iter().any(|path| !allowed(path, &home)) {
        eprintln!("cmux-screen-sharing {MODE}: only Safari's own files under the home may be read");
        return EXIT_NOT_ALLOWED;
    }
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    match (verb.as_str(), paths.as_slice()) {
        ("probe", _) => {
            let line = probe(&paths, &home).to_string();
            if writeln!(out, "{line}").and_then(|()| out.flush()).is_ok() {
                0
            } else {
                1
            }
        }
        ("read", [path]) => read(path, &home, &mut out),
        _ => {
            eprintln!("{USAGE}");
            2
        }
    }
}

/// The parent is a cmux app of this helper's team (module doc, SECURITY).
#[cfg(target_os = "macos")]
fn check_parent() -> Result<(), String> {
    // SAFETY: no preconditions.
    let parent = unsafe { libc::getppid() };
    if parent <= 1 {
        return Err("no app started this helper".into());
    }
    crate::webrtc_child::check_parent_peer(parent)
}

#[cfg(not(target_os = "macos"))]
fn check_parent() -> Result<(), String> {
    Err("macOS only".into())
}

#[cfg(test)]
#[path = "protected_files_tests.rs"]
mod tests;

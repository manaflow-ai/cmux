//! Untracked files a seed leaves out because they likely hold secrets.
//! Tracked files are never left out: the remote already has them. One rule
//! everywhere ([`stays`]): the Mac's seed plan leaves these out of its WORK
//! commit, the machine's export (cmux-tui-core `git_seed::export`) leaves out
//! the same, so an `.env` the machine made never comes back to the Mac,
//! `acpmux session move --carry-changes` leaves them out of what it carries,
//! and a plain folder's copy (cmux-tui `link/sync_cli`) leaves them out too.
//! The rule is the same whether the folder is a git checkout or not.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;

/// Why the untracked file at `relative` (under `top`, git's raw bytes)
/// stays where it is, or None when it goes. The raw path is what is read: a
/// name that is not UTF-8 is never looked up by a lossy spelling.
pub fn reason(top: &Path, relative: &[u8]) -> Option<&'static str> {
    let raw_name = relative.rsplit(|byte| *byte == b'/').next().unwrap_or(relative);
    let name = String::from_utf8_lossy(raw_name);
    let name = name.as_ref();
    if name.starts_with(".env") {
        return Some(".env file: it may hold secrets, so it is shared only on purpose");
    }
    let lower = name.to_ascii_lowercase();
    if ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"].iter().any(|key| lower.starts_with(key))
        && !lower.ends_with(".pub")
    {
        return Some("SSH private key");
    }
    if [".pem", ".p12", ".pfx", ".key"].iter().any(|ext| lower.ends_with(ext)) {
        return Some("key or certificate file");
    }
    if name == ".netrc" {
        return Some("credentials file (.netrc)");
    }
    let token_markers: &[&str] = match name {
        ".npmrc" => &["_authToken", "_auth", "_password"],
        ".pypirc" => &["password"],
        _ => &[],
    };
    if !token_markers.is_empty() {
        // A registry file that can't be read counts as holding a token. Only a regular file is
        // read, and at most a MiB of it: a FIFO, a device or a symlink by that name would block
        // the walk or never end, so it stays here unread, and so does a longer file.
        let path = top.join(OsStr::from_bytes(relative));
        match std::fs::symlink_metadata(&path) {
            Ok(meta) if meta.file_type().is_file() => {}
            Ok(_) => return Some("package registry credentials file that is not a regular file"),
            Err(_) => return Some("package registry credentials file that could not be read"),
        }
        let Some(text) = read_head(&path, REGISTRY_FILE_BYTES + 1) else {
            return Some("package registry credentials file that could not be read");
        };
        if text.len() as u64 > REGISTRY_FILE_BYTES {
            return Some("package registry credentials file too long to check for a token");
        }
        let text = String::from_utf8_lossy(&text);
        if token_markers.iter().any(|marker| text.contains(marker)) {
            return Some("package registry credentials file with a token");
        }
    }
    None
}

/// Folders of keys and logins, as paths of one or more names, left out at
/// any depth (by case too). The same list, in the same order, as the App's
/// `AgentPaneCloudFolderRefusal.secretFolders`, which refuses home's as a
/// selected folder (a cmux-tui test reads that list and compares): one list
/// for both. A project's own `.cargo/` and `.docker/` stay here too.
pub const CREDENTIAL_FOLDERS: &[&str] = &[
    ".ssh",
    ".aws",
    ".gnupg",
    ".config/gcloud",
    ".config/gh",
    ".kube",
    ".docker",
    ".secrets",
    ".azure",
    ".cargo",
    ".gem",
    ".terraform.d",
    ".password-store",
    "Library/Keychains",
];

/// Files of tokens or passwords by name, anywhere.
pub const CREDENTIAL_NAMES: &[&str] =
    &[".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials", ".pgpass"];

/// Files of tokens by path (`.config/hub`: hub's GitHub token).
pub const CREDENTIAL_FILES: &[&str] = &[".config/hub"];

/// What [`credential`] found a path to be.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Credential {
    /// A folder of keys and logins ([`CREDENTIAL_FOLDERS`]), or a file in one.
    Folder,
    /// A file of tokens or passwords ([`CREDENTIAL_NAMES`], [`CREDENTIAL_FILES`]).
    File,
}

impl Credential {
    /// The reason in plain words, as a copy's summary says it.
    pub fn text(self) -> &'static str {
        match self {
            Self::Folder => "secret: credential folders are shared only on purpose",
            Self::File => "secret: credential files are shared only on purpose",
        }
    }
}

/// Whether the names of `names` (lower case) that end at `end` (exclusive) are `path`.
pub fn path_ends_with(names: &[String], end: usize, path: &str) -> bool {
    let parts: Vec<String> = path.split('/').map(str::to_ascii_lowercase).collect();
    end.checked_sub(parts.len())
        .and_then(|start| names.get(start..end))
        .is_some_and(|tail| tail == parts.as_slice())
}

/// Whether `relative` (a folder when `folder`) is, or is in, a folder of
/// keys and logins, or is a file of tokens or passwords: never copied
/// (gh's `hosts.yml`, Cargo's `credentials.toml`, `.netrc`, ...).
pub fn credential(relative: &str, folder: bool) -> Option<Credential> {
    let names: Vec<String> = relative.split('/').map(str::to_ascii_lowercase).collect();
    let folders = if folder { names.len() } else { names.len().saturating_sub(1) };
    for end in 1..=folders {
        if CREDENTIAL_FOLDERS.iter().any(|path| path_ends_with(&names, end, path)) {
            return Some(Credential::Folder);
        }
    }
    if folder {
        return None;
    }
    let last = names.last().map_or("", String::as_str);
    (CREDENTIAL_NAMES.contains(&last)
        || CREDENTIAL_FILES.iter().any(|path| path_ends_with(&names, names.len(), path)))
    .then_some(Credential::File)
}

/// Why the file at `relative` (under `top`, git's raw bytes) that git does not track stays
/// where it is on every move, carry, seed and copy, or None when it goes: [`reason`]'s names
/// and registry tokens, then [`credential`]'s folders and files. Tracked files are never asked.
pub fn stays(top: &Path, relative: &[u8]) -> Option<&'static str> {
    reason(top, relative)
        .or_else(|| credential(&String::from_utf8_lossy(relative), false).map(Credential::text))
}

/// The longest registry file searched for a token; a longer one stays here.
const REGISTRY_FILE_BYTES: u64 = 1024 * 1024;

/// The first `limit` bytes of the file at `path`, opened without following a symlink and without
/// blocking on a FIFO swapped in after the type check.
fn read_head(path: &Path, limit: u64) -> Option<Vec<u8>> {
    use std::io::Read as _;
    use std::os::unix::fs::OpenOptionsExt as _;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    if !file.metadata().ok()?.file_type().is_file() {
        return None;
    }
    let mut text = Vec::new();
    file.take(limit).read_to_end(&mut text).ok()?;
    Some(text)
}

#[cfg(test)]
#[path = "secrets_tests.rs"]
mod tests;

//! What a push leaves out, by name: the summary lists each skipped path with
//! a plain reason, so the person is told what stayed on this Mac instead of
//! a bare count (design/cloud.md, "Anything skipped is said, by name").

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

/// Most skipped paths a summary lists; the counts cover the rest.
pub(super) const LISTED: usize = 200;

/// Most ignored paths named (they are collapsed to the top folder, but a project can have many);
/// the `ignored` count covers the rest, so they never crowd out a secret in [`LISTED`].
pub(super) const IGNORED_LISTED: usize = 50;

/// Why a path was left out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Why {
    /// A `.env*` file.
    EnvFile,
    /// A private key or certificate store (`id_rsa*`, `*.pem`, `*.key`, ...).
    KeyFile,
    /// A folder of keys and logins ([`credential`]: `.ssh`, `.aws`, `.config/gh`, ...).
    CredentialFolder,
    /// A file of tokens or passwords ([`credential`]: `.netrc`,
    /// `.cargo/credentials.toml`, ...; [`secret_at`]: a registry file with a token).
    CredentialFile,
    SymlinkInside,
    SymlinkOutside,
    /// A symlink to nothing.
    SymlinkBroken,
    /// A symlink into a repository folder (`.git` under any spelling).
    SymlinkIntoRepository,
    /// A symlink the machine's daemon is too old to make or read.
    SymlinkUnsupported,
    /// A symlink whose path the other side holds something else at.
    SymlinkTaken,
    /// A socket, FIFO or device.
    Special,
    NameTooLong,
    NameControl,
    NameNotUtf8,
    /// A dependency or build folder the project rebuilds on the machine.
    Heavy,
    /// A path the folder's `.gitignore` (or git's other ignore rules) names; it
    /// stays on this Mac.
    Ignored,
    /// The name of the sync record itself.
    Reserved,
    /// A pull's merge with conflict markers, kept on this Mac.
    ConflictMerge,
    /// A linked worktree's `.git` file inside a folder copied outside git: it names a folder of
    /// this Mac.
    NestedRepository,
}

impl Why {
    /// The category, a stable code the App may group by.
    pub(super) fn kind(self) -> &'static str {
        match self {
            Self::EnvFile | Self::KeyFile | Self::CredentialFolder | Self::CredentialFile => {
                "secret"
            }
            Self::SymlinkInside
            | Self::SymlinkOutside
            | Self::SymlinkBroken
            | Self::SymlinkIntoRepository
            | Self::SymlinkUnsupported
            | Self::SymlinkTaken => "symlink",
            Self::Special => "special",
            Self::NameTooLong | Self::NameControl | Self::NameNotUtf8 => "name",
            Self::Heavy => "heavy",
            Self::Ignored => "ignored",
            Self::Reserved | Self::ConflictMerge => "reserved",
            Self::NestedRepository => "repository",
        }
    }

    /// The reason in plain words.
    pub(super) fn text(self) -> &'static str {
        match self {
            Self::EnvFile => "secret: .env files are shared only on purpose",
            Self::KeyFile => "secret: key files are shared only on purpose",
            Self::CredentialFolder => "secret: credential folders are shared only on purpose",
            Self::CredentialFile => "secret: credential files are shared only on purpose",
            Self::SymlinkInside => "a symlink (to a place inside the folder)",
            Self::SymlinkOutside => "a symlink (to a place outside the folder)",
            Self::SymlinkBroken => "a symlink (to nothing)",
            Self::SymlinkIntoRepository => "a symlink (into the repository folder)",
            Self::SymlinkUnsupported => "a symlink (this Cloud machine is too old to make one)",
            Self::SymlinkTaken => "a symlink (something else is at its path on the other side)",
            Self::Special => "a socket, FIFO or device",
            Self::NameTooLong => "a name Linux can't hold (too long)",
            Self::NameControl => "a name Linux can't hold (control character)",
            Self::NameNotUtf8 => "a name Linux can't hold (not UTF-8)",
            Self::Heavy => "a heavy folder rebuilt on the machine",
            Self::Ignored => "ignored (by .gitignore; stays on this Mac)",
            Self::Reserved => "the name of the sync record",
            Self::ConflictMerge => "a sync conflict's merge, kept on this Mac",
            Self::NestedRepository => {
                "a linked worktree's .git file (it names a folder on this Mac)"
            }
        }
    }
}

/// The paths a push left out: every one counted, the first [`LISTED`] named.
#[derive(Debug)]
pub(super) struct Skips {
    /// The pushed folder (canonical): where a symlink points is judged
    /// against it.
    top: PathBuf,
    total: u64,
    counts: BTreeMap<&'static str, u64>,
    listed: Vec<(String, Why)>,
    /// How many [`Why::Ignored`] paths were named.
    ignored_named: usize,
}

impl Skips {
    pub(super) fn new(top: &Path) -> Self {
        Self {
            top: top.to_path_buf(),
            total: 0,
            counts: BTreeMap::new(),
            listed: Vec::new(),
            ignored_named: 0,
        }
    }

    /// `path` (relative to the folder; a folder ends in `/`) was left out.
    pub(super) fn note(&mut self, path: &str, why: Why) {
        self.total += 1;
        *self.counts.entry(why.kind()).or_default() += 1;
        if why == Why::Ignored {
            if self.ignored_named >= IGNORED_LISTED {
                return;
            }
            self.ignored_named += 1;
        }
        if self.listed.len() < LISTED {
            self.listed.push((path.to_string(), why));
        }
    }

    /// The entry at `path` (`relative` in the folder) is not a regular file
    /// whose name the machine can hold: noted with why.
    pub(super) fn note_entry(&mut self, relative: &str, path: &Path, meta: &std::fs::Metadata) {
        let why = if meta.file_type().is_symlink() {
            match std::fs::canonicalize(path) {
                Ok(target) if target.starts_with(&self.top) => Why::SymlinkInside,
                Ok(_) => Why::SymlinkOutside,
                Err(_) => Why::SymlinkBroken,
            }
        } else if !meta.file_type().is_file() {
            Why::Special
        } else {
            unholdable(relative)
        };
        self.note(relative, why);
    }

    /// The folder whose skips these are.
    pub(super) fn top(&self) -> &Path {
        &self.top
    }

    /// `count` more were left out without a name (`other`).
    pub(super) fn unnamed(&mut self, count: u64) {
        if count > 0 {
            self.total += count;
            *self.counts.entry("other").or_default() += count;
        }
    }

    /// `count` files of a copy past its limits stayed on this Mac after its first pass
    /// ([`super::size_cap`]): counted as `left_on_mac`, never named (there may be thousands).
    pub(super) fn left_on_mac(&mut self, count: u64) {
        if count > 0 {
            self.total += count;
            *self.counts.entry("left_on_mac").or_default() += count;
        }
    }

    pub(super) fn total(&self) -> u64 {
        self.total
    }

    /// `skipped_files` (`[{path, kind, why}]`, sorted by path) and
    /// `skipped_counts` (`{kind: N}`) of the summary.
    pub(super) fn json(&self) -> (Value, Value) {
        let mut listed = self.listed.clone();
        listed.sort_by_erased(|a, b| a.0.cmp(&b.0));
        let files: Vec<Value> = listed
            .iter()
            .map(|(path, why)| json!({"path": path, "kind": why.kind(), "why": why.text()}))
            .collect();
        (Value::Array(files), json!(self.counts))
    }
}

/// Why the machine cannot hold a file named `relative` (its name has a
/// control character, else it is too long).
pub(super) fn unholdable(relative: &str) -> Why {
    if relative.chars().any(char::is_control) { Why::NameControl } else { Why::NameTooLong }
}

/// Whether a file named `name` is a secret shared only on purpose: `.env*`,
/// SSH private keys, certificate stores and key files.
pub(super) fn secret(name: &str) -> Option<Why> {
    if name.starts_with(".env") {
        return Some(Why::EnvFile);
    }
    let bytes = name.as_bytes();
    let has_key_prefix = bytes.first().is_some_and(|&b| b == b'i' || b == b'I')
        && ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].iter().any(|prefix| {
            bytes
                .get(..prefix.len())
                .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
        });
    if has_key_prefix {
        return Some(Why::KeyFile);
    }
    let has_key_suffix =
        bytes.len().checked_sub(4).and_then(|start| bytes.get(start..)).is_some_and(|tail| {
            tail.first() == Some(&b'.')
                && [".pem", ".p12", ".pfx", ".key"]
                    .iter()
                    .any(|suffix| tail.eq_ignore_ascii_case(suffix.as_bytes()))
        });
    has_key_suffix.then_some(Why::KeyFile)
}

/// Why the untracked file at `relative` (under `top`) stays on this Mac
/// because it may hold a secret: [`secret`]'s names, plus everything the git
/// seed leaves out (`git_seed::secrets::reason`: `.netrc`, a registry file
/// with a token). One rule for a chat's copy and its seed, so a folder never
/// sends a secret on one path that the other keeps here.
pub(super) fn secret_at(top: &Path, relative: &str) -> Option<Why> {
    let name = relative.rsplit('/').next().unwrap_or(relative);
    if let Some(why) = secret(name) {
        return Some(why);
    }
    cmux_tui_git::git_seed::secrets::reason(top, relative.as_bytes()).map(|_| Why::CredentialFile)
}

/// Folders of keys and logins, as paths of one or more names, left out at
/// any depth (by case too). The same list, in the same order, as the App's
/// `AgentPaneCloudFolderRefusal.secretFolders`, which refuses home's as a
/// selected folder (a test reads that list and compares): one list for both.
/// A project's own `.cargo/` and `.docker/` stay here too.
pub(super) const CREDENTIAL_FOLDERS: &[&str] = &[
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

/// Files of tokens or passwords by name, anywhere. Home's own sit in home,
/// which the App refuses as a whole, so only a copy needs them by name.
const CREDENTIAL_NAMES: &[&str] =
    &[".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials", ".pgpass"];

/// Files of tokens by path (`.config/hub`: hub's GitHub token).
const CREDENTIAL_FILES: &[&str] = &[".config/hub"];

/// Compile-time ASCII first-byte bitmask of the final path component of every entry in `list`.
/// Lets the hot per-segment scan reject non-matching folder/file names in ~2 cycles with zero drift.
const fn last_segment_first_byte_mask(mut list: &[&str]) -> u128 {
    let mut mask = 0u128;
    while let Some((&entry, rest)) = list.split_first() {
        let mut bytes = entry.as_bytes();
        let mut seg_first: Option<u8> = None;
        let mut at_start = true;
        while let Some((&b, tail)) = bytes.split_first() {
            if b == b'/' {
                at_start = true;
                seg_first = None;
            } else if at_start {
                seg_first = Some(b);
                at_start = false;
            }
            bytes = tail;
        }
        if let Some(b) = seg_first {
            let low = b.to_ascii_lowercase();
            if low < 128 {
                mask |= 1u128 << low;
            }
        }
        list = rest;
    }
    mask
}

const CREDENTIAL_FOLDER_FIRST_MASK: u128 = last_segment_first_byte_mask(CREDENTIAL_FOLDERS);
const CREDENTIAL_NAME_FIRST_MASK: u128 = last_segment_first_byte_mask(CREDENTIAL_NAMES);
const CREDENTIAL_FILE_FIRST_MASK: u128 = last_segment_first_byte_mask(CREDENTIAL_FILES);

#[inline]
fn first_byte_in_mask(seg: &str, mask: u128) -> bool {
    match seg.as_bytes().first() {
        Some(&b) if b < 128 => (mask & (1u128 << b.to_ascii_lowercase())) != 0,
        _ => false,
    }
}

/// Whether the slash-delimited `prefix` ends with the slash-delimited `pattern`, ASCII
/// case-insensitively on full path components, with zero heap allocations.
#[inline]
fn path_ends_with_ci(prefix: &str, last_seg: &str, pattern: &str) -> bool {
    let Some((pat_parent, pat_last)) = pattern.rsplit_once('/') else {
        return last_seg.eq_ignore_ascii_case(pattern);
    };
    if !last_seg.eq_ignore_ascii_case(pat_last) {
        return false;
    }
    let Some((pre_parent, _)) = prefix.rsplit_once('/') else {
        return false;
    };
    let mut pat_parts = pat_parent.rsplit('/');
    let mut pre_parts = pre_parent.rsplit('/');
    for pat_seg in &mut pat_parts {
        let Some(pre_seg) = pre_parts.next() else {
            return false;
        };
        if !pre_seg.eq_ignore_ascii_case(pat_seg) {
            return false;
        }
    }
    true
}

/// Whether `relative` (a folder when `folder`) is, or is in, a folder of
/// keys and logins, or is a file of tokens or passwords: never copied
/// (gh's `hosts.yml`, Cargo's `credentials.toml`, `.netrc`, ...).
pub(super) fn credential(relative: &str, folder: bool) -> Option<Why> {
    let mut seg_start = 0usize;
    for (slash_idx, _) in relative.match_indices('/') {
        let seg = relative.get(seg_start..slash_idx).unwrap_or("");
        if first_byte_in_mask(seg, CREDENTIAL_FOLDER_FIRST_MASK) {
            let prefix = relative.get(..slash_idx).unwrap_or("");
            if CREDENTIAL_FOLDERS.iter().any(|path| path_ends_with_ci(prefix, seg, path)) {
                return Some(Why::CredentialFolder);
            }
        }
        seg_start = slash_idx.saturating_add(1);
    }
    let last = relative.get(seg_start..).unwrap_or("");
    if folder {
        return (first_byte_in_mask(last, CREDENTIAL_FOLDER_FIRST_MASK)
            && CREDENTIAL_FOLDERS.iter().any(|path| path_ends_with_ci(relative, last, path)))
        .then_some(Why::CredentialFolder);
    }
    let is_cred_name = first_byte_in_mask(last, CREDENTIAL_NAME_FIRST_MASK)
        && CREDENTIAL_NAMES.iter().any(|&name| last.eq_ignore_ascii_case(name));
    let is_cred_file = !is_cred_name
        && first_byte_in_mask(last, CREDENTIAL_FILE_FIRST_MASK)
        && CREDENTIAL_FILES.iter().any(|path| path_ends_with_ci(relative, last, path));
    (is_cred_name || is_cred_file).then_some(Why::CredentialFile)
}

/// The first of [`CREDENTIAL_FOLDERS`] that the canonical `folder` is in anywhere on this Mac
/// (`/Users/me/backup/.aws`), in any case: a copy of it would hold only the files inside, whose
/// own names say nothing. Mirrors the App's `AgentPaneCloudFolderRefusal.nestedSecretFolder`.
pub fn credential_folder_of(folder: &str) -> Option<&'static str> {
    let mut seg_start = 0usize;
    for (slash_idx, _) in folder.match_indices('/') {
        let seg = folder.get(seg_start..slash_idx).unwrap_or("");
        if first_byte_in_mask(seg, CREDENTIAL_FOLDER_FIRST_MASK) {
            let prefix = folder.get(..slash_idx).unwrap_or("");
            if let Some(matched) =
                CREDENTIAL_FOLDERS.iter().copied().find(|path| path_ends_with_ci(prefix, seg, path))
            {
                return Some(matched);
            }
        }
        seg_start = slash_idx.saturating_add(1);
    }
    let last = folder.get(seg_start..).unwrap_or("");
    if first_byte_in_mask(last, CREDENTIAL_FOLDER_FIRST_MASK) {
        CREDENTIAL_FOLDERS.iter().copied().find(|path| path_ends_with_ci(folder, last, path))
    } else {
        None
    }
}

/// Why an untracked file at `relative` (in its working copy) stays on this Mac as a credential, for the
/// seed's untracked files: the same rule a plain copy leaves files out by ([`credential`]).
pub fn credential_text(relative: &str) -> Option<&'static str> {
    credential(relative, false).map(Why::text)
}

/// Why the file at `relative` (under `top`) stays on this Mac as a secret, in words: the copy's
/// own rule ([`secret_at`], then [`credential`]), for a snapshot of the folder
/// (`seed/snapshot.rs`) that must leave out exactly what the copy does.
pub fn secret_text(top: &Path, relative: &str) -> Option<&'static str> {
    secret_at(top, relative).or_else(|| credential(relative, false)).map(Why::text)
}

/// The first of [`CREDENTIAL_FOLDERS`] under `home` that the canonical `folder` is in or holds, in any case:
/// a selected folder the App refuses too (`AgentPaneCloudFolderRefusal.secretFolder`), which
/// `cloud start-chat --from-folder` checks before any machine is made.
pub fn home_credential_folder(folder: &str, home: &str) -> Option<&'static str> {
    let home_trimmed = home.trim_end_matches('/');
    if within(home_trimmed, folder) {
        return CREDENTIAL_FOLDERS.first().copied();
    }
    if !within(folder, home_trimmed) {
        return None;
    }
    if folder.is_ascii() && home_trimmed.is_ascii() {
        let rel_folder = if home_trimmed.is_empty() {
            folder.strip_prefix('/').unwrap_or(folder)
        } else {
            folder.get(home_trimmed.len().saturating_add(1)..).unwrap_or("")
        };
        return CREDENTIAL_FOLDERS
            .iter()
            .copied()
            .find(|relative| within(relative, rel_folder) || within(rel_folder, relative));
    }
    CREDENTIAL_FOLDERS.iter().copied().find(|relative| {
        let secret = format!("{home_trimmed}/{relative}");
        within(&secret, folder) || within(folder, &secret)
    })
}

/// Whether `path` is `root` or inside it, by path components and in any case (this Mac's disk does
/// not tell `~/.SSH` from `~/.ssh`). The root `/` holds every path.
pub fn within(path: &str, root: &str) -> bool {
    let root_trimmed = root.trim_end_matches('/');
    if root_trimmed.is_empty() {
        return true;
    }
    if path.is_ascii() && root_trimmed.is_ascii() {
        let pb = path.as_bytes();
        let rb = root_trimmed.as_bytes();
        return pb.len() >= rb.len()
            && pb.get(..rb.len()).is_some_and(|head| head.eq_ignore_ascii_case(rb))
            && (pb.len() == rb.len() || pb.get(rb.len()) == Some(&b'/'));
    }
    let (root, path) = (root_trimmed.to_lowercase(), path.to_lowercase());
    path == root || path.strip_prefix(&root).is_some_and(|rest| rest.starts_with('/'))
}

/// Whether the folder `name` in `dir` is a dependency or build folder its
/// project rebuilds on the machine. The ambiguous names (`target`, `build`,
/// `dist`, `venv`, `Pods`) count only beside the file that makes them one.
pub(super) fn heavy(dir: &Path, name: &str) -> bool {
    heavy_by(name, |file| dir.join(file).is_file())
}

/// [`heavy`] for a folder that is not on this Mac: `has_file` says whether
/// the folder holding `name` has the file at that relative path (a sibling
/// such as `Cargo.toml`, or `venv/pyvenv.cfg`).
pub(super) fn heavy_by(name: &str, mut has_file: impl FnMut(&str) -> bool) -> bool {
    let mut beside = |files: &[&str]| files.iter().any(|file| has_file(file));
    match name {
        "node_modules" | ".venv" | "__pycache__" | ".next" | ".nuxt" | "DerivedData"
        | ".gradle" | ".tox" | ".mypy_cache" | ".pytest_cache" | ".cache" | ".turbo"
        | ".parcel-cache" => true,
        "venv" => beside(&["venv/pyvenv.cfg"]),
        "Pods" => beside(&["Podfile", "Podfile.lock"]),
        "target" => beside(&["Cargo.toml", "pom.xml"]),
        "build" => beside(&[
            "package.json",
            "build.gradle",
            "build.gradle.kts",
            "settings.gradle",
            "settings.gradle.kts",
            "setup.py",
            "pyproject.toml",
        ]),
        "dist" => beside(&["package.json", "setup.py", "pyproject.toml"]),
        _ => false,
    }
}

#[cfg(test)]
#[path = "skips_tests.rs"]
mod tests;

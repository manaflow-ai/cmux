//! What a capture or a candidate list reads from a repository: where its git
//! directories are, the index entries and HEAD (the observation a capture
//! re-verifies before it publishes), and the untracked and ignored paths.
//! Every read uses the read runner; nothing here writes.

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::record::SkipCode;
use crate::git_ops::GitOpError;
use crate::git_ops::Repository;
use crate::git_ops::run::GitFailure;
use cmux_json::JsonSet as _;

/// Listings larger than this cannot be trusted to be complete.
const MAX_LISTING_BYTES: usize = 64 * 1024 * 1024;
const MAX_SMALL_BYTES: usize = 64 * 1024;

/// A repository's canonical git directories.
pub struct Layout {
    pub git_dir: PathBuf,
    pub common_dir: PathBuf,
}

impl Layout {
    pub fn locate(repository: &Repository, operation: &'static str) -> Result<Self, GitOpError> {
        let arguments = ["rev-parse", "--path-format=absolute", "--git-common-dir", "--git-dir"];
        let output = repository
            .run(&arguments, MAX_SMALL_BYTES)
            .map_err(|failure| crate::git_ops::git_failed(operation, &failure))?;
        // A folder's name can have a line break: the answer is read as bytes.
        let Some((common, own)) = cmux_git::two_folders(&output.stdout) else {
            return Err(failed(operation, "git_failed", "git did not name its directories"));
        };
        let canonical = |path: PathBuf| {
            fs::canonicalize(path)
                .map_err(|error| failed(operation, "git_failed", error.to_string()))
        };
        Ok(Self { git_dir: canonical(own)?, common_dir: canonical(common)? })
    }
}

/// One stage-0 index entry.
#[derive(Debug, Clone)]
pub struct IndexEntry {
    pub mode: String,
    pub oid: String,
    pub path: Vec<u8>,
}

/// HEAD and the index as a capture saw them.
pub struct Observation {
    pub head: Option<String>,
    pub branch: Option<String>,
    pub entries: Vec<IndexEntry>,
    /// Changes when HEAD, the branch or any index entry, flag or stage does.
    pub fingerprint: String,
}

/// Reads HEAD and the index, refusing index modes a checkpoint cannot
/// round-trip with `unsupported_index`.
pub fn observe(
    repository: &Repository,
    operation: &'static str,
) -> Result<Observation, GitOpError> {
    let listing = listing(repository, &["ls-files", "-z", "-v", "-s"], operation)?;
    let mut entries = Vec::new();
    for record in records(&listing) {
        // `<tag> <mode> <oid> <stage>\t<path>`
        let Some(tab) = record.iter().position(|byte| *byte == b'\t') else { continue };
        let header = String::from_utf8_lossy(record.get(..tab).unwrap_or_default()).into_owned();
        let fields = header.split(' ').collect::<Vec<_>>();
        let [tag, mode, oid, stage] = fields.as_slice() else {
            return Err(failed(operation, "git_failed", "unexpected ls-files output"));
        };
        let path = record.get(tab.saturating_add(1)..).unwrap_or_default().to_vec();
        let mode_name = if *stage != "0" {
            Some("unresolved stages")
        } else if *tag == "S" {
            Some("skip-worktree (sparse checkout)")
        } else if tag.chars().all(|letter| letter.is_ascii_lowercase()) {
            Some("assume-unchanged")
        } else {
            None
        };
        if let Some(mode_name) = mode_name {
            return Err(unsupported(operation, mode_name, Some(&path)));
        }
        entries.push(IndexEntry { mode: (*mode).to_string(), oid: (*oid).to_string(), path });
    }
    let shared = repository
        .run(&["rev-parse", "--shared-index-path"], MAX_SMALL_BYTES)
        .map_err(|failure| crate::git_ops::git_failed(operation, &failure))?;
    if !String::from_utf8_lossy(&shared.stdout).trim().is_empty() {
        return Err(unsupported(operation, "split index", None));
    }
    let sparse = repository.run(&["config", "--bool", "--get", "core.sparseCheckout"], 64);
    if sparse.is_ok_and(|output| String::from_utf8_lossy(&output.stdout).trim() == "true") {
        return Err(unsupported(operation, "sparse checkout", None));
    }
    if let Some(path) = intent_to_add(repository, operation)? {
        return Err(unsupported(operation, "intent-to-add", Some(&path)));
    }
    let head = repository.commit("HEAD");
    let branch = repository
        .run(&["symbolic-ref", "--quiet", "HEAD"], MAX_SMALL_BYTES)
        .ok()
        .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_string())
        .and_then(|name| name.strip_prefix("refs/heads/").map(str::to_string));
    let mut hasher = Sha256::new();
    hasher.update(head.as_deref().unwrap_or("unborn").as_bytes());
    hasher.update([0]);
    hasher.update(branch.as_deref().unwrap_or("detached").as_bytes());
    hasher.update([0]);
    hasher.update(&listing);
    let fingerprint = super::store::hex(&hasher.finalize());
    Ok(Observation { head, branch, entries, fingerprint })
}

/// The first intent-to-add path: `git status` shows one as `.A`.
fn intent_to_add(
    repository: &Repository,
    operation: &'static str,
) -> Result<Option<Vec<u8>>, GitOpError> {
    let arguments = [
        "status",
        "--porcelain=v2",
        "-z",
        "--untracked-files=no",
        "--ignore-submodules=all",
        "--no-renames",
    ];
    let output = listing(repository, &arguments, operation)?;
    for record in records(&output) {
        // `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>`; renames are off.
        if record.starts_with(b"1 ") && record.get(2..4) == Some(b".A".as_slice()) {
            let path = record.splitn(9, |byte| *byte == b' ').nth(8).unwrap_or_default();
            return Ok(Some(path.to_vec()));
        }
    }
    Ok(None)
}

/// What an untracked path is on disk.
#[derive(Debug, Clone)]
pub enum Kind {
    File {
        size: u64,
        executable: bool,
        modified: Option<std::time::SystemTime>,
    },
    Symlink {
        target: Vec<u8>,
    },
    /// A folder git does not descend: a nested repository.
    Folder,
    Other,
}

#[derive(Debug, Clone)]
pub struct Untracked {
    pub path: Vec<u8>,
    pub kind: Kind,
}

impl Untracked {
    pub fn size(&self) -> u64 {
        match &self.kind {
            Kind::File { size, .. } => *size,
            Kind::Symlink { target } => target.len() as u64,
            Kind::Folder | Kind::Other => 0,
        }
    }

    /// Why this untracked path cannot be selected, or `None` when eligible.
    pub fn ineligible(&self, max_file_bytes: u32) -> Option<SkipCode> {
        match self.kind {
            Kind::Folder => Some(SkipCode::NestedRepository),
            Kind::Other => Some(SkipCode::UnsupportedType),
            _ if credential(&self.path) => Some(SkipCode::Credential),
            _ if self.size() > u64::from(max_file_bytes) => Some(SkipCode::OverLimit),
            _ => None,
        }
    }
}

/// Untracked, nonignored paths in path order. A nested repository is one
/// entry ending with `/`. None in the home folder's repository, whose
/// untracked files are the whole home folder (`cmux_git::home`).
pub fn untracked(
    repository: &Repository,
    operation: &'static str,
) -> Result<Vec<Untracked>, GitOpError> {
    if !repository.lists_untracked() {
        return Ok(Vec::new());
    }
    let arguments = ["ls-files", "-z", "--others", "--exclude-standard"];
    let output = listing(repository, &arguments, operation)?;
    let mut paths = records(&output).map(<[u8]>::to_vec).collect::<Vec<_>>();
    paths.sort();
    Ok(paths
        .into_iter()
        .map(|path| {
            let kind = if path.ends_with(b"/") {
                Kind::Folder
            } else {
                inspect(&repository.root, &path).ok().flatten().unwrap_or(Kind::Other)
            };
            Untracked { path, kind }
        })
        .collect())
}

/// Ignored paths, an ignored folder as one entry ending with `/`. None in
/// the home folder's repository: the listing walks every folder that is not
/// ignored to find them (`cmux_git::home`).
pub fn ignored(
    repository: &Repository,
    operation: &'static str,
) -> Result<Vec<Vec<u8>>, GitOpError> {
    if !repository.lists_untracked() {
        return Ok(Vec::new());
    }
    let arguments =
        ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"];
    let output = listing(repository, &arguments, operation)?;
    let mut paths = records(&output).map(<[u8]>::to_vec).collect::<Vec<_>>();
    paths.sort();
    Ok(paths)
}

/// What `relative` is on disk without following it, `None` when it is
/// absent, or the error that kept it from being read.
pub fn inspect(root: &Path, relative: &[u8]) -> io::Result<Option<Kind>> {
    let path = join(root, relative);
    let metadata = match fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let file_type = metadata.file_type();
    Ok(Some(if file_type.is_symlink() {
        Kind::Symlink { target: link_target(&path)? }
    } else if file_type.is_file() {
        let modified = metadata.modified().ok();
        Kind::File { size: metadata.len(), executable: executable(&metadata), modified }
    } else if file_type.is_dir() {
        Kind::Folder
    } else {
        Kind::Other
    }))
}

/// Whether a leading folder of `relative` is not a real folder (a symlink, a
/// file or nothing): git then treats the path as deleted. `folders` caches
/// the folders already seen to be real.
pub fn behind_a_link(root: &Path, relative: &[u8], folders: &mut HashSet<Vec<u8>>) -> bool {
    let mut end = 0usize;
    while let Some(offset) =
        relative.get(end..).and_then(|rest| rest.iter().position(|byte| *byte == b'/'))
    {
        end = end.saturating_add(offset);
        let prefix = relative.get(..end).unwrap_or_default();
        if !folders.contains(prefix) {
            let real = fs::symlink_metadata(join(root, prefix))
                .is_ok_and(|metadata| metadata.file_type().is_dir());
            if !real {
                return true;
            }
            folders.insert(prefix.to_vec());
        }
        end = end.saturating_add(1);
    }
    false
}

/// Credential file names an untracked file is never stored under.
const CREDENTIAL_NAMES: [&str; 8] = [
    ".env",
    ".netrc",
    ".pgpass",
    ".git-credentials",
    ".npmrc",
    ".pypirc",
    "credentials",
    ".htpasswd",
];
/// SSH private keys, and any variant of their names but the public half.
const KEY_PREFIXES: [&str; 4] = ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"];
const CREDENTIAL_SUFFIXES: [&str; 6] = [".pem", ".key", ".p12", ".pfx", ".jks", ".keystore"];

#[inline]
fn starts_with_ignore_ascii_case(haystack: &[u8], prefix: &[u8]) -> bool {
    haystack.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

#[inline]
fn ends_with_ignore_ascii_case(haystack: &[u8], suffix: &[u8]) -> bool {
    haystack
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| haystack.get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}

/// Whether an untracked path is a credential file that is never stored.
pub fn credential(path: &[u8]) -> bool {
    let name = match path.iter().rposition(|&b| b == b'/') {
        Some(pos) => path.get(pos.saturating_add(1)..).unwrap_or_default(),
        None => path,
    };
    if CREDENTIAL_NAMES.iter().any(|exact| name.eq_ignore_ascii_case(exact.as_bytes())) {
        return true;
    }
    if starts_with_ignore_ascii_case(name, b".env.") {
        let template = [".example", ".sample", ".template"]
            .iter()
            .any(|end| ends_with_ignore_ascii_case(name, end.as_bytes()));
        if !template {
            return true;
        }
    }
    if KEY_PREFIXES.iter().any(|prefix| starts_with_ignore_ascii_case(name, prefix.as_bytes()))
        && !ends_with_ignore_ascii_case(name, b".pub")
    {
        return true;
    }
    CREDENTIAL_SUFFIXES.iter().any(|suffix| ends_with_ignore_ascii_case(name, suffix.as_bytes()))
}

pub fn join(root: &Path, relative: &[u8]) -> PathBuf {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        root.join(std::ffi::OsStr::from_bytes(relative))
    }
    #[cfg(not(unix))]
    {
        root.join(String::from_utf8_lossy(relative).as_ref())
    }
}

pub fn link_target(path: &Path) -> io::Result<Vec<u8>> {
    let target = fs::read_link(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Ok(target.as_os_str().as_bytes().to_vec())
    }
    #[cfg(not(unix))]
    {
        Ok(target.to_string_lossy().replace('\\', "/").into_bytes())
    }
}

pub fn executable(metadata: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        false
    }
}

/// NUL-terminated records.
pub fn records(output: &[u8]) -> impl Iterator<Item = &[u8]> {
    output.split(|byte| *byte == 0).filter(|record| !record.is_empty())
}

fn listing(
    repository: &Repository,
    arguments: &[&str],
    operation: &'static str,
) -> Result<Vec<u8>, GitOpError> {
    match repository.run(arguments, MAX_LISTING_BYTES) {
        Ok(output) if output.truncated => Err(failed(
            operation,
            "budget_exceeded",
            "the repository listing is too large to capture safely",
        )),
        Ok(output) => Ok(output.stdout),
        Err(failure) => Err(crate::git_ops::git_failed(operation, &failure)),
    }
}

/// `operation.failed` with the machine `reason` and the explanation in
/// `extra.message`, beside the object `extra` fields (or none: `Null`).
pub fn refused(
    operation: &str,
    reason: &str,
    message: impl Into<String>,
    extra: Value,
) -> GitOpError {
    let mut extra = match extra {
        Value::Object(fields) => fields,
        _ => serde_json::Map::new(),
    };
    extra.insert("message".into(), Value::String(message.into()));
    GitOpError::operation_failed(operation, reason, Value::Object(extra))
}

pub fn failed(operation: &'static str, reason: &str, message: impl Into<String>) -> GitOpError {
    refused(operation, reason, message, Value::Null)
}

/// Rewrites a shared git refusal that carries its reason in `extra.code`
/// (target, repository and git failures) into the checkpoint shape.
pub fn normalized(error: GitOpError) -> GitOpError {
    let GitOpError::OperationFailed { operation, reason, mut extra } = error else {
        return error;
    };
    let Some(code) = extra.get("code").and_then(Value::as_str).map(str::to_owned) else {
        return GitOpError::OperationFailed { operation, reason, extra };
    };
    if let Some(fields) = extra.as_object_mut() {
        fields.remove("code");
    }
    let message = if reason.is_empty() { code.clone() } else { reason };
    refused(&operation, &code, message, extra)
}

fn unsupported(operation: &'static str, mode: &str, path: Option<&[u8]>) -> GitOpError {
    let mut extra = json!({"mode":mode});
    if let Some(path) = path {
        extra.set("path", json!(String::from_utf8_lossy(path)));
    }
    let message = format!("the index uses {mode}, which a checkpoint cannot round-trip yet");
    refused(operation, "unsupported_index", message, extra)
}

/// A git failure as a capture refusal.
pub fn git(operation: &'static str, failure: &GitFailure) -> GitOpError {
    crate::git_ops::git_failed(operation, failure)
}

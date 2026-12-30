//! `git.diff`: one scope's changed files, with line counts and, on request,
//! each file's patch cut to a byte budget.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::Read;
use std::path::{Component, Path};

use base64::Engine as _;
use cmux_git::diff::{Comparison, ScopeError, diff_args, untracked_args};
use cmux_git::run::{GitOutput, GitWindow};
use serde_json::{Map, Value, json};

use super::work_tree_entry::Tree;
use super::{Repository, clamp, git_failed, parse};
use crate::git_ops::GitOpError;
use crate::wire_decimal::WireDecimal;
use cmux_json::JsonSet as _;

const OPERATION: &str = "git.diff";
const MAX_LISTING_BYTES: usize = 8 * 1024 * 1024;
/// git output read per patch run.
const MAX_PATCH_OUTPUT_BYTES: usize = 16 * 1024 * 1024;
/// Patch bytes in one reply, across its files; past it, files are marked
/// `patch_truncated` without a patch.
const MAX_REPLY_PATCH_BYTES: usize = 8 * 1024 * 1024;
/// Paths per patch run, so a long file list never exceeds the argument limit.
const PATCH_BATCH: usize = 256;
/// git's own test for a binary file: a NUL in the first 8000 bytes.
const BINARY_PROBE_BYTES: usize = 8000;
/// Untracked text one request reads to count lines, across its files in path
/// order. A file past what is left is probed for binary but not read: its lines
/// count none and it is tallied in `untracked_uncounted`. A work tree full of
/// untracked dumps (a 70 MB JSON, a dSYM's YAML) otherwise read 445 MB on each
/// Session Info open and showed "+5975452" as its Changes (Leo, 2026-11-29).
const MAX_UNTRACKED_COUNT_BYTES: u64 = 16 * 1024 * 1024;
/// Base64 keeps arbitrary UTF-8 boundaries intact across bounded replies.
const PATCH_PAGE_BYTES: usize = 512 * 1024;

#[derive(Debug)]
struct ChangedFile {
    path: String,
    previous_path: Option<String>,
    status: &'static str,
    additions: u64,
    deletions: u64,
    binary: bool,
    /// An untracked text file past the request's line-count budget.
    uncounted: bool,
    patch: Option<String>,
    blob_fingerprint: Option<String>,
    patch_truncated: bool,
}

impl ChangedFile {
    fn new(path: String, status: &'static str) -> Self {
        Self {
            path,
            previous_path: None,
            status,
            additions: 0,
            deletions: 0,
            binary: false,
            uncounted: false,
            patch: None,
            blob_fingerprint: None,
            patch_truncated: false,
        }
    }

    fn has_patch(&self) -> bool {
        self.status != "untracked" && !self.binary
    }

    fn to_json(&self) -> Value {
        let mut value = json!({
            "path":self.path,
            "status":self.status,
            "additions":clamp(self.additions),
            "deletions":clamp(self.deletions),
        });
        if let Some(previous_path) = &self.previous_path {
            value.set("previous_path", json!(previous_path));
        }
        if self.binary {
            value.set("binary", json!(true));
        }
        if let Some(patch) = &self.patch {
            value.set("patch", json!(patch));
        }
        if let Some(fingerprint) = &self.blob_fingerprint {
            value.set("blob_fingerprint", json!(fingerprint));
        }
        if self.patch_truncated {
            value.set("patch_truncated", json!(true));
        }
        value
    }
}

/// Stable request identity, independent of the current HEAD/tree. The revision
/// separately identifies immutable bytes. No caller supplies a cache key.
fn capture_key(
    repository: &Repository,
    fields: &Map<String, Value>,
    operation: &'static str,
) -> Result<String, GitOpError> {
    let scope = (operation == OPERATION)
        .then(|| fields.get("scope").and_then(Value::as_str).unwrap_or("uncommitted"));
    let paths = pathspecs(fields)?;
    let ctx = limit(fields, "context_lines", 3).min(MAX_CONTEXT_LINES);
    Ok(serde_json::to_string(&(
        &repository.root,
        operation,
        &paths,
        ctx,
        scope,
        fields.get("from"),
        fields.get("to"),
        fields.get("base"),
        fields.get("head"),
    ))
    .unwrap_or_default())
}

fn page_offset(fields: &Map<String, Value>) -> Result<Option<u64>, GitOpError> {
    fields
        .get("patch_offset")
        .map(|value| {
            serde_json::from_value::<WireDecimal>(value.clone()).map(WireDecimal::get).map_err(
                |_| {
                    GitOpError::validation_invalid(
                        Some("patch_offset"),
                        "patch_offset must be an unsigned decimal string",
                    )
                },
            )
        })
        .transpose()
}

/// Serve a continuation before rebuilding a live comparison. Unrelated
/// working-tree changes must not invalidate an already-issued page cursor.
pub fn continuation(
    repository: &Repository,
    fields: &Map<String, Value>,
    operation: &'static str,
) -> Result<Option<Value>, GitOpError> {
    let Some(offset) = page_offset(fields)?.filter(|offset| *offset > 0) else {
        return Ok(None);
    };
    if fields.get("include_patch").and_then(Value::as_bool) != Some(true)
        || pathspecs(fields)?.len() != 1
    {
        return Err(GitOpError::validation_invalid(
            Some("patch_offset"),
            "a patch page requires include_patch and exactly one file path",
        ));
    }
    let revision = fields.get("patch_revision").and_then(Value::as_str).ok_or_else(|| {
        GitOpError::validation_invalid(
            Some("patch_revision"),
            "continuing a patch requires the first page's revision",
        )
    })?;
    let key = capture_key(repository, fields, operation)?;
    let Some((window, mut metadata)) = super::diff_pages::get(&key, revision) else {
        return Err(GitOpError::operation_failed(
            operation,
            "the patch capture expired; restart at offset zero",
            json!({"code":"patch_expired"}),
        ));
    };
    let bytes = window.read(offset, PATCH_PAGE_BYTES).map_err(|_| {
        GitOpError::operation_failed(
            operation,
            "could not read the captured patch",
            json!({"code":"patch_read_failed"}),
        )
    })?;
    metadata.set("patch_page", page_value(&window, revision, offset, bytes)?);
    Ok(Some(metadata))
}

pub fn read(repository: &Repository, fields: &Map<String, Value>) -> Result<Value, GitOpError> {
    let scope = fields.get("scope").and_then(Value::as_str).unwrap_or("uncommitted");
    pathspecs(fields)?;
    if let Some(value) = continuation(repository, fields, OPERATION)? {
        return Ok(value);
    }
    let comparison = match scope {
        "commits" => commits(repository, fields)?,
        "branch" if fields.get("base").and_then(Value::as_str).is_some() => {
            branch_base(repository, fields)?
        }
        scope => comparison(repository, scope)?,
    };
    report(repository, &comparison, OPERATION, fields, json!({"scope":scope}))
}

/// The commits scope: `head` against its merge base with `base`, both full
/// commit ids the repository already has (a pull request's head and base, read
/// with no fetch). A missing one is `commit_missing`, so the caller reads the
/// diff elsewhere.
fn commits(repository: &Repository, fields: &Map<String, Value>) -> Result<Comparison, GitOpError> {
    let field = |name: &'static str| {
        fields.get(name).and_then(Value::as_str).ok_or_else(|| {
            GitOpError::validation_invalid(Some(name), "the commits scope needs base and head")
        })
    };
    let (base, head) = (field("base")?, field("head")?);
    cmux_git::diff::commits(repository, base, head).map_err(|error| match error {
        ScopeError::MissingCommit { commit } => GitOpError::operation_failed(
            OPERATION,
            format!("the repository has no commit {commit}"),
            json!({"code":"commit_missing","commit":commit}),
        ),
        ScopeError::NoMergeBase { .. } => GitOpError::operation_failed(
            OPERATION,
            format!("{base} and {head} have no common commit"),
            json!({"code":"no_merge_base","base":base}),
        ),
        ScopeError::Git(failure) => git_failed(OPERATION, &failure),
        other => GitOpError::validation_invalid(Some("scope"), other.to_string()),
    })
}

/// One tree against another.
pub fn between(
    repository: &Repository,
    from: String,
    to: String,
    fields: &Map<String, Value>,
    operation: &'static str,
    complete: bool,
) -> Result<Value, GitOpError> {
    let comparison = cmux_git::diff::between(repository, from, to);
    let mut metadata = json!({"from":fields.get("from"), "complete":complete});
    if let Some(to) = fields.get("to") {
        metadata.set("to", to.clone());
    }
    report(repository, &comparison, operation, fields, metadata)
}

/// The most unchanged lines a patch carries around each change.
const MAX_CONTEXT_LINES: usize = 1_000_000;

/// How much of each file's patch a reply carries.
#[derive(Clone, Copy)]
struct PatchLimits {
    max_patch_bytes: usize,
    context_lines: usize,
}

/// The changed files a comparison finds, with counts and bounded patches.
fn report(
    repository: &Repository,
    comparison: &Comparison,
    operation: &'static str,
    fields: &Map<String, Value>,
    metadata: Value,
) -> Result<Value, GitOpError> {
    let include_patch = fields.get("include_patch").and_then(Value::as_bool).unwrap_or(false);
    let max_patch_bytes = limit(fields, "max_patch_bytes", 262_144);
    let max_files = limit(fields, "max_files", 500);
    // Unchanged lines around each change; enough for a whole file lets the
    // changes view show more lines (cx-ncc.85).
    let context_lines = limit(fields, "context_lines", 3).min(MAX_CONTEXT_LINES);
    let paths = pathspecs(fields)?;
    let page_offset = page_offset(fields)?;
    if page_offset.is_some() && (!include_patch || paths.len() != 1) {
        return Err(GitOpError::validation_invalid(
            Some("patch_offset"),
            "a patch page requires include_patch and exactly one file path",
        ));
    }
    let page_key = capture_key(repository, fields, operation)?;
    if let Some(value) = continuation(repository, fields, operation)? {
        return Ok(value);
    }

    let mut files = tracked(repository, comparison, operation, &paths)?;
    let mut untracked_uncounted = 0_u64;
    // The home folder's repository lists its tracked changes only: its
    // untracked files are the whole home folder (`cmux_git::home`).
    if comparison.untracked && repository.lists_untracked() {
        let listing = git(repository, operation, &untracked_args(&paths), MAX_LISTING_BYTES)?;
        let mut names = parse::file_list(&listing.stdout);
        if listing.truncated {
            // The last name may be cut short.
            names.pop();
        }
        // One set of open folders for the listing: its names are in order.
        let mut tree = Tree::open(&repository.root);
        let mut budget = MAX_UNTRACKED_COUNT_BYTES;
        for name in names {
            let file = untracked(tree.as_mut(), name, &mut budget);
            untracked_uncounted = untracked_uncounted.saturating_add(u64::from(file.uncounted));
            files.push(file);
        }
    }
    files.sort_by(|left, right| left.path.cmp(&right.path));
    let additions = files.iter().map(|file| file.additions).sum::<u64>();
    let deletions = files.iter().map(|file| file.deletions).sum::<u64>();
    let total_files = files.len();
    if let Some(after_path) = fields.get("after_path").and_then(Value::as_str) {
        files.retain(|file| file.path.as_str() > after_path);
    }
    let page_files = files.len();
    // The commit preview uses this warning before staging all untracked files.
    // Count only this page's omissions: every one is available via next_path.
    let untracked_skipped =
        files.iter().skip(max_files).filter(|file| file.status == "untracked").count();
    files.truncate(max_files);
    let files_omitted = page_files.saturating_sub(files.len());
    let wants_patch = include_patch && page_offset.is_none() && comparison.revisions.is_some();
    if wants_patch && files.iter().any(|file| file.status != "untracked") {
        let batches = if files_omitted == 0 && !fields.contains_key("after_path") {
            // Every file is returned: the request's own paths select them.
            vec![paths.clone()]
        } else {
            returned_paths(&files).chunks(PATCH_BATCH).map(<[String]>::to_vec).collect()
        };
        let limits = PatchLimits { max_patch_bytes, context_lines };
        attach_patches(repository, comparison, operation, &batches, &mut files, limits)?;
    }

    let mut value = json!({
        "root":repository.root.to_string_lossy(),
        "files":files.iter().map(ChangedFile::to_json).collect::<Vec<_>>(),
        "additions":clamp(additions),
        "deletions":clamp(deletions),
        "total_files":clamp(total_files as u64),
        "files_omitted":clamp(files_omitted as u64),
    });
    if let Some(head) = &comparison.head {
        value.set("head", json!(head));
    }
    if let Some(base) = &comparison.base {
        value.set("base", json!(base));
    }
    if untracked_skipped > 0 {
        value.set("untracked_skipped", json!(clamp(untracked_skipped as u64)));
    }
    if untracked_uncounted > 0 {
        value.set("untracked_uncounted", json!(clamp(untracked_uncounted)));
    }
    if files_omitted > 0
        && let Some(last) = files.last()
    {
        value.set("next_path", json!(last.path));
    }
    if let Some(extra) = metadata.as_object()
        && let Some(object) = value.as_object_mut()
    {
        object.extend(extra.clone());
    }
    if let Some(offset) = page_offset {
        let file = match files.as_slice() {
            [file] if paths.first() == Some(&file.path) && file.has_patch() => file,
            _ => {
                return Err(GitOpError::validation_invalid(
                    Some("paths"),
                    "a patch page requires one changed text file",
                ));
            }
        };
        let (page, revision) = patch_page(
            repository,
            comparison,
            operation,
            file,
            context_lines,
            offset,
            fields,
            &value,
        )?;
        super::diff_pages::put(page_key, revision, value.clone());
        value.set("patch_page", page);
    }
    Ok(value)
}

#[allow(clippy::too_many_arguments)]
fn patch_page(
    repository: &Repository,
    comparison: &Comparison,
    operation: &'static str,
    file: &ChangedFile,
    context_lines: usize,
    offset: u64,
    fields: &Map<String, Value>,
    metadata: &Value,
) -> Result<(Value, super::diff_pages::Capture), GitOpError> {
    let paths = returned_paths(std::slice::from_ref(file));
    let unified = format!("--unified={context_lines}");
    let arguments = diff_args(comparison, &["--patch", "--full-index", &unified], &paths);
    let output = repository
        .run_window(&arguments, offset, PATCH_PAGE_BYTES)
        .map_err(|failure| git_failed(operation, &failure))?;
    let Some(window) = output.window else {
        return Err(GitOpError::operation_failed(
            operation,
            "could not read the patch page",
            json!({"code":"patch_read_failed"}),
        ));
    };
    let revision = page_revision(&window, metadata);
    if fields
        .get("patch_revision")
        .and_then(Value::as_str)
        .is_some_and(|expected| expected != revision)
    {
        return Err(GitOpError::operation_failed(
            operation,
            "the file changed while its patch was loading",
            json!({"code":"repository_changed"}),
        ));
    }
    if offset > window.total_bytes {
        return Err(GitOpError::validation_invalid(
            Some("patch_offset"),
            "patch_offset is past the end of the patch",
        ));
    }
    let page = page_value(&window, &revision, offset, output.stdout)?;
    Ok((page, super::diff_pages::Capture { revision, window }))
}

/// A page revision names the captured patch bytes and the listing returned
/// with page zero together. Continuations replay that listing, so a later
/// page zero with the same bytes but a different listing (say `complete`
/// changed) is a different revision and can never lend its listing to an
/// earlier reader's continuation, or the reverse.
struct Sha256BufWriter {
    hasher: sha2::Sha256,
    buf: [u8; 512],
    len: usize,
}

impl Sha256BufWriter {
    fn new(hasher: sha2::Sha256) -> Self {
        Self { hasher, buf: [0u8; 512], len: 0 }
    }

    fn finish(mut self) -> [u8; 32] {
        use sha2::Digest as _;
        if let Some(filled) = self.buf.get(..self.len) {
            self.hasher.update(filled);
        }
        self.hasher.finalize().into()
    }
}

impl std::io::Write for Sha256BufWriter {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        use sha2::Digest as _;
        if self.len.saturating_add(bytes.len()) > self.buf.len() {
            if let Some(filled) = self.buf.get(..self.len) {
                self.hasher.update(filled);
            }
            self.len = 0;
            if bytes.len() >= self.buf.len() {
                self.hasher.update(bytes);
                return Ok(bytes.len());
            }
        }
        let end = self.len.saturating_add(bytes.len());
        if let Some(dst) = self.buf.get_mut(self.len..end) {
            dst.copy_from_slice(bytes);
            self.len = end;
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn page_revision(window: &GitWindow, metadata: &Value) -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    hash.update(window.sha256.as_bytes());
    hash.update([0]);
    let mut writer = Sha256BufWriter::new(hash);
    let _ = serde_json::to_writer(&mut writer, metadata);
    let digest = writer.finish();
    crate::hex_lower(&digest)
}

fn page_value(
    window: &GitWindow,
    revision: &str,
    offset: u64,
    bytes: Vec<u8>,
) -> Result<Value, GitOpError> {
    if offset > window.total_bytes {
        return Err(GitOpError::validation_invalid(
            Some("patch_offset"),
            "patch_offset is past the end of the patch",
        ));
    }
    let next = offset.saturating_add(bytes.len() as u64);
    Ok(json!({
        "offset": WireDecimal::new(offset),
        "next_offset": WireDecimal::new(next),
        "total_bytes": WireDecimal::new(window.total_bytes),
        "revision": revision,
        "data_base64": base64::engine::general_purpose::STANDARD.encode(bytes),
        "complete": next == window.total_bytes,
    }))
}

/// `branch` scope against an explicit `base` ref (e.g. from the remote diff branch picker).
fn branch_base(
    repository: &Repository,
    fields: &Map<String, Value>,
) -> Result<Comparison, GitOpError> {
    let base = fields
        .get("base")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| {
            !value.is_empty()
                && !value.starts_with('-')
                && !value.bytes().any(|b| b <= 0x20 || b == 0x7f)
        })
        .ok_or_else(|| {
            GitOpError::validation_invalid(Some("base"), "base must be a valid git ref name")
        })?;
    cmux_git::diff::branch_with_base(repository, base).map_err(|error| match error {
        ScopeError::NoMergeBase { base } => GitOpError::operation_failed(
            OPERATION,
            format!("HEAD and {base} have no common commit"),
            json!({"code":"no_merge_base","base":base}),
        ),
        ScopeError::Git(failure) => git_failed(OPERATION, &failure),
        other => GitOpError::validation_invalid(Some("base"), other.to_string()),
    })
}

/// A scope's comparison, with `git.diff`'s errors.
fn comparison(repository: &Repository, scope: &str) -> Result<Comparison, GitOpError> {
    cmux_git::diff::comparison(repository, scope).map_err(|error| match error {
        ScopeError::UnknownScope(other) => {
            GitOpError::validation_invalid(Some("scope"), format!("unknown scope {other:?}"))
        }
        ScopeError::NoBaseBranch => GitOpError::operation_failed(
            OPERATION,
            "no base branch: origin's default branch, main and master are all missing",
            json!({"code":"no_base_branch"}),
        ),
        ScopeError::NoMergeBase { base } => GitOpError::operation_failed(
            OPERATION,
            format!("HEAD and {base} have no common commit"),
            json!({"code":"no_merge_base","base":base}),
        ),
        ScopeError::MissingCommit { commit } => GitOpError::operation_failed(
            OPERATION,
            format!("the repository has no commit {commit}"),
            json!({"code":"commit_missing","commit":commit}),
        ),
        ScopeError::Git(failure) => git_failed(OPERATION, &failure),
    })
}

/// The tracked files the comparison changes, with their counts.
fn tracked(
    repository: &Repository,
    comparison: &Comparison,
    operation: &'static str,
    paths: &[String],
) -> Result<Vec<ChangedFile>, GitOpError> {
    if comparison.revisions.is_none() {
        return Ok(Vec::new());
    }
    let statuses =
        listing(repository, operation, &diff_args(comparison, &["--name-status", "-z"], paths))?;
    let counts =
        listing(repository, operation, &diff_args(comparison, &["--numstat", "-z"], paths))?;
    let counts = parse::numstat(&counts.stdout);
    // An unmerged path is listed once per side; keep its first entry.
    let mut seen = HashSet::new();
    Ok(parse::name_status(&statuses.stdout)
        .into_iter()
        .filter(|entry| seen.insert(entry.path.clone()))
        .map(|entry| {
            let mut file = ChangedFile::new(entry.path, entry.status);
            file.previous_path = entry.previous_path;
            match counts.get(&file.path) {
                Some(Some(lines)) => {
                    file.additions = lines.additions;
                    file.deletions = lines.deletions;
                }
                Some(None) => file.binary = true,
                None => {}
            }
            file
        })
        .collect())
}

/// A file listing, which must be complete to pair its entries.
fn listing(
    repository: &Repository,
    operation: &'static str,
    arguments: &[&str],
) -> Result<GitOutput, GitOpError> {
    let output = git(repository, operation, arguments, MAX_LISTING_BYTES)?;
    if output.truncated {
        return Err(GitOpError::operation_failed(
            operation,
            "too many changed files to list; narrow the read with paths",
            json!({"code":"too_many_changes"}),
        ));
    }
    Ok(output)
}

fn attach_patches(
    repository: &Repository,
    comparison: &Comparison,
    operation: &'static str,
    batches: &[Vec<String>],
    files: &mut [ChangedFile],
    limits: PatchLimits,
) -> Result<(), GitOpError> {
    let PatchLimits { max_patch_bytes, context_lines } = limits;
    let unified = format!("--unified={context_lines}");
    let mut patches = HashMap::new();
    // Files whose patch may be incomplete: the last one of a cut run.
    let mut cut = HashSet::new();
    // Some run was cut or skipped, so a missing patch may exist.
    let mut incomplete = false;
    let mut collected = 0;
    for batch in batches {
        if collected >= MAX_REPLY_PATCH_BYTES {
            incomplete = true;
            break;
        }
        let arguments = diff_args(comparison, &["--patch", "--full-index", &unified], batch);
        let output = git(repository, operation, &arguments, MAX_PATCH_OUTPUT_BYTES)?;
        let parsed = parse::patches_and_fingerprints(&output.stdout);
        let sections = parsed.patches;
        let fingerprints = parsed.fingerprints.into_iter().collect::<HashMap<_, _>>();
        for file in files.iter_mut().filter(|file| file.status != "untracked") {
            if let Some(fingerprint) = fingerprints.get(&file.path) {
                file.blob_fingerprint = Some(fingerprint.clone());
            }
        }
        if output.truncated {
            incomplete = true;
            cut.extend(sections.last().map(|(path, _)| path.clone()));
        }
        collected =
            collected.saturating_add(sections.iter().map(|(_, patch)| patch.len()).sum::<usize>());
        patches.extend(sections);
    }
    let mut budget = MAX_REPLY_PATCH_BYTES;
    for file in files.iter_mut().filter(|file| file.has_patch()) {
        let Some(mut patch) = patches.remove(&file.path) else {
            file.patch_truncated = incomplete && file.additions.saturating_add(file.deletions) > 0;
            continue;
        };
        let cut_here = parse::truncate_patch(&mut patch, max_patch_bytes.min(budget));
        file.patch_truncated = cut_here || cut.contains(&file.path);
        budget = budget.saturating_sub(patch.len());
        if !patch.is_empty() {
            file.patch = Some(patch);
        }
    }
    Ok(())
}

/// The returned files' paths, with a rename's old path so git still pairs it.
fn returned_paths(files: &[ChangedFile]) -> Vec<String> {
    files
        .iter()
        .filter(|file| file.status != "untracked")
        .flat_map(|file| std::iter::once(file.path.clone()).chain(file.previous_path.clone()))
        .collect()
}

/// Count every text line without retaining the file. Binary and special files
/// count none, and so does a file that is not in the work tree `tree` any
/// more; the binary probe has the same 8000-byte scope as git. A text file
/// longer than what is left of `budget` is only probed: it is `uncounted`.
fn untracked(tree: Option<&mut Tree>, path: String, budget: &mut u64) -> ChangedFile {
    let mut file = ChangedFile::new(path, "untracked");
    let opened = tree.and_then(|tree| open_regular(tree, Path::new(&file.path)));
    let Some((mut handle, length)) = opened else { return file };
    let mut buffer = [0_u8; 32 * 1024];
    let mut probe_remaining = BINARY_PROBE_BYTES;
    let mut newlines = 0_u64;
    let mut last = None;
    let fits = length <= *budget;
    if fits {
        *budget = budget.saturating_sub(length);
    }
    loop {
        // Past the budget, read only the probe.
        let want = if fits { buffer.len() } else { probe_remaining };
        if want == 0 {
            break;
        }
        let Some(window) = buffer.get_mut(..want) else { return file };
        let read = match handle.read(window) {
            Ok(0) => break,
            Ok(read) => read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return file,
        };
        let Some(bytes) = buffer.get(..read) else { return file };
        let probe = probe_remaining.min(read);
        if bytes.get(..probe).is_some_and(|prefix| prefix.contains(&0)) {
            file.binary = true;
            return file;
        }
        probe_remaining = probe_remaining.saturating_sub(probe);
        newlines = newlines.saturating_add(count_newlines(bytes));
        last = bytes.last().copied();
    }
    if !fits {
        file.uncounted = true;
        return file;
    }
    file.additions = newlines.saturating_add(u64::from(last.is_some_and(|byte| byte != b'\n')));
    file
}

/// Opens a regular file of the work tree without following a link, at its
/// name or at a folder above it, and without waiting on a FIFO. Read its
/// initial extent so concurrent appends cannot keep this request running.
fn open_regular(tree: &mut Tree, path: &Path) -> Option<(std::io::Take<File>, u64)> {
    let handle = tree.entry(path).ok()?.open_file().ok()?;
    let length = handle.metadata().ok()?.len();
    Some((handle.take(length), length))
}

/// The request's paths, which must stay inside the repository.
fn pathspecs(fields: &Map<String, Value>) -> Result<Vec<String>, GitOpError> {
    let Some(paths) = fields.get("paths").and_then(Value::as_array) else {
        return Ok(Vec::new());
    };
    paths
        .iter()
        .map(|path| {
            let raw = path.as_str().unwrap_or_default();
            let inside = Path::new(raw)
                .components()
                .all(|component| matches!(component, Component::Normal(_) | Component::CurDir));
            if inside {
                let mut normalized = String::with_capacity(raw.len());
                for part in Path::new(raw).components() {
                    if let Component::Normal(name) = part {
                        if !normalized.is_empty() {
                            normalized.push('/');
                        }
                        normalized.push_str(&name.to_string_lossy());
                    }
                }
                Ok(if normalized.is_empty() && !raw.is_empty() {
                    ".".to_owned()
                } else {
                    normalized
                })
            } else {
                Err(GitOpError::validation_invalid(
                    Some("paths"),
                    format!("{raw:?} must be relative to the repository root and stay inside it"),
                ))
            }
        })
        .collect()
}

fn limit(fields: &Map<String, Value>, name: &str, default: u64) -> usize {
    let value = fields.get(name).and_then(Value::as_u64).unwrap_or(default);
    usize::try_from(value).unwrap_or(usize::MAX)
}

fn git(
    repository: &Repository,
    operation: &'static str,
    arguments: &[&str],
    max_stdout: usize,
) -> Result<GitOutput, GitOpError> {
    repository.run(arguments, max_stdout).map_err(|failure| git_failed(operation, &failure))
}

/// Carry-free 8-byte-at-a-time SWAR newline counter for untracked file line counting.
/// Each byte lane computes `(x & 0x7f) + 0x7f <= 0xfe`, so zero-byte matches never
/// borrow or carry across adjacent lanes (e.g., `\n` next to `\x0b`).
fn count_newlines(bytes: &[u8]) -> u64 {
    const HI: u64 = 0x8080_8080_8080_8080;
    const MASK7F: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    const NL: u64 = 0x0a0a_0a0a_0a0a_0a0a;
    let mut total = 0u64;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let x = u64::from_ne_bytes(arr) ^ NL;
            let mask = !(((x & MASK7F).wrapping_add(MASK7F)) | x) & HI;
            total = total.saturating_add(u64::from(mask.count_ones()));
        }
    }
    for &b in chunks.remainder() {
        if b == b'\n' {
            total = total.saturating_add(1);
        }
    }
    total
}

#[cfg(test)]
mod count_newlines_tests {
    use super::count_newlines;

    #[test]
    fn swar_count_newlines_matches_naive_across_alignments() {
        for len in 0..=40usize {
            let mut buf = vec![b'x'; len];
            for pos in (0..len).step_by(3) {
                buf[pos] = b'\n';
            }
            let expected = buf.iter().filter(|&&b| b == b'\n').count() as u64;
            assert_eq!(count_newlines(&buf), expected, "len={len}");
        }
        assert_eq!(count_newlines(b"\n\n\n\n\n\n\n\n\n"), 9);
        // Adjacent `\n` + `\x0b` (vertical tab) and every byte pair must never borrow across lanes.
        assert_eq!(count_newlines(b"\n\x0bxxxxxx"), 1);
        assert_eq!(count_newlines(b"xxxxxx\x0b\n"), 1);
        assert_eq!(count_newlines(b"\n\x0b\n\x0b\n\x0b\n\x0b"), 4);
        for a in 0u8..=255 {
            for b in [0u8, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x7f, 0x80, 0x8a, 0xff] {
                let word = [a, b, b, a, 0x0a, b, a, 0x0b];
                let expected = word.iter().filter(|&&x| x == b'\n').count() as u64;
                assert_eq!(count_newlines(&word), expected, "pair ({a:#x}, {b:#x})");
            }
        }
    }
}

#[cfg(test)]
mod sha256_buf_writer_tests {
    use super::*;

    #[test]
    fn sha256_buf_writer_matches_reference_across_buffer_boundaries_and_unicode() {
        use sha2::{Digest, Sha256};

        let reference = |prefix: &str, metadata: &Value| -> String {
            let mut hash = Sha256::new();
            hash.update(prefix.as_bytes());
            hash.update([0]);
            hash.update(metadata.to_string().as_bytes());
            format!("{:x}", hash.finalize())
        };
        let streaming = |prefix: &str, metadata: &Value| -> String {
            let mut hash = Sha256::new();
            hash.update(prefix.as_bytes());
            hash.update([0]);
            let mut writer = Sha256BufWriter::new(hash);
            serde_json::to_writer(&mut writer, metadata).unwrap();
            crate::hex_lower(&writer.finish())
        };

        let prefix = "0123456789abcdef".repeat(4);
        for v in [serde_json::json!({}), serde_json::json!({"complete": true, "files": 3})] {
            assert_eq!(streaming(&prefix, &v), reference(&prefix, &v));
        }
        // Sweep across the 512-byte Sha256BufWriter flush boundary + multi-flush + Unicode
        for pad in [490usize, 498, 500, 501, 502, 512, 600, 1400] {
            let meta = serde_json::json!({
                "complete": true,
                "note": "x".repeat(pad),
                "unicode": "über 🚀 日本語",
            });
            assert_eq!(
                streaming(&prefix, &meta),
                reference(&prefix, &meta),
                "mismatch at pad={pad}"
            );
        }
    }
}

#[cfg(test)]
mod branch_base_tests {
    use cmux_process::Command;
    use std::fs;

    use super::{Repository, read};
    use serde_json::{Map, json};

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn git(dir: &std::path::Path, args: &[&str]) {
        let out = Command::new("git").current_dir(dir).args(args).output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    }

    #[test]
    fn branch_scope_with_explicit_base_diffs_against_chosen_ref() {
        let dir_path = std::env::temp_dir().join(format!("cmux-diff-base-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir_path);
        fs::create_dir_all(&dir_path).unwrap();
        let scratch = Scratch(dir_path);
        let dir = scratch.0.as_path();
        git(dir, &["init", "-b", "main"]);
        git(dir, &["config", "user.email", "test@example.com"]);
        git(dir, &["config", "user.name", "Test"]);
        fs::write(dir.join("base.txt"), "root\n").unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-m", "root"]);

        // Create release branch with its own file, then advance feature branch from release.
        git(dir, &["checkout", "-b", "release"]);
        fs::write(dir.join("release.txt"), "rel\n").unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-m", "release"]);

        git(dir, &["checkout", "-b", "feature"]);
        fs::write(dir.join("feature.txt"), "feat\n").unwrap();
        git(dir, &["add", "."]);
        git(dir, &["commit", "-m", "feature"]);

        let repo = Repository::open(dir).unwrap();
        // Against default main: both release.txt and feature.txt appear.
        let mut main_fields = Map::new();
        main_fields.insert("scope".into(), json!("branch"));
        let against_main = read(&repo, &main_fields).unwrap();
        let main_paths: Vec<&str> = against_main["files"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|f| f["path"].as_str())
            .collect();
        assert_eq!(main_paths, vec!["feature.txt", "release.txt"]);

        // Against explicit base "release": only feature.txt appears.
        let mut release_fields = Map::new();
        release_fields.insert("scope".into(), json!("branch"));
        release_fields.insert("base".into(), json!("release"));
        let against_release = read(&repo, &release_fields).unwrap();
        let release_paths: Vec<&str> = against_release["files"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|f| f["path"].as_str())
            .collect();
        assert_eq!(release_paths, vec!["feature.txt"]);

        // Flag-like base ref is rejected.
        let mut bad_fields = Map::new();
        bad_fields.insert("scope".into(), json!("branch"));
        bad_fields.insert("base".into(), json!("--all"));
        assert!(read(&repo, &bad_fields).is_err());
    }
}

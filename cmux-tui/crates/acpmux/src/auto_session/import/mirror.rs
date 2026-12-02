//! A chat's repository from a warm mirror on this machine: AutoCloud start and move's fast checkout.
//!
//! A chat started in or moved to the Cloud used to get its folder with a full `git clone` of the
//! remote, or re-fetched every branch on every move even when the snapshot's base commit was
//! already local. Now:
//!
//! - **Host / regional mirrors first.** Before cloning from GitHub, this module checks for an
//!   existing host bare mirror (`CMUX_AUTO_MIRRORS`, `/opt/cmux/mirrors`, `~/Projects/.wt-mirrors`,
//!   or `/var/cache/cmux/git-cache/<tenant>/github.com/<owner>/<repo>.git`) and borrows its objects
//!   through `objects/info/alternates` with zero network transfer. Missing commits or branches try
//!   the regional `fleet-git` HTTP mirror (`CMUX_FLEET_GIT_URL` or loopback `127.0.0.1:18432`) with
//!   `X-Fleet-Git-Want` before falling back to `origin`.
//! - **Skip redundant fetches.** For `Want::Commit(base)` (every Cloud-move snapshot import), if
//!   the warm mirror already holds `base`, no remote fetch runs at all; if `base` is missing, only
//!   `base` is fetched, not every branch of the repository.
//! - **Atomic packed-refs.** `origin/*` tracking refs are written into `.git/packed-refs` in one
//!   write instead of creating thousands of loose ref files via `git update-ref --stdin`.
//! - **The commit's files.** Missing blobs of the wanted commit are fetched into the mirror in one
//!   batch, so the next chat or move at that commit downloads none.
//!
//! The mirror never prunes (`gc.auto 0`, `gc.pruneExpire never`): chats borrow its objects.
//! Anything that fails here leaves the start or move to the direct path it always had, and
//! `CMUX_AUTO_MIRROR=off` turns the mirror off.

use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

use sha2::{Digest as _, Sha256};

use super::folder::{git, git_input};
use crate::home_fs;

/// The mirrors' folder, beside the chats' own folders.
const MIRRORS: &str = ".cmux-git-mirrors";

/// Loopback port of the regional `fleet-git` mirror service.
const FLEET_GIT_PORT: u16 = 18432;

/// Fast probe timeout for loopback `fleet-git`.
const FLEET_PROBE_TIMEOUT: Duration = Duration::from_millis(150);

/// The mirror is on unless `CMUX_AUTO_MIRROR=off`.
pub(super) fn enabled() -> bool {
    std::env::var("CMUX_AUTO_MIRROR").map_or(true, |v| v != "off")
}

/// What the chat starts at.
pub(super) enum Want<'a> {
    /// A branch of the remote; its default branch's head when it has none of that name.
    Branch(&'a str),
    /// A commit the remote has.
    Commit(&'a str),
}

/// Local mirror roots and regional `fleet-git` base URL consulted before `remote`.
#[derive(Clone, Debug, Default)]
pub(super) struct Sources {
    /// Roots holding `<owner>/<repo>.git` bare mirrors (first match wins).
    pub(super) host_roots: Vec<PathBuf>,
    /// Root holding `<tenant>/github.com/<owner>/<repo>.git` git-cache mirrors.
    pub(super) git_cache_root: Option<PathBuf>,
    /// Regional `fleet-git` base URL (e.g. `http://127.0.0.1:18432`), serving `/<owner>/<repo>.git`.
    pub(super) fleet_url: Option<String>,
}

impl Sources {
    fn from_env() -> Self {
        let mut host_roots = Vec::new();
        if let Ok(custom) = std::env::var("CMUX_AUTO_MIRRORS")
            && !custom.trim().is_empty()
        {
            host_roots.push(PathBuf::from(custom.trim()));
        }
        host_roots.push(PathBuf::from("/opt/cmux/mirrors"));
        if let Some(home) = dirs::home_dir() {
            host_roots.push(home.join("Projects").join(".wt-mirrors"));
        }
        let git_cache_root = Some(PathBuf::from("/var/cache/cmux/git-cache"));
        let fleet_url = match std::env::var("CMUX_FLEET_GIT_URL") {
            Ok(v) if v.trim().eq_ignore_ascii_case("off") || v.trim() == "0" => None,
            Ok(v) if !v.trim().is_empty() => Some(v.trim().trim_end_matches('/').to_owned()),
            _ => loopback_fleet_listening().then(|| format!("http://127.0.0.1:{FLEET_GIT_PORT}")),
        };
        Self { host_roots, git_cache_root, fleet_url }
    }
}

fn loopback_fleet_listening() -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], FLEET_GIT_PORT));
    TcpStream::connect_timeout(&addr, FLEET_PROBE_TIMEOUT).is_ok()
}

/// Parses `owner/repo` from a GitHub HTTPS or SSH remote URL.
pub(super) fn github_repo(remote: &str) -> Option<String> {
    let rest = remote
        .strip_prefix("https://github.com/")
        .or_else(|| remote.strip_prefix("http://github.com/"))
        .or_else(|| remote.strip_prefix("git@github.com:"))
        .or_else(|| remote.strip_prefix("ssh://git@github.com/"))?;
    let trimmed = rest.trim_end_matches('/');
    let trimmed = trimmed.strip_suffix(".git").unwrap_or(trimmed);
    let (owner, name) = trimmed.split_once('/')?;
    let valid = |s: &str| {
        !s.is_empty()
            && !s.contains('/')
            && s != "."
            && s != ".."
            && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    };
    (valid(owner) && valid(name)).then(|| format!("{owner}/{name}"))
}

fn same_github_repo(a: &str, b: &str) -> bool {
    match (github_repo(a), github_repo(b)) {
        (Some(x), Some(y)) => x.eq_ignore_ascii_case(&y),
        _ => a == b,
    }
}

/// Finds an existing pre-warmed bare mirror for `remote` on this host.
fn find_host_mirror(remote: &str, sources: &Sources) -> Option<PathBuf> {
    let repo = github_repo(remote)?;
    for root in &sources.host_roots {
        let candidate = root.join(format!("{repo}.git"));
        if candidate.join("HEAD").is_file() && candidate.join("objects").is_dir() {
            let origin = git(&candidate, &["config", "--get", "remote.origin.url"]).ok();
            let matches = origin.as_deref().is_none_or(|url| same_github_repo(url, remote));
            if matches && let Ok(canon) = candidate.canonicalize() {
                return Some(canon);
            }
        }
    }
    if let Some(cache_root) = &sources.git_cache_root
        && let Ok(entries) = std::fs::read_dir(cache_root)
    {
        for entry in entries.flatten() {
            let candidate = entry.path().join("github.com").join(format!("{repo}.git"));
            if candidate.join("HEAD").is_file()
                && candidate.join("objects").is_dir()
                && let Ok(canon) = candidate.canonicalize()
            {
                return Some(canon);
            }
        }
    }
    None
}

fn fleet_repo_url(remote: &str, sources: &Sources) -> Option<String> {
    let base = sources.fleet_url.as_deref()?;
    let repo = github_repo(remote)?;
    Some(format!("{}/{repo}.git", base.trim_end_matches('/')))
}

/// The chat's repository at `dir`, an empty folder, made from the warm mirror of `remote`:
/// `origin` set, the mirror's objects borrowed, the wanted commit's files in the mirror.
/// Answers the commit, and the branch it is the head of when the remote has that branch.
/// Nothing is checked out.
pub(super) fn attach(
    dir: &Path,
    remote: &str,
    want: Want<'_>,
) -> Result<(String, Option<String>), String> {
    attach_with(dir, remote, want, &Sources::from_env())
}

pub(super) fn attach_with(
    dir: &Path,
    remote: &str,
    want: Want<'_>,
    sources: &Sources,
) -> Result<(String, Option<String>), String> {
    let root = dir.parent().ok_or("the chat's folder has no parent")?.join(MIRRORS);
    let (mirror, already_has_commit) = ensure_mirror(&root, remote, &want, sources)?;
    let (commit, branch) = match want {
        Want::Branch(branch) => match head_of(&mirror, &format!("refs/heads/{branch}"))
            .or_else(|| head_of(&mirror, &format!("refs/remotes/origin/{branch}")))
        {
            Some(commit) => (commit, Some(branch.to_owned())),
            None => (default_head(&mirror).ok_or("the remote has no default branch")?, None),
        },
        Want::Commit(commit) => {
            if !already_has_commit && head_of(&mirror, commit).is_none() {
                fetch_from_fleet_or_origin(&mirror, remote, sources, commit, &[commit])?;
            }
            (head_of(&mirror, commit).ok_or("the remote does not have the commit")?, None)
        }
    };
    fill(&mirror, remote, sources, &commit)?;
    if !dir.join(".git").is_dir() {
        git(dir, &["init", "-q"])?;
        git(dir, &["remote", "add", "origin", remote])?;
    }
    let objects = mirror.join("objects");
    let alternates = dir.join(".git/objects/info/alternates");
    home_fs::create_dirs(dir.join(".git/objects/info"))
        .map_err(|e| format!("objects/info: {e}"))?;
    let mut alt_lines = format!("{}\n", objects.display());
    if let Ok(extra) = std::fs::read_to_string(mirror.join("objects/info/alternates")) {
        for line in extra.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#')) {
            alt_lines.push_str(line);
            alt_lines.push('\n');
        }
    }
    home_fs::write(&alternates, alt_lines)
        .map_err(|e| format!("write {}: {e}", alternates.display()))?;
    // A partial clone of `origin`, with no filter of its own: what the chat fetches later comes
    // whole, an old blob it never had comes on demand.
    git(dir, &["config", "core.repositoryformatversion", "1"])?;
    git(dir, &["config", "extensions.partialClone", "origin"])?;
    git(dir, &["config", "remote.origin.promisor", "true"])?;
    track(dir, &mirror)?;
    Ok((commit, branch))
}

fn mirror_key(remote: &str) -> String {
    Sha256::digest(remote.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// Ensures the warm mirror of `remote` under `root` exists and holds what `want` needs.
/// Returns `(mirror_path, commit_already_present)`.
fn ensure_mirror(
    root: &Path,
    remote: &str,
    want: &Want<'_>,
    sources: &Sources,
) -> Result<(PathBuf, bool), String> {
    home_fs::create_dirs(root).map_err(|e| format!("create {}: {e}", root.display()))?;
    let root = root.canonicalize().map_err(|e| format!("{}: {e}", root.display()))?;
    let key = mirror_key(remote);
    let mirror = root.join(format!("{key}.git"));

    if mirror.join("HEAD").is_file() {
        match want {
            Want::Commit(commit) => {
                // Fast path: the snapshot's base commit is already local -> zero remote fetch.
                if head_of(&mirror, commit).is_some() {
                    return Ok((mirror, true));
                }
                // Try syncing refs from a host mirror if one appeared, before hitting the network.
                if let Some(host) = find_host_mirror(remote, sources) {
                    link_host_alternates(&mirror, &host);
                    if head_of(&mirror, commit).is_some() {
                        return Ok((mirror, true));
                    }
                }
                return Ok((mirror, false));
            }
            Want::Branch(branch) => {
                let refspec = format!("+refs/heads/{branch}:refs/heads/{branch}");
                if fetch_from_fleet_or_origin(&mirror, remote, sources, branch, &[&refspec])
                    .is_err()
                {
                    git(&mirror, &["fetch", "-q", "--no-tags", "--filter=blob:none", "origin"])?;
                }
                return Ok((mirror, false));
            }
        }
    }

    // Cold mirror: borrow an existing host mirror first (zero network), else regional fleet-git,
    // else clone blobless from `remote`. Made aside and renamed in atomically.
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let tmp = root.join(format!(".tmp-{key}-{}-{nanos}", std::process::id()));
    let made = (|| {
        if let Some(host) = find_host_mirror(remote, sources) {
            seed_from_host_mirror(&tmp, &host, remote)?;
        } else {
            let path = tmp.to_string_lossy();
            let cloned_from_fleet = fleet_repo_url(remote, sources).is_some_and(|fleet| {
                let want_hdr = match want {
                    Want::Branch(b) => *b,
                    Want::Commit(c) => *c,
                };
                clone_from_fleet(&root, &fleet, &path, want_hdr).is_ok()
            });
            if cloned_from_fleet {
                git(&tmp, &["remote", "set-url", "origin", remote])?;
            } else {
                git(&root, &["clone", "-q", "--bare", "--filter=blob:none", "--", remote, &path])?;
            }
            git(&tmp, &["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"])?;
            git(&tmp, &["config", "gc.auto", "0"])?;
            git(&tmp, &["config", "gc.pruneExpire", "never"])?;
        }
        home_fs::rename(&tmp, &mirror).map_err(|e| format!("rename the mirror in: {e}"))
    })();
    match made {
        Ok(()) => {
            let has = matches!(want, Want::Commit(c) if head_of(&mirror, c).is_some());
            Ok((mirror, has))
        }
        Err(_) if mirror.join("HEAD").is_file() => {
            let _ = home_fs::remove_dir_all(&tmp);
            let has = matches!(want, Want::Commit(c) if head_of(&mirror, c).is_some());
            Ok((mirror, has))
        }
        Err(e) => {
            let _ = home_fs::remove_dir_all(&tmp);
            Err(e)
        }
    }
}

fn link_host_alternates(mirror: &Path, host: &Path) {
    let host_objects = host.join("objects");
    if !host_objects.is_dir() {
        return;
    }
    let alt = mirror.join("objects/info/alternates");
    let line = format!("{}\n", host_objects.display());
    let existing = std::fs::read_to_string(&alt).unwrap_or_default();
    if existing.lines().any(|l| l.trim() == host_objects.to_string_lossy()) {
        return;
    }
    let _ = home_fs::create_dirs(mirror.join("objects/info"));
    let _ = home_fs::write(&alt, format!("{existing}{line}"));
}

/// Seeds a bare mirror at `tmp` by borrowing `host`'s object store via `alternates` and copying
/// its refs (supporting both `refs/heads/*` and `wt`'s `refs/remotes/origin/*`). Zero network.
fn seed_from_host_mirror(tmp: &Path, host: &Path, remote: &str) -> Result<(), String> {
    home_fs::create_dirs(tmp).map_err(|e| format!("create {}: {e}", tmp.display()))?;
    git(tmp, &["init", "-q", "--bare"])?;
    git(tmp, &["remote", "add", "origin", remote])?;
    git(tmp, &["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"])?;
    git(tmp, &["config", "core.repositoryformatversion", "1"])?;
    git(tmp, &["config", "extensions.partialClone", "origin"])?;
    git(tmp, &["config", "remote.origin.promisor", "true"])?;
    git(tmp, &["config", "remote.origin.partialclonefilter", "blob:none"])?;
    git(tmp, &["config", "gc.auto", "0"])?;
    git(tmp, &["config", "gc.pruneExpire", "never"])?;
    link_host_alternates(tmp, host);

    let refs = git(
        host,
        &[
            "for-each-ref",
            "--format=%(objectname) %(refname)",
            "refs/heads/",
            "refs/remotes/origin/",
        ],
    )?;
    let mut branches = std::collections::BTreeMap::<String, String>::new();
    for line in refs.lines() {
        let Some((sha, name)) = line.split_once(' ') else { continue };
        if let Some(b) = name.strip_prefix("refs/heads/") {
            branches.insert(b.to_owned(), sha.to_owned());
        } else if let Some(b) = name.strip_prefix("refs/remotes/origin/")
            && b != "HEAD"
        {
            branches.entry(b.to_owned()).or_insert_with(|| sha.to_owned());
        }
    }
    if !branches.is_empty() {
        let mut packed = String::from("# pack-refs with: peeled fully-peeled sorted\n");
        for (b, sha) in &branches {
            packed.push_str(&format!("{sha} refs/heads/{b}\n"));
        }
        home_fs::write(tmp.join("packed-refs"), packed)
            .map_err(|e| format!("write packed-refs: {e}"))?;
    }
    if let Ok(head) = git(host, &["symbolic-ref", "-q", "HEAD"])
        && let Some(b) = head.strip_prefix("refs/heads/")
        && branches.contains_key(b)
    {
        let _ = git(tmp, &["symbolic-ref", "HEAD", &format!("refs/heads/{b}")]);
    } else if let Ok(head) = git(host, &["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])
        && let Some(b) = head.strip_prefix("refs/remotes/origin/")
        && branches.contains_key(b)
    {
        let _ = git(tmp, &["symbolic-ref", "HEAD", &format!("refs/heads/{b}")]);
    }
    Ok(())
}

fn clone_from_fleet(root: &Path, fleet: &str, path: &str, want: &str) -> Result<String, String> {
    if fleet.starts_with("http://") || fleet.starts_with("https://") {
        let header = format!("http.extraHeader=X-Fleet-Git-Want: {want}");
        git(
            root,
            &[
                "-c",
                "http.proxy=",
                "-c",
                &header,
                "clone",
                "-q",
                "--bare",
                "--filter=blob:none",
                "--",
                fleet,
                path,
            ],
        )
    } else {
        git(root, &["clone", "-q", "--bare", "--filter=blob:none", "--", fleet, path])
    }
}

fn fetch_from_fleet_or_origin(
    mirror: &Path,
    remote: &str,
    sources: &Sources,
    want: &str,
    refspecs: &[&str],
) -> Result<(), String> {
    if let Some(fleet) = fleet_repo_url(remote, sources) {
        let ok = if fleet.starts_with("http://") || fleet.starts_with("https://") {
            let header = format!("http.extraHeader=X-Fleet-Git-Want: {want}");
            let mut args = vec![
                "-c",
                "http.proxy=",
                "-c",
                &header,
                "fetch",
                "-q",
                "--no-tags",
                "--filter=blob:none",
                &fleet,
            ];
            args.extend_from_slice(refspecs);
            git(mirror, &args).is_ok()
        } else {
            let mut args = vec!["fetch", "-q", "--no-tags", "--filter=blob:none", &fleet];
            args.extend_from_slice(refspecs);
            git(mirror, &args).is_ok()
        };
        if ok {
            return Ok(());
        }
    }
    let mut args = vec!["fetch", "-q", "--no-tags", "--filter=blob:none", "origin"];
    args.extend_from_slice(refspecs);
    git(mirror, &args).map(|_| ())
}

/// The commit `name` names in `repo`, if it has one.
fn head_of(repo: &Path, name: &str) -> Option<String> {
    git(repo, &["rev-parse", "-q", "--verify", &format!("{name}^{{commit}}")])
        .ok()
        .filter(|id| !id.is_empty())
}

fn default_head(repo: &Path) -> Option<String> {
    head_of(repo, "HEAD").or_else(|| head_of(repo, "refs/remotes/origin/HEAD"))
}

/// The files of `commit` fetched into the mirror, in one batch: the ones it has are skipped.
fn fill(mirror: &Path, remote: &str, sources: &Sources, commit: &str) -> Result<(), String> {
    let listed = git(mirror, &["rev-list", "--objects", "--missing=print", "--no-walk", commit])?;
    let missing: String = listed
        .lines()
        .filter_map(|line| line.strip_prefix('?'))
        .flat_map(|id| [id, "\n"])
        .collect();
    if missing.is_empty() {
        return Ok(());
    }
    // Try regional fleet-git first for missing blobs, then fall back to origin.
    if let Some(fleet) = fleet_repo_url(remote, sources) {
        let fleet_ok = if fleet.starts_with("http://") || fleet.starts_with("https://") {
            let header = format!("http.extraHeader=X-Fleet-Git-Want: {commit}");
            git_input(
                mirror,
                missing.as_bytes(),
                &[
                    "-c",
                    "http.proxy=",
                    "-c",
                    &header,
                    "-c",
                    "fetch.negotiationAlgorithm=noop",
                    "fetch",
                    "-q",
                    "--no-tags",
                    "--no-write-fetch-head",
                    "--recurse-submodules=no",
                    "--filter=blob:none",
                    "--stdin",
                    &fleet,
                ],
            )
            .is_ok()
        } else {
            git_input(
                mirror,
                missing.as_bytes(),
                &[
                    "-c",
                    "fetch.negotiationAlgorithm=noop",
                    "fetch",
                    "-q",
                    "--no-tags",
                    "--no-write-fetch-head",
                    "--recurse-submodules=no",
                    "--filter=blob:none",
                    "--stdin",
                    &fleet,
                ],
            )
            .is_ok()
        };
        if fleet_ok {
            let still =
                git(mirror, &["rev-list", "--objects", "--missing=print", "--no-walk", commit])?;
            if !still.lines().any(|l| l.starts_with('?')) {
                return Ok(());
            }
        }
    }
    // git's own form for a promisor fetch by object id (`promisor-remote.c`): any id, no
    // negotiation, no FETCH_HEAD.
    git_input(
        mirror,
        missing.as_bytes(),
        &[
            "-c",
            "fetch.negotiationAlgorithm=noop",
            "fetch",
            "-q",
            "--no-tags",
            "--no-write-fetch-head",
            "--recurse-submodules=no",
            "--filter=blob:none",
            "--stdin",
            "origin",
        ],
    )
    .map(|_| ())
}

/// The mirror's branches as the chat's `origin/*`, and `origin/HEAD`, written atomically into
/// `.git/packed-refs` (O(1) file write instead of creating thousands of loose ref files).
fn track(dir: &Path, mirror: &Path) -> Result<(), String> {
    let heads = git(
        mirror,
        &[
            "for-each-ref",
            "--format=%(objectname) %(refname)",
            "refs/heads/",
            "refs/remotes/origin/",
        ],
    )?;
    let mut entries = std::collections::BTreeMap::<String, String>::new();
    for line in heads.lines() {
        let Some((id, name)) = line.split_once(' ') else { continue };
        if let Some(branch) = name.strip_prefix("refs/heads/") {
            entries.insert(format!("refs/remotes/origin/{branch}"), id.to_owned());
        } else if let Some(branch) = name.strip_prefix("refs/remotes/origin/")
            && branch != "HEAD"
        {
            entries.entry(format!("refs/remotes/origin/{branch}")).or_insert_with(|| id.to_owned());
        }
    }
    if !entries.is_empty() {
        let mut packed = String::from("# pack-refs with: peeled fully-peeled sorted\n");
        for (refname, id) in &entries {
            packed.push_str(&format!("{id} {refname}\n"));
        }
        home_fs::write(dir.join(".git/packed-refs"), packed)
            .map_err(|e| format!("write packed-refs: {e}"))?;
    }
    if let Ok(default) = git(mirror, &["symbolic-ref", "-q", "HEAD"])
        && let Some(branch) = default.strip_prefix("refs/heads/")
    {
        let target = format!("refs/remotes/origin/{branch}");
        let _ = git(dir, &["symbolic-ref", "refs/remotes/origin/HEAD", &target]);
    }
    Ok(())
}

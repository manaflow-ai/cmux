//! The git leg of `cmux link sync pull`: the machine's branch and staged
//! changes come back by the same three-way rule as files, against the git
//! state the push recorded ([`GitBase`]).
//!
//! - HEAD: the machine still at the pushed commit keeps this Mac's; this
//!   Mac still at it moves to the machine's, only as a fast-forward of the
//!   same branch; both moved to different commits, a switched branch or a
//!   rewritten history is a conflict (`.git/HEAD`).
//! - Staged changes (`git ls-files --stage`): the same rule; the machine's
//!   come back as the tree they make (`.git/index` on conflict).
//!
//! Nothing of the machine's `.git` is copied here as it is: no hooks,
//! config, info, alternates or refs files. Its objects (loose ones and pack
//! data, never its pack indexes) go into a quarantine repository this
//! command makes in its staging folder, whose object store borrows this
//! repository's (`objects/info/alternates`); its HEAD and index are read as
//! data. Git itself then fetches only what the new commit and staged tree
//! need from the quarantine, checking every object (`transfer.fsckObjects`),
//! and the branch moves by compare-and-swap (`git update-ref NEW OLD`).

use std::fs::File;
use std::io::{Seek as _, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use anyhow::{Context as _, bail};
use cmux_projection::git_swap::SWAP_MARKER;
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use super::remote::Remote;
use super::{Manifest, names};

/// The git state of a working copy, as a push records it and a pull
/// compares it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct GitBase {
    /// The branch HEAD is on (`refs/heads/...`); None when detached.
    #[serde(default)]
    pub head_ref: Option<String>,
    /// HEAD's commit; None before the first commit.
    #[serde(default)]
    pub head: Option<String>,
    /// SHA-256 of `git ls-files --stage -z`: what is staged.
    pub staged: String,
}

/// The git state of the working copy at `folder`, read by [`probe`]s: never a
/// lazy fetch, each one stopped after [`READ_DEADLINE`].
pub(super) fn base_of(folder: &Path) -> anyhow::Result<GitBase> {
    let text = |file: File| -> anyhow::Result<String> {
        let mut text = String::new();
        std::io::Read::read_to_string(&mut std::io::Read::take(file, 64 * 1024), &mut text)?;
        Ok(text.trim().to_string())
    };
    let head_ref = match bounded(probe(folder).args(["symbolic-ref", "-q", "HEAD"]))? {
        (0, out) => Some(text(out)?),
        (1, _) => None,
        (_, err) => bail!("git symbolic-ref: {}", text(err)?),
    };
    let head = match bounded(probe(folder).args(["rev-parse", "-q", "--verify", "HEAD^{commit}"]))?
    {
        (0, out) => Some(text(out)?),
        (1, _) => None,
        (_, err) => bail!("git rev-parse: {}", text(err)?),
    };
    let mut staged_file = match bounded(probe(folder).args(["ls-files", "--stage", "-z"]))? {
        (0, out) => out,
        (_, err) => bail!("git ls-files: {}", text(err)?),
    };
    staged_file.seek(SeekFrom::Start(0))?;
    let staged = digest_reader(&mut staged_file)?;
    Ok(GitBase { head_ref, head, staged })
}

/// The longest one [`probe`] may run. A read of HEAD in a partial clone
/// whose commit was missing fetched it from the remote first: such reads
/// ran minutes at about 1 GB each, one per nested repository, and with them
/// the link server that waited on them.
const READ_DEADLINE: std::time::Duration = std::time::Duration::from_secs(20);

/// git that only reads the working copy at `folder`, confined by
/// [`cmux_git::run::confine_read`]: no lazy fetch from a promisor remote
/// (a partial clone's missing object is an error, not a download), no
/// transport, fsmonitor or hook, no `GIT_*` of the caller's, no optional
/// lock. Run it with [`bounded`].
pub(super) fn probe(folder: &Path) -> Command {
    let mut command = Command::new(cmux_git::run::PROGRAM);
    cmux_git::run::confine_read(&mut command, &[]);
    command.arg("-C").arg(folder).env("GIT_OPTIONAL_LOCKS", "0").stdin(Stdio::null());
    command
}

/// Runs `command` (a [`probe`]) with its stdout and stderr on scratch files,
/// never held in memory or a pipe, and kills it with everything it started
/// once [`READ_DEADLINE`] passes. Its exit code with its stdout (code 0 or
/// 1) or its stderr (any other), rewound.
pub(super) fn bounded(command: &mut Command) -> anyhow::Result<(i32, File)> {
    use std::os::unix::process::CommandExt as _;
    use wait_timeout::ChildExt as _;
    let mut out = tempfile::tempfile().context("cannot create git scratch")?;
    let mut err = tempfile::tempfile().context("cannot create git scratch")?;
    command
        .stdout(Stdio::from(out.try_clone()?))
        .stderr(Stdio::from(err.try_clone()?))
        .process_group(0);
    let name = crate::link::spans::git_name(command.get_args());
    let status = crate::link::spans::time(&name, || -> std::io::Result<_> {
        let mut child = command.spawn()?;
        let status = child.wait_timeout(READ_DEADLINE)?;
        if status.is_none() {
            if let Ok(group) = libc::pid_t::try_from(child.id()) {
                // SAFETY: `kill` takes plain integers; the group is the one this git leads,
                // unreaped until the wait below.
                unsafe {
                    libc::kill(-group, libc::SIGKILL);
                }
            }
            let _ = child.kill();
            let _ = child.wait();
        }
        Ok(status)
    })
    .context("cannot run git")?;
    let Some(status) = status else {
        bail!("{name} did not finish within {} s", READ_DEADLINE.as_secs());
    };
    let code = status.code().unwrap_or(-1);
    let mut file = if matches!(code, 0 | 1) { out } else { err };
    file.seek(SeekFrom::Start(0))?;
    Ok((code, file))
}

/// This working copy's `core.hooksPath` as its own settings give it; None
/// when unset.
pub(super) fn hooks_path(folder: &Path) -> anyhow::Result<Option<String>> {
    Ok(output(local(folder).args(["config", "--get", "core.hooksPath"]))?
        .map(|text| text.trim_end_matches('\n').to_string())
        .filter(|path| !path.is_empty()))
}

/// What the git leg changes here once no file conflicts.
pub(super) struct GitPlan {
    quarantine: PathBuf,
    local: GitBase,
    /// Move HEAD's branch (or a detached HEAD) to this commit.
    head: Option<String>,
    /// Stage this commit's tree (the machine's staged changes).
    staged: Option<String>,
    /// The base a later pull compares with.
    pub settled: GitBase,
}

/// A conflict of the git leg: `.git/HEAD` or `.git/index`, and why.
pub(super) type GitConflict = (String, String);

/// Where a pull's git leg works: the working copy, its common git folder,
/// and this pull's own folder (the quarantine goes under it).
pub(super) struct Where<'a> {
    pub folder: &'a Path,
    pub common_dir: &'a Path,
    pub staging: &'a Path,
}

/// Compares the machine's git state with the pushed base and this Mac's.
/// A commit or staged tree that would add or change a hook (in `hooks`) or
/// a repository here is a conflict ([`names::carries_repository_or_hook`]):
/// once in the branch or index, any checkout would write it out.
pub(super) fn plan(
    remote: &mut Remote,
    remote_root: &str,
    at: &Where<'_>,
    manifest: &Manifest,
    hooks: &[String],
) -> anyhow::Result<Result<Option<GitPlan>, Vec<GitConflict>>> {
    let Where { folder, common_dir, staging } = *at;
    let here = base_of(folder)?;
    let remote_git = format!("{remote_root}/.git");
    let (vm_ref, vm_head) = machine_head(remote, &remote_git)?;
    // The machine's HEAD and index as the push left them: nothing came back.
    if let Some(base) = &manifest.git
        && base.head_ref == vm_ref
        && base.head == vm_head
    {
        let pushed = manifest.files.get(".git/index").map(|file| file.revision.as_str());
        let stat = remote.stat(&format!("{remote_git}/index"))?;
        let now = stat.as_ref().and_then(|stat| stat["revision"].as_str());
        if pushed.is_some() && pushed == now {
            return Ok(Ok(None));
        }
    }
    let quarantine = staging.join("quarantine.git");
    quarantined(&quarantine, common_dir)?;
    copy_objects(remote, &remote_git, &quarantine, manifest)?;
    let vm_index = quarantine.join("machine-index");
    let mut index = File::create(&vm_index)?;
    let downloaded = remote.read_into(&format!("{remote_git}/index"), &mut index)?;
    drop(index);
    if downloaded.is_none() {
        // Git treats an absent index as empty staging; a zero-byte index is invalid.
        std::fs::remove_file(&vm_index)?;
    }
    let staged_path = quarantine.join("machine-staged");
    let staged_file = File::create(&staged_path)?;
    let vm_staged = quarantine_git(&quarantine)
        .env("GIT_INDEX_FILE", &vm_index)
        .args(["ls-files", "--stage", "-z"])
        .stdout(Stdio::from(staged_file))
        .output()
        .context("cannot run git")?;
    if !vm_staged.status.success() {
        let why = "cmux can't read the machine's staged changes";
        return Ok(Err(vec![(".git/index".into(), why.into())]));
    }
    let vm = GitBase { head_ref: vm_ref, head: vm_head, staged: digest_file(&staged_path)? };
    // An older push recorded no git state: only an unchanged machine is safe.
    let base = manifest.git.clone().unwrap_or_else(|| here.clone());
    let at = Decide { quarantine, staged_path, here, vm, base, recorded: manifest.git.is_some() };
    decide(at, hooks)
}

/// What [`decide`] compares: the quarantine holding the machine's objects, the machine's staged
/// entries (`ls-files --stage -z`) in `staged_path`, and the three git states. `recorded`: the
/// base was recorded (not this Mac's state standing in for it).
struct Decide {
    quarantine: PathBuf,
    staged_path: PathBuf,
    here: GitBase,
    vm: GitBase,
    base: GitBase,
    recorded: bool,
}

/// The three-way of HEAD and the staged changes (module docs).
fn decide(
    at: Decide,
    hooks: &[String],
) -> anyhow::Result<Result<Option<GitPlan>, Vec<GitConflict>>> {
    let Decide { quarantine, staged_path, here, vm, base, recorded } = at;
    let mut conflicts = Vec::new();
    let mut settled = base.clone();
    let mut head = None;
    let head_of = |state: &GitBase| (state.head_ref.clone(), state.head.clone());
    if head_of(&vm) != head_of(&base) {
        if head_of(&here) == head_of(&vm) {
            settled.head_ref = vm.head_ref.clone();
            settled.head = vm.head.clone();
        } else if head_of(&here) != head_of(&base) {
            conflicts.push(head_conflict("both this Mac and the machine moved the branch"));
        } else if vm.head_ref != base.head_ref {
            let name = vm.head_ref.as_deref().unwrap_or("a detached HEAD");
            conflicts.push(head_conflict(&format!("the machine switched to {name}")));
        } else if let Some(new) = vm.head.clone() {
            let fast_forward = base.head.as_ref().is_none_or(|old| {
                quarantine_git(&quarantine)
                    .args(["merge-base", "--is-ancestor"])
                    .arg(old)
                    .arg(&new)
                    .status()
                    .is_ok_and(|status| status.success())
            });
            if fast_forward {
                settled.head = Some(new.clone());
                head = Some(new);
            } else {
                conflicts.push(head_conflict("the machine rewrote the branch's history"));
            }
        } else {
            conflicts.push(head_conflict("the machine's branch has no commit"));
        }
    }
    let mut staged = None;
    if vm.staged != base.staged {
        if here.staged == vm.staged {
            settled.staged = vm.staged;
        } else if here.staged != base.staged {
            let why = "both this Mac and the machine changed what is staged";
            conflicts.push((".git/index".into(), why.into()));
        } else {
            match staged_commit(&quarantine, &staged_path)? {
                Some(commit) => {
                    settled.staged = vm.staged;
                    staged = Some(commit);
                }
                None => {
                    let why = "the machine's staged changes are unmerged or incomplete";
                    conflicts.push((".git/index".into(), why.into()));
                }
            }
        }
    }
    if let Some(why) = carried(&quarantine, base.head.as_deref(), head.as_deref(), hooks)? {
        conflicts.push(head_conflict(&why));
    }
    if staged.is_some() {
        let tree_of = head.as_deref().or(here.head.as_deref());
        if let Some(why) = carried(&quarantine, tree_of, staged.as_deref(), hooks)? {
            conflicts.push((".git/index".into(), why));
        }
    }
    if !conflicts.is_empty() {
        return Ok(Err(conflicts));
    }
    if head.is_none() && staged.is_none() && settled == base && recorded {
        return Ok(Ok(None));
    }
    Ok(Ok(Some(GitPlan { quarantine, local: here, head, staged, settled })))
}

/// Why the commit `new` can't come back over `old` (None: nothing before):
/// a path it adds or changes carries a hook or a repository here.
fn carried(
    quarantine: &Path,
    old: Option<&str>,
    new: Option<&str>,
    hooks: &[String],
) -> anyhow::Result<Option<String>> {
    let Some(new) = new else { return Ok(None) };
    let mut command = quarantine_git(quarantine);
    match old {
        Some(old) => {
            command.args(["diff-tree", "-r", "-z", "--no-renames", "--name-only"]).arg(old)
        }
        None => command.args(["ls-tree", "-r", "-z", "--name-only"]),
    };
    let paths = checked(command.arg(new))?;
    let hit = paths
        .split(|byte| *byte == 0)
        .map(String::from_utf8_lossy)
        .find(|path| !path.is_empty() && names::carries_repository_or_hook(path, hooks));
    Ok(hit.map(|path| format!("the machine's changes add a hook or a repository: {path}")))
}

fn head_conflict(why: &str) -> GitConflict {
    (".git/HEAD".into(), why.into())
}

impl GitPlan {
    /// Fetches what the plan needs from the quarantine, every object
    /// checked. Only objects arrive: no ref, index or file changes here.
    pub(super) fn fetch(&self, folder: &Path) -> anyhow::Result<()> {
        let mut wanted = Vec::new();
        if let Some(head) = &self.head {
            set_ref(&self.quarantine, "refs/cmux-sync/head", head)?;
            wanted.push("refs/cmux-sync/head");
        }
        if let Some(staged) = &self.staged {
            set_ref(&self.quarantine, "refs/cmux-sync/staged", staged)?;
            wanted.push("refs/cmux-sync/staged");
        }
        if !wanted.is_empty() {
            checked(
                local(folder)
                    .args(["-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true"])
                    .args(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head"])
                    .args(["--no-recurse-submodules", "--no-auto-gc"])
                    .arg(&self.quarantine)
                    .args(&wanted),
            )
            .context("cannot fetch the machine's commits")?;
        }
        Ok(())
    }

    /// Moves HEAD's branch, then the staged changes, once this Mac's branch
    /// and index are checked to be still as the plan saw them. The branch
    /// moves by compare-and-swap, and moves back if the index can't follow.
    /// Returns whether the branch moved.
    pub(super) fn commit(&self, folder: &Path) -> anyhow::Result<bool> {
        if base_of(folder)? != self.local {
            bail!("this Mac's branch or staged changes changed during the pull");
        }
        // The index as it was, for [`Self::undo`], kept before anything moves.
        if self.staged.is_some() {
            let kept = self.quarantine.join("index-before");
            match std::fs::copy(index_file(folder)?, &kept) {
                Ok(_) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(anyhow::Error::from(error).context("cannot keep the index"));
                }
            }
        }
        if let Some(head) = &self.head {
            let old = self.local.head.clone().unwrap_or_else(|| "0".repeat(head.len()));
            self.move_ref(folder, head, &old).context("cannot move the branch")?;
        }
        if let Some(staged) = &self.staged {
            let read = checked(local(folder).arg("read-tree").arg(format!("{staged}^{{tree}}")));
            if let Err(error) = read {
                if self.head.is_some() {
                    let _ = self.unmove_ref(folder);
                }
                return Err(error.context("cannot stage the machine's changes"));
            }
        }
        Ok(self.head.is_some())
    }

    /// Puts back what [`Self::commit`] moved: the index it replaced, then the branch, by
    /// compare-and-swap (a branch moved again since stays). A pull of a folder of repositories
    /// undoes the ones that moved when a later one can't.
    pub(super) fn undo(&self, folder: &Path) -> anyhow::Result<()> {
        if self.staged.is_some() {
            let index = index_file(folder)?;
            let kept = self.quarantine.join("index-before");
            if kept.exists() {
                let back = self.quarantine.join("index-back");
                std::fs::copy(&kept, &back)?;
                std::fs::rename(&back, &index).context("cannot put the index back")?;
            } else {
                std::fs::remove_file(&index).context("cannot put the index back")?;
            }
        }
        if self.head.is_some() {
            self.unmove_ref(folder).context("cannot move the branch back")?;
        }
        Ok(())
    }

    /// Moves HEAD's branch (or a detached HEAD) from `old` to `new`.
    fn move_ref(&self, folder: &Path, new: &str, old: &str) -> anyhow::Result<()> {
        let mut command = local(folder);
        command.args(["update-ref", "-m", "cmux sync pull: bring back from the machine"]);
        match &self.local.head_ref {
            Some(name) => command.arg(name),
            None => command.args(["--no-deref", "HEAD"]),
        };
        checked(command.args([new, old])).map(drop)
    }

    /// Moves the branch [`Self::commit`] moved back where it was: a branch that had no commit
    /// goes again.
    fn unmove_ref(&self, folder: &Path) -> anyhow::Result<()> {
        let Some(head) = &self.head else { return Ok(()) };
        match (&self.local.head, &self.local.head_ref) {
            (Some(old), _) => self.move_ref(folder, old, head),
            (None, Some(name)) => {
                checked(local(folder).args(["update-ref", "-d"]).arg(name).arg(head)).map(drop)
            }
            (None, None) => bail!("a detached HEAD with no commit can't move back"),
        }
    }
}

/// The index file of the working copy at `folder`.
fn index_file(folder: &Path) -> anyhow::Result<PathBuf> {
    let path =
        output(local(folder).args(["rev-parse", "--path-format=absolute", "--git-path", "index"]))?
            .context("git gave no index path")?;
    Ok(PathBuf::from(path.trim_end_matches('\n')))
}

/// The most nested repositories [`nested_bases`] reads at once.
const NESTED_AT_ONCE: usize = 4;

/// How long [`nested_bases`] goes on starting reads; the repositories left
/// after it have no base, as a repository git cannot read has none.
const NESTED_BUDGET: std::time::Duration = std::time::Duration::from_secs(60);

/// The git state of each repository inside `folder` whose own files a listing of it holds
/// (`paths`, relative to it: a `NAME/.git/HEAD` for the repository at `NAME`), by its folder: what
/// a pull of a folder of repositories compares each one's branch and staged changes with (RFD
/// 0007 hard case 12). Only a real `.git` folder at the top of its own working copy counts; the
/// repositories are read a few at a time.
pub(super) fn nested_bases<'a>(
    folder: &Path,
    paths: impl Iterator<Item = &'a String>,
) -> std::collections::BTreeMap<String, GitBase> {
    let dirs: Vec<&str> = paths
        .filter_map(|path| path.strip_suffix("/.git/HEAD"))
        .filter(|dir| !dir.split('/').any(names::is_dotgit))
        .filter(|dir| {
            std::fs::symlink_metadata(folder.join(dir).join(".git")).is_ok_and(|meta| meta.is_dir())
        })
        .collect();
    // At most [`NESTED_AT_ONCE`] gits at a time, and none started past [`NESTED_BUDGET`]: one
    // per nested repository, all at once, held the Mac's memory while each ran.
    let threads = std::thread::available_parallelism()
        .map_or(NESTED_AT_ONCE, std::num::NonZero::get)
        .min(NESTED_AT_ONCE);
    let started = std::time::Instant::now();
    let per = dirs.len().div_ceil(threads).max(1);
    std::thread::scope(|scope| {
        let parts: Vec<_> = dirs
            .chunks(per)
            .map(|part| {
                scope.spawn(move || {
                    part.iter()
                        .take_while(|_| started.elapsed() < NESTED_BUDGET)
                        .filter_map(|dir| {
                            let at = folder.join(dir);
                            let own = matches!(super::local::GitDirs::of(&at), Ok(Some(_)));
                            let base = base_of(&at).ok().filter(|_| own)?;
                            Some(((*dir).to_owned(), base))
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        parts.into_iter().flat_map(|part| part.join().unwrap_or_default()).collect()
    })
}

/// The machine's HEAD: its branch (None when detached) and commit (None on
/// a branch with no commit).
pub(super) fn machine_head(
    remote: &mut Remote,
    remote_git: &str,
) -> anyhow::Result<(Option<String>, Option<String>)> {
    head_from(&mut |relative| remote.read(&format!("{remote_git}/{relative}")))
}

/// A git folder's HEAD, its files read by `read` (a path relative to the git folder; None when
/// missing): its branch (None when detached) and commit (None on a branch with no commit).
fn head_from(
    read: &mut dyn FnMut(&str) -> anyhow::Result<Option<Vec<u8>>>,
) -> anyhow::Result<(Option<String>, Option<String>)> {
    let head = read("HEAD")?.context("the machine has no HEAD")?;
    let head = String::from_utf8(head).context("the machine's HEAD is not text")?;
    let head = head.trim();
    let Some(name) = head.strip_prefix("ref:").map(str::trim) else {
        return Ok((None, Some(object_id(head)?)));
    };
    let plain = name.strip_prefix("refs/heads/").is_some_and(|branch| {
        !branch.is_empty()
            && branch.split('/').all(|part| {
                !part.is_empty()
                    && !part.starts_with('.')
                    && !part.ends_with(".lock")
                    && part.chars().all(|c| c.is_ascii_graphic() && !"~^:?*[\\".contains(c))
            })
            && !branch.contains("..")
            && !branch.contains("@{")
    });
    if !plain {
        bail!("the machine's HEAD names {name}, not a branch");
    }
    if let Some(loose) = read(name)? {
        let loose = String::from_utf8(loose).context("the machine's branch is not text")?;
        return Ok((Some(name.to_string()), Some(object_id(loose.trim())?)));
    }
    let packed = read("packed-refs")?.unwrap_or_default();
    let packed = String::from_utf8_lossy(&packed);
    let commit = packed.lines().find_map(|line| {
        let (id, listed) = line.split_once(' ')?;
        (listed == name).then(|| id.to_string())
    });
    Ok((Some(name.to_string()), commit.map(|id| object_id(&id)).transpose()?))
}

/// `text` if it is a SHA-1 or SHA-256 object id.
fn object_id(text: &str) -> anyhow::Result<String> {
    let hex = text.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte));
    if !hex || !matches!(text.len(), 40 | 64) {
        bail!("the machine's HEAD is not an object id");
    }
    Ok(text.to_string())
}

/// The git leg of Bring Back over a projected folder (RFD 0007, hard case 13): the machine's git
/// files are what its upper layer holds under `.git` (copied to `machine_git`, a folder of this
/// pull's own), the rest of its `.git` being this Mac's as the session started. So the machine's
/// HEAD, branch and index are read from `machine_git` first, else from this Mac's git folder,
/// and its objects are exactly the upper layer's (loose objects and packs, new on the machine).
/// `base_known`: this Mac's HEAD, branch and index are as the manifest listed them, so this
/// Mac's state is the session's base. When they are not, only a machine whose state equals this
/// Mac's is safe; any other is a conflict. An index that differs only in stat data stages the
/// same entries, so it is dropped (the staged digest compares entries, never stat data).
pub(super) fn plan_from_layer(
    at: &Where<'_>,
    machine_git: &Path,
    base_known: bool,
    hooks: &[String],
) -> anyhow::Result<Result<Option<GitPlan>, Vec<GitConflict>>> {
    let Where { folder, common_dir, staging } = *at;
    let here = base_of(folder)?;
    let own_dir = local_git_dir(folder)?;
    let machine_complete = machine_git.join(SWAP_MARKER).is_file();
    let read_either = |relative: &str| -> anyhow::Result<Option<Vec<u8>>> {
        let dirs: &[&Path] = if machine_complete {
            &[machine_git]
        } else {
            &[machine_git, own_dir.as_path(), common_dir]
        };
        for dir in dirs {
            match std::fs::read(dir.join(relative)) {
                Ok(bytes) => return Ok(Some(bytes)),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(None)
    };
    let (vm_ref, vm_head) = head_from(&mut |relative| read_either(relative))?;
    let quarantine = staging.join("quarantine.git");
    quarantined(&quarantine, common_dir)?;
    copy_layer_objects(machine_git, &quarantine)?;
    let vm_index = if machine_complete {
        machine_git.join("index").is_file().then(|| machine_git.join("index"))
    } else {
        [machine_git.join("index"), own_dir.join("index")].into_iter().find(|path| path.is_file())
    };
    let staged_path = quarantine.join("machine-staged");
    let staged_file = File::create(&staged_path)?;
    let mut list = quarantine_git(&quarantine);
    match &vm_index {
        Some(index) => list.env("GIT_INDEX_FILE", index),
        None => list.env("GIT_INDEX_FILE", quarantine.join("no-index")),
    };
    let vm_staged = list
        .args(["ls-files", "--stage", "-z"])
        .stdout(Stdio::from(staged_file))
        .output()
        .context("cannot run git")?;
    if !vm_staged.status.success() {
        let why = "cmux can't read the machine's staged changes";
        return Ok(Err(vec![(".git/index".into(), why.into())]));
    }
    let vm = GitBase { head_ref: vm_ref, head: vm_head, staged: digest_file(&staged_path)? };
    if !base_known {
        if vm == here {
            return Ok(Ok(None));
        }
        let why = "this Mac's branch or staged changes moved since the chat started, and the \
                   machine's did too";
        return Ok(Err(vec![(".git/HEAD".into(), why.into())]));
    }
    let base = here.clone();
    decide(Decide { quarantine, staged_path, here, vm, base, recorded: true }, hooks)
}

/// The working copy's own git folder (a linked worktree's differs from the common one).
fn local_git_dir(folder: &Path) -> anyhow::Result<PathBuf> {
    let dir = checked(local(folder).args(["rev-parse", "--absolute-git-dir"]))?;
    Ok(PathBuf::from(String::from_utf8_lossy(&dir).trim()))
}

/// Copies the loose objects and pack data under `machine_git/objects` into the quarantine (pack
/// indexes are rebuilt by git, never taken).
fn copy_layer_objects(machine_git: &Path, quarantine: &Path) -> anyhow::Result<()> {
    let objects = machine_git.join("objects");
    let Ok(top) = std::fs::read_dir(&objects) else { return Ok(()) };
    for folder in top.filter_map(Result::ok) {
        let Ok(name) = folder.file_name().into_string() else { continue };
        let loose = name.len() == 2 && is_hex(&name);
        if !(loose || name == "pack") || !folder.file_type().is_ok_and(|kind| kind.is_dir()) {
            continue;
        }
        for file in std::fs::read_dir(folder.path())?.filter_map(Result::ok) {
            let Ok(file_name) = file.file_name().into_string() else { continue };
            let wanted = if loose {
                matches!(file_name.len(), 38 | 62) && is_hex(&file_name)
            } else {
                file_name
                    .strip_prefix("pack-")
                    .and_then(|rest| rest.strip_suffix(".pack"))
                    .is_some_and(|id| matches!(id.len(), 40 | 64) && is_hex(id))
            };
            if !wanted || !file.file_type().is_ok_and(|kind| kind.is_file()) {
                continue;
            }
            let target = quarantine.join("objects").join(&name).join(&file_name);
            std::fs::create_dir_all(target.parent().context("no parent")?)?;
            std::fs::copy(file.path(), &target)?;
            if !loose {
                checked(quarantine_git(quarantine).arg("index-pack").arg(&target)).with_context(
                    || format!("the machine's {name}/{file_name} is not a valid pack"),
                )?;
            }
        }
    }
    Ok(())
}

/// Makes the quarantine: an empty bare repository of this command's own,
/// whose object store borrows this repository's.
pub(super) fn quarantined(quarantine: &Path, common_dir: &Path) -> anyhow::Result<()> {
    let format = output(
        Command::new("git").arg("-C").arg(common_dir).args(["rev-parse", "--show-object-format"]),
    )?
    .unwrap_or_else(|| "sha1".into());
    checked(
        clean(Command::new("git"))
            .args(["init", "--quiet", "--bare", "--template="])
            .arg(format!("--object-format={}", format.trim()))
            .arg(quarantine),
    )?;
    let objects = std::fs::canonicalize(common_dir.join("objects"))?;
    let objects = objects.to_str().context("the repository's path is not UTF-8")?;
    std::fs::create_dir_all(quarantine.join("objects/info"))?;
    std::fs::write(quarantine.join("objects/info/alternates"), format!("{objects}\n"))?;
    // A shallow clone's boundary: without it, an ancestry walk from the machine's commit runs
    // past the oldest commit this Mac has, fails on the missing parent, and a plain commit on
    // the machine reads as rewritten history.
    match std::fs::read(common_dir.join("shallow")) {
        Ok(shallow) => std::fs::write(quarantine.join("shallow"), shallow)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).context("cannot read the repository's shallow file"),
    }
    Ok(())
}

/// Copies the machine's objects this Mac did not push into the quarantine:
/// loose objects, and pack data that git indexes itself. Nothing else of
/// `objects/` (alternates, info, pack indexes) is read.
fn copy_objects(
    remote: &mut Remote,
    remote_git: &str,
    quarantine: &Path,
    manifest: &Manifest,
) -> anyhow::Result<()> {
    let objects = format!("{remote_git}/objects");
    let Some(top) = remote.list(&objects)? else { return Ok(()) };
    let pushed = |relative: &str, revision: &Option<String>| {
        manifest
            .files
            .get(&format!(".git/objects/{relative}"))
            .is_some_and(|file| Some(&file.revision) == revision.as_ref())
    };
    for (name, entry) in top {
        let loose = name.len() == 2 && is_hex(&name);
        if entry.kind != "dir" || !(loose || name == "pack") {
            continue;
        }
        let Some(files) = remote.list(&format!("{objects}/{name}"))? else { continue };
        for (file, found) in files {
            let relative = format!("{name}/{file}");
            let wanted = if loose {
                matches!(file.len(), 38 | 62) && is_hex(&file)
            } else {
                file.strip_prefix("pack-")
                    .and_then(|rest| rest.strip_suffix(".pack"))
                    .is_some_and(|id| matches!(id.len(), 40 | 64) && is_hex(id))
            };
            if found.kind != "file" || !wanted || pushed(&relative, &found.revision) {
                continue;
            }
            let target = quarantine.join("objects").join(&relative);
            std::fs::create_dir_all(target.parent().context("no parent")?)?;
            let mut out = File::create(&target)?;
            let source = format!("{objects}/{relative}");
            if remote.read_into(&source, &mut out)?.is_none() {
                drop(out);
                std::fs::remove_file(&target)?;
                continue;
            }
            if !loose {
                checked(quarantine_git(quarantine).arg("index-pack").arg(&target))
                    .with_context(|| format!("the machine's {relative} is not a valid pack"))?;
            }
        }
    }
    Ok(())
}

fn is_hex(text: &str) -> bool {
    text.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// The tree the machine's staged entries make (`entries`: its index's
/// `ls-files --stage -z`), as a commit of the quarantine; None when it
/// can't make one (unmerged entries, a missing object). The tree is built
/// from the entries in a new index, never from the machine's index's own
/// cached trees, which could name any tree.
fn staged_commit(quarantine: &Path, entries: &Path) -> anyhow::Result<Option<String>> {
    let index = quarantine.join("rebuilt-index");
    let _ = std::fs::remove_file(&index);
    let built = quarantine_git(quarantine)
        .env("GIT_INDEX_FILE", &index)
        .args(["update-index", "-z", "--index-info"])
        .stdin(Stdio::from(File::open(entries)?))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .context("cannot run git")?;
    if !built.success() {
        return Ok(None);
    }
    let tree = quarantine_git(quarantine)
        .env("GIT_INDEX_FILE", &index)
        .arg("write-tree")
        .output()
        .context("cannot run git")?;
    if !tree.status.success() {
        return Ok(None);
    }
    let tree = String::from_utf8_lossy(&tree.stdout).trim().to_string();
    let commit = checked(
        quarantine_git(quarantine)
            .args(["-c", "user.name=cmux", "-c", "user.email=cmux@localhost"])
            .args(["commit-tree", "-m", "cmux sync pull: staged on the machine"])
            .arg(tree),
    )?;
    Ok(Some(String::from_utf8_lossy(&commit).trim().to_string()))
}

/// Where [`keep`] keeps the machine's commits for the workspace `name`: outside `refs/heads`, so no
/// branch, checkout or `git branch` shows it.
pub(super) fn kept_ref(name: &str) -> String {
    format!("refs/cmux/bring-back/{name}")
}

/// Keeps the machine's commit `head` (in `quarantine`, the pull's quarantine repository) in the
/// working copy at `folder` as [`kept_ref`]: fetched with every object checked, replacing what an
/// earlier pull kept there. A pull that can't move the branch (both sides committed, a rewritten
/// history) loses none of the machine's commits; nothing else here changes.
pub(super) fn keep(
    folder: &Path,
    quarantine: &Path,
    head: &str,
    name: &str,
) -> anyhow::Result<String> {
    let kept = kept_ref(name);
    set_ref(quarantine, "refs/cmux-sync/kept", head)?;
    checked(
        local(folder)
            .args(["-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true"])
            .args(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head"])
            .args(["--no-recurse-submodules", "--no-auto-gc"])
            .arg(quarantine)
            .arg(format!("+refs/cmux-sync/kept:{kept}")),
    )
    .context("cannot keep the machine's commits")?;
    Ok(kept)
}

fn set_ref(quarantine: &Path, name: &str, id: &str) -> anyhow::Result<()> {
    checked(quarantine_git(quarantine).args(["update-ref", name, id]))?;
    Ok(())
}

/// git in the working copy at `folder`, with the person's own settings.
pub(super) fn local(folder: &Path) -> Command {
    let mut command = Command::new("git");
    command.arg("-C").arg(folder);
    command
}

/// git in the quarantine, with no global or system settings.
pub(super) fn quarantine_git(quarantine: &Path) -> Command {
    let mut command = clean(Command::new("git"));
    command.arg("--git-dir").arg(quarantine);
    command
}

fn clean(mut command: Command) -> Command {
    command
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_OBJECT_DIRECTORY")
        .env_remove("GIT_ALTERNATE_OBJECT_DIRECTORIES");
    command
}

/// The command's stdout, or an error with its stderr.
pub(super) fn checked(command: &mut Command) -> anyhow::Result<Vec<u8>> {
    let output = {
        let name = crate::link::spans::git_name(command.get_args());
        crate::link::spans::time(&name, || command.output())
    }
    .context("cannot run git")?;
    if !output.status.success() {
        bail!("git: {}", String::from_utf8_lossy(&output.stderr).trim());
    }
    Ok(output.stdout)
}

/// The command's stdout as text; None when it exits 1 (a question answered
/// "no"); an error otherwise.
fn output(command: &mut Command) -> anyhow::Result<Option<String>> {
    let output = {
        let name = crate::link::spans::git_name(command.get_args());
        crate::link::spans::time(&name, || command.output())
    }
    .context("cannot run git")?;
    match output.status.code() {
        Some(0) => Ok(Some(String::from_utf8_lossy(&output.stdout).into_owned())),
        Some(1) => Ok(None),
        _ => bail!("git: {}", String::from_utf8_lossy(&output.stderr).trim()),
    }
}

fn digest_file(path: &Path) -> anyhow::Result<String> {
    digest_reader(&mut File::open(path)?)
}

fn digest_reader(reader: &mut dyn std::io::Read) -> anyhow::Result<String> {
    let mut hash = Sha256::new();
    std::io::copy(reader, &mut hash)?;
    Ok(hash.finalize().iter().map(|byte| format!("{byte:02x}")).collect())
}

#[cfg(test)]
#[path = "git_back_tests.rs"]
mod tests;

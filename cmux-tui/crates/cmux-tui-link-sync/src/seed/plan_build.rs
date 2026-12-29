use super::*;

/// The working copy at `folder` as a seed would send it now: HEAD and its
/// branch, and the INDEX and WORK commits [`plan`] would make (written to
/// the repository's object store, unreferenced). `cmux link seed pull`
/// compares them with the seed's.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Current {
    pub head_ref: Option<String>,
    pub head: String,
    pub index: String,
    pub work: String,
}

pub fn current(folder: &Path) -> Result<Current, Fallback> {
    let repo = Here::open(folder)?;
    let scratch = Scratch::new()?;
    let sparse_checkout =
        git::optional(git::at(&repo.top).args(["config", "--bool", "core.sparseCheckout"]));
    let made = commits(&repo, &scratch, sparse_checkout.as_deref() == Some("true"))?;
    Ok(Current { head_ref: repo.head_ref, head: repo.head, index: made.index, work: made.work })
}

/// The INDEX and WORK commits of a seed, and what WORK left out.
pub(crate) struct Commits {
    pub(crate) index: String,
    pub(crate) work: String,
    pub(crate) skipped: Vec<Skipped>,
    pub(crate) sparse: Option<String>,
    /// `ls-files -z --others --exclude-standard`, as [`untracked_left_out`] read it.
    pub(crate) untracked: Vec<u8>,
}

pub(crate) fn build(
    repo: &Repo,
    out_bundle: &Path,
    since: &Since<'_>,
    bases: Vec<String>,
) -> Result<Planned, Fallback> {
    let (submodules, submodule_work, staged) = submodules(repo)?;
    let scratch = Scratch::new()?;
    let Commits { index: index_commit, work: work_commit, mut skipped, sparse, untracked } =
        commits(repo, &scratch, repo.sparse_checkout)?;
    let store = scratch.0.join("store.git");
    git::output(git::at(&scratch.0).args(["init", "-q", "--bare", "--template="]).arg(&store))
        .map_err(|error| failed("making the scratch repository", error))?;
    borrow_objects(repo, &store)?;
    let stash = repo.refs().stash.clone();
    let lfs_attributes = lfs_attributes(repo, attribute_files(&staged, &untracked), &skipped);
    skipped.extend(submodule_work);
    let lfs_files = if super::super::lfs::enabled() {
        super::super::lfs::scan(&repo.top, &repo.paths.lfs, &work_commit)
    } else {
        Vec::new()
    };
    skipped.extend(super::super::lfs::skipped(&lfs_files));

    let mut refs = vec![
        ("refs/cmux-seed/head", repo.head.as_str()),
        ("refs/cmux-seed/index", index_commit.as_str()),
        ("refs/cmux-seed/work", work_commit.as_str()),
    ];
    if let Some(stash) = &stash {
        refs.push(("refs/cmux-seed/stash", stash.as_str()));
    }
    // WORK's parents are INDEX and HEAD. The stash ref is independent of all three.
    let (base, unchanged) = match since {
        Since::Base(base) => ((*base).to_string(), false),
        Since::Previous(previous) => {
            (previous.work.clone(), previous.work == work_commit && previous.stash == stash)
        }
    };
    // A stash-only deletion has no new Git object. Git refuses an empty bundle,
    // so carry a tiny synthetic commit, excluded from the destination's seed record.
    // WORK remains stable: the next unchanged delta stays a zero-byte send.
    let stash_clear_marker = if let Since::Previous(previous) = since
        && previous.stash.is_some()
        && stash.is_none()
        && previous.work == work_commit
    {
        let tree =
            git::text(git::at(&repo.top).args(["rev-parse", &format!("{work_commit}^{{tree}}")]))
                .map_err(|error| failed("reading the work tree", error))?;
        Some(commit(repo, &tree, &previous.work, "cmux seed stash cleared")?)
    } else {
        None
    };
    if let Some(marker) = &stash_clear_marker {
        refs.push(("refs/cmux-seed/stash-cleared", marker.as_str()));
    }
    let mut bundle_bytes = 0;
    if !unchanged {
        name_refs(&store, &refs)?;
        let mut bundle = git::bare(&store);
        bundle.args(["bundle", "create", "-q"]).arg(out_bundle);
        bundle.args(refs.iter().map(|(name, _)| *name));
        match since {
            Since::Base(base) => {
                bundle.arg(format!("^{base}"));
            }
            Since::Previous(previous) => {
                bundle.arg(format!("^{}", previous.work)).arg(format!("^{}", previous.head));
                // The new commits are siblings of the previous ones, not
                // descendants, so git would not look inside the previous
                // trees and would send every unchanged file again. Their
                // trees, excluded too, keep it to what changed.
                for id in [&previous.head, &previous.index, &previous.work] {
                    bundle.arg(format!("^{id}^{{tree}}"));
                }
            }
        }
        run(&mut bundle, "making the bundle")?;
        bundle_bytes = std::fs::metadata(out_bundle)
            .map_err(|error| failed("reading the bundle", error.to_string()))?
            .len();
    }
    let since = match since {
        Since::Base(_) => None,
        Since::Previous(previous) => Some(previous.work.clone()),
    };

    Ok(Planned {
        params: SeedParams {
            url: repo.github.url(),
            repo: repo.github.slug(),
            base,
            head_ref: repo.head_ref.clone(),
            head: repo.head.clone(),
            index: index_commit,
            work: work_commit,
            stash,
            sparse,
            lfs: !lfs_attributes.is_empty(),
            since,
        },
        skipped,
        submodules,
        bases,
        bundle_bytes,
        unchanged,
        lfs_attributes,
        lfs_files,
    })
}

/// The INDEX commit (the staged tree on HEAD) and the WORK commit (the
/// working tree with untracked files that are not ignored, less
/// [`untracked_left_out`], on INDEX), built through a copy of the index in
/// `scratch`.
pub(crate) fn commits(
    repo: &Here,
    scratch: &Scratch,
    sparse_checkout: bool,
) -> Result<Commits, Fallback> {
    let index = scratch.0.join("index");
    let real_index = &repo.paths.index;
    if real_index.is_file() {
        std::fs::copy(real_index, &index)
            .map_err(|error| failed("copying the index", error.to_string()))?;
    } else {
        run(repo.scratch_git(&index).args(["read-tree", repo.head.as_str()]), "reading HEAD")?;
    }

    let index_tree = repo.write_tree(&index)?;
    let index_commit = commit(repo, &index_tree, &repo.head, "cmux seed index")?;

    let (skipped, untracked) = untracked_left_out(repo)?;
    let sparse = sparse_patterns(repo, sparse_checkout);
    // In a sparse checkout `--sparse` also takes untracked files outside
    // the patterns; entries git keeps out of the working tree stay as they
    // are either way.
    let sparse_flag: &[&str] = if sparse.is_some() { &["--sparse"] } else { &[] };
    if skipped.is_empty() {
        run(
            repo.scratch_git(&index).args(["add", "-A"]).args(sparse_flag),
            "adding the working tree",
        )?;
    } else {
        // Git add writes blobs to the repository's real object store even
        // with a scratch index. Removing a skipped secret from that index
        // afterwards leaves its unreferenced blob behind, where a fallback
        // whole-repository copy could send it to Cloud.
        //
        // Include everything except the skipped raw paths during the add.
        // NUL-delimited literal pathspecs preserve odd/non-UTF-8 names and
        // avoid treating characters such as '*' or '[' as patterns.
        let list = scratch.0.join("add-pathspecs");
        let mut paths = b".\0".to_vec();
        for item in &skipped {
            paths.extend_from_slice(b":(exclude,literal)");
            paths.extend_from_slice(item.raw.strip_suffix(b"/").unwrap_or(&item.raw));
            paths.push(0);
        }
        write(&list, paths)?;
        run(
            repo.scratch_git(&index)
                .args(["add", "-A", "--pathspec-file-nul"])
                .args(sparse_flag)
                .arg(format!("--pathspec-from-file={}", list.display())),
            "adding the working tree",
        )?;
    }
    if !skipped.is_empty() {
        let list = scratch.0.join("left-out");
        let mut paths = Vec::new();
        for item in &skipped {
            paths.extend_from_slice(item.raw.strip_suffix(b"/").unwrap_or(&item.raw));
            paths.push(0);
        }
        write(&list, paths)?;
        run(
            repo.scratch_git(&index)
                .env("GIT_LITERAL_PATHSPECS", "1")
                .args([
                    "rm",
                    "--cached",
                    "-r",
                    "-f",
                    "-q",
                    "--ignore-unmatch",
                    "--pathspec-file-nul",
                ])
                .args(sparse_flag)
                .arg(format!("--pathspec-from-file={}", list.display())),
            "leaving out secrets",
        )?;
    }
    let work_tree = repo.write_tree(&index)?;
    let work = commit(repo, &work_tree, &index_commit, "cmux seed work")?;
    Ok(Commits { index: index_commit, work, skipped, sparse, untracked })
}

impl Here {
    /// git in the working copy with the scratch index.
    pub(crate) fn scratch_git(&self, index: &Path) -> git::GitCommand {
        let mut command = git::at(&self.top);
        command.env("GIT_INDEX_FILE", index);
        command
    }

    pub(crate) fn write_tree(&self, index: &Path) -> Result<String, Fallback> {
        git::text(self.scratch_git(index).arg("write-tree")).map_err(|error| {
            if error.contains("unmerged") {
                Fallback::new(
                    FallbackCode::Unmerged,
                    "the index has unresolved merge conflicts; resolve them or the folder is copied",
                )
            } else {
                failed("writing a tree", error)
            }
        })
    }
}

pub(crate) fn commit(
    repo: &Here,
    tree: &str,
    parent: &str,
    message: &str,
) -> Result<String, Fallback> {
    git::text(
        git::at(&repo.top)
            .env("GIT_AUTHOR_NAME", SEED_NAME)
            .env("GIT_AUTHOR_EMAIL", SEED_EMAIL)
            .env("GIT_AUTHOR_DATE", SEED_DATE)
            .env("GIT_COMMITTER_NAME", SEED_NAME)
            .env("GIT_COMMITTER_EMAIL", SEED_EMAIL)
            .env("GIT_COMMITTER_DATE", SEED_DATE)
            .args(["commit-tree", "--no-gpg-sign", "-p", parent, "-m", message, tree]),
    )
    .map_err(|error| failed("making a seed commit", error))
}

/// The scratch bare repository at `store` borrows the repository's objects (alternates) and
/// its shallow list, so walks stop where this Mac's history does.
pub(crate) fn borrow_objects(repo: &Repo, store: &Path) -> Result<(), Fallback> {
    std::fs::create_dir_all(store.join("objects/info"))
        .map_err(|error| failed("making the scratch object store", error.to_string()))?;
    write(&store.join("objects/info/alternates"), format!("{}\n", repo.paths.objects.display()))?;
    if repo.paths.shallow.is_file() {
        std::fs::copy(&repo.paths.shallow, store.join("shallow"))
            .map_err(|error| failed("copying the shallow list", error.to_string()))?;
    }
    Ok(())
}

/// Points each of `refs` at its commit in the scratch repository at `store`, in one git.
pub(crate) fn name_refs(store: &Path, refs: &[(&str, &str)]) -> Result<(), Fallback> {
    let cap: usize = refs.iter().map(|(name, id)| 9 + name.len() + id.len()).sum();
    let mut input = String::with_capacity(cap);
    for (name, id) in refs {
        input.push_str("update ");
        input.push_str(name);
        input.push(' ');
        input.push_str(id);
        input.push('\n');
    }
    git::output_fed(git::bare(store).args(["update-ref", "--stdin"]), input.as_bytes())
        .map(drop)
        .map_err(|error| failed("naming the seed commits", error))
}

pub(crate) fn run(command: &mut git::GitCommand, what: &str) -> Result<(), Fallback> {
    git::output(command).map(drop).map_err(|error| failed(what, error))
}

pub(crate) fn write(path: &Path, contents: impl AsRef<[u8]>) -> Result<(), Fallback> {
    std::fs::write(path, contents)
        .map_err(|error| failed(&format!("writing {}", path.display()), error.to_string()))
}

/// An untracked file bigger than this is a big one: it goes in the work
/// commit while it fits [`BIG_UNTRACKED_FILE_CAP`] and what is left of
/// [`BIG_UNTRACKED_TOTAL_CAP`] (RFD 0066 piece 4; it used to stay here).
pub(crate) const BIG_UNTRACKED: u64 = 5 * 1024 * 1024;

/// An untracked file bigger than this stays on this Mac, named with its
/// size: one checkpoint or dataset would outweigh the rest of the seed.
pub const BIG_UNTRACKED_FILE_CAP: u64 = 100_000_000;

/// The most bytes the big untracked files (over [`BIG_UNTRACKED`]) add to a
/// seed together; one that would pass it stays on this Mac, named.
pub const BIG_UNTRACKED_TOTAL_CAP: u64 = 1_000_000_000;

/// Untracked files that are not ignored but stay on this Mac: likely
/// secrets, git repositories nested in the folder (not submodules), heavy
/// folders the project rebuilds on the machine (one entry each, as a copy
/// names them) and big files past [`BIG_UNTRACKED_FILE_CAP`] or, in path
/// order, past what is left of [`BIG_UNTRACKED_TOTAL_CAP`].
/// The listing it read comes along, for [`attribute_files`].
pub(crate) fn untracked_left_out(repo: &Here) -> Result<(Vec<Skipped>, Vec<u8>), Fallback> {
    use std::os::unix::ffi::OsStrExt as _;
    let listed =
        git::output(git::at(&repo.top).args(["ls-files", "-z", "--others", "--exclude-standard"]))
            .map_err(|error| failed("listing untracked files", error))?;
    let mut skipped = Vec::new();
    let mut heavy_named = std::collections::BTreeSet::new();
    let mut big_sent = 0_u64;
    for raw in listed.split(|&byte| byte == 0).filter(|path| !path.is_empty()) {
        let utf8 = std::str::from_utf8(raw).ok();
        if let Some((folder, why)) = utf8.and_then(|name| sync_cli::heavy_folder(&repo.top, name)) {
            if heavy_named.insert(folder.clone()) {
                skipped.push(Skipped {
                    raw: folder.clone().into_bytes(),
                    path: folder,
                    why: why.to_string(),
                });
            }
            continue;
        }
        let mut lossy = None;
        let why = if raw.ends_with(b"/") {
            Some("a separate git repository inside this folder (not a submodule)".to_string())
        } else if let Some(why) = secrets::reason(&repo.top, raw).or_else(|| {
            // A plain copy's credential rule too (`.aws/credentials`, `.config/gh/hosts.yml`).
            if let Some(name) = utf8 {
                skips::credential_text(name)
            } else {
                let text = String::from_utf8_lossy(raw).into_owned();
                let hit = skips::credential_text(&text);
                lossy = Some(text);
                hit
            }
        }) {
            Some(why.to_string())
        } else {
            std::fs::symlink_metadata(repo.top.join(std::ffi::OsStr::from_bytes(raw)))
                .ok()
                .filter(|meta| meta.is_file() && meta.len() > BIG_UNTRACKED)
                .and_then(|meta| big_left_here(meta.len(), &mut big_sent))
        };
        if let Some(why) = why {
            let path = lossy
                .or_else(|| utf8.map(str::to_owned))
                .unwrap_or_else(|| String::from_utf8_lossy(raw).into_owned());
            skipped.push(Skipped { path, why, raw: raw.to_vec() });
        }
    }
    Ok((skipped, listed))
}

/// Why a big untracked file of `len` bytes stays on this Mac, or None when
/// it goes (counted into `sent`, the big files' bytes so far).
pub(crate) fn big_left_here(len: u64, sent: &mut u64) -> Option<String> {
    let size = sync_cli::bytes_text(len);
    if len > BIG_UNTRACKED_FILE_CAP {
        return Some(format!(
            "a big file ({size}) that stays on this Mac: over the seed's {} limit for one untracked file",
            sync_cli::bytes_text(BIG_UNTRACKED_FILE_CAP)
        ));
    }
    if sent.saturating_add(len) > BIG_UNTRACKED_TOTAL_CAP {
        return Some(format!(
            "a big file ({size}) that stays on this Mac: the seed already carries {} of big untracked files, its limit is {}",
            sync_cli::bytes_text(*sent),
            sync_cli::bytes_text(BIG_UNTRACKED_TOTAL_CAP)
        ));
    }
    *sent = sent.saturating_add(len);
    None
}

/// [`submodules`]' answer: the seedable submodules, the work it cannot seed, and the index
/// listing it read.
pub(crate) type SubmoduleScan = (Vec<Submodule>, Vec<Skipped>, Vec<u8>);

/// Each submodule with the commit checked out in it, and the submodules
/// whose uncommitted changes stay on this Mac (the machine gets the
/// commit). One whose commit is not on its remote-tracking refs is local
/// work this plan cannot seed: the machine could not fetch it. The `ls-files -z -s` it read
/// comes along, for [`attribute_files`].
pub(crate) fn submodules(repo: &Repo) -> Result<SubmoduleScan, Fallback> {
    let staged = git::output(git::at(&repo.top).args(["ls-files", "-z", "-s"]))
        .map_err(|error| failed("listing the index", error))?;
    let mut found = Vec::new();
    let mut left_here = Vec::new();
    for (recorded_raw, path_raw) in submodule_entries(&staged) {
        let recorded = String::from_utf8_lossy(recorded_raw).into_owned();
        let path_cow = String::from_utf8_lossy(path_raw);
        let path = path_cow.as_ref();
        let checkout = repo.top.join(path);
        if !checkout.join(".git").exists() {
            found.push(Submodule { path: path.to_string(), commit: recorded });
            continue;
        }
        let local_work = |why: String| {
            Fallback::new(FallbackCode::SubmoduleLocalWork, format!("submodule {path} {why}"))
        };
        let commit = git::optional(git::at(&checkout).args([
            "rev-parse",
            "--verify",
            "-q",
            "HEAD^{commit}",
        ]))
        .ok_or_else(|| local_work("has no commit checked out".to_string()))?;
        let dirty = git::text(git::at(&checkout).args(["status", "--porcelain"]))
            .map_err(|error| failed(&format!("reading submodule {path}"), error))?;
        if !dirty.is_empty() {
            let folder = format!("{path}/");
            left_here.push(Skipped {
                raw: folder.clone().into_bytes(),
                path: folder,
                why: "a submodule's uncommitted changes stay on this Mac".to_string(),
            });
        }
        let on_remote = git::optional(git::at(&checkout).args([
            "for-each-ref",
            "--count=1",
            "--format=%(refname)",
            "--contains",
            commit.as_str(),
            "refs/remotes",
        ]));
        if on_remote.is_none() {
            return Err(local_work(format!("is at {commit}, which is not on its remote")));
        }
        found.push(Submodule { path: path.to_string(), commit });
    }
    Ok((found, left_here, staged))
}

/// The sparse-checkout patterns when sparse checkout is on.
pub(crate) fn sparse_patterns(repo: &Here, sparse_checkout: bool) -> Option<String> {
    sparse_checkout
        .then(|| std::fs::read_to_string(&repo.paths.sparse_checkout).unwrap_or_default())
}

/// The `.gitattributes` files among the untracked listing (`ls-files -z --others
/// --exclude-standard`) and the index (`ls-files -z -s`), in the order one
/// `ls-files --cached --others -- ':(glob)**/.gitattributes'` lists them: untracked first.
pub(crate) fn attribute_files<'a>(
    staged: &'a [u8],
    untracked: &'a [u8],
) -> impl Iterator<Item = &'a [u8]> {
    let untracked = untracked.split(|byte| *byte == 0);
    // `MODE OID STAGE\tPATH`.
    let staged = staged
        .split(|byte| *byte == 0)
        .filter_map(|entry| entry.splitn(2, |byte| *byte == b'\t').nth(1));
    untracked
        .chain(staged)
        .filter(|path| *path == b".gitattributes".as_slice() || path.ends_with(b"/.gitattributes"))
}

/// The `.gitattributes` files in the working tree (tracked, or untracked and
/// going) that name `filter=lfs`, from the top, out of `listed`. The seed uses LFS when any does.
/// Extracts `(recorded_oid, path)` byte slices for every `160000` gitlink entry in
/// `git ls-files -z -s` output without UTF-8 scanning or allocating on regular files.
pub(crate) fn submodule_entries(staged: &[u8]) -> impl Iterator<Item = (&[u8], &[u8])> {
    staged.split(|&byte| byte == 0).filter_map(|entry| {
        let rest = entry.strip_prefix(b"160000")?;
        match rest.first().copied() {
            Some(b' ') => {
                let after = &rest[1..];
                let tab = after.iter().position(|&b| b == b'\t')?;
                let (meta, path) = (after.get(..tab)?, after.get(tab + 1..)?);
                let oid = meta.split(|&b| b == b' ').next().unwrap_or_default();
                Some((oid, path))
            }
            Some(b'\t') => Some((&b""[..], rest.get(1..)?)),
            _ => None,
        }
    })
}

pub(crate) fn lfs_attributes<'a>(
    repo: &Repo,
    listed: impl Iterator<Item = &'a [u8]>,
    skipped: &[Skipped],
) -> Vec<String> {
    listed
        .filter(|path| !path.is_empty())
        .map(|path| String::from_utf8_lossy(path).into_owned())
        .filter(|path| !skipped.iter().any(|item| &item.path == path))
        .filter(|path| {
            std::fs::read(repo.top.join(path))
                .is_ok_and(|text| String::from_utf8_lossy(&text).contains("filter=lfs"))
        })
        .collect()
}

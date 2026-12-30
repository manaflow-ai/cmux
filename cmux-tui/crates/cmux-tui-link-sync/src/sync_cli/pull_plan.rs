use super::*;

/// One working copy a pull brings back: the folder, or a repository inside it.
pub(crate) struct Scope<'a> {
    /// Its folder from the top, ending in `/` (empty for the top).
    pub(crate) prefix: String,
    pub(crate) local: PathBuf,
    pub(crate) remote_root: String,
    /// The part of the record under it, by paths from it ([`within`]): the record itself for
    /// the top.
    pub(crate) manifest: std::borrow::Cow<'a, Manifest>,
    pub(crate) git: Option<GitDirs>,
    pub(crate) plain_in_git: bool,
}

/// What a pull would do in one [`Scope`], by paths from it.
pub(crate) struct ScopePlan {
    pub(crate) planned: Vec<Planned>,
    pub(crate) conflicts: Vec<String>,
    pub(crate) reasons: Vec<String>,
    pub(crate) overlaps: Vec<(String, Vec<u8>)>,
    pub(crate) beside: Vec<(String, PathBuf)>,
    pub(crate) git_plan: Option<GitPlan>,
    /// The machine's commit, when it differs from the record's and the git leg put it in the
    /// quarantine (the quarantine repository, the commit): what a per-file pull keeps as a ref.
    pub(crate) machine_commit: Option<(PathBuf, String)>,
    pub(crate) unchanged: u64,
    pub(crate) skipped: u64,
    /// The repositories inside it that come back each by its own pull ([`own_repository`]).
    pub(crate) repositories: Vec<String>,
}

/// The part of `manifest` under the folder `dir`, by paths from it: its files, links, git state
/// and the repositories inside it.
pub(crate) fn within(manifest: &Manifest, dir: &str) -> Manifest {
    let prefix = format!("{dir}/");
    fn under<T: Clone>(map: &BTreeMap<String, T>, prefix: &str) -> BTreeMap<String, T> {
        map.range(prefix.to_owned()..)
            .take_while(|(path, _)| path.starts_with(prefix))
            .filter_map(|(path, value)| {
                path.strip_prefix(prefix).map(|path| (path.to_owned(), value.clone()))
            })
            .collect()
    }
    Manifest {
        version: manifest.version,
        files: under(&manifest.files, &prefix),
        git: manifest.repos.get(dir).cloned(),
        links: under(&manifest.links, &prefix),
        projected: manifest.projected,
        repos: under(&manifest.repos, &prefix),
    }
}

/// Whether the fenced folder `dir` is a repository both sides have, which comes back by a pull of
/// its own: a `.git` folder (not a link or a file) here and on the machine, under that very name
/// on this Mac, no hooks folder, nothing of git's own above it.
pub(crate) fn own_repository(
    remote: &mut Remote,
    local: &Path,
    remote_root: &str,
    dir: &str,
    hooks: &[String],
) -> anyhow::Result<bool> {
    if dir.is_empty()
        || !names::safe_relative(dir)
        || hooks.iter().any(|folder| names::folded_within(folder, dir))
    {
        return Ok(false);
    }
    let (parent, name) = dir.rsplit_once('/').unwrap_or(("", dir));
    if !local_names(local, parent).iter().any(|here| here == name) {
        return Ok(false);
    }
    let at = local.join(dir);
    let plain_dir = |path: &Path| std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_dir());
    if !plain_dir(&at) || !plain_dir(&at.join(".git")) {
        return Ok(false);
    }
    let machine = remote.stat(&format!("{remote_root}/{dir}/.git"))?;
    Ok(machine.is_some_and(|stat| stat.get("kind").and_then(Value::as_str) == Some("dir")))
}

/// Plans the pull of one [`Scope`]: nothing here changes. New paths are named to `keep_new` and
/// `skips` by their path from the top.
pub(crate) fn plan_scope(
    remote: &mut Remote,
    scope: &Scope<'_>,
    staging: &Staging,
    quarantine: &Path,
    keep_new: &dyn Fn(&str) -> bool,
    links_ok: bool,
    skips: &mut Skips,
) -> anyhow::Result<ScopePlan> {
    let Scope { prefix, local, remote_root, manifest, git, plain_in_git } = scope;
    let (local, remote_root, plain_in_git) = (local.as_path(), remote_root.as_str(), *plain_in_git);
    let manifest: &Manifest = manifest;
    let root = Dir::open(local)?;
    let hooks = if git.is_some() { hook_folders(local)? } else { Vec::new() };
    let MachineFiles { found, mut skipped, mut fenced } =
        machine_files(remote, remote_root, local, git.is_some(), manifest, &hooks)?;
    let mut symlinks_served = true;
    // A repository here in a folder the push sent, whether or not the
    // machine still lists it: nothing in it is deleted.
    for dir in pushed_folders(manifest) {
        if !fenced.iter().any(|folder| names::folded_within(&dir, folder))
            && local_names(local, &dir)
                .iter()
                .any(|name| names::is_dotgit(name) || names::is_repository_marker(name))
        {
            fenced.insert(dir);
        }
    }
    let mut conflicts = Vec::new();
    let mut reasons = Vec::new();
    // Text files both sides changed on the same lines: their merge.
    let mut overlaps: Vec<(String, Vec<u8>)> = Vec::new();
    // Projected files both sides changed: the machine's version, staged, to go beside this Mac's.
    let mut beside: Vec<(String, PathBuf)> = Vec::new();
    let mut planned = Vec::new();
    let mut unchanged = 0u64;
    let mut paths: BTreeSet<&String> = manifest
        .files
        .keys()
        .filter(|path| is_tree_path(path))
        .filter(|path| !fenced.iter().any(|folder| names::folded_within(path, folder)))
        .collect();
    paths.extend(
        manifest
            .links
            .keys()
            .filter(|path| is_tree_path(path))
            .filter(|path| !fenced.iter().any(|folder| names::folded_within(path, folder))),
    );
    paths.extend(found.keys());
    // Every symlink of the machine's, read once: a text is checked through
    // these and this Mac's own, so a chain of links never climbs out.
    let mut machine_links: BTreeMap<String, Option<String>> = BTreeMap::new();
    if links_ok {
        for (relative, kind) in &found {
            if matches!(kind, Found::Link) {
                let target = format!("{remote_root}/{relative}");
                let text = machine_link(remote, &target, &mut symlinks_served)?;
                machine_links.insert(relative.clone(), text);
            }
        }
    }
    // Looked up as this Mac's disk compares names: `d/UP` is `d/up` here.
    let mut folded_links: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for (relative, text) in &machine_links {
        if let Some(text) = text {
            folded_links.entry(names::folded_path(relative)).or_default().push(text.clone());
        }
    }
    let links_at = |path: &str| -> Vec<String> {
        let mut texts: Vec<String> =
            folded_links.get(&names::folded_path(path)).cloned().unwrap_or_default();
        let here = local.join(path);
        if std::fs::symlink_metadata(&here).is_ok_and(|meta| meta.file_type().is_symlink())
            && let Some(text) =
                std::fs::read_link(&here).ok().and_then(|text| text.to_str().map(str::to_string))
        {
            texts.push(text);
        }
        texts
    };
    // Every name of the base and the machine, and each folder above one, as the Mac's disk compares
    // names: made when the machine has a new path.
    let mut folded_names: Option<BTreeMap<String, BTreeSet<&str>>> = None;
    for relative in paths {
        let listed = manifest.files.get(relative);
        // A projected folder's file the machine changed or deleted: its base is this Mac's file
        // while it is still as projected, else unknown (both changed).
        let resolved = match (listed, found.get(relative)) {
            (Some(pushed), Some(Found::File(revision)))
                if revision.as_ref() == Some(&pushed.revision) =>
            {
                None
            }
            (Some(pushed), _) if super::super::project::is_stand_in(&pushed.sha256) => {
                Some(projected_base(&root, relative, pushed)?)
            }
            _ => None,
        };
        let base = resolved.as_ref().or(listed);
        let pushed_link = manifest.links.get(relative);
        let pushed_side = match (base, pushed_link) {
            (Some(pushed), _) => {
                Side::File { sha256: pushed.sha256.clone(), permissions: pushed.permissions }
            }
            (None, Some(linked)) => Side::Link(linked.target.clone()),
            (None, None) => Side::Missing,
        };
        // This Mac's own text of a link the push wrote relative.
        let pushed_here = match pushed_link.and_then(|linked| linked.here.clone()) {
            Some(text) if base.is_none() => Side::Link(text),
            _ => pushed_side.clone(),
        };
        let target = format!("{remote_root}/{relative}");
        let (machine, staged) = match found.get(relative) {
            None => (Side::Missing, None),
            Some(Found::Other) => (Side::Other, None),
            Some(Found::Link) if !links_ok => (Side::Other, None),
            // A link at a hooks folder or above one would hand git hooks
            // the machine chose.
            Some(Found::Link)
                if !hooks.is_empty() && {
                    let folded_rel = names::folded_path(relative);
                    hooks.iter().any(|folder| {
                        let folded_hook = names::folded_path(folder);
                        folded_hook == folded_rel
                            || folded_hook
                                .strip_prefix(folded_rel.as_str())
                                .is_some_and(|rest| rest.starts_with('/'))
                    })
                } =>
            {
                skips.note(
                    &format!("{prefix}{relative}"),
                    super::super::skips::Why::SymlinkIntoRepository,
                );
                continue;
            }
            Some(Found::Link) => match machine_links.get(relative).cloned().flatten() {
                // Only a text that stays inside, through every link on its
                // way on either side, comes back.
                Some(text)
                    if links::resolve(links::parent_of(relative), &text).is_some()
                        && links::reaches_inside(links::parent_of(relative), &text, &links_at) =>
                {
                    (Side::Link(text), None)
                }
                Some(text) => {
                    skips.note(&format!("{prefix}{relative}"), links::refused(&text));
                    continue;
                }
                None => (Side::Other, None),
            },
            Some(Found::File(revision)) => {
                if base.is_some_and(|pushed| Some(&pushed.revision) == revision.as_ref()) {
                    unchanged += 1;
                    continue;
                }
                let staged = staging.stage(remote, &target)?;
                let side =
                    Side::File { sha256: staged.sha256.clone(), permissions: staged.permissions };
                (side, Some(staged))
            }
        };
        if machine == pushed_side {
            unchanged += 1;
            continue;
        }
        let new = base.is_none() && pushed_link.is_none();
        if new
            && (is_new_and_kept_out(relative, &machine)
                || !keep_new(&format!("{prefix}{relative}")))
        {
            skipped += 1;
            continue;
        }
        // A new name that a Mac's disk reads as another one (`Readme.md` beside `README.md`, or
        // below `SRC/` beside `src/`) would land on it there: a conflict, never an overwrite.
        if new {
            let names = folded_names.get_or_insert_with(|| {
                folded_index(manifest.files.keys().chain(manifest.links.keys()).chain(found.keys()))
            });
            if let Some(other) = folds_onto(names, relative) {
                reasons.push(format!(
                    "{relative}: a Mac's disk reads it as {other}, so it can't come back beside it"
                ));
                conflicts.push(relative.clone());
                continue;
            }
        }
        let here = local_side(&root, relative)?;
        // The three-tree rule (RFD 0140, [`cmux_sync::three_tree`]): the base this Mac kept, this
        // Mac's and the machine's.
        let side = |side: &Side| (*side != Side::Missing).then(|| side.clone());
        let decision = three_tree::decide(
            side(&pushed_here).as_ref(),
            side(&here).as_ref(),
            side(&machine).as_ref(),
        );
        let step = match decision {
            Decision::Nothing | Decision::RecordSynced(_) => match &machine {
                Side::Link(text) => Step::SettleLink(text.clone()),
                _ => Step::Settle(staged.map(|staged| staged.pushed())),
            },
            // Only this Mac changed it: this Mac's stays, and the next push sends it.
            Decision::Push(_) => {
                unchanged += 1;
                continue;
            }
            // Both changed it, or one side deleted what the other edited: a conflict, named and
            // never decided here. Two text edits are merged by line when they do not overlap.
            Decision::Conflict(_) => {
                let merged = match (&pushed_side, &here, &machine, &staged) {
                    (
                        Side::File { sha256: base_sha, permissions: base_mode },
                        Side::File { sha256: here_sha, permissions: here_mode },
                        Side::File { sha256: machine_sha, permissions: machine_mode },
                        Some(staged),
                    ) => merge::merge(
                        &root,
                        relative,
                        &merge::Version { sha256: base_sha, permissions: *base_mode },
                        &merge::Version { sha256: here_sha, permissions: *here_mode },
                        &merge::Version { sha256: machine_sha, permissions: *machine_mode },
                        &staging.0.join(&staged.name),
                    )?,
                    _ => merge::Merged::Whole,
                };
                match (merged, staged) {
                    (merge::Merged::Clean { bytes, permissions }, Some(staged)) => {
                        let (name, sha256) = staging.stage_bytes(&bytes, permissions)?;
                        Step::Merged { staged: name, sha256, permissions, machine: staged.pushed() }
                    }
                    (merge::Merged::Overlap(bytes), _) => {
                        overlaps.push((relative.clone(), bytes));
                        conflicts.push(relative.clone());
                        continue;
                    }
                    (_, staged) => {
                        // A projected file both sides changed has no base to merge against: the
                        // machine's version goes beside this Mac's, never over it.
                        if base.is_some_and(|pushed| {
                            super::super::project::is_stand_in(&pushed.sha256)
                        }) {
                            match staged {
                            Some(staged) => {
                                beside.push((relative.clone(), staging.0.join(&staged.name)));
                            }
                            None => reasons.push(format!(
                                "{relative}: changed on this Mac since it was projected, and the \
                                 machine changed it too"
                            )),
                        }
                        }
                        conflicts.push(relative.clone());
                        continue;
                    }
                }
            }
            // Only the machine changed it: the machine's comes back.
            Decision::Apply(_) => match (machine, staged) {
                (Side::File { .. }, Some(staged)) => Step::Write {
                    permissions: staged.permissions,
                    revision: staged.revision,
                    sha256: staged.sha256,
                    staged: staged.name,
                },
                (Side::Missing, _) => Step::Delete,
                (Side::Link(text), _) => Step::Link(text),
                _ => {
                    conflicts.push(relative.clone());
                    continue;
                }
            },
        };
        planned.push(Planned { relative: relative.clone(), local: here, step });
    }
    drop(folded_names);

    let mut git_plan: Option<GitPlan> = None;
    let mut machine_commit = None;
    if let Some(dirs) = git.as_ref().filter(|_| !plain_in_git) {
        let at = git_back::Where { folder: local, common_dir: &dirs.common, staging: quarantine };
        match git_back::plan(remote, remote_root, &at, manifest, &hooks)? {
            Ok(plan) => git_plan = plan,
            Err(git_conflicts) => {
                for (path, why) in git_conflicts {
                    reasons.push(format!("{path}: {why}"));
                    conflicts.push(path);
                }
            }
        }
        // The git leg made a quarantine only when the machine's git state moved.
        let held = quarantine.join("quarantine.git");
        if held.is_dir()
            && let (_, Some(commit)) =
                git_back::machine_head(remote, &format!("{remote_root}/.git"))?
            && manifest.git.as_ref().and_then(|base| base.head.as_ref()) != Some(&commit)
        {
            machine_commit = Some((held, commit));
        }
    }
    let mut repositories = Vec::new();
    for dir in &fenced {
        if own_repository(remote, local, remote_root, dir, &hooks)? {
            repositories.push(dir.clone());
        }
    }
    Ok(ScopePlan {
        planned,
        conflicts,
        reasons,
        overlaps,
        beside,
        git_plan,
        machine_commit,
        unchanged,
        skipped,
        repositories,
    })
}

/// Puts back what `transaction` changed after `error`. A file that changed
/// here during the pull is a conflict; what could not be put back stays in
/// the staging folder, which the answer names.
pub(crate) fn undone(
    transaction: Transaction,
    staging: &Staging,
    error: anyhow::Error,
) -> anyhow::Result<Pulled> {
    if let Err(left) = transaction.roll_back() {
        staging.keep();
        return Err(error.context(format!(
            "cmux could not put back {}; what it moved aside is in {}",
            left.join(", "),
            staging.0.display()
        )));
    }
    if let Some(changed) = error.downcast_ref::<place::Changed>() {
        return Ok(Pulled::Conflict(vec![changed.0.clone()], Vec::new(), Vec::new()));
    }
    Err(error)
}

/// Applies the planned steps through `transaction`, recording each in
/// `next`: written, deleted and bytes written.
pub(crate) fn apply(
    transaction: &mut Transaction,
    staging: &Staging,
    planned: Vec<Planned>,
    next: &mut Manifest,
) -> anyhow::Result<(u64, u64, u64)> {
    let (mut written, mut deleted, mut bytes) = (0u64, 0u64, 0u64);
    for step in planned {
        match step.step {
            Step::Write { staged, permissions, revision, sha256 } => {
                bytes += std::fs::metadata(staging.0.join(&staged))?.len();
                if let Side::Link(text) = &step.local {
                    transaction.remove_link(&step.relative, text)?;
                }
                transaction.write(&step.relative, &staged, expected(&step.local).as_ref())?;
                written += 1;
                next.links.remove(&step.relative);
                next.files.insert(step.relative, Pushed { sha256, permissions, revision });
            }
            Step::Delete => {
                match (&step.local, expected(&step.local)) {
                    (Side::Link(text), _) => transaction.remove_link(&step.relative, text)?,
                    (_, Some(expected)) => transaction.delete(&step.relative, &expected)?,
                    (_, None) => bail!("{} here is not a file", step.relative),
                }
                deleted += 1;
                next.files.remove(&step.relative);
                next.links.remove(&step.relative);
            }
            Step::Link(text) => {
                match (&step.local, expected(&step.local)) {
                    (Side::Link(old), _) => transaction.remove_link(&step.relative, old)?,
                    (_, Some(expected)) => transaction.delete(&step.relative, &expected)?,
                    (_, None) => {}
                }
                transaction.link(&step.relative, &text)?;
                written += 1;
                next.files.remove(&step.relative);
                next.links.insert(step.relative, Linked { target: text, here: None });
            }
            Step::Merged { staged, machine, .. } => {
                bytes += std::fs::metadata(staging.0.join(&staged))?.len();
                transaction.write(&step.relative, &staged, expected(&step.local).as_ref())?;
                written += 1;
                next.links.remove(&step.relative);
                next.files.insert(step.relative, machine);
            }
            Step::Settle(Some(pushed)) => {
                next.links.remove(&step.relative);
                next.files.insert(step.relative, pushed);
            }
            Step::Settle(None) => {
                next.files.remove(&step.relative);
                next.links.remove(&step.relative);
            }
            Step::SettleLink(text) => {
                next.files.remove(&step.relative);
                next.links.insert(step.relative, Linked { target: text, here: None });
            }
        }
    }
    Ok((written, deleted, bytes))
}

//! The facts the plan needs, gathered from disk and git: whether each
//! repository is still a repository, its worktrees (`git worktree list`),
//! its settings, and for each workspace whether its folder is one of those
//! worktrees, whether its archive commit or branch still exists, and its
//! linked chats. Read-only.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::catalog::{Catalog, Repo, Workspace};
use crate::chats::{self, ChatLink};
use crate::git;
use crate::settings::{self, RepoSettings};

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Facts {
    /// By repo id.
    pub repos: BTreeMap<String, RepoFacts>,
    /// By workspace id.
    pub workspaces: BTreeMap<String, WorkspaceFacts>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct RepoFacts {
    /// Why the root is not a usable repository; none when it is.
    pub unusable: Option<String>,
    pub settings: RepoSettings,
    /// Lines of the repository's `.worktreeinclude`, when it has one.
    pub worktreeinclude: Vec<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct WorkspaceFacts {
    pub folder_exists: bool,
    /// `git worktree list` of its repository lists the folder (and does not
    /// call it prunable); the branch it has checked out, if any.
    pub listed: Option<Listed>,
    /// Its archive commit still exists in the repository.
    pub commit_exists: bool,
    /// Its recorded branch is still a local branch.
    pub branch_exists: bool,
    /// Under `~/conductor/cloud-workspaces`: Conductor Cloud's own clone.
    pub cloud: bool,
    pub chats: Option<ChatLink>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Listed {
    pub branch: Option<String>,
}

struct RepoLookup<'a> {
    root: &'a Path,
    overrides: Vec<cmux_git::run::Override>,
    /// Non-prunable linked worktrees indexed by raw path (main worktree excluded).
    by_raw: HashMap<PathBuf, Option<String>>,
    /// Same worktrees indexed by canonical path, populated lazily on raw lookup miss.
    by_canon: Option<HashMap<PathBuf, Option<String>>>,
    listing: Vec<git::ListEntry>,
    branches: Option<HashSet<String>>,
    commits: HashSet<String>,
}

impl RepoLookup<'_> {
    fn find_listed(&mut self, path: &Path) -> Option<Listed> {
        if let Some(branch) = self.by_raw.get(path) {
            return Some(Listed { branch: branch.clone() });
        }
        let canon = std::fs::canonicalize(path).ok()?;
        let by_canon = self.by_canon.get_or_insert_with(|| {
            let mut map = HashMap::with_capacity(self.listing.len());
            for entry in self.listing.iter().skip(1).filter(|e| !e.prunable) {
                if let Ok(entry_canon) = std::fs::canonicalize(&entry.path) {
                    map.entry(entry_canon).or_insert_with(|| entry.branch.clone());
                }
            }
            map
        });
        by_canon.get(&canon).map(|branch| Listed { branch: branch.clone() })
    }
}

pub fn inspect(catalog: &Catalog, home: &Path) -> Facts {
    let mut facts = Facts::default();
    let cloud_root = crate::detect::cloud_workspaces_path(home);
    let claude_projects_dir = home.join(".claude").join("projects");
    let claude_dirs = chats::claude_project_dirs(&claude_projects_dir);

    // Pre-collect per-repo branch/commit queries so each repo runs at most one
    // `for-each-ref` and one batched `rev-list` across all its workspaces.
    let mut repo_commits: HashMap<&str, Vec<&str>> = HashMap::new();
    let mut repo_needs_branches: HashSet<&str> = HashSet::new();
    for workspace in &catalog.workspaces {
        if let Some(commit) = workspace.archive_commit.as_deref() {
            repo_commits.entry(workspace.repo_id.as_str()).or_default().push(commit);
        }
        if workspace.branch.is_some() {
            repo_needs_branches.insert(workspace.repo_id.as_str());
        }
    }

    let mut lookups: HashMap<&str, RepoLookup<'_>> = HashMap::with_capacity(catalog.repos.len());
    for repo in &catalog.repos {
        let (repo_facts, lookup) = inspect_repo(
            repo,
            repo_needs_branches.contains(repo.id.as_str()),
            repo_commits.get(repo.id.as_str()).map(Vec::as_slice).unwrap_or(&[]),
        );
        if let Some(lookup) = lookup {
            lookups.insert(repo.id.as_str(), lookup);
        }
        facts.repos.insert(repo.id.clone(), repo_facts);
    }
    for workspace in &catalog.workspaces {
        let lookup = lookups.get_mut(workspace.repo_id.as_str());
        facts.workspaces.insert(
            workspace.id.clone(),
            inspect_workspace(
                workspace,
                lookup,
                &claude_projects_dir,
                claude_dirs.as_ref(),
                &cloud_root,
            ),
        );
    }
    facts
}

fn inspect_repo<'a>(
    repo: &'a Repo,
    need_branches: bool,
    commits_needed: &[&str],
) -> (RepoFacts, Option<RepoLookup<'a>>) {
    let Some(root) = repo.root_path.as_deref() else {
        return (
            RepoFacts { unusable: Some("no folder recorded".into()), ..RepoFacts::default() },
            None,
        );
    };
    if !root.is_dir() {
        let reason = format!("{} no longer exists", root.display());
        return (RepoFacts { unusable: Some(reason), ..RepoFacts::default() }, None);
    }
    let overrides = match git::overrides(root) {
        Ok(ov) => ov,
        Err(reason) => {
            let reason = format!("{} is not a git repository ({reason})", root.display());
            return (RepoFacts { unusable: Some(reason), ..RepoFacts::default() }, None);
        }
    };
    let listing = match git::worktrees_with(root, &overrides) {
        Ok(listing) => listing,
        Err(reason) => {
            let reason = format!("{} is not a git repository ({reason})", root.display());
            return (RepoFacts { unusable: Some(reason), ..RepoFacts::default() }, None);
        }
    };
    let worktreeinclude = std::fs::read_to_string(root.join(".worktreeinclude"))
        .map(|text| text.lines().map(str::to_string).collect())
        .unwrap_or_default();
    let facts = RepoFacts { unusable: None, settings: settings::read(repo, root), worktreeinclude };
    let mut by_raw = HashMap::with_capacity(listing.len());
    for entry in listing.iter().skip(1).filter(|e| !e.prunable) {
        by_raw.entry(entry.path.clone()).or_insert_with(|| entry.branch.clone());
    }
    let branches = need_branches.then(|| git::local_branches(root, &overrides)).flatten();
    let commits = if commits_needed.is_empty() {
        HashSet::new()
    } else {
        git::existing_commits(root, &overrides, commits_needed)
    };
    let lookup = RepoLookup { root, overrides, by_raw, by_canon: None, listing, branches, commits };
    (facts, Some(lookup))
}

fn inspect_workspace(
    workspace: &Workspace,
    mut lookup: Option<&mut RepoLookup<'_>>,
    claude_projects_dir: &Path,
    claude_dirs: Option<&HashSet<std::ffi::OsString>>,
    cloud_root: &Path,
) -> WorkspaceFacts {
    let path = workspace.path.as_deref();
    let folder_exists = path.is_some_and(Path::is_dir);
    // The main worktree is the repository itself, never a workspace to adopt.
    let listed = path
        .filter(|_| folder_exists)
        .and_then(|path| lookup.as_deref_mut().and_then(|repo| repo.find_listed(path)));
    let commit_exists = match (lookup.as_deref(), workspace.archive_commit.as_deref()) {
        (Some(repo), Some(commit)) if !commit.is_empty() => {
            if commit.bytes().any(|b| b.is_ascii_uppercase()) {
                repo.commits.contains(&commit.to_ascii_lowercase())
            } else {
                repo.commits.contains(commit)
            }
        }
        _ => false,
    };
    let branch_exists = match (lookup.as_deref(), workspace.branch.as_deref()) {
        (Some(repo), Some(branch)) => match &repo.branches {
            Some(branches) => branches.contains(branch),
            None => git::has_branch_with(repo.root, &repo.overrides, branch),
        },
        _ => false,
    };
    let chats = match (path, claude_dirs) {
        (Some(path), Some(dirs)) => chats::claude_chats_in(claude_projects_dir, Some(dirs), path),
        _ => None,
    };
    WorkspaceFacts {
        folder_exists,
        listed,
        commit_exists,
        branch_exists,
        cloud: path.is_some_and(|path| path.starts_with(cloud_root)),
        chats,
    }
}

/// A catalog from Conductor's workspaces folder alone, for a machine whose
/// `conductor.db` is gone: each `<repo>/<workspace>` folder that is a linked
/// worktree, under the repository `git worktree list` names first.
pub fn catalog_from_folder(workspaces: &Path) -> Catalog {
    let mut catalog = Catalog { database: workspaces.to_path_buf(), ..Catalog::default() };
    let mut roots: BTreeMap<PathBuf, String> = BTreeMap::new();
    let Ok(repo_dirs) = std::fs::read_dir(workspaces) else { return catalog };
    let mut folders: Vec<PathBuf> = repo_dirs
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_type()
                .map(|ft| ft.is_dir() || (ft.is_symlink() && entry.path().is_dir()))
                .unwrap_or(false)
        })
        .flat_map(|entry| {
            std::fs::read_dir(entry.path()).into_iter().flatten().filter_map(Result::ok)
        })
        .map(|entry| entry.path())
        .filter(|path| path.join(".git").is_file())
        .collect();
    folders.sort();
    // Cache every linked worktree seen from each `git worktree list` call so a
    // repository with N worktrees invokes git once instead of N times.
    let mut cached: HashMap<PathBuf, (PathBuf, Option<String>)> = HashMap::new();
    for folder in folders {
        let hit = cached
            .get(&folder)
            .cloned()
            .or_else(|| std::fs::canonicalize(&folder).ok().and_then(|c| cached.get(&c).cloned()));
        let (main_path, branch) = match hit {
            Some(found) => found,
            None => {
                let Ok(listing) = git::worktrees(&folder) else { continue };
                let Some(main) = listing.first() else { continue };
                let mut matched: Option<Option<String>> = None;
                let folder_canon = std::fs::canonicalize(&folder).ok();
                for entry in listing.iter().skip(1) {
                    let pair = (main.path.clone(), entry.branch.clone());
                    cached.entry(entry.path.clone()).or_insert_with(|| pair.clone());
                    let entry_canon = std::fs::canonicalize(&entry.path).ok();
                    if let Some(ref ec) = entry_canon {
                        cached.entry(ec.clone()).or_insert_with(|| pair.clone());
                    }
                    if matched.is_none()
                        && (entry.path == folder
                            || (folder_canon.is_some() && folder_canon == entry_canon))
                    {
                        matched = Some(entry.branch.clone());
                    }
                }
                let Some(branch) = matched else { continue };
                (main.path.clone(), branch)
            }
        };
        let repo_id = roots.entry(main_path.clone()).or_insert_with(|| {
            let id = main_path.to_string_lossy().into_owned();
            catalog.repos.push(Repo {
                id: id.clone(),
                name: main_path
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default(),
                root_path: Some(main_path.clone()),
                ..Repo::default()
            });
            id
        });
        catalog.workspaces.push(Workspace {
            id: folder.to_string_lossy().into_owned(),
            repo_id: repo_id.clone(),
            branch,
            state: "ready".into(),
            path: Some(folder),
            archive_commit: None,
        });
    }
    catalog
}
